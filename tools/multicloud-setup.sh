#!/usr/bin/env bash
set -euo pipefail

# ===== multicloud-setup.sh =====
# Easy multi-cloud setup. Run from the consumer (cPouta / OSS-MLOps Platform).
# Replaces the manual steps in docs/multi-cloud-setup.md (sections 3-6):
#
#   1. Runs cluster-setup-verda.sh over SSH (skipped if already done)
#   2. Pulls the provider kubeconfig (SSH)
#   3. Installs liqoctl + Liqo on the consumer (pod/service CIDRs auto-detected)
#   4. Peers the clusters
#   5. Offloads kubeflow + mlflow (istio-system with --with-inference)
#   6. With --gpu: advertises the provider GPU through Liqo (NOT TESTED)
#
# Every step is skipped when already done, so it is safe to re-run
# after a failure, a VM recreation or a reboot.
#
# Usage:
#   ./multicloud-setup.sh <verda-public-ip> [--gpu] [--with-inference]
#
#   --gpu             provider has a GPU (installs the NVIDIA toolkit, patches Liqo)
#   --with-inference  also offload istio-system (needed by the KServe inference step)
#
# Make sure to add the SSH public key of the cPouta VM during Verda VM creation.
#
# Disconnect with: tools/liqo-cleanup.sh
# ===========================

# Adjust the following to change cluster IDs, versions, timeouts etc.
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
CLUSTER_ID="cluster-b"                     # Liqo cluster-id of the provider VM
CONSUMER_CLUSTER_ID="kind-mlops-platform"  # Liqo cluster-id of the consumer
LIQO_VERSION="v1.0.1"
OUT="$HOME/cluster-b.yaml"                 # where the provider kubeconfig is stored
REMOTE_SETUP="${SCRIPT_DIR}/cluster-setup-verda.sh"
POD_CIDR=""                                # empty = auto-detect on the consumer
SERVICE_CIDR=""                            # empty = auto-detect on the consumer
GPU_COUNT=1
BOOTSTRAP_TIMEOUT=1200                     # seconds to wait for the provider setup
PEER_TIMEOUT=300                           # seconds to wait for the virtual node

# Provider-side paths (written by the remote bootstrap)
REMOTE_SCRIPT="/tmp/cluster-setup-verda.sh"
REMOTE_LOG="/tmp/cluster-setup-verda.log"
REMOTE_EXIT="/tmp/cluster-setup-verda.exit"
MARKER="/var/lib/verda-liqo-start.done"

# ===== arguments =====
usage() {
    sed -n '/^# ===== multicloud-setup.sh =====$/,/^# =\{10,\}$/p' "${BASH_SOURCE[0]}" \
        | sed 's/^# \{0,1\}//'
}

die() {
    echo "ERROR: $*" >&2
    exit 1
}

GPU=false
WITH_INFERENCE=false
case "${1:-}" in
    "")        usage >&2; exit 1 ;;
    -h|--help) usage; exit 0 ;;
    *)         VERDA_HOST="$1"; shift ;;
esac
while [[ $# -gt 0 ]]; do
    case "$1" in
        --gpu)            GPU=true; shift ;;
        --with-inference) WITH_INFERENCE=true; shift ;;
        -h|--help)        usage; exit 0 ;;
        *)                die "unknown option: $1 (see --help)" ;;
    esac
done

STEP=0

log() {
    echo "[$(date '+%H:%M:%S')] $*"
}

note() {
    printf '> %s\n' "$*"
}

step() {
    STEP=$((STEP + 1))
    log "($STEP) $*"
}

trap 'echo "ERROR: setup failed at line $LINENO" >&2' ERR

TENANT_NS="liqo-tenant-${CLUSTER_ID}"

# Run a command on the provider VM as root. Arguments are expanded locally on
# purpose (paths, flags).
# shellcheck disable=SC2029
run_remote() {
    ssh "${SSH_OPTS[@]}" "root@${VERDA_HOST}" "$@"
}

# ===== helpers =====

# Consumer pod CIDR (first node), e.g. 10.244.0.0/24 on kind.
detect_pod_cidr() {
    kubectl get nodes -o jsonpath='{.items[*].spec.podCIDR}' 2>/dev/null \
        | tr ' ' '\n' | awk 'NF { print; exit }' || true
}

