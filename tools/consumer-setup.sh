#!/usr/bin/env bash
set -euo pipefail

# ===== consumer-setup.sh =====
# Local installation for the consumer cluster (CSC cPouta / kind-mlops-platform).
# It covers the local (consumer-side) parts of docs/multi-cloud-setup.md:
#
#   1. installs/checks the local command-line tools: jq, the Verda CLI and
#      liqoctl (the client is forced to LIQO_VERSION - a client that differs
#      from the deployed Liqo server fails later with a confusing error)
#   2. checks cluster access (kubectl + a reachable consumer cluster)
#   3. installs (or upgrades) Liqo on the consumer cluster, auto-detecting the
#      pod and service CIDRs when they are not configured
#   4. installs the offload admission policy (tools/offload-admission-policy.yaml),
#      so a GPU pod can WAIT for a provider that does not exist yet instead of
#      having to be recreated after it appears
#   5. verifies the result (client version == server version == LIQO_VERSION)
#
# This is the single place for consumer-side tool downloads/installs. The
# provider VM's own bootstrap (k3s, kubectl, liqoctl, ...) stays in
# cluster-setup-verda.sh, because it runs on the provider, not here.
#
# Usage:
#   ./consumer-setup.sh [--check] [--force]
#
#   --check   only verify the local installation; never install or upgrade.
#             tools/multicloud-setup.sh uses this before doing anything that
#             could create billable resources.
#   --force   reinstall liqoctl and re-run the Liqo install even when the
#             current installation already matches LIQO_VERSION.
#
# The script is idempotent and safe to re-run. Shared cluster values come from
# tools/multicloud.conf (written by tools/configure.sh):
# CONSUMER_CLUSTER_ID, POD_CIDR, SERVICE_CIDR.
# The Liqo version is not a per-install config value: it comes from the single
# source of truth in tools/liqo-version.conf, so the consumer client/server and
# the provider server always target the same release.
# ===========================

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
CONF="${MLOPS_MULTICLOUD_CONFIG:-${SCRIPT_DIR}/multicloud.conf}"
LIQO_VERSION_FILE="${SCRIPT_DIR}/liqo-version.conf"

# An explicit environment value wins over the shared file (tests/temporary
# pinning). Capture it before sourcing an older config that may still contain
# LIQO_VERSION; the shared file is applied afterwards, so the old value is
# ignored and the version stays centralized.
_liqo_version_override="${LIQO_VERSION:-}"
if [[ -f "$CONF" ]]; then
    # shellcheck source=/dev/null
    . "$CONF"
fi
[[ -f "$LIQO_VERSION_FILE" ]] \
    || { echo "ERROR: missing Liqo version file: ${LIQO_VERSION_FILE}" >&2; exit 1; }
# shellcheck source=/dev/null
. "$LIQO_VERSION_FILE"
if [[ -n "$_liqo_version_override" ]]; then
    LIQO_VERSION="$_liqo_version_override"
fi
unset _liqo_version_override
[[ -n "${LIQO_VERSION:-}" ]] \
    || { echo "ERROR: LIQO_VERSION is empty in ${LIQO_VERSION_FILE}" >&2; exit 1; }

CONSUMER_CLUSTER_ID="${CONSUMER_CLUSTER_ID:-kind-mlops-platform}"
POD_CIDR="${POD_CIDR:-}"
SERVICE_CIDR="${SERVICE_CIDR:-}"
OFFLOAD_NAMESPACES="${OFFLOAD_NAMESPACES:-kubeflow mlflow}"

CHECK_ONLY=false
FORCE=false
STEP=0

log()  { echo "[$(date '+%H:%M:%S')] $*"; }
note() { printf '> %s\n' "$*"; }
step() { STEP=$((STEP + 1)); log "($STEP) $*"; }
die()  { echo "ERROR: $*" >&2; exit 1; }

usage() {
    sed -n '/^# ===== consumer-setup.sh =====$/,/^# =\{10,\}$/p' "${BASH_SOURCE[0]}" \
        | sed 's/^# \{0,1\}//'
}

