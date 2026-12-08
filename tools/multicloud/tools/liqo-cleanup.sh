#!/bin/bash
set -euo pipefail

# ===== liqo-cleanup.sh =====
# Safely disconnects a Liqo peering and removes leftover state for a
# clean new peering connection.
#
# Gets rid of offloaded namespaces, the stale nonce secret, the tenant
# namespace, the ForeignCluster CR and the virtual node.
#
# Run from the consumer cluster (cPouta / kind-mlops-platform).
# Provider kubeconfig: searched in ~, ~/.kube, the current directory and the
# workspace root. Locating the kubeconfig is needed for checking peering state
# and unpeering. Specify a path with REMOTE_KUBECONFIG=path
#
# Usage:
#   liqo-cleanup.sh                 unpeer only
#   liqo-cleanup.sh --shutdown-vm   also power off the Verda VM (kept billing!)
#   liqo-cleanup.sh --delete-vm     also DELETE the Verda VM + volumes (stops billing)
#
# The VM flags use the Verda CLI ("verda") and Verda Cloud API credentials.
#
# Shared settings come from tools/multicloud.conf (tools/configure.sh): the
# provider cluster-id (PROVIDER_CLUSTER_ID -> REMOTE_ID), kubeconfig location
# (PROVIDER_KUBECONFIG) and idle-action defaults for the monitor script.
# REMOTE_KUBECONFIG=path still overrides everything.
# ===========================

# ===== shared config (tools/configure.sh) =====
CONF="${MLOPS_MULTICLOUD_CONFIG:-$(dirname "${BASH_SOURCE[0]}")/multicloud.conf}"
if [[ -f "$CONF" ]]; then
    # shellcheck source=/dev/null
    . "$CONF"
fi

REMOTE_ID="${REMOTE_ID:-${PROVIDER_CLUSTER_ID:-cluster-b}}"
TENANT_NS="liqo-tenant-${REMOTE_ID}"
REMOTE_KUBECONFIG="${REMOTE_KUBECONFIG:-${PROVIDER_KUBECONFIG:-}}"

log()  { echo "[$(date '+%H:%M:%S')] $*"; }
note() { printf '> %s\n' "$*"; }
die()  { echo "ERROR: $*" >&2; exit 1; }
step() { STEP=$((STEP + 1)); log "($STEP/$TOTAL_STEPS) $*"; }

# Arguments: none, or one of --shutdown-vm / --delete-vm (tear the provider VM
# down through the Verda API after the cleanup). --delete-vm is the only flag
# that stops Verda billing; --shutdown-vm just powers the instance off.
VM_SHUTDOWN=false
VM_DELETE=false
if (( $# > 0 )); then
    for arg in "$@"; do
        case "$arg" in
            --shutdown-vm) VM_SHUTDOWN=true ;;
            --delete-vm)   VM_DELETE=true ;;
            *) die "unknown argument '${arg}' (usage: $0 [--shutdown-vm|--delete-vm])" ;;
        esac
    done
fi
$VM_SHUTDOWN && $VM_DELETE && die "--shutdown-vm and --delete-vm are mutually exclusive"

TOTAL_STEPS=6
{ $VM_SHUTDOWN || $VM_DELETE; } && TOTAL_STEPS=7

STEP=0

# Namespaces currently offloaded to a remote cluster (CRs and/or labels).
get_offloaded_ns() {
    {
        kubectl get namespaceoffloadings.offloading.liqo.io -A \
            -o jsonpath='{range .items[*]}{.metadata.namespace}{"\n"}{end}' 2>/dev/null || true
        kubectl get ns -o json 2>/dev/null \
            | jq -r '.items[] | select((.metadata.labels // {})["liqo.io/scheduling-enabled"]) | .metadata.name' 2>/dev/null || true
    } | sort -u | awk 'NF'
}

