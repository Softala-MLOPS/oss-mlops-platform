#!/usr/bin/env bash
set -euo pipefail

# ===== run-quick-demo.sh =====
# Run the quick demo pipeline on the consumer (cPouta) VM on demand, without a
# git commit and without waiting for the GitHub Actions runner and the full
# demo pipeline (3 pods instead of 6, no KServe, MLflow optional).
#
# After the run finishes it prints a per-step placement report: which node
# every pipeline pod ran on, marked LOCAL or OFFLOADED (<virtual node>), and
# - when a provider kubeconfig exists - whether the same pod is visible on the
# provider (Verda) cluster (PROVIDER column), i.e. proof that offloaded pods
# really executed there. That single table answers "is peering up and did the
# work land on the provider VM?".
#
# Output is structured in numbered steps and colored for a terminal, with an
# ANSI palette (bold/cyan/magenta/red) that stays readable on dark and light
# backgrounds. Piped or redirected output and NO_COLOR disable the colors, so
# logs stay plain text.
#
# Usage:
#   ./run-quick-demo.sh [options]
#
# Options:
#   --with-mlflow       train step also logs to MLflow (tracking + MinIO)
#   --gpu               GPU variant: the train step trains on the provider
#                       GPU (requests one nvidia.com/gpu; needs a provider
#                       provisioned with multicloud-setup.sh --gpu).
#                       Mutually exclusive with --with-mlflow.
#   --timeout-minutes N give up on the run after N minutes (default: 20)
#   --virtual-node NAME Liqo virtual node in the consumer cluster
#                       (default: cluster-b)
#   --provider-vc PATH  provider kubeconfig for the cross-cluster check
#                       (default: ~/cluster-b.yaml, as written by
#                       multicloud-setup.sh; missing file simply skips it)
#   --no-provider-vc    always skip the provider confirmation column
#   --python PATH       base interpreter for the run (default: python3)
#   --venv DIR          cached venv used when the base interpreter has no
#                       kfp 1.8.x (default: <repo>/.venv-quick-demo)
#   --url/--target/--alpha/--l1-ratio/--run-name/--experiment-name:
#                       forwarded to pipelines.quick_demo.submit_quick
#
#   --url/--target/--alpha/--l1-ratio/--run-name/--experiment-name:
#                       forwarded to pipelines.quick_demo.submit_quick
#
# Shared defaults come from tools/multicloud.conf (written once by
# tools/configure.sh); env vars override the config, CLI flags override both.
#
# Requires on the consumer VM: kubectl, curl, jq and, for the KFP API
# connection, an active port-forward:
#   kubectl port-forward svc/ml-pipeline-ui -n kubeflow 8080:80
# jq is part of the local consumer installation (tools/consumer-setup.sh). The
# kfp==1.8.22 Python environment below is demo-specific: it is created lazily
# in a cached venv and is intentionally not part of consumer-setup.sh.
# Details in docs/quick-demo.md. Disconnect peering with tools/liqo-cleanup.sh.
# ===========================

# ===== shared config (tools/configure.sh) =====
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_DIR="$(cd "${SCRIPT_DIR}/.." && pwd)"
CONF="${MLOPS_MULTICLOUD_CONFIG:-${SCRIPT_DIR}/multicloud.conf}"
if [[ -f "$CONF" ]]; then
    # shellcheck source=/dev/null
    . "$CONF"
fi
KFP_UI_URL="${KFP_UI_URL:-http://localhost:8080}"   # must match submit_quick.KFP_ENDPOINT
VENV_DIR_DEFAULT="${REPO_DIR}/.venv-quick-demo"
VIRTUAL_NODE_DEFAULT="cluster-b"           # Liqo cluster-id of the provider VM
PROVIDER_KUBECONFIG_DEFAULT="${HOME}/cluster-b.yaml"  # multicloud-setup.sh output
PIPELINE_TIMEOUT_MINUTES="${PIPELINE_TIMEOUT_MINUTES:-20}"  # default until --timeout-minutes

# ===== helpers =====