# Consumer service CIDR, e.g. 10.96.0.0/16 on kind.
detect_service_cidr() {
    kubectl cluster-info dump 2>/dev/null \
        | grep -m1 -E 'service-cluster-ip-range|serviceSubnet' \
        | grep -oE '([0-9]{1,3}\.){3}[0-9]{1,3}/[0-9]{1,2}' | head -1 || true
}

# Wait until the provider bootstrap writes its exit code; report success or die.
wait_for_provider_bootstrap() {
    local elapsed=0 rc
    log "waiting for the provider bootstrap (timeout ${BOOTSTRAP_TIMEOUT}s)..."
    while (( elapsed < BOOTSTRAP_TIMEOUT )); do
        if run_remote "test -f ${REMOTE_EXIT}" 2>/dev/null; then
            rc=$(run_remote "cat ${REMOTE_EXIT}" | tr -d '[:space:]')
            if [[ "$rc" == "0" ]] && run_remote "test -f ${MARKER}" 2>/dev/null; then
                log "provider bootstrap complete"
                return 0
            fi
            run_remote "tail -n 25 ${REMOTE_LOG}" || true
            die "provider bootstrap failed (exit code ${rc:-?}), see log above"
        fi
        sleep 15
        elapsed=$((elapsed + 15))
    done
    run_remote "tail -n 25 ${REMOTE_LOG}" || true
    die "provider bootstrap timed out after ${BOOTSTRAP_TIMEOUT}s"
}

# Wait until the Liqo virtual node is Ready.
wait_for_virtual_node() {
    local elapsed=0 ready
    while (( elapsed < PEER_TIMEOUT )); do
        ready=$(kubectl get node "$CLUSTER_ID" 2>/dev/null \
            -o jsonpath='{.status.conditions[?(@.type=="Ready")].status}' || true)
        if [[ "$ready" == "True" ]]; then
            log "virtual node $CLUSTER_ID is Ready"
            return 0
        fi
        sleep 5
        elapsed=$((elapsed + 5))
    done
    die "virtual node $CLUSTER_ID not Ready after ${PEER_TIMEOUT}s (check 'liqoctl info')"
}

# Offload a namespace if it exists on the consumer.
offload_namespace() {
    local ns=$1; shift
    if ! kubectl get ns "$ns" >/dev/null 2>&1; then
        note "namespace $ns not present on the consumer, skipping offload"
        return 0
    fi
    liqoctl offload namespace "$ns" "$@"
}

# ===== (1) preflight =====
step "checking prerequisites (consumer)"
for cmd in kubectl ssh curl; do
    command -v "$cmd" >/dev/null 2>&1 || die "'$cmd' not found on this machine"
done
kubectl get nodes >/dev/null 2>&1 \
    || die "cannot reach the consumer cluster (check KUBECONFIG / current context)"

if ! command -v liqoctl >/dev/null 2>&1; then
    step "installing liqoctl ${LIQO_VERSION} (consumer)"
    tmp_dir=$(mktemp -d)
    curl --fail -LS \
        "https://github.com/liqotech/liqo/releases/download/${LIQO_VERSION}/liqoctl-linux-amd64.tar.gz" \
        | tar -xz -C "$tmp_dir"
    if [[ $EUID -eq 0 ]]; then
        install -o root -g root -m 0755 "$tmp_dir/liqoctl" /usr/local/bin/liqoctl
    else
        sudo install -o root -g root -m 0755 "$tmp_dir/liqoctl" /usr/local/bin/liqoctl
    fi
    rm -rf "$tmp_dir"
fi

step "checking SSH access to the provider (root@${VERDA_HOST})"
mkdir -p "${HOME}/.ssh"
SSH_OPTS=(-o ConnectTimeout=10
          -o StrictHostKeyChecking=accept-new
          -o "UserKnownHostsFile=${HOME}/.ssh/multicloud-setup-known_hosts")
run_remote true >/dev/null 2>&1 \
    || die "cannot SSH to root@${VERDA_HOST} (check the IP and that your public key is registered on Verda; if the VM was recreated, delete ${HOME}/.ssh/multicloud-setup-known_hosts)"

# ===== (2) provider environment (k3s + Liqo) =====
step "setting up the provider VM"
if run_remote "test -f ${MARKER}" 2>/dev/null; then
    note "provider bootstrap already done (${MARKER})"