# Delete a resource; if finalizers block deletion (controllers cannot reach
# a dead remote cluster), strip them and retry. Failures are only reported.
delete_force() {
    local resource=$1 namespace=$2 name=$3
    local -a args=()
    [[ -n "$namespace" ]] && args=(-n "$namespace")

    kubectl delete "$resource" ${args[@]+"${args[@]}"} "$name" \
        --ignore-not-found --wait=false >/dev/null 2>&1 || true

    for _ in 1 2 3 4 5 6; do
        kubectl get "$resource" ${args[@]+"${args[@]}"} "$name" >/dev/null 2>&1 || return 0
        sleep 5
    done

    kubectl patch "$resource" ${args[@]+"${args[@]}"} "$name" --type=merge \
        -p '{"metadata":{"finalizers":[]}}' >/dev/null 2>&1 || true

    for _ in 1 2 3 4 5 6; do
        kubectl get "$resource" ${args[@]+"${args[@]}"} "$name" >/dev/null 2>&1 || return 0
        sleep 5
    done

    log "WARNING: could not delete $resource/$name"
    return 1
}

# Delete a namespace; strips finalizers from its contents if deletion stalls.
delete_namespace() {
    local ns=$1 res name
    kubectl get ns "$ns" >/dev/null 2>&1 || { note "namespace $ns not present"; return 0; }

    note "deleting namespace $ns"
    kubectl delete ns "$ns" --ignore-not-found --wait=false >/dev/null 2>&1 || true

    for _ in $(seq 1 12); do
        kubectl get ns "$ns" >/dev/null 2>&1 || { note "namespace $ns deleted"; return 0; }
        sleep 5
    done

    while read -r res; do
        [[ -z "$res" ]] && continue
        while read -r name; do
            [[ -z "$name" ]] && continue
            kubectl patch "$res" -n "$ns" "$name" --type=merge \
                -p '{"metadata":{"finalizers":[]}}' >/dev/null 2>&1 || true
        done < <(kubectl get "$res" -n "$ns" -o json 2>/dev/null \
                    | jq -r '.items[]? | select((.metadata.finalizers // []) | length > 0) | .metadata.name' \
                    2>/dev/null || true)
    done < <(kubectl api-resources --verbs=list --namespaced -o name 2>/dev/null || true)

    kubectl get ns "$ns" -o json 2>/dev/null \
        | jq '.spec.finalizers = []' \
        | kubectl replace --raw "/api/v1/namespaces/$ns/finalize" -f - >/dev/null 2>&1 || true

    for _ in 1 2 3 4 5 6; do
        kubectl get ns "$ns" >/dev/null 2>&1 || { note "namespace $ns deleted"; return 0; }
        sleep 5
    done

    log "WARNING: namespace $ns could not be deleted"
    return 1
}