while [[ $# -gt 0 ]]; do
    case "$1" in
        -h|--help) usage; exit 0 ;;
        --check)   CHECK_ONLY=true; shift ;;
        --force)   FORCE=true; shift ;;
        -*)        die "unknown option: $1 (see --help)" ;;
        *)         die "unexpected argument: $1 (see --help)" ;;
    esac
done

# ===== versions =====
# liqoctl version prints "Client version: v1.2.0" and, when a server is
# reachable, "Server version: v1.2.0". The server line is whatever cluster the
# current kubeconfig points at (the consumer here), NOT the provider. Always
# label it accordingly and query it only when checking that cluster.
# Comparisons ignore the leading "v" so a LIQO_VERSION of "1.2.0" and a binary
# reporting "v1.2.0" are the same version.

normalize_version() {
    local v=${1:-}
    v="${v#v}"
    v="${v#V}"
    printf '%s' "$v"
}

liqoctl_client_version() {
    command -v liqoctl >/dev/null 2>&1 || return 1
    # --client never contacts a cluster; this is the binary's own version.
    liqoctl version --client 2>/dev/null \
        | awk '/Client version[[:space:]]*:/{print $3; exit}'
}

liqoctl_server_version() { # [kubeconfig] - version of the Liqo server in that cluster
    command -v liqoctl >/dev/null 2>&1 || return 1
    local kubeconfig="${1:-}" v
    local -a args=(version)
    [[ -n "$kubeconfig" ]] && args+=(--kubeconfig "$kubeconfig")
    v="$(liqoctl "${args[@]}" 2>/dev/null \
        | awk '/Server version[[:space:]]*:/{print $3; exit}')" || return 1
    case "$v" in
        ""|Unknown|unknown) return 0 ;;
    esac
    printf '%s' "$v"
}

version_is() { # version expected
    [[ "$(normalize_version "${1:-}")" == "$(normalize_version "${2:-}")" ]]
}

# ===== local tool helpers =====

VERDA_CLI_INSTALLER="https://raw.githubusercontent.com/verda-cloud/verda-cli/main/scripts/install.sh"

# Print the Verda CLI path, accepting both PATH and the ~/.local/bin install
# location used below. type -aP skips a shell function named "verda" (the
# setup/cleanup scripts define one around --agent) and only searches PATH.
verda_bin() {
    local bin
    if bin="$(type -aP verda 2>/dev/null | head -n1)" && [[ -n "$bin" ]]; then
        printf '%s' "$bin"
        return 0
    fi
    if [[ -x "${HOME}/.local/bin/verda" ]]; then
        printf '%s' "${HOME}/.local/bin/verda"
        return 0
    fi
    return 1
}

# ===== cluster helpers =====

liqo_deployed() {
    kubectl -n liqo get deploy liqo-controller-manager >/dev/null 2>&1
}

detect_pod_cidr() {
    kubectl get nodes -o jsonpath='{.items[*].spec.podCIDR}' 2>/dev/null \
        | tr ' ' '\n' | awk 'NF { print; exit }' || true
}

detect_service_cidr() {
    kubectl cluster-info dump 2>/dev/null \
        | grep -m1 -E 'service-cluster-ip-range|serviceSubnet' \
        | grep -oE '([0-9]{1,3}\.){3}[0-9]{1,3}/[0-9]{1,2}' | head -1 || true
}

require_cluster() {
    command -v kubectl >/dev/null 2>&1 \
        || die "'kubectl' not found - install it and configure KUBECONFIG for the consumer cluster"
    kubectl get nodes >/dev/null 2>&1 \
        || die "cannot reach the consumer cluster (check KUBECONFIG / current context)"
}

# ===== checks (also used by --check / the setup scripts) =====