usage() {
    sed -n '/^# ===== run-quick-demo.sh =====$/,/^# =\{10,\}$/p' "${BASH_SOURCE[0]}" \
        | sed 's/^# \{0,1\}//'
}

# Palette: bold + cyan/magenta/red only. Those are the SGR choices that stay
# readable on both dark and light terminals (e.g. yellow would wash out on a
# white background, standard blue on a black one). Emitted only for
# interactive terminals; piped/redirected output and NO_COLOR keep the
# following output plain text.
if [[ -t 1 && -z "${NO_COLOR:-}" ]]; then
    C_RESET=$'\033[0m'
    C_STEP=$'\033[1;36m'   # bold cyan    - step banners, final takeaway line
    C_MARK=$'\033[0;36m'   # cyan         - the note bullet, provider "yes"
    C_LOCAL=$'\033[0;35m'  # magenta      - LOCAL cells, skipped provider cell
    C_WARN=$'\033[1;35m'   # bold magenta - warnings worth a second look
    C_ERR=$'\033[1;31m'    # bold red     - errors
    C_OFFL=$'\033[1;36m'   # bold cyan    - OFFLOADED cells (the expected case)
    C_B=$'\033[1m'         # bold         - the table header row
else
    C_RESET="" C_STEP="" C_MARK="" C_LOCAL="" C_WARN="" C_ERR="" C_OFFL="" C_B=""
fi

STEP=0
TOTAL_STEPS=4

die() {
    trap - ERR  # dying is reported here; the ERR trap would only add noise
    printf '%sERROR: %s%s\n' "$C_ERR" "$*" "$C_RESET" >&2
    exit 1
}

log() {
    echo "[$(date '+%H:%M:%S')] $*"
}

# note: informational one-liners under the current step (cyan bullet).
note() {
    printf '%s> %s%s\n' "$C_MARK" "$*" "$C_RESET"
}

# warn: things that work but deserve attention (bold magenta bullet).
warn() {
    printf '%s! %s%s\n' "$C_WARN" "$*" "$C_RESET"
}

# Is the provider manager daemon (tools/multicloud-manager.sh) running? It
# holds a flock on STATE_DIR/manager.lock for its whole life, so being able to
# take that lock means no daemon is running. This distinguishes "nothing will
# provision a GPU for us" from "the manager is waiting for exactly this pod".
manager_running() {
    local lock="${STATE_DIR:-${XDG_STATE_HOME:-$HOME/.local/state}/mlops-multicloud}/manager.lock"
    [[ -f "$lock" ]] || return 1
    command -v flock >/dev/null 2>&1 || return 1
    ! flock -n "$lock" true 2>/dev/null
}

# step: numbered banner; a blank line before it keeps the steps apart.
step() {
    STEP=$((STEP + 1))
    echo ""
    log "${C_STEP}($STEP/$TOTAL_STEPS) $*${C_RESET}"
}

trap 'printf "%sERROR: quick demo failed at line %s%s\n" "$C_ERR" "${LINENO}" "$C_RESET" >&2' ERR

# ===== arguments =====
WITH_MLFLOW=false
GPU=false
VIRTUAL_NODE="${VIRTUAL_NODE:-${PROVIDER_CLUSTER_ID:-$VIRTUAL_NODE_DEFAULT}}"
PROVIDER_KUBECONFIG="${PROVIDER_KUBECONFIG:-$PROVIDER_KUBECONFIG_DEFAULT}"
PYTHON_BASE="${PYTHON_BASE:-python3}"
VENV_DIR="${VENV_DIR:-$VENV_DIR_DEFAULT}"
PY_ARGS=()
while [[ $# -gt 0 ]]; do
    case "$1" in
        "")                   shift ;;
        -h|--help)            usage; exit 0 ;;
        --with-mlflow)        WITH_MLFLOW=true; PY_ARGS+=(--with-mlflow); shift ;;
        --gpu)                GPU=true; PY_ARGS+=(--gpu); shift ;;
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

# The GPU train step has no MLflow logging (see build_pipeline in
# pipelines/quick_demo/pipeline.py); say so up front instead of failing in
# submit_quick.
if $GPU && $WITH_MLFLOW; then
    die "--gpu and --with-mlflow are mutually exclusive (the GPU train step does not log to MLflow)"
