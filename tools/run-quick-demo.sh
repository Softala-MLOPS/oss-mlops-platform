#!/usr/bin/env bash
set -euo pipefail

# ===== run-quick-demo.sh =====
# Run the quick demo pipeline on the consumer (cPouta) VM on demand, without a
# git commit and without waiting for the GitHub Actions runner and the full
# demo pipeline (3 pods instead of 6, no KServe, MLflow optional).
#
# After the run finishes it prints a per-step placement report: which node
# every pipeline pod ran on, marked LOCAL or OFFLOADED (<virtual node>), plus
# the Liqo virtual node state and - when a provider kubeconfig exists - the
# same pods as seen from the provider (Verda) cluster. That single output
# answers "is peering up and did the work land on the provider VM?".
#
# Usage:
#   ./run-quick-demo.sh [options]
#
# Options:
#   --with-mlflow       train step also logs to MLflow (tracking + MinIO)
#   --timeout-minutes N give up on the run after N minutes (default: 20)
#   --virtual-node NAME Liqo virtual node in the consumer cluster
#                       (default: cluster-b)
#   --provider-vc PATH  provider kubeconfig for the cross-cluster check
#                       (default: ~/cluster-b.yaml, as written by
#                       multicloud-setup.sh; missing file simply skips it)
#   --python PATH       base interpreter for the run (default: python3)
#   --venv DIR          cached venv used when the base interpreter has no
#                       kfp 1.8.x (default: <repo>/.venv-quick-demo)
#   --url/--target/--alpha/--l1-ratio/--run-name/--experiment-name:
#                       forwarded to pipelines.quick_demo.submit_quick
#
# Requires on the consumer VM: kubectl, curl, jq and, for the KFP API
# connection, an active port-forward:
#   kubectl port-forward svc/ml-pipeline-ui -n kubeflow 8080:80
# Details in docs/quick-demo.md. Disconnect peering with tools/liqo-cleanup.sh.
# ===========================

# Adjust the following to change cluster IDs, versions, timeouts etc.
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_DIR="$(cd "${SCRIPT_DIR}/.." && pwd)"
KFP_UI_URL="http://localhost:8080"         # must match submit_quick.KFP_ENDPOINT
VENV_DIR_DEFAULT="${REPO_DIR}/.venv-quick-demo"
VIRTUAL_NODE_DEFAULT="cluster-b"           # Liqo cluster-id of the provider VM
PROVIDER_KUBECONFIG_DEFAULT="${HOME}/cluster-b.yaml"  # multicloud-setup.sh output
PIPELINE_TIMEOUT_MINUTES=20                # default until --timeout-minutes

# ===== helpers =====

usage() {
    sed -n '/^# ===== run-quick-demo.sh =====$/,/^# =\{10,\}$/p' "${BASH_SOURCE[0]}" \
        | sed 's/^# \{0,1\}//'
}

die() {
    echo "ERROR: $*" >&2
    exit 1
}

log() {
    echo "[$(date '+%H:%M:%S')] $*"
}

note() {
    printf '> %s\n' "$*"
}

step() {
    log "($1) $2"
}

trap 'echo "ERROR: quick demo failed at line $LINENO" >&2' ERR

# ===== arguments =====
WITH_MLFLOW=false
VIRTUAL_NODE="${VIRTUAL_NODE:-$VIRTUAL_NODE_DEFAULT}"
PROVIDER_KUBECONFIG="${PROVIDER_KUBECONFIG:-$PROVIDER_KUBECONFIG_DEFAULT}"
PYTHON_BASE="${PYTHON_BASE:-python3}"
VENV_DIR="${VENV_DIR:-$VENV_DIR_DEFAULT}"
PY_ARGS=()
while [[ $# -gt 0 ]]; do
    case "$1" in
        "")                   shift ;;
        -h|--help)            usage; exit 0 ;;
        --with-mlflow)        WITH_MLFLOW=true; PY_ARGS+=(--with-mlflow); shift ;;
        --timeout-minutes)    PIPELINE_TIMEOUT_MINUTES="$2"; PY_ARGS+=(--timeout-minutes "$2"); shift 2 ;;
        --virtual-node)       VIRTUAL_NODE="$2"; shift 2 ;;
        --provider-vc)        PROVIDER_KUBECONFIG="$2"; shift 2 ;;
        --no-provider-vc)     PROVIDER_KUBECONFIG=""; shift ;;
        --python)             PYTHON_BASE="$2"; shift 2 ;;
        --venv)               VENV_DIR="$2"; shift 2 ;;
        # Everything else is forwarded to submit_quick (run name, data URL, ...).
        --url|--target|--alpha|--l1-ratio|--run-name|--experiment-name)
                              PY_ARGS+=("$1" "$2"); shift 2 ;;
        -*)                   die "unknown option: $1 (see --help)" ;;
        *)                    die "unexpected argument: $1 (see --help)" ;;
    esac
