#!/usr/bin/env bash

# ===== provider-activity.sh =====
# Shared definition of "the provider is busy" for tools/multicloud-manager.sh
# and tools/monitor-verda-activity.sh.
#
# Busy means at least one pod that Liqo actually offloaded is Running or
# Pending. Liqo also assigns system DaemonSets (kindnet, kube-proxy, ...) to a
# virtual node even when their namespace is not offloaded; those pods stay
# Pending with reason OffloadingBackOff and must NOT keep the VM alive.
#
# Callers provide:
#   PROVIDER_CLUSTER_ID (or PROVIDER) - virtual node name
#   OFFLOAD_NAMESPACES                 - fallback when NamespaceOffloading is
#                                        unavailable (CONFIG_OFFLOAD_NAMESPACES
#                                        is accepted for the standalone monitor)
#
# provider_active_pods prints "<namespace>/<name>" lines.
# Return: 0 = query succeeded (empty output = idle), 1 = kubectl failed.
# ==================================================

# Namespaces Liqo is actually extending. NamespaceOffloading is the source of
# truth; the configured list is kept as a fallback (and as a union) because it
# also covers namespaces that have not been reconciled yet.
provider_offloaded_namespaces() {
    local discovered fallback ns
    fallback="${OFFLOAD_NAMESPACES:-${CONFIG_OFFLOAD_NAMESPACES:-kubeflow mlflow}}"
    discovered="$(kubectl get namespaceoffloadings.offloading.liqo.io -A \
        --no-headers \
        -o custom-columns='NS:.metadata.namespace,PHASE:.status.offloadingPhase' \
        2>/dev/null | awk '$2 == "Ready" {print $1}')"
    {
        [[ -n "$discovered" ]] && printf '%s\n' "$discovered"
        for ns in $fallback; do printf '%s\n' "$ns"; done
    } | sort -u
}

# Print the real offloaded workload pods, or return 1 when the pod list could
# not be read. The caller must treat rc 1 as "unknown", never as "idle".
provider_active_pods() {
    local node nss out
    node="${PROVIDER_CLUSTER_ID:-${PROVIDER:-cluster-b}}"
    nss=" $(provider_offloaded_namespaces | tr '\n' ' ') "

    # Capture stderr too: a failed API call must not look like an empty list.
    if ! out="$(kubectl get pods --all-namespaces \
            --field-selector "spec.nodeName=${node}" \
            --no-headers \
            -o custom-columns='NS:.metadata.namespace,NAME:.metadata.name,PHASE:.status.phase,REASON:.status.reason' \
            2>&1)"; then
        printf '%s\n' "$out" >&2
        return 1
    fi

    awk -v nss="$nss" '
        ($3 == "Running" || $3 == "Pending") &&
        $4 != "OffloadingBackOff" &&
        index(nss, " " $1 " ") > 0 { print $1 "/" $2 }' <<<"$out"
}