fi

# ===== (1) preflight (consumer) =====
step "checking prerequisites (consumer)"
for cmd in kubectl curl jq; do
    if ! command -v "$cmd" >/dev/null 2>&1; then
        if [[ "$cmd" == jq ]]; then
            die "'jq' not found on this machine (install it with tools/consumer-setup.sh)"
        fi
        die "'$cmd' not found on this machine"
    fi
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

# The GPU train step requests one nvidia.com/gpu extended resource. If a
# peered provider advertises no GPU the run would just sit in Pending until
# the timeout, so fail fast - unless the provider manager is running, where
# the pending pod IS the trigger: the manager provisions the GPU provider on
# demand (EMPTY/DORMANT -> ACTIVATING -> READY).
if $GPU; then
    GPU_AVAILABLE=""
    if kubectl get node "${VIRTUAL_NODE}" >/dev/null 2>&1; then
        GPU_AVAILABLE="$(kubectl get node "${VIRTUAL_NODE}" \
            -o jsonpath='{.status.allocatable.nvidia\.com/gpu}' 2>/dev/null || true)"
    fi
    if [[ -z "$GPU_AVAILABLE" || "$GPU_AVAILABLE" == "0" ]]; then
        manager_running || die "no provider with a GPU is peered (virtual node ${VIRTUAL_NODE} is missing or advertises no nvidia.com/gpu) - the GPU step would hang in Pending.
Provision it with 'multicloud-setup.sh --gpu' (or CREATE_KIND=gpu in tools/multicloud.conf), or start
the manager (tools/mcctl.sh start) to provision it on demand (see docs/quick-demo.md, GPU variant)."
        if [[ "${AUTO_CREATE:-true}" == "true" ]]; then
            note "no GPU provider peered yet - the manager will provision it while the train pod stays Pending"
        else
            note "no GPU provider peered yet, and AUTO_CREATE=false - force it with: tools/mcctl.sh demand"
        fi
        note "watch: tools/mcctl.sh status (bootstrap takes ~10 min; pass --timeout-minutes 40 if needed)"
    else
        note "virtual node ${VIRTUAL_NODE} advertises nvidia.com/gpu=${GPU_AVAILABLE}"
    fi
    # Liqo's ShadowPod webhook does not free the peering quota for finished
    # pods (liqo issue #3137): after a --gpu run its Succeeded/Failed pods
    # keep the nvidia.com/gpu quota used and the next run's train step is
    # rejected with "peering nvidia.com/gpu quota usage exceeded". Delete the
    # finished pods of earlier quick-demo runs before submitting (look at
    # their logs in the KFP UI first if you still need them).
    STALE_PODS="$(kubectl get pods -n kubeflow -o json 2>/dev/null \
        | jq -r '.items[]
            | select(.metadata.name | startswith("quick-demo-pipeline-"))
            | select(.status.phase == "Succeeded" or .status.phase == "Failed")
            | .metadata.name' || true)"
    if [[ -n "$STALE_PODS" ]]; then
        note "deleting $(wc -l <<<"$STALE_PODS") finished pod(s) of earlier quick-demo runs to free the GPU quota"
        xargs -r kubectl delete pod -n kubeflow --ignore-not-found <<<"$STALE_PODS" >/dev/null
        sleep 15  # shadowpod deletion cascades asynchronously before the quota frees
    fi
fi

# ===== (2) python environment =====
# submit_quick only needs kfp 1.8.x locally (the components run in-cluster).
# Reuse a cached venv across runs; creating it is a one-time (slow) cost.
step "checking the local python environment"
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
# failed run leaves pods worth inspecting. (submit_quick.py also filters
# kfp's "V2_COMPATIBLE ... Beta quality" disclaimer: the mode is required by
# the kfp.v2 components and chosen on purpose, see pipeline.py.)
step "submitting the quick demo pipeline and waiting for it"
RUN_START_ISO="$(date -u +%Y-%m-%dT%H:%M:%SZ)"
RUN_FAILED=0
if ! (cd "${REPO_DIR}" && "${PYTHON_BIN}" -m pipelines.quick_demo.submit_quick "${PY_ARGS[@]+"${PY_ARGS[@]}"}"); then
    RUN_FAILED=1
    warn "the run did not finish successfully - see the placement report below"