check_local_installation() {
    local problems=() client server

    command -v kubectl >/dev/null 2>&1 \
        || problems+=("kubectl is not installed")
    command -v jq >/dev/null 2>&1 \
        || problems+=("jq is not installed")
    verda_bin >/dev/null 2>&1 \
        || problems+=("the Verda CLI is not installed")
    command -v liqoctl >/dev/null 2>&1 \
        || problems+=("liqoctl is not installed")

    if command -v kubectl >/dev/null 2>&1; then
        if ! kubectl get nodes >/dev/null 2>&1; then
            problems+=("cannot reach the consumer cluster (check KUBECONFIG / current context)")
        elif ! liqo_deployed; then
            problems+=("Liqo is not installed on the consumer cluster")
        fi
    fi

    if command -v liqoctl >/dev/null 2>&1; then
        client="$(liqoctl_client_version || true)"
        if [[ -z "$client" ]]; then
            problems+=("cannot determine the liqoctl client version")
        elif ! version_is "$client" "$LIQO_VERSION"; then
            problems+=("liqoctl client version ${client} does not match the required ${LIQO_VERSION}")
        fi

        # Only read the consumer's server version when the client is usable;
        # an old client may fail against a newer server with a confusing error.
        if [[ -n "$client" ]] && version_is "$client" "$LIQO_VERSION"; then
            server="$(liqoctl_server_version || true)"
            if [[ -z "$server" ]]; then
                problems+=("cannot determine the Liqo server version on the consumer")
            elif ! version_is "$server" "$LIQO_VERSION"; then
                problems+=("Liqo server on the consumer is ${server}, expected ${LIQO_VERSION} (client and server must match)")
            fi
        fi
    fi

    if (( ${#problems[@]} > 0 )); then
        echo "ERROR: the local installation (consumer, cPouta) is missing or out of date:" >&2
        printf '  - %s\n' "${problems[@]}" >&2
        printf '  run: %s\n' "${SCRIPT_DIR}/consumer-setup.sh" >&2
        printf '  or enable CONSUMER_INSTALL=true in tools/multicloud.conf / tools/configure.sh\n' >&2
        exit 1
    fi
}

# ===== installation =====

install_jq() {
    if command -v jq >/dev/null 2>&1; then
        note "jq already installed ($(command -v jq))"
        return 0
    fi
    command -v apt-get >/dev/null 2>&1 \
        || die "jq is not installed and apt-get is unavailable (install jq with your package manager)"
    log "installing jq..."
    local -a apt=(apt-get -o DPkg::Lock::Timeout=300)
    if [[ $EUID -ne 0 ]]; then
        command -v sudo >/dev/null 2>&1 \
            || die "sudo is required to install jq (or run this script as root)"
        apt=(sudo "${apt[@]}")
    fi
    "${apt[@]}" update -y >/dev/null \
        || die "apt-get update failed (see the output above)"
    "${apt[@]}" install -y --no-install-recommends jq >/dev/null \
        || die "could not install jq with apt-get (see the output above)"
    command -v jq >/dev/null 2>&1 \
        || die "jq installation finished but jq is still not on the PATH"
    note "jq installed"
}

install_verda_cli() {
    local bin_dir="${HOME}/.local/bin" installer existing
    if existing="$(verda_bin)"; then
        note "Verda CLI already installed (${existing})"
        return 0
    fi
    command -v curl >/dev/null 2>&1 \
        || die "'curl' is required to install the Verda CLI"
    log "installing the Verda CLI to ${bin_dir} ..."
    mkdir -p "$bin_dir" || die "cannot create ${bin_dir}"
    installer="$(mktemp)" || die "cannot create a temporary file"
    if ! curl --fail -sSL "$VERDA_CLI_INSTALLER" -o "$installer"; then
        rm -f "$installer"
        die "cannot download the Verda CLI installer (check network access)"
    fi
    if ! VERDA_INSTALL_DIR="$bin_dir" bash "$installer"; then
        rm -f "$installer"
        die "Verda CLI installation failed (see the output above)"
    fi
    rm -f "$installer"
    [[ -x "$bin_dir/verda" ]] \
        || die "the Verda CLI installer did not create ${bin_dir}/verda"
    case ":${PATH}:" in
        *":${bin_dir}:"*) ;;
        *) export PATH="${bin_dir}:${PATH}" ;;
    esac
    # Make 'verda' available in future shells as well (idempotent).
    grep -qxF 'export PATH="$HOME/.local/bin:$PATH"' "${HOME}/.bashrc" 2>/dev/null \
        || echo 'export PATH="$HOME/.local/bin:$PATH"' >> "${HOME}/.bashrc"
    hash -r
    note "Verda CLI installed (${bin_dir}/verda)"
}

install_liqoctl() {
    local current tmp
    current="$(liqoctl_client_version || true)"

    if $FORCE || ! version_is "$current" "$LIQO_VERSION"; then
        if [[ -n "$current" ]]; then
            log "replacing liqoctl ${current} with ${LIQO_VERSION} (the client must match the Liqo server on this cluster)"
        else
            log "installing liqoctl ${LIQO_VERSION}..."
        fi

        command -v curl >/dev/null 2>&1 || die "'curl' is required to install liqoctl"
        command -v tar  >/dev/null 2>&1 || die "'tar' is required to install liqoctl"

        tmp="$(mktemp -d)" || die "cannot create a temporary directory"
        if ! curl --fail -LS \
                "https://github.com/liqotech/liqo/releases/download/${LIQO_VERSION}/liqoctl-linux-amd64.tar.gz" \
                | tar -xz -C "$tmp"; then
            rm -rf "$tmp"
            die "could not download/extract liqoctl ${LIQO_VERSION} (check network access and the version in LIQO_VERSION)"
        fi
        [[ -x "$tmp/liqoctl" ]] \
            || { rm -rf "$tmp"; die "the liqoctl ${LIQO_VERSION} archive did not contain a liqoctl binary"; }

        if [[ $EUID -eq 0 ]]; then
            install -o root -g root -m 0755 "$tmp/liqoctl" /usr/local/bin/liqoctl \
                || { rm -rf "$tmp"; die "could not install liqoctl to /usr/local/bin"; }
        else
            command -v sudo >/dev/null 2>&1 \
                || { rm -rf "$tmp"; die "sudo is required to install liqoctl to /usr/local/bin (or run this script as root)"; }
            sudo install -o root -g root -m 0755 "$tmp/liqoctl" /usr/local/bin/liqoctl \
                || { rm -rf "$tmp"; die "could not install liqoctl to /usr/local/bin"; }
        fi
        rm -rf "$tmp"
        hash -r

        current="$(liqoctl_client_version || true)"
        version_is "$current" "$LIQO_VERSION" \
            || die "liqoctl installation finished but the client reports '${current:-unknown}' instead of ${LIQO_VERSION}"
        note "liqoctl ${current} installed"
    else
        note "liqoctl ${current} already matches ${LIQO_VERSION}"
    fi
}

install_liqo() {
    local server

    if liqo_deployed && ! $FORCE; then
        server="$(liqoctl_server_version || true)"
        if version_is "$server" "$LIQO_VERSION"; then
            note "Liqo ${server} already installed on the consumer"
            return 0
        fi
        log "Liqo server on the consumer '${server:-unknown}' differs from ${LIQO_VERSION}; upgrading..."
    else
        # 'liqoctl uninstall' leaves an empty namespace behind and Helm keeps
        # old CRDs, which reject fields added in newer Liqo versions. Clean
        # those leftovers before a fresh install.
        if kubectl get ns liqo >/dev/null 2>&1; then
            note "removing leftover 'liqo' namespace from a previous uninstall"
            kubectl delete ns liqo --ignore-not-found --wait=true --timeout=180s >/dev/null \
                || die "could not remove the leftover 'liqo' namespace (inspect with: kubectl get all -n liqo)"
        fi
        local stale_crds
        stale_crds="$(kubectl get crds -o name 2>/dev/null | grep -c '\.liqo\.io$' || true)"
        if [[ "$stale_crds" -gt 0 ]]; then
            note "removing ${stale_crds} stale Liqo CRDs left by a previous install"
            kubectl get crds -o name | grep '\.liqo\.io$' | xargs -r kubectl delete >/dev/null
        fi
    fi

    [[ -n "$POD_CIDR" ]]     || POD_CIDR="$(detect_pod_cidr)"
    [[ -n "$SERVICE_CIDR" ]] || SERVICE_CIDR="$(detect_service_cidr)"
    [[ -n "$POD_CIDR" ]] \
        || die "could not detect the consumer pod CIDR (set POD_CIDR in tools/multicloud.conf)"
    [[ -n "$SERVICE_CIDR" ]] \
        || die "could not detect the consumer service CIDR (set SERVICE_CIDR in tools/multicloud.conf)"
    note "pod CIDR:     $POD_CIDR"
    note "service CIDR: $SERVICE_CIDR"

    liqoctl install --cluster-id "$CONSUMER_CLUSTER_ID" \
        --pod-cidr "$POD_CIDR" --service-cidr "$SERVICE_CIDR" \
        --version "$LIQO_VERSION" --skip-confirm \
        || die "Liqo installation failed on the consumer (see the output above)"

    server="$(liqoctl_server_version || true)"
    version_is "$server" "$LIQO_VERSION" \
        || die "Liqo installation finished but the server on the consumer reports '${server:-unknown}' instead of ${LIQO_VERSION}"
    note "Liqo ${server} installed on the consumer"
}

# ===== offload admission policy =====

cluster_serves_mutation_policy() {
    kubectl api-resources --api-group=admissionregistration.k8s.io 2>/dev/null \
        | awk '{print $1}' | grep -qx mutatingadmissionpolicies
}

# GPU pods must be able to wait for a provider that does not exist yet: Liqo
# injects the virtual-node toleration at pod ADMISSION time, so a pod created
# before the peering can never schedule onto the provider it triggered. The
# policy (pure CEL, no webhook) adds that toleration - and the runtimeClassName
# the k3s provider needs - to GPU pods in the namespaces labelled here.
install_offload_policy() {
    local policy="${SCRIPT_DIR}/offload-admission-policy.yaml" ns

    if ! cluster_serves_mutation_policy; then
        note "cluster does not serve MutatingAdmissionPolicy (needs Kubernetes >= 1.34)"
        note "  GPU pods must then be created after the provider is peered"
        return 0
    fi
    [[ -f "$policy" ]] || die "policy manifest not found: $policy"

    # The policy sets runtimeClassName: nvidia, and the API server rejects pods
    # naming a RuntimeClass that does not exist - so install the stub first
    # (it never runs on the consumer; the pod only runs on the provider).
    kubectl apply -f - >/dev/null <<'EOF'
apiVersion: node.k8s.io/v1
kind: RuntimeClass
metadata:
  name: nvidia
handler: nvidia
EOF

    for ns in $OFFLOAD_NAMESPACES; do
        if kubectl get ns "$ns" >/dev/null 2>&1; then
            kubectl label ns "$ns" mlops.offload/enabled=true --overwrite >/dev/null
            note "labelled namespace ${ns} (GPU pods there wait for the provider)"
        else
            note "namespace ${ns} does not exist yet - label it to enable GPU demand there"
        fi
    done

    kubectl apply -f "$policy" >/dev/null \
        || die "could not apply ${policy}"
    note "offload admission policy installed"
}

check_offload_policy() {
    if ! cluster_serves_mutation_policy; then
        note "WARNING: cluster does not serve MutatingAdmissionPolicy (Kubernetes < 1.34)"
        note "  GPU pods must be created after the provider is peered"
        return 0
    fi
    if ! kubectl get mutatingadmissionpolicy offload-gpu-pods >/dev/null 2>&1 \
        || ! kubectl get mutatingadmissionpolicybinding offload-gpu-pods >/dev/null 2>&1; then
        note "WARNING: offload admission policy is not installed - GPU pods cannot wait for a provider"
        note "  fix: ${SCRIPT_DIR}/consumer-setup.sh"
    fi
}

# ===== main =====

if $CHECK_ONLY; then
    check_local_installation
    check_offload_policy
    note "local installation (consumer, cPouta) is present: jq, Verda CLI, liqoctl and Liqo ${LIQO_VERSION}"
    exit 0
fi

step "installing/checking local command-line tools (jq, Verda CLI, liqoctl)"
install_jq
install_verda_cli
install_liqoctl

step "checking cluster access (consumer, cPouta)"
require_cluster

step "installing/checking Liqo on the consumer"
install_liqo

step "installing the offload admission policy (GPU pods wait for the provider)"
install_offload_policy

step "verifying the local installation"
check_local_installation
note "local installation (consumer, cPouta) is ready (jq, Verda CLI, liqoctl and Liqo ${LIQO_VERSION})"