# Remove offloading state from user namespaces (works with a dead peer).
sweep_offloaded_namespaces() {
    local ns crname
    local -a ns_arr=()

    mapfile -t ns_arr < <(get_offloaded_ns || true)
    if [[ ${#ns_arr[@]} -eq 0 ]]; then
        note "none"
        return 0
    fi
    note "offloaded: ${ns_arr[*]}"

    for ns in "${ns_arr[@]}"; do
        kubectl delete namespaceoffloadings.offloading.liqo.io -n "$ns" --all \
            --ignore-not-found --wait=false >/dev/null 2>&1 || true
    done

    # Give Liqo's controller a moment, then strip finalizers if it cannot
    # finish (the remote cluster is down).
    sleep 5
    for ns in "${ns_arr[@]}"; do
        for crname in $(kubectl get namespaceoffloadings.offloading.liqo.io -n "$ns" \
                -o jsonpath='{.items[*].metadata.name}' 2>/dev/null || true); do
            kubectl patch namespaceoffloadings.offloading.liqo.io -n "$ns" "$crname" \
                --type=merge -p '{"metadata":{"finalizers":[]}}' >/dev/null 2>&1 || true
            kubectl delete namespaceoffloadings.offloading.liqo.io -n "$ns" "$crname" \
                --ignore-not-found --wait=false >/dev/null 2>&1 || true
        done
        kubectl label ns "$ns" liqo.io/scheduling-enabled- --overwrite >/dev/null 2>&1 || true
    done
}

# Optional Verda VM teardown (--shutdown-vm / --delete-vm), run after the
# Liqo state has been cleaned up. Uses the Verda CLI + Verda Cloud API
# credentials (VERDA_CLIENT_ID/VERDA_CLIENT_SECRET or ~/.verda/credentials).
teardown_provider_vm() {
    step "provider VM teardown (Verda)"
    if ! VERDA_BIN="$(command -v verda 2>/dev/null)"; then
        [[ -x "${HOME}/.local/bin/verda" ]] \
            || die "the Verda CLI is required (install it with tools/consumer-setup.sh, then re-run)"
        VERDA_BIN="${HOME}/.local/bin/verda"
        export PATH="${HOME}/.local/bin:${PATH}"
    fi
    if [[ -z "${VERDA_CLIENT_ID:-}" || -z "${VERDA_CLIENT_SECRET:-}" ]] \
            && [[ ! -f "${VERDA_SHARED_CREDENTIALS_FILE:-${HOME}/.verda/credentials}" ]]; then
        die "no Verda Cloud API credentials (run '${VERDA_BIN} auth login' or export VERDA_CLIENT_ID/VERDA_CLIENT_SECRET)"
    fi

    local listing id status vm_hostname="${VM_HOSTNAME:-$REMOTE_ID}"
    listing="$("$VERDA_BIN" --agent -o json vm list)" \
        || die "cannot list Verda instances (check credentials)"
    id="$(jq -r --arg h "$vm_hostname" '[.[] | select(.hostname == $h) | .id][0] // empty' <<<"$listing")"
    if [[ -z "$id" ]]; then
        note "no Verda instance named '${vm_hostname}' - nothing to tear down"
        return 0
    fi
    status="$("$VERDA_BIN" --agent -o json vm describe "$id" | jq -r '.status // empty' 2>/dev/null || true)"

    if $VM_DELETE; then
        note "deleting instance ${vm_hostname} (${id}) including its volumes - billing stops once deletion completes"
        "$VERDA_BIN" --agent vm delete "$id" --yes --with-volumes \
            || die "could not delete instance ${id} (see output)"
        rm -f "${HOME}/.ssh/multicloud-setup-known_hosts"
        note "the old provider kubeconfig on disk (e.g. ${HOME}/cluster-b.yaml) is stale now"
    else
        if [[ "$status" == "offline" ]]; then
            note "instance ${vm_hostname} (${id}) is already powered off"
        else
            note "powering off instance ${vm_hostname} (${id})"
            "$VERDA_BIN" --agent vm action --id "$id" --action shutdown --yes \
                || die "could not shutdown instance ${id} (see output)"
            note "WARNING: the instance keeps billing until it is deleted (use --delete-vm)"
        fi
    fi
}

echo "=== running the peering cleanup script! ==="

# (1/6) environment
step "checking environment"
command -v kubectl >/dev/null 2>&1 || die "kubectl not found"
command -v liqoctl >/dev/null 2>&1 || die "liqoctl not found"
command -v jq     >/dev/null 2>&1 || die "jq not found (install it with tools/consumer-setup.sh)"
kubectl get ns default >/dev/null 2>&1 \
    || die "cannot reach the local cluster (check KUBECONFIG / current context)"
note "local cluster: $(kubectl config current-context 2>/dev/null || echo unknown)"

# Find the provider kubeconfig; newest wins so a stale copy elsewhere on
# disk cannot be picked by mistake.
if [[ -z "$REMOTE_KUBECONFIG" ]]; then
    mapfile -t configs < <(
        for candidate in "$HOME/cluster-b.yaml" "$HOME/.kube/cluster-b.yaml" \
                "./cluster-b.yaml" "$(dirname "$0")/../../cluster-b.yaml"; do
            [[ -f "$candidate" ]] && readlink -f "$candidate"
        done | sort -u
    )
    if [[ ${#configs[@]} -gt 0 ]]; then
        REMOTE_KUBECONFIG=$(ls -1t "${configs[@]}" | head -1)
    fi
fi

REMOTE_REACHABLE=false
if [[ -z "$REMOTE_KUBECONFIG" || ! -f "$REMOTE_KUBECONFIG" ]]; then
    note "remote $REMOTE_ID: kubeconfig not found"
elif kubectl --kubeconfig "$REMOTE_KUBECONFIG" --request-timeout=8s get nodes >/dev/null 2>&1; then
    REMOTE_REACHABLE=true
    note "remote $REMOTE_ID: reachable ($REMOTE_KUBECONFIG)"
else
    note "remote $REMOTE_ID: unreachable ($REMOTE_KUBECONFIG)"
fi

# (2/6) disconnect
step "disconnecting from $REMOTE_ID"
if ! $REMOTE_REACHABLE; then
    note "remote not reachable; cleaning local state"
elif timeout 200 liqoctl unpeer --remote-kubeconfig "$REMOTE_KUBECONFIG" \
        --delete-namespaces --timeout 150s >/dev/null 2>&1; then
    note "unpeer completed"
else
    note "unpeer failed; cleaning local state"
fi

# (3/6) unoffload
step "unoffloading namespaces"
sweep_offloaded_namespaces

# (4/6) nonce secret
step "deleting stale nonce secret"
if kubectl get ns "$TENANT_NS" >/dev/null 2>&1 \
        && kubectl get secret liqo-signed-nonce -n "$TENANT_NS" >/dev/null 2>&1; then
    kubectl delete secret liqo-signed-nonce -n "$TENANT_NS" --wait=false
    note "deleted $TENANT_NS/liqo-signed-nonce"
else
    note "no nonce secret found"
fi

# (5/6) tenant namespace
step "deleting tenant namespace"
delete_namespace "$TENANT_NS" || true

# (6/6) leftover objects
step "removing leftover peer objects"
if kubectl get foreignclusters.core.liqo.io "$REMOTE_ID" >/dev/null 2>&1; then
    delete_force foreignclusters.core.liqo.io "" "$REMOTE_ID" \
        && note "ForeignCluster $REMOTE_ID removed" || true
else
    note "ForeignCluster $REMOTE_ID not present"
fi

vtype=$(kubectl get node "$REMOTE_ID" -o jsonpath='{.metadata.labels.liqo\.io/type}' 2>/dev/null || true)
if [[ "$vtype" == "virtual-node" ]]; then
    kubectl delete node "$REMOTE_ID" --ignore-not-found --wait=false
    note "virtual node $REMOTE_ID removed"
else
    note "no virtual node named $REMOTE_ID"
fi

# (7/7) optional Verda VM teardown
if $VM_DELETE || $VM_SHUTDOWN; then
    teardown_provider_vm
fi

# verification
leftovers=0
if kubectl get ns "$TENANT_NS" >/dev/null 2>&1; then
    log "LEFTOVER: namespace $TENANT_NS"
    leftovers=$((leftovers + 1))
fi
if kubectl get secret liqo-signed-nonce -n "$TENANT_NS" >/dev/null 2>&1; then
    log "LEFTOVER: secret $TENANT_NS/liqo-signed-nonce"
    leftovers=$((leftovers + 1))
fi
if kubectl get foreignclusters.core.liqo.io "$REMOTE_ID" >/dev/null 2>&1; then
    log "LEFTOVER: ForeignCluster $REMOTE_ID"
    leftovers=$((leftovers + 1))
fi
vtype=$(kubectl get node "$REMOTE_ID" -o jsonpath='{.metadata.labels.liqo\.io/type}' 2>/dev/null || true)
if [[ "$vtype" == "virtual-node" ]]; then
    log "LEFTOVER: virtual node $REMOTE_ID"
    leftovers=$((leftovers + 1))
fi
leftover_ns=$(get_offloaded_ns || true)
if [[ -n "$leftover_ns" ]]; then
    log "LEFTOVER: offloaded namespaces: $(tr '\n' ' ' <<< "$leftover_ns")"
    leftovers=$((leftovers + 1))
fi

if [[ $leftovers -eq 0 ]]; then
    log "verification: no leftover peering state"
else
    log "verification: $leftovers leftover item(s) remain (see LEFTOVER lines above)"
fi

log "to rejoin:"
echo "  liqoctl peer --remote-kubeconfig <provider-kubeconfig>"
echo "  liqoctl offload namespace kubeflow --namespace-mapping-strategy EnforceSameName"
echo "  liqoctl offload namespace mlflow --namespace-mapping-strategy EnforceSameName --pod-offloading-strategy Local"