done

# ===== (1) preflight (consumer) =====
step 1 "checking prerequisites (consumer)"
for cmd in kubectl curl jq; do
    command -v "$cmd" >/dev/null 2>&1 || die "'$cmd' not found on this machine"
done
kubectl get nodes >/dev/null 2>&1 \
    || die "cannot reach the consumer cluster (check KUBECONFIG / current context)"
command -v "$PYTHON_BASE" >/dev/null 2>&1 \
    || die "'$PYTHON_BASE' not found (pick another with --python)"

# The submit script talks to KFP through the UI port-forward; fail fast with
# the exact command to fix it instead of a cryptic kfp connection error later.
if ! curl -sf -o /dev/null -m 8 "${KFP_UI_URL}/"; then
    die "KFP UI not reachable at ${KFP_UI_URL}.
Run the port-forward in another terminal first:
  kubectl port-forward svc/ml-pipeline-ui -n kubeflow 8080:80"
fi
note "KFP UI reachable at ${KFP_UI_URL}"

# ===== (2) python environment =====
# submit_quick only needs kfp 1.8.x locally (the components run in-cluster).
# Reuse a cached venv across runs; creating it is a one-time (slow) cost.
step 2 "checking the local python environment"
# Note: kfp is pinned exactly. The v2 subpackage (kfp.v2.dsl) that the
# components import was removed in kfp 1.8.23+, so "~=" (which would resolve
# to 1.8.24) breaks the submission; 1.8.22 is the last version with
# kfp.v2 + PipelineExecutionMode.V2_COMPATIBLE + use_aws_secret together.
PYTHON_BIN=""
if "$PYTHON_BASE" -m pip show kfp >/dev/null 2>&1 \
    && [[ "$("$PYTHON_BASE" -m pip show kfp 2>/dev/null | awk '/^Version:/{print $2}')" == 1.8* ]]; then
    PYTHON_BIN="$PYTHON_BASE"
    note "using ${PYTHON_BASE} (kfp $( "$PYTHON_BASE" -m pip show kfp 2>/dev/null | awk '/^Version:/{print $2}'))"
else
    if [[ -x "${VENV_DIR}/bin/python" ]]; then
        PYTHON_BIN="${VENV_DIR}/bin/python"
        note "reusing venv ${VENV_DIR}"
    else
        log "creating venv ${VENV_DIR} (one-time, installs kfp==1.8.22) ..."
        "$PYTHON_BASE" -m venv "$VENV_DIR" \
            || die "could not create the venv (install python3-venv or pick --python)"
        "${VENV_DIR}/bin/python" -m pip install --quiet --upgrade pip \
            || die "pip upgrade inside the venv failed"
        "${VENV_DIR}/bin/pip" install --quiet "kfp==1.8.22" \
            || die "installing kfp==1.8.22 into the venv failed"
        PYTHON_BIN="${VENV_DIR}/bin/python"
        note "venv created"
    fi
fi
"$PYTHON_BIN" - <<'PYEOF' >/dev/null 2>&1 \
    || die "no usable python environment with kfp 1.8.x + kfp.v2 (checked ${PYTHON_BASE} and ${VENV_DIR})"
import kfp
assert kfp.__version__.startswith("1.8"), kfp.__version__
import kfp.v2.dsl  # removed in kfp 1.8.23+; the components rely on it
PYEOF

# ===== (3) submit + wait =====
# The return status is kept so the placement report below still runs - even a
# failed run leaves pods worth inspecting.
step 3 "submitting the quick demo pipeline and waiting for it"
RUN_START_ISO="$(date -u +%Y-%m-%dT%H:%M:%SZ)"
RUN_FAILED=0
if ! (cd "${REPO_DIR}" && "${PYTHON_BIN}" -m pipelines.quick_demo.submit_quick "${PY_ARGS[@]+"${PY_ARGS[@]}"}"); then
    RUN_FAILED=1
    note "the run did not finish successfully - see the placement report below"