fi

# ===== (4) placement report (consumer table + provider confirmation) =====
# Pods created during this run, week-long names incl. the step, from the
# consumer cluster. The virtual node name in the NODE column means the pod
# was scheduled onto the Liqo virtual node -> executed on the provider VM.
# When the provider kubeconfig exists, the PROVIDER column proves for each
# offloaded pod that it is also visible on the provider cluster - this
# replaces the former step 5, which repeated the table from the provider.
step "placement report: which cluster ran each step"

# --- Liqo virtual node state (peering health) ---
kubectl get node "${VIRTUAL_NODE}" >/dev/null 2>&1 \
    || warn "virtual node ${VIRTUAL_NODE} not present - peering is down (run tools/multicloud-setup.sh to restore it)"
NODE_READY="$(kubectl get node "${VIRTUAL_NODE}" \
    -o jsonpath='{.status.conditions[?(@.type=="Ready")].status}' 2>/dev/null || true)"
if [[ -z "$NODE_READY" ]]; then
    warn "virtual node ${VIRTUAL_NODE}: not found (no peering)"
elif [[ "$NODE_READY" == "True" ]]; then
    note "virtual node ${VIRTUAL_NODE}: ${C_OFFL}Ready${C_RESET} (peering up)"
else
    warn "virtual node ${VIRTUAL_NODE}: NOT Ready (check 'liqoctl info')"
fi