else
    [[ -f "$REMOTE_SETUP" ]] || die "cluster-setup-verda.sh not found at $REMOTE_SETUP"
    scp "${SSH_OPTS[@]}" "$REMOTE_SETUP" "root@${VERDA_HOST}:${REMOTE_SCRIPT}" >/dev/null
    run_remote "rm -f ${REMOTE_EXIT}" || true
    run_remote "nohup bash -c 'ENABLE_NVIDIA_TOOLKIT=${GPU} bash ${REMOTE_SCRIPT}; echo \$? > ${REMOTE_EXIT}' > ${REMOTE_LOG} 2>&1 < /dev/null & echo launched" >/dev/null
    wait_for_provider_bootstrap
fi

# ===== (3) provider kubeconfig =====
step "fetching the provider kubeconfig"
run_remote "cat /root/cluster-b.yaml" > "$OUT"
chmod 600 "$OUT"
grep -q "server: https://" "$OUT" || die "$OUT does not look like a kubeconfig"
kubectl --kubeconfig "$OUT" get nodes >/dev/null 2>&1 \
    || die "cannot reach the provider API with $OUT"
note "saved to $OUT"

# ===== (4) Liqo on the consumer =====
step "installing Liqo (consumer)"
if kubectl get ns liqo >/dev/null 2>&1; then
    note "Liqo already installed"
else
    [[ -n "$POD_CIDR" ]]     || POD_CIDR=$(detect_pod_cidr)
    [[ -n "$SERVICE_CIDR" ]] || SERVICE_CIDR=$(detect_service_cidr)
    [[ -n "$POD_CIDR" ]]     || die "could not detect the consumer pod CIDR (set POD_CIDR in this script)"
    [[ -n "$SERVICE_CIDR" ]] || die "could not detect the consumer service CIDR (set SERVICE_CIDR in this script)"
    note "pod CIDR:     $POD_CIDR"
    note "service CIDR: $SERVICE_CIDR"
    liqoctl install --cluster-id "$CONSUMER_CLUSTER_ID" \
        --pod-cidr "$POD_CIDR" --service-cidr "$SERVICE_CIDR"
fi

# ===== (5) peering =====
step "peering the clusters"
if kubectl get node "$CLUSTER_ID" >/dev/null 2>&1; then
    note "virtual node $CLUSTER_ID already present, skipping peering"
else
    # A recreated provider VM leaves a stale nonce secret behind, which makes
    # peering fail at the authentication step. Always drop it before peering.
    kubectl delete secret liqo-signed-nonce -n "$TENANT_NS" --ignore-not-found >/dev/null 2>&1 || true
    liqoctl peer --remote-kubeconfig "$OUT"
    wait_for_virtual_node
fi

# ===== (6) namespace offloading =====
step "offloading namespaces"
offload_namespace kubeflow --namespace-mapping-strategy EnforceSameName
offload_namespace mlflow --namespace-mapping-strategy EnforceSameName \
    --pod-offloading-strategy Local
if $WITH_INFERENCE; then
    offload_namespace istio-system --namespace-mapping-strategy EnforceSameName \
        --pod-offloading-strategy Local
fi

# ===== (7) GPU extras =====
if $GPU; then
    step "advertising the provider GPU through Liqo"
    # Liqo does not automatically advertise GPUs on the virtual node: patch the
    # ResourceSlice and label the node so GPU pods can schedule onto it.
    for _ in $(seq 1 24); do
        kubectl get resourceslice "$CLUSTER_ID" -n "$TENANT_NS" >/dev/null 2>&1 && break
        sleep 5
    done
    kubectl get resourceslice "$CLUSTER_ID" -n "$TENANT_NS" >/dev/null 2>&1 \
        || die "ResourceSlice $CLUSTER_ID not found in $TENANT_NS"
    kubectl patch resourceslice "$CLUSTER_ID" -n "$TENANT_NS" --type=merge \
        -p "{\"spec\":{\"resources\":{\"nvidia.com/gpu\":\"${GPU_COUNT}\"}}}"
    kubectl label node "$CLUSTER_ID" nvidia.com/gpu=true --overwrite
fi

# ===== done =====
echo
log "=== multi-cloud setup complete ==="
kubectl get nodes -o wide
echo
note "run the demo pipeline as usual; pods in kubeflow can now schedule onto ${CLUSTER_ID}"
note "verify peering with: liqoctl info"
note "disconnect with:     ${SCRIPT_DIR}/liqo-cleanup.sh"
note "re-run this script any time; completed steps are skipped"