fi

# ===== (4) placement report =====
# Pods created during this run, week-long names incl. the step, from the
# consumer cluster. 'cluster-b' in the NODE column means the pod was
# scheduled onto the Liqo virtual node -> executed on the Verda VM.
step 4 "per-step placement on the consumer"
kubectl get node "${VIRTUAL_NODE}" >/dev/null 2>&1 \
    || note "virtual node ${VIRTUAL_NODE} not present - peering is down (run tools/multicloud-setup.sh to restore it)"
NODE_READY="$(kubectl get node "${VIRTUAL_NODE}" \
    -o jsonpath='{.status.conditions[?(@.type=="Ready")].status}' 2>/dev/null || true)"
if [[ -z "$NODE_READY" ]]; then
    note "virtual node ${VIRTUAL_NODE}: not found (no peering)"
elif [[ "$NODE_READY" == "True" ]]; then
    note "virtual node ${VIRTUAL_NODE}: Ready (peering up)"
else
    note "virtual node ${VIRTUAL_NODE}: NOT Ready (check 'liqoctl info')"
fi

POD_ROWS="$(kubectl get pods -n kubeflow -o json \
    | jq -r --arg since "$RUN_START_ISO" '
        .items[]
        | select(.metadata.creationTimestamp >= $since)
        | [ .metadata.name, (.spec.nodeName // "<unscheduled>"), (.status.phase // "?") ]
        | @tsv' 2>/dev/null || true)"

if [[ -z "$POD_ROWS" ]]; then
    note "no pipeline pods found since the run started - check the KFP UI (the run may never have started)"
else
    printf '%-58s %-28s %-10s %s\n' "POD" "NODE" "PHASE" "PLACEMENT"
    while IFS=$'\t' read -r pod node phase; do
        if [[ "$node" == "$VIRTUAL_NODE" ]]; then placement="OFFLOADED"; else placement="LOCAL"; fi
        printf '%-58s %-28s %-10s %s\n' "$pod" "$node" "$phase" "$placement"
    done <<<"$POD_ROWS"
    if [[ "$NODE_READY" == "True" ]] \
        && ! grep -qP "\t${VIRTUAL_NODE}\t" <<<"$POD_ROWS"; then
        note "virtual node ${VIRTUAL_NODE} is Ready but nothing ran on it during this run"
        note "the consumer may simply have had spare capacity (Liqo schedules opportunistically)"
    fi
fi

# Cross-cluster check: offloaded pods are visible on the provider (Verda)
# k3s cluster too, via the kubeconfig that multicloud-setup.sh saved.
if [[ -n "$PROVIDER_KUBECONFIG" ]]; then
    step 5 "per-step placement on the provider"
    if [[ ! -f "$PROVIDER_KUBECONFIG" ]]; then
        note "no provider kubeconfig at ${PROVIDER_KUBECONFIG} - skipping (see multicloud-setup.sh)"
    elif ! kubectl --kubeconfig "$PROVIDER_KUBECONFIG" get pods -n kubeflow >/dev/null 2>&1; then
        note "cannot list kubeflow pods on the provider with ${PROVIDER_KUBECONFIG}"
    else
        PROVIDER_ROWS="$(kubectl --kubeconfig "$PROVIDER_KUBECONFIG" get pods -n kubeflow -o json \
            | jq -r --arg since "$RUN_START_ISO" '
                .items[]
                | select(.metadata.creationTimestamp >= $since)
                | [ .metadata.name, .status.phase ]
                | @tsv' 2>/dev/null || true)"
        if [[ -z "$PROVIDER_ROWS" ]]; then
            note "no pods from this run are visible on the provider - nothing was offloaded"
        else
            printf '%-58s %-10s\n' "POD (provider view)" "PHASE"
            while IFS=$'\t' read -r pod phase; do
                printf '%-58s %-10s\n' "$pod" "$phase"
            done <<<"$PROVIDER_ROWS"
        fi
    fi
fi

# ===== done =====
if [[ "$RUN_FAILED" == 1 ]]; then
    die "the quick demo run failed (placement report above)"
fi
log "=== quick demo run succeeded ==="
note "placement report above; pipelinerun details in the KFP UI at ${KFP_UI_URL}"
