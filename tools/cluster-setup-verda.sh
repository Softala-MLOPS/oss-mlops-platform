#!/bin/bash
set -euo pipefail

# ===== Verda VM Startup Script (Liqo) =====
# This script sets up a Verda VM as a Provider cluster for Liqo peering.
# It replaces the old ClusterSetupDC.sh which used Submariner.
#
# What this script does:
#   1. Installs system dependencies
#   2. Configures kernel for Kubernetes networking
#   3. Optionally installs the NVIDIA container toolkit (GPU support)
#   4. Installs k3s
#   5. Sets up the kubeconfig and waits for the k3s API
#   6. Exports the kubeconfig (cluster-b.yaml) with the public IP
#   7. Installs liqoctl and Liqo at the central LIQO_VERSION from
#      tools/liqo-version.conf, verifying both client and provider server
#   8. Installs NVIDIA device plugin with correct runtimeClassName (GPU support)
#
# After this script runs, you still need to:
#   - Transfer cluster-b.yaml to cPouta
#   - Run the local consumer install (tools/consumer-setup.sh) if not done yet
#   - Run liqoctl peer from cPouta
#   - Run liqoctl offload commands from cPouta
#   - Advertise GPU (Liqo v1.x): patch the VirtualNode's resourceQuota -
#     kubectl patch virtualnode cluster-b -n liqo-tenant-cluster-b --type=merge -p '{"spec":{"resourceQuota":{"hard":{"nvidia.com/gpu":"1"}}}}'
#     (the v0.x-era ResourceSlice patch no longer applies: the ResourceSlice
#     is only the auth handshake now, and bare 'resourceslice' resolves to
#     the unrelated Kubernetes DRA ResourceSlice)
#   - Label virtual node: kubectl label node cluster-b nvidia.com/gpu=true
#   - For GPU support: ENABLE_NVIDIA_TOOLKIT=true ./cluster-setup-verda.sh
#
# Usage: Run as root on a fresh Ubuntu 24.04 VM on Verda
# ======================================================

# ===== shared config (tools/configure.sh) =====
# Defaults can come from tools/multicloud.conf (next to this script, or via
# MLOPS_MULTICLOUD_CONFIG); multicloud-setup.sh passes its values as env vars,
# which win over the config either way.
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
CONF="${MLOPS_MULTICLOUD_CONFIG:-${SCRIPT_DIR}/multicloud.conf}"
LIQO_VERSION_FILE="${SCRIPT_DIR}/liqo-version.conf"

# The Liqo release is centralized in tools/liqo-version.conf. On the provider
# that file may not be copied along with this script; multicloud-setup.sh
# passes the same value as LIQO_VERSION, which is captured here as the one-run
# override. A LIQO_VERSION left in an older config file is ignored.
_liqo_version_override="${LIQO_VERSION:-}"
if [[ -f "$CONF" ]]; then
    # shellcheck source=/dev/null
    . "$CONF"
fi
if [[ -f "$LIQO_VERSION_FILE" ]]; then
    # shellcheck source=/dev/null
    . "$LIQO_VERSION_FILE"
elif [[ -z "$_liqo_version_override" ]]; then
    echo "ERROR: missing Liqo version file: ${LIQO_VERSION_FILE} (and no LIQO_VERSION override)" >&2
    exit 1
fi
if [[ -n "$_liqo_version_override" ]]; then
    LIQO_VERSION="$_liqo_version_override"
fi
unset _liqo_version_override
[[ -n "${LIQO_VERSION:-}" ]] || { echo "ERROR: LIQO_VERSION is empty" >&2; exit 1; }

CLUSTER_ID="${CLUSTER_ID:-cluster-b}"
ENABLE_NVIDIA_TOOLKIT="${ENABLE_NVIDIA_TOOLKIT:-false}"
MARKER="/var/lib/verda-liqo-start.done"

log() { echo "[startup] $(date '+%H:%M:%S') $*"; }

# ===== Liqo version helpers =====
# liqoctl installs the chart matching its own client version, and a client
# different from the deployed server breaks later with a confusing error.
# Client checks use --client (no cluster needed); server checks read the Liqo
# installed in the explicitly selected cluster. Both are compared ignoring a
# leading "v".
normalize_version() {
    local v=${1:-}
    v="${v#v}"
    v="${v#V}"
    printf '%s' "$v"
}