# --- pods of this run, as seen from the consumer ---
POD_ROWS="$(kubectl get pods -n kubeflow -o json \
    | jq -r --arg since "$RUN_START_ISO" '
        .items[]
        | select(.metadata.creationTimestamp >= $since)
        | [ .metadata.name, (.spec.nodeName // "<unscheduled>"), (.status.phase // "?") ]
        | @tsv' 2>/dev/null || true)"

# --- optional provider confirmation (feeds the PROVIDER column) ---
# Offloaded pods are visible on the provider (Verda) k3s cluster too, via the
# kubeconfig that multicloud-setup.sh saved; it is fetched before the table
# so the table can confirm pod-by-pod instead of listing everything twice.
PROVIDER_CHECKED=0
PROVIDER_SEEN=""
if [[ -n "$PROVIDER_KUBECONFIG" ]]; then
    if [[ ! -f "$PROVIDER_KUBECONFIG" ]]; then
        note "no provider kubeconfig at ${PROVIDER_KUBECONFIG} - skipping the provider confirmation (see multicloud-setup.sh)"
    elif ! kubectl --kubeconfig "$PROVIDER_KUBECONFIG" get pods -n kubeflow >/dev/null 2>&1; then
        warn "cannot list kubeflow pods on the provider with ${PROVIDER_KUBECONFIG}"
    else
        PROVIDER_CHECKED=1
        PROVIDER_SEEN="$(kubectl --kubeconfig "$PROVIDER_KUBECONFIG" get pods -n kubeflow -o json \
            | jq -r --arg since "$RUN_START_ISO" '
                .items[]
                | select(.metadata.creationTimestamp >= $since)
                | .metadata.name' 2>/dev/null || true)"
    fi
else
    note "provider confirmation skipped (--no-provider-vc)"
fi

# --- the table itself ---
POD_COUNT=0
OFFLOADED_COUNT=0
CONFIRMED_COUNT=0

if [[ -z "$POD_ROWS" ]]; then
    warn "no pipeline pods found since the run started - check the KFP UI (the run may never have started)"
else
    if [[ "$PROVIDER_CHECKED" == 1 ]]; then
        ROW_FMT='%-58s %-28s %-10s %s %s\n'
        header="$(printf '%-58s %-28s %-10s %-10s %s' "POD" "NODE" "PHASE" "PLACEMENT" "PROVIDER")"
    else
        ROW_FMT='%-58s %-28s %-10s %s\n'
        header="$(printf '%-58s %-28s %-10s %s' "POD" "NODE" "PHASE" "PLACEMENT")"
    fi
    printf '%s%s%s\n' "$C_B" "$header" "$C_RESET"
    while IFS=$'\t' read -r pod node phase; do
        POD_COUNT=$((POD_COUNT + 1))
        if [[ "$node" == "$VIRTUAL_NODE" ]]; then
            placement="OFFLOADED"
            OFFLOADED_COUNT=$((OFFLOADED_COUNT + 1))
            row_glow="$C_OFFL"
        else
            placement="LOCAL"
            row_glow="$C_LOCAL"
        fi
        # Color the cell around the clean text: padding must not count the
        # escape bytes, so the width is applied to the plain value first (the
        # last column stays unpadded when the PROVIDER column is absent).
        if [[ "$PROVIDER_CHECKED" == 1 ]]; then
            placement_cell="${row_glow}$(printf '%-10s' "$placement")${C_RESET}"
        else
            placement_cell="${row_glow}${placement}${C_RESET}"
        fi
        prov_cell=""
        if [[ "$PROVIDER_CHECKED" == 1 ]]; then
            if [[ "$placement" != "OFFLOADED" ]]; then
                prov_cell="$(printf '%-9s' "-")"  # local pod: provider check moot
            elif grep -Fxq "$pod" <<<"$PROVIDER_SEEN"; then
                prov_cell="${C_MARK}$(printf '%-9s' "yes")${C_RESET}"
                CONFIRMED_COUNT=$((CONFIRMED_COUNT + 1))
            else
                prov_cell="${C_WARN}$(printf '%-9s' "no")${C_RESET}"
            fi
        fi
        row_args=("$pod" "$node" "$phase" "$placement_cell")
        if [[ "$PROVIDER_CHECKED" == 1 ]]; then
            row_args+=("$prov_cell")
        fi
        printf "$ROW_FMT" "${row_args[@]}"
    done <<<"$POD_ROWS"
    if [[ "$PROVIDER_CHECKED" == 1 ]]; then
        note "PROVIDER 'yes' = the offloaded pod is also visible on the provider cluster - it really ran in Verda"
    fi
    if [[ "$NODE_READY" == "True" && "$OFFLOADED_COUNT" == 0 ]]; then
        warn "virtual node ${VIRTUAL_NODE} is Ready but nothing ran on it during this run"
        note "the consumer may simply have had spare capacity (Liqo schedules opportunistically)"
    fi
    if [[ "$PROVIDER_CHECKED" == 1 && "$OFFLOADED_COUNT" -gt 0 \
          && "$CONFIRMED_COUNT" -lt "$OFFLOADED_COUNT" ]]; then
        warn "${CONFIRMED_COUNT} of ${OFFLOADED_COUNT} offloaded pods confirmed on the provider; the rest may still be running there (re-check shortly)"
    fi
fi

# ===== done =====
# The run status itself ("Run finished with status '...' in Ns") was printed
# by submit_quick above; this takeaway line adds what the run alone cannot
# say: how the pods were placed. The script still exits non-zero on a failed
# run so it can be used in scripts.
if [[ "$RUN_FAILED" == 1 ]]; then
    die "the quick demo run failed (status reported above; the placement report may still be useful)"
fi

if [[ "$POD_COUNT" == 0 ]]; then
    VERDICT="no pipeline pods found (see the notes above)"
elif [[ "$OFFLOADED_COUNT" == 0 ]]; then
    VERDICT="0/${POD_COUNT} steps offloaded - everything stayed on the consumer"
else
    VERDICT="${OFFLOADED_COUNT}/${POD_COUNT} steps offloaded via ${VIRTUAL_NODE}"
    if [[ "$PROVIDER_CHECKED" == 1 ]]; then
        VERDICT+=", ${CONFIRMED_COUNT} confirmed on the provider"
    fi
fi
log "${C_STEP}=== quick demo done: ${VERDICT} ===${C_RESET}"
note "pipelinerun details in the KFP UI at ${KFP_UI_URL}"