liqoctl_client_version() {
    command -v liqoctl >/dev/null 2>&1 || return 1
    liqoctl version --client 2>/dev/null \
        | awk '/Client version[[:space:]]*:/{print $3; exit}'
}

liqoctl_server_version() { # [kubeconfig] - Liqo server in that cluster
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

export HOME="${HOME:-/root}"

# apt-get wrapper: on a fresh VM, cloud-init/unattended-upgrades hold the apt
# lock during first boot and apt-get fails with exit 100. Wait for cloud-init,
# then retry apt-get while the lock is busy.
apt_get() {
    for _ in $(seq 1 30); do
        if apt-get -o DPkg::Lock::Timeout=300 "$@"; then
            return 0
        fi
        log "apt-get $* failed (busy apt lock?), retrying in 10s..."
        sleep 10
    done
    log "ERROR: apt-get $* failed after many attempts"
    return 1
}

if command -v cloud-init >/dev/null 2>&1; then
    log "Waiting for cloud-init (first-boot background setup)..."
    cloud-init status --wait >/dev/null 2>&1 || true
fi

# Skip if already ran - but only when the local Liqo installation still
# matches LIQO_VERSION. A stale client/server must be repaired, not skipped.
if [ -f "$MARKER" ]; then
    current_client="$(liqoctl_client_version || true)"
    current_server="$(liqoctl_server_version /root/.kube/config || true)"
    if version_is "$current_client" "$LIQO_VERSION" \
        && version_is "$current_server" "$LIQO_VERSION"; then
        log "Setup already completed (Liqo ${LIQO_VERSION}). Delete $MARKER to re-run."
        exit 0
    fi
    log "Setup marker exists but the Liqo version is missing/out of date"
    log "  client: ${current_client:-missing}  provider server: ${current_server:-unknown}  required: ${LIQO_VERSION}"
    log "Re-running the version enforcement (delete $MARKER to force a full re-run)."
fi

# ===== 1. System Dependencies =====
log "Installing system dependencies..."
export DEBIAN_FRONTEND=noninteractive
apt_get update -y
apt_get install -y --no-install-recommends \
    curl ca-certificates gnupg lsb-release jq iproute2 \
    iptables iputils-ping conntrack socat python3

# ===== 2. Kernel Configuration =====
log "Configuring kernel for Kubernetes networking..."
modprobe br_netfilter || true
echo br_netfilter > /etc/modules-load.d/k8s.conf
cat > /etc/sysctl.d/99-k8s.conf <<EOF
net.ipv4.ip_forward=1
net.bridge.bridge-nf-call-iptables=1
EOF
sysctl --system

# ===== 3. NVIDIA Toolkit (optional) =====
if [ "$ENABLE_NVIDIA_TOOLKIT" = "true" ]; then
    if ! command -v nvidia-ctk >/dev/null 2>&1; then
        log "Installing NVIDIA container toolkit..."
        # The repo .list is distro-agnostic - there is no per-distro path
        # ('stable/deb/${ID}${VERSION_ID}/...' 404s) and apt substitutes
        # $(ARCH) in the .list itself. Remove the old keyring first: gpg
        # --dearmor prompts before overwriting, which fails without a tty.
        rm -f /usr/share/keyrings/nvidia-container-toolkit-keyring.gpg
        curl -fsSL https://nvidia.github.io/libnvidia-container/gpgkey \
            | gpg --dearmor -o /usr/share/keyrings/nvidia-container-toolkit-keyring.gpg
        curl -fsSL "https://nvidia.github.io/libnvidia-container/stable/deb/nvidia-container-toolkit.list" \
            | sed 's#deb https://#deb [signed-by=/usr/share/keyrings/nvidia-container-toolkit-keyring.gpg] https://#' \
            | tee /etc/apt/sources.list.d/nvidia-container-toolkit.list > /dev/null
        apt_get update -y
        apt_get install -y nvidia-container-toolkit
    else
        log "NVIDIA toolkit already installed."
    fi
else
    log "Skipping NVIDIA toolkit (set ENABLE_NVIDIA_TOOLKIT=true to install)"
fi

# ===== 4. Install k3s =====
if ! systemctl is-active --quiet k3s 2>/dev/null; then
    log "Installing k3s..."
    curl -sfL https://get.k3s.io | sh -

    # The nvidia runtime does not need to be configured manually: current k3s
    # auto-detects nvidia-container-runtime (installed above) and registers a
    # matching runtime (with runtimeClassName 'nvidia') in the base containerd
    # config it generates. A manual config.toml.tmpl must NOT be written for
    # this: k3s uses it as the WHOLE config, so a bare template drops all base
    # settings (CNI bin/conf dirs -> node stuck NotReady with "cni plugin not
    # initialized"), and including the base template conflicts with the nvidia
    # runtime the base template already defines (duplicate TOML table ->
    # containerd exits).
    if [ "$ENABLE_NVIDIA_TOOLKIT" = "true" ] && [ -d /var/lib/rancher/k3s/agent/etc/containerd ]; then
        # k3s regenerates the config on every start; give it a moment.
        sleep 5
        if grep -q "runtimes.*nvidia" /var/lib/rancher/k3s/agent/etc/containerd/config.toml 2>/dev/null; then
            log "k3s containerd has the nvidia runtime registered."
        else
            log "WARNING: nvidia runtime not found in the k3s containerd config -"
            log "         GPU pods will not start (check k3s/containerd logs)."
        fi
    fi
else
    log "k3s already running."
fi

# ===== 5. Setup kubeconfig =====
log "Setting up kubeconfig..."
mkdir -p /root/.kube
cp /etc/rancher/k3s/k3s.yaml /root/.kube/config
chmod 600 /root/.kube/config

if id ubuntu >/dev/null 2>&1; then
    mkdir -p /home/ubuntu/.kube
    cp /etc/rancher/k3s/k3s.yaml /home/ubuntu/.kube/config
    chown -R ubuntu:ubuntu /home/ubuntu/.kube
fi

# ===== 6. Wait for the k3s API =====
# k3s was only just started, so give the API server time to come up before
# anything (liqoctl, kubectl) tries to talk to it.
log "Waiting for the k3s API to become ready..."
api_ready=false
for _ in $(seq 1 60); do
    if kubectl --kubeconfig /root/.kube/config --request-timeout=5s get nodes >/dev/null 2>&1; then
        api_ready=true
        break
    fi
    sleep 2
done
if [ "$api_ready" != "true" ]; then
    log "ERROR: k3s API not ready after 120s"
    exit 1
fi
log "k3s API is ready."

# ===== 7. Export kubeconfig with public IP =====
# This runs before Liqo is installed on purpose: /root/cluster-b.yaml must
# exist for the transfer step even if the Liqo installation fails later.
log "Detecting public IP..."
PUBLIC_IP=$(curl -sf --max-time 10 http://checkip.amazonaws.com || curl -sf --max-time 10 https://ifconfig.me || true)
PUBLIC_IP=$(printf '%s' "$PUBLIC_IP" | tr -d '[:space:]')
if [ -z "$PUBLIC_IP" ]; then
    log "ERROR: could not detect the public IP, cannot build the kubeconfig"
    exit 1
fi
log "Detected public IP: ${PUBLIC_IP}"

# k3s signs its serving certificate for 127.0.0.1 only, so certificate
# validation fails when connecting through the public IP. Disable it so
# cPouta can connect without errors.
log "Disabling TLS verification for public IP access..."
kubectl config set-cluster default --insecure-skip-tls-verify=true --kubeconfig /root/.kube/config

cp /root/.kube/config /root/cluster-b.yaml
chmod 600 /root/cluster-b.yaml
sed -i "s|server: https://127.0.0.1:6443|server: https://${PUBLIC_IP}:6443|" /root/cluster-b.yaml

if ! grep -q "server: https://${PUBLIC_IP}:6443" /root/cluster-b.yaml; then
    log "ERROR: failed to rewrite the server address in /root/cluster-b.yaml"
    exit 1
fi
log "kubeconfig exported to /root/cluster-b.yaml with public IP"

# ===== 8. Install liqoctl =====
# Install liqoctl when missing, or replace it when its version does not match
# LIQO_VERSION (liqoctl install deploys the chart matching the binary's own
# version, so a stale binary yields a stale Liqo install).
current_client="$(liqoctl_client_version || true)"
if ! version_is "$current_client" "$LIQO_VERSION"; then
    if [ -n "$current_client" ]; then
        log "Replacing liqoctl ${current_client} with ${LIQO_VERSION} (client must match the provider Liqo server)..."
    else
        log "Installing liqoctl ${LIQO_VERSION}..."
    fi
    tmp_dir=$(mktemp -d)
    if ! curl --fail -LS \
            "https://github.com/liqotech/liqo/releases/download/${LIQO_VERSION}/liqoctl-linux-amd64.tar.gz" \
            | tar -xz -C "$tmp_dir"; then
        rm -rf "$tmp_dir"
        log "ERROR: could not download/extract liqoctl ${LIQO_VERSION}"
        exit 1
    fi
    install -o root -g root -m 0755 "$tmp_dir/liqoctl" /usr/local/bin/liqoctl
    rm -rf "$tmp_dir"
    hash -r
    current_client="$(liqoctl_client_version || true)"
    if ! version_is "$current_client" "$LIQO_VERSION"; then
        log "ERROR: liqoctl installation failed (client reports '${current_client:-unknown}', expected ${LIQO_VERSION})"
        exit 1
    fi
else
    log "liqoctl ${LIQO_VERSION} already installed."
fi

# ===== 9. Install Liqo on cluster =====
log "Installing Liqo ${LIQO_VERSION} with cluster-id: ${CLUSTER_ID}..."
liqoctl install k3s --cluster-id "${CLUSTER_ID}" --kubeconfig /root/.kube/config \
    --version "${LIQO_VERSION}" --skip-confirm \
    || { log "ERROR: Liqo installation failed on the provider (see the output above)"; exit 1; }

# Enforce the exact version on both sides: a client/server mismatch breaks
# later Liqo commands with a confusing error instead of an obvious one.
current_client="$(liqoctl_client_version || true)"
current_server="$(liqoctl_server_version /root/.kube/config || true)"
if ! version_is "$current_client" "$LIQO_VERSION" || ! version_is "$current_server" "$LIQO_VERSION"; then
    log "ERROR: Liqo version verification failed on the provider"
    log "  client: ${current_client:-missing}  provider server: ${current_server:-unknown}  required: ${LIQO_VERSION}"
    exit 1
fi
log "Liqo ${LIQO_VERSION} verified on the provider (client and provider server)."

# ===== Install NVIDIA device plugin (GPU support) =====
# The standard device plugin yaml does not work with k3s because it runs
# with the default container runtime instead of the NVIDIA runtime.
# Fix: download the yaml and add runtimeClassName: nvidia to the pod spec.
# Without this, the plugin cannot find the NVML library (libnvidia-ml.so.1)
# and the GPU is not advertised to Kubernetes.
if [ "$ENABLE_NVIDIA_TOOLKIT" = "true" ]; then
    log "Installing NVIDIA device plugin with runtimeClassName fix..."
    curl -o /tmp/nvidia-device-plugin.yml \
        https://raw.githubusercontent.com/NVIDIA/k8s-device-plugin/v0.14.1/nvidia-device-plugin.yml
    sed -i 's/priorityClassName: "system-node-critical"/priorityClassName: "system-node-critical"\n      runtimeClassName: nvidia/' \
        /tmp/nvidia-device-plugin.yml
    kubectl apply -f /tmp/nvidia-device-plugin.yml
    log "NVIDIA device plugin installed."
fi

# ===== Done =====
touch "$MARKER"

log "============================================"
log "Verda VM setup complete!"
log "============================================"
log ""
log "Next steps (run from cPouta):"
log "  1. Transfer kubeconfig:  wget http://${PUBLIC_IP}:8080/cluster-b.yaml"
log "     (run 'python3 -m http.server 8080' on this VM first)"
log "  2. Peer:  liqoctl peer --kubeconfig ~/.kube/config --remote-kubeconfig ~/cluster-b.yaml"
log "  3. Offload namespaces:"
log "     liqoctl offload namespace kubeflow"
log "     liqoctl offload namespace mlflow --namespace-mapping-strategy EnforceSameName --pod-offloading-strategy Local"
log "  4. [GPU only] Advertise GPU on the virtual node (Liqo v1.x: VirtualNode quota):"
log "     kubectl patch virtualnode cluster-b -n liqo-tenant-cluster-b --type=merge -p '{\"spec\":{\"resourceQuota\":{\"hard\":{\"nvidia.com/gpu\":\"1\"}}}}'"
log "     kubectl label node cluster-b nvidia.com/gpu=true"
log ""
log "Cluster ID: ${CLUSTER_ID}"
log "Public IP:  ${PUBLIC_IP}"
log "k3s:        $(kubectl get nodes -o wide 2>/dev/null | tail -1)"
log "Liqo:       $(liqoctl version --client 2>/dev/null | head -1)"
