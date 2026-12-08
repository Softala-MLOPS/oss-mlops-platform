#!/usr/bin/env bash
set -euo pipefail

# ===== multicloud-manager.sh =====
# Long-running manager for the provider VM lifecycle (consumer side).
# Started once (normally via tools/mcctl.sh start) before a session and
# stopped after one; in between it runs a reconciliation loop that keeps the
# provider in the desired shape:
#
#   - Demand trigger: pods in the offloaded namespaces that stay
#     Pending/unschedulable on the consumer activate the provider. WHAT gets
#     created always comes from tools/multicloud.conf (CREATE_KIND etc.); a
#     job can never influence the spec, only the timing.
#   - The trigger goes to the idle VM first: an existing but unpeered or
#     powered-off VM is started/re-peered (multicloud-setup.sh reuses its
#     hostname). A NEW VM is only created when none exists and fewer than
#     MAX_PROVIDERS exist on Verda.
#   - Activity tracking: real offloaded workload pods (in an offloaded
#     namespace, exact spec.nodeName match, not Liqo's OffloadingBackOff
#     placeholders) keep it BUSY. Idle for MONITOR_IDLE_MINUTES (only when
#     MONITOR_ENABLED=true) triggers the configured teardown via
#     liqo-cleanup.sh (IDLE_ACTION). A failed pod query pauses the idle timer
#     instead of treating the provider as idle.
#   - Anti-loop bookkeeping: every activation is recorded against the demand
#     that caused it (the ledger). Demand still unschedulable STABILIZE_SEC
#     after the activation is marked unsatisfiable and stops counting as
#     demand - a too-large request cannot cause create/delete ping-pong
#     ('mcctl demand clear' resets it).
#   - Cooldown: after ANY teardown (automatic or manual) auto-activation is
#     paused for TEARDOWN_COOLDOWN_SEC. Manual commands bypass cooldowns
#     (but never MAX_PROVIDERS).
#
# State (default ~/.local/state/mlops-multicloud, STATE_DIR in the config):
#   state.json    lifecycle state, vm record, demand ledger, history
#   spool/*.cmd   one-line commands written by tools/mcctl.sh
#   manager.log   this daemon's log (activation/teardown get their own)
#
# It deliberately does not reimplement provisioning/teardown: those are the
# existing, idempotent tools/multicloud-setup.sh and tools/liqo-cleanup.sh.
# Details and usage: docs/provider-manager.md
# ===========================

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
CONF="${MLOPS_MULTICLOUD_CONFIG:-${SCRIPT_DIR}/multicloud.conf}"

# The config file is mandatory: without it the scripts would run on silent
# built-in defaults (gitignored creator answers, MAX_PROVIDERS etc. lost).
_raw_fail() { printf 'ERROR: %s\n' "$*" >&2; exit 1; }
if [[ ! -f "$CONF" ]]; then
    _raw_fail "config file not found: $CONF
  create it first:        tools/configure.sh
  (or export MLOPS_MULTICLOUD_CONFIG=<path> to point at an existing one)"
fi
if [[ ! -r "$CONF" ]]; then
    _raw_fail "config file not readable: $CONF (check its permissions)"
fi
# shellcheck source=/dev/null
if ! . "$CONF" 2>/dev/null; then
    printf 'ERROR: could not source the config file: %s\n' "$CONF" >&2
    printf 'details (syntax check):\n' >&2
    bash -n "$CONF" 2>&1 | head -5 >&2 || true
    printf '  fix it by hand, or regenerate with: tools/configure.sh\n' >&2
    exit 1
fi

# ===== settings (built-in defaults < tools/multicloud.conf < environment) =====

PROVIDER_CLUSTER_ID="${PROVIDER_CLUSTER_ID:-cluster-b}"   # Liqo virtual-node name to watch
PROVIDER_HOSTNAME="${PROVIDER_HOSTNAME:-cluster-b}"       # Verda instance hostname of the provider VM
PROVIDER_KUBECONFIG="${PROVIDER_KUBECONFIG:-$HOME/cluster-b.yaml}"
OFFLOAD_NAMESPACES="${OFFLOAD_NAMESPACES:-kubeflow mlflow}"

MAX_PROVIDERS="${MAX_PROVIDERS:-1}"         # hard cap of concurrent provider VMs
AUTO_CREATE="${AUTO_CREATE:-true}"          # false = activation only via 'mcctl demand'
IDLE_ACTION="${IDLE_ACTION:-delete-vm}"     # delete-vm | power-off | unpeer-only
MONITOR_ENABLED="${MONITOR_ENABLED:-true}"  # automatic idle teardown switch
MONITOR_IDLE_MINUTES="${MONITOR_IDLE_MINUTES:-10}"

TICK_INTERVAL_SEC="${TICK_INTERVAL_SEC:-30}"          # main loop poll interval
DEMAND_GRACE_SEC="${DEMAND_GRACE_SEC:-60}"            # sustained demand before auto-activation
STABILIZE_SEC="${STABILIZE_SEC:-120}"                 # post-activation window before suppressing
TEARDOWN_COOLDOWN_SEC="${TEARDOWN_COOLDOWN_SEC:-30}"  # auto-activation pause after any teardown
END_ACTION="${END_ACTION:-ask}"                       # delete-vm|power-off|unpeer-only|ask|nothing (mcctl stop)
# Writeable by a non-root user: /var/run is root-owned on cPouta consumers.
STATE_DIR="${STATE_DIR:-${XDG_STATE_HOME:-$HOME/.local/state}/mlops-multicloud}"

SETUP_SCRIPT="${SCRIPT_DIR}/multicloud-setup.sh"
CLEANUP_SCRIPT="${SCRIPT_DIR}/liqo-cleanup.sh"
ACTIVITY_HELPER="${SCRIPT_DIR}/provider-activity.sh"
STATE_FILE="${STATE_DIR}/state.json"
SPOOL_DIR="${STATE_DIR}/spool"
LOCK_FILE="${STATE_DIR}/manager.lock"
LOG_FILE="${STATE_DIR}/manager.log"
IDLE_SECONDS=$((MONITOR_IDLE_MINUTES * 60))
# Set by reconcile() when kubectl cannot tell whether workload pods exist.
ACTIVITY_UNKNOWN=0
ACTIVITY_UNKNOWN_NOTE="cannot determine provider activity (kubectl failed); idle teardown paused"

# ===== sanity =====

die() {
    echo "ERROR: $*" >&2
    exit 1
}

command -v jq >/dev/null 2>&1     || die "'jq' not found (install it with: tools/consumer-setup.sh)"
command -v kubectl >/dev/null 2>&1 || die "'kubectl' not found"
[[ -f "$SETUP_SCRIPT" ]]   || die "setup script not found: $SETUP_SCRIPT"
[[ -f "$CLEANUP_SCRIPT" ]] || die "cleanup script not found: $CLEANUP_SCRIPT"
[[ -f "$ACTIVITY_HELPER" ]] \
    || die "provider activity helper not found: $ACTIVITY_HELPER"
# shellcheck source=/dev/null
. "$ACTIVITY_HELPER"
case "$AUTO_CREATE" in true|false) ;; *) die "AUTO_CREATE must be true or false (got '$AUTO_CREATE')" ;; esac
case "$IDLE_ACTION" in delete-vm|power-off|unpeer-only) ;; *)
    die "IDLE_ACTION must be delete-vm, power-off or unpeer-only" ;;
esac
case "$END_ACTION" in delete-vm|power-off|unpeer-only|ask|nothing) ;; *)
    die "END_ACTION must be delete-vm, power-off, unpeer-only, ask or nothing" ;;
esac
for _num in TICK_INTERVAL_SEC DEMAND_GRACE_SEC STABILIZE_SEC \
            TEARDOWN_COOLDOWN_SEC MAX_PROVIDERS MONITOR_IDLE_MINUTES; do
    [[ "${!_num}" =~ ^[0-9]+$ ]] || die "$_num must be a whole number (got '${!_num}')"
done
if ! kubectl get nodes >/dev/null 2>&1; then
    die "cannot reach the consumer cluster (check KUBECONFIG / current context)"
fi

mkdir -p "$STATE_DIR" "$SPOOL_DIR"
chmod 700 "$STATE_DIR" 2>/dev/null || true

# Single instance: hold this lock for the whole life of the process.
exec 9>"$LOCK_FILE"
flock -n 9 || die "manager already running (state: $STATE_DIR)"

# Everything the daemon prints - including die() - goes to the log.
exec >>"$LOG_FILE" 2>&1
log() { printf '[%s] %s\n' "$(date '+%H:%M:%S')" "$*"; }
log "=== manager starting (pid $$) ==="

# Signals exit cleanly; state is left as-is and reconciled by the next start.
trap 'log "signal received, exiting (state is reconciled on next start)"; exit 143' INT TERM

now() { date +%s; }

# ===== state (single JSON document, rewritten atomically) =====
# STATE_JSON is in memory; each tick reloads it from disk first, so a failed
# tick leaves the last consistent state file in place.

STATE_JSON=""

load_state() {
    if [[ -s "$STATE_FILE" ]] && jq -e . "$STATE_FILE" >/dev/null 2>&1; then
        STATE_JSON="$(<"$STATE_FILE")"
        return 0
    fi
    STATE_JSON="$(jq -n --argjson t "$(now)" '{
        version: 1,
        state: "EMPTY",
        state_since: $t,
        last_tick: $t,
        daemon_pid: null,
        note: "",
        vm: null,
        activation_pid: null,
        activation_started: null,
        activation_log: null,
        activation_trigger: null,
        activation_demand_ids: null,
        activation_failures: 0,
        deactivation_pid: null,
        deactivation_started: null,
        deactivation_log: null,
        deactivation_action: null,
        deactivation_mode: null,
        demand_since: 0,
        last_activation_error: null,
        last_error_at: null,
        stabilize_until: 0,
        cooldown_until: 0,
        idle_since: 0,
        manual_demand: false,
        stopping: null,
        ledger: [],
        history: []
    }')"
    persist_state
    log "initialized new state file: $STATE_FILE"
}

persist_state() {
    local tmp="${STATE_FILE}.tmp.$$"
    jq -e . >/dev/null 2>&1 <<<"$STATE_JSON" \
        || { log "INTERNAL: state produced invalid JSON; keeping the last persisted state"; return 1; }
    printf '%s\n' "$STATE_JSON" > "$tmp"
    mv "$tmp" "$STATE_FILE"
    chmod 600 "$STATE_FILE" 2>/dev/null || true
}

# Apply a jq filter in memory (persist separately).
st() { STATE_JSON="$(jq "$@" <<<"$STATE_JSON")"; }

stget() { jq -r "$1" <<<"$STATE_JSON"; }

history() {
    st --argjson t "$(now)" --arg msg "$*" \
        '.history = (((.history // []) + [{t:$t, msg:$msg}]) | .[-25:])'
}

set_state() {   # state name [note]
    local new=$1 note=${2:-}
    if [[ "$(stget '.state')" != "$new" ]]; then
        st --arg s "$new" --argjson t "$(now)" '.state = $s | .state_since = $t'
        history "state -> ${new}${note:+: $note}"
        log "state -> ${new}${note:+: $note}"
    fi
    if [[ -n "$note" ]]; then
        st --arg n "$note" '.note = $n'
    fi
    return 0
}

set_note() {
    st --arg n "$1" '.note = $n'
}

# The recorded activation problem (failure count + last reason) is only
# meaningful while activation is actually failing. Clear it as soon as
# reality proves otherwise (provider peered/ready, activation succeeded) or
# the operator clears it manually - a resolved issue must not linger in
# 'mcctl status' forever.
clear_activation_problem() {  # $1 = why it is being cleared
    local why=${1:-resolved}
    local fails err err_at
    fails="$(stget '.activation_failures // 0')"
    err="$(stget '.last_activation_error // empty')"
    err_at="$(stget '.last_error_at // 0')"
    [[ "$fails" =~ ^[0-9]+$ ]] || fails=0
    [[ "$err_at" =~ ^[0-9]+$ ]] || err_at=0
    if (( fails == 0 )) && [[ -z "$err" && "$err_at" == "0" ]]; then
        return 0
    fi
    st '.activation_failures = 0 | .last_activation_error = null | .last_error_at = null'
    history "activation problem cleared (${why}; was ${fails} failed attempt(s)${err:+: ${err:0:100}})"
    log "activation problem cleared (${why})"
}

# ===== Verda helpers (slot counting + reconciliation) =====

verda_credentials_present() {
    if [[ -n "${VERDA_CLIENT_ID:-}" && -n "${VERDA_CLIENT_SECRET:-}" ]]; then
        return 0
    fi
    [[ -f "${VERDA_SHARED_CREDENTIALS_FILE:-${HOME}/.verda/credentials}" ]]
}

verda_vm_list() {  # prints the JSON list; rc 1 when unusable
    local vb="${HOME}/.local/bin/verda"
    if ! [[ -x "$vb" ]]; then
        vb="$(type -aP verda 2>/dev/null | head -n1)" || return 1
        [[ -n "$vb" ]] || return 1
    fi
    verda_credentials_present || return 1
    "$vb" --agent -o json --timeout 60s vm list 2>/dev/null
}

# <id>\t<status> of the managed instance (hostname or future
# hostname-<n> multi-provider names), or empty when none exists. rc 1 = the
# Verda API could not be used (not an "absent" answer).
find_managed_instance() {
    local listing
    listing="$(verda_vm_list)" || return 1
    jq -r --arg h "$PROVIDER_HOSTNAME" '
        [.[] | select((.hostname // "") == $h
                      or ((.hostname // "") | startswith($h + "-")))
             | select(.status as $s | ($s != "deleted" and $s != "notfound"))
             | (.id // "?") + "\t" + (.status // "unknown")][0]
        // empty' <<<"$listing" 2>/dev/null
}

slot_count() {     # -> count (all managed instances still existing on Verda)
    local listing
    listing="$(verda_vm_list)" || return 1
    jq -r --arg h "$PROVIDER_HOSTNAME" --argjson m "$MAX_PROVIDERS" '
        [.[] | select((.hostname // "") == $h
                      or ((.hostname // "") | startswith($h + "-")))
             | select(.status as $s | ($s != "deleted" and $s != "notfound"))] | length' \
        <<<"$listing" 2>/dev/null
}

# ===== cluster state helpers =====

virtual_node_ready() {
    [[ "$(kubectl get node "$PROVIDER_CLUSTER_ID" 2>/dev/null \
        -o jsonpath='{.status.conditions[?(@.type=="Ready")].status}')" == "True" ]]
}

# rc 0 when this pod cannot tolerate virtual nodes, i.e. it was admitted
# before a provider existed (Liqo injects the toleration at admission time).
# Such a pod can never be scheduled on the provider it triggered - it needs to
# be recreated, or the offload admission policy (tools/consumer-setup.sh) has
# to be installed so future pods get the toleration up front.
pod_missing_virtual_node_toleration() {  # ns/name
    local ref=$1
    kubectl get pod -n "${ref%%/*}" "${ref##*/}" -o json 2>/dev/null \
        | jq -e '[.spec.tolerations[]? |
                  select(.key == "virtual-node.liqo.io/not-allowed")] | length == 0' \
            >/dev/null 2>&1
}

# Provider activity (what counts as BUSY) lives in provider-activity.sh so the
# manager and the standalone monitor use exactly the same definition.

# Demand source: pods in the offloaded namespaces that are Pending AND
# unschedulable on the consumer ("Insufficient ...", "no GPUs available", ...).
# This is the pluggable part: a future per-job/pipeline detector replaces only
# this function; the ledger + state machine keep working unchanged.
# One "<namespace>/<name>\t<uid>" line per pod.
unschedulable_pods() {
    local ns json
    for ns in $OFFLOAD_NAMESPACES; do
        json="$(kubectl get pods -n "$ns" -o json 2>/dev/null)" || continue
        if [[ -z "$json" ]]; then continue; fi
        jq -r '.items[]? | select(.status.phase == "Pending") | select([(.status.conditions // [])[]? | select(.type == "PodScheduled" and .reason == "Unschedulable")] | length > 0) | "\(.metadata.namespace)/\(.metadata.name)\t\(.metadata.uid)"' \
            <<<"$json" 2>/dev/null || true
    done | sort -u
}

# Fill DEMAND_IDS (ns/name) + DEMAND_UIDS.
DEMAND_IDS=(); DEMAND_UIDS=()
gather_demand() {
    local pair
    DEMAND_IDS=(); DEMAND_UIDS=()
    while IFS= read -r pair; do
        if [[ -z "$pair" ]]; then continue; fi
        DEMAND_IDS+=("${pair%%$'\t'*}")
        DEMAND_UIDS+=("${pair##*$'\t'}")
    done < <(unschedulable_pods)
    return 0
}

# Best-effort human-readable reason why an activation did not succeed: pull
# the error-ish lines out of the setup script's log. Stored in state.json so
# 'mcctl status' can show WHY the provider is not coming up.
activation_error_snippet() {  # $1 activation log path -> one short string
    local f=$1 out
    if [[ ! -f "$f" ]]; then
        printf '%s' "activation log missing or never written (expected: $(basename "${f:-?}"))"
        return 0
    fi
    if [[ ! -s "$f" ]]; then
        printf '%s' "activation produced no output (empty log: $(basename "$f"))"
        return 0
    fi
    # Prefer genuine error lines; fall back to the last log lines as context.
    out="$(grep -iE 'error|failed|failure|unavailable|no capacity|out of capacity|no gpus?|quota|denied|timed? ?out|refused|invalid|exception|traceback|cursor|could not|cannot' "$f" 2>/dev/null | tail -n 3 | cut -c1-140 | paste -sd ' | ' -)" || true
    if [[ -z "$out" ]]; then
        out="$(tail -n 3 "$f" 2>/dev/null | cut -c1-140 | paste -sd ' | ' -)" || true
    fi
    printf '%s' "${out:0:320}"
}

# ===== demand ledger =====

ledger_suppressed() {  # rc 0 when the id is suppressed
    local id=$1
    jq -e --arg id "$id" 'any(.ledger[]?; .id == $id and .status == "suppressed")' \
        >/dev/null 2>&1 <<<"$STATE_JSON"
}

ledger_see() {         # id uid -> add/update the visible-demand entry
    local id=$1 uid=$2 t
    t="$(now)"
    if jq -e --arg id "$id" 'any(.ledger[]?; .id == $id)' >/dev/null 2>&1 <<<"$STATE_JSON"; then
        st --arg id "$id" --arg uid "$uid" --argjson t "$t" '.ledger |= [.[] | if .id == $id and .status != "suppressed" then .last_seen = $t | .uid = $uid else . end]'
    else
        st --arg id "$id" --arg uid "$uid" --argjson t "$t" '.ledger += [{id:$id, uid:$uid, status:"demand", first_seen:$t, last_seen:$t, activated_vm:null, suppressed_reason:null}]'
    fi
}

ledger_entry_activated() {  # id -> activated_vm of the entry ("" when none)
    local id=$1
    { jq -r --arg id "$id" '.ledger[]? | select(.id == $id) | .activated_vm // empty' \
        2>/dev/null <<<"$STATE_JSON"; } | head -n1
    return 0
}

ledger_mark_suppressed() {  # id reason
    local id=$1 reason=$2
    st --arg id "$id" --arg reason "$reason" '.ledger |= [.[] | if .id == $id and .status == "demand" then .status = "suppressed" | .suppressed_reason = $reason else . end]'
}

ledger_mark_activated() {   # host ids... -> mark entries the activation answers
    local host=$1; shift
    local ids_json
    ids_json="$(printf '%s\n' "$@" | jq -R . | jq -s .)"
    st --arg host "$host" --argjson ids "$ids_json" '.ledger |= [.[] | if .status == "demand" and ((.activated_vm // null) == null) and ((.id as $i | ($ids | index($i))) != null) then .activated_vm = $host else . end]'
}

ledger_clear_suppressed() {
    st '.ledger |= ([.[] | select(.status != "suppressed")])'
    history "suppressed demand cleared manually (mcctl demand clear)"
}

ledger_prune() {  # drop stale unsatisfied entries (pod gone for >= 300s)
    st --argjson nowts "$(now)" --argjson cutoff 300 '.ledger |= ([.[] | select(.status != "demand" or ((.activated_vm // null) != null) or (($nowts - .last_seen) < $cutoff))])'
}

# ===== background action runners =====
# setsid makes each spawned script a process-group leader, so the stop path
# can tear down the whole group (ssh/scp children included).

run_setup() {          # -> "<log>\t<pid>"
    local act_log="${STATE_DIR}/activation-$(date +%Y%m%d-%H%M%S).log"
    setsid bash "$SETUP_SCRIPT" >>"$act_log" 2>&1 </dev/null &
    printf '%s\t%s\n' "$act_log" "$!"
}

run_cleanup() {        # [args] -> "<log>\t<pid>"
    local clean_log="${STATE_DIR}/teardown-$(date +%Y%m%d-%H%M%S).log"
    setsid bash "$CLEANUP_SCRIPT" "$@" >>"$clean_log" 2>&1 </dev/null &
    printf '%s\t%s\n' "$clean_log" "$!"
}

start_activation() {   # $1 trigger (manual|auto)  $2.. demand ids to credit
    local trigger=$1; shift
    local count run_info act_log pid

    count="$(slot_count)" || count=""
    if [[ -z "$count" ]]; then
        # Without the Verda API we cannot verify the slot count. Creating a
        # NEW VM needs that check; re-peering an existing provider does not.
        local cur; cur="$(stget '.state')"
        if [[ "$cur" == "READY" || "$cur" == "BUSY" || "$cur" == "DORMANT" ]]; then
            log "Verda slot check unavailable; proceeding (provider already exists: $cur)"
            count=0
        else
            st --arg e "Verda API could not be contacted - cannot verify the provider slot count (check verda CLI + credentials, or Verda may be down)" \
               --argjson t "$(now)" '.last_activation_error = $e | .last_error_at = $t'
            log "activation aborted: cannot verify the provider slot count on Verda"
            return 1
        fi
    fi
    if (( count >= MAX_PROVIDERS )); then
        # MAX_PROVIDERS limits VM *creation*. When our managed provider VM
        # already exists on Verda (vm record present - DORMANT/READY/BUSY),
        # activation re-peers THAT VM and creates nothing: the slot it would
        # occupy is the one it already holds. Only block when activation
        # would have to create a new VM (no provider exists).
        if [[ -z "$(stget '.vm.hostname // empty')" ]]; then
            set_note "demand present but the slot limit is reached (${count}/${MAX_PROVIDERS})"
            st '.last_activation_error = null'
            if [[ "$trigger" == "manual" ]]; then
                log "manual activation skipped: MAX_PROVIDERS=$MAX_PROVIDERS already on Verda"
            fi
            return 1
        fi
        log "slot count ${count}/${MAX_PROVIDERS}, but the provider VM already exists - activation re-peers it (creates nothing)"
    fi

    run_info="$(run_setup)" || { log "could not spawn the setup script"; return 1; }
    act_log="${run_info%%$'\t'*}"
    pid="${run_info##*$'\t'}"

    st --argjson pid "$pid" --arg alog "$act_log" --arg trig "$trigger" \
        --argjson t "$(now)" '.activation_pid = $pid | .activation_started = $t | .activation_log = $alog | .activation_trigger = $trig'
    if (( $# )); then
        ledger_mark_activated "$PROVIDER_HOSTNAME" "$@"
        st --argjson ids "$(printf '%s\n' "$@" | jq -R . | jq -s .)" \
           '.activation_demand_ids = $ids'
    else
        st '.activation_demand_ids = null'
    fi
    st '.manual_demand = false'
    set_state "ACTIVATING" "activation ($trigger; log: ${act_log##*/})"
    history "activation started (${trigger}): pid $pid, demand: ${*:-none}"
    log "activation started ($trigger): pid $pid, demand: ${*:-none}"
}

start_teardown() {     # $1 action (delete-vm|power-off|unpeer-only), $2 mode (auto|manual)
    local action=$1 mode=${2:-manual}
    local -a args=()
    case "$action" in
        delete-vm)   args=(--delete-vm) ;;
        power-off)   args=(--shutdown-vm) ;;
        unpeer-only) args=() ;;
        *) log "unknown teardown action '$action'"; return 1 ;;
    esac
    local run_info clean_log pid
    if ! run_info="$(run_cleanup "${args[@]+"${args[@]}"}")"; then
        log "could not spawn the cleanup script"
        return 1
    fi
    clean_log="${run_info%%$'\t'*}"
    pid="${run_info##*$'\t'}"
    st --argjson pid "$pid" --arg clog "$clean_log" --arg act "$action" \
        --arg mode "$mode" --argjson t "$(now)" '
        .deactivation_pid = $pid | .deactivation_started = $t | .deactivation_log = $clog |
        .deactivation_action = $act | .deactivation_mode = $mode'
    set_state "DEACTIVATING" "teardown ($mode, $action; log: ${clean_log##*/})"
    history "teardown started ($mode, $action): pid $pid"
    log "teardown started ($mode, $action): pid $pid, log: $clean_log"
}

# ===== stop handling =====

end_session() {        # $1 final action: nothing|unpeer-only|power-off|delete-vm
    local action=$1
    log "stop requested; final action: $action"
    local apid
    apid="$(stget '.activation_pid // empty')"
    if [[ -n "$apid" ]] && kill -0 "$apid" 2>/dev/null; then
        log "stopping the in-flight activation (process group $apid)"
        kill -TERM -- "-$apid" 2>/dev/null || true
        sleep 2
        kill -KILL -- "-$apid" 2>/dev/null || true
    fi
    local -a clean_args=()
    case "$action" in
        nothing) log "leaving the provider as it is" ;;
        unpeer-only) clean_args=() ;;
        power-off)   clean_args=(--shutdown-vm) ;;
        delete-vm)   clean_args=(--delete-vm) ;;
    esac
    if [[ "$action" != "nothing" ]]; then
        bash "$CLEANUP_SCRIPT" "${clean_args[@]+"${clean_args[@]}"}" \
            >>"$LOG_FILE" 2>&1 || log "WARNING: final cleanup exited non-zero"
    fi
    # Direct assignment (not set_state): a session that stops a previously
    # STOPPED state must still refresh state_since, or "stopped Xm ago" would
    # count from the FIRST stop forever.
    st --arg action "$action" --argjson t "$(now)" \
        '.stopping = $action | .state = "STOPPED" | .state_since = $t'
    # A deliberate stop ends the session: an activation problem from it is no
    # longer a current problem (the reason stays in the history/log).
    clear_activation_problem "manager stopped deliberately"
    history "manager stopped (final action: $action)"
    persist_state
    log "=== manager stopped (final action: $action) ==="
    # Not exit 0: tick runs in a subshell, so return a signal the main loop acts on.
    return 42
}

# ===== reconciliation: make the state file match Verda/k8s reality =====

reconcile() {
    local cur; cur="$(stget '.state')"
    ACTIVITY_UNKNOWN=0
    case "$cur" in ACTIVATING|DEACTIVATING|STOPPED) return 0 ;; esac

    if virtual_node_ready; then
        local active
        st --arg h "$PROVIDER_HOSTNAME" --arg st "peered" '.vm = ((.vm // {}) + {hostname:$h, status:$st})'
        clear_activation_problem "provider is peered and ready"
        if active="$(provider_active_pods)"; then
            if [[ -n "$active" ]]; then
                set_state "BUSY"
            else
                set_state "READY"
            fi
            # Drop notes left over from a previous failure/teardown (e.g.
            # "VM exists ... but is not peered"); they are wrong now.
            set_note ""
        else
            # The API call failed. Do not guess: keep the current state and
            # make the idle path skip this tick (see tick's activity block).
            ACTIVITY_UNKNOWN=1
            log "reconcile: cannot determine provider workload activity; keeping state '${cur}'"
        fi
        return 0
    fi

    local found prev_id api_rc=0
    prev_id="$(stget '.vm.id // empty')"
    found="$(find_managed_instance 2>/dev/null)" || api_rc=$?
    if [[ -n "$found" ]]; then
        local id status
        id="${found%%$'\t'*}"
        status="${found##*$'\t'}"
        st --arg h "$PROVIDER_HOSTNAME" --arg id "$id" --arg st "$status" '.vm = (((.vm // {}) + {hostname:$h, id:$id}) + {status:$st})'
        set_state "DORMANT" "VM exists on Verda (id $id, status $status) but is not peered"
    elif (( api_rc != 0 )) && [[ -f "$PROVIDER_KUBECONFIG" ]]; then
        # Verda could not be queried, so the kubeconfig is the only evidence
        # that a VM might exist. Treat it as DORMANT (do not create another).
        st --arg h "$PROVIDER_HOSTNAME" '.vm = ((.vm // {}) + {hostname:$h})'
        set_state "DORMANT" "VM assumed (kubeconfig present); Verda API unavailable"
    else
        # Either Verda answered with no managed instance or there is no
        # evidence at all. An existing kubeconfig alone is NOT proof of a VM
        # when the API answered: it is left over from a deleted/recreated
        # instance, and claiming DORMANT would warn about billing for a VM
        # that does not exist.
        if [[ -n "$prev_id" ]]; then
            local dstamp; dstamp="$(stget '.deactivation_started // 0')"
            # Only mention external deletion when OUR teardown has not just finished.
            if (( $(now) - dstamp > 120 )); then
                history "managed VM no longer on Verda (deleted externally); cooldown set"
                log "reconcile: VM '$PROVIDER_HOSTNAME' vanished from Verda (deleted externally?); \
short cooldown ${TEARDOWN_COOLDOWN_SEC}s"
            fi
            st --argjson t "$(now)" --argjson c "$TEARDOWN_COOLDOWN_SEC" \
                '.cooldown_until = ($t + $c)'
        fi
        st '.vm = null'
        if (( api_rc == 0 )) && [[ -f "$PROVIDER_KUBECONFIG" ]]; then
            set_state "EMPTY" "no managed VM on Verda (stale kubeconfig ${PROVIDER_KUBECONFIG##*/} ignored; delete it or re-run tools/multicloud-setup.sh)"
        else
            set_state "EMPTY"
        fi
    fi
    return 0
}

# ===== command spool (mcctl writes one-line command files) =====

drain_spool() {
    local f verb arg
    local -a spool_files
    spool_files=("$SPOOL_DIR"/*.cmd)
    [[ -e "${spool_files[0]}" ]] || return 0
    for f in "${spool_files[@]}"; do
        [[ -e "$f" ]] || continue
        verb="$(awk 'NR==1 {print tolower($1); exit}' "$f" 2>/dev/null)"; verb="${verb:-}"
        arg="$(awk 'NR==1 {print $2; exit}' "$f" 2>/dev/null)"; arg="${arg:-}"
        rm -f "$f"
        log "command: ${verb} ${arg}"
        case "$verb" in
            demand)
                st '.manual_demand = true'
                history "manual activation queued (bypasses AUTO_CREATE and teardown cooldown)"
                ;;
            demand-clear)
                ledger_clear_suppressed
                ;;
            problem-clear)
                if [[ "$(stget '.activation_failures // 0')" == "0" \
                    && -z "$(stget '.last_activation_error // empty')" ]]; then
                    log "problem-clear: no recorded activation problem"
                else
                    clear_activation_problem "cleared manually (mcctl problem clear)"
                fi
                ;;
            teardown)
                case "$arg" in
                    delete-vm|power-off|unpeer-only) start_teardown "$arg" manual ;;
                    "")                              start_teardown "$IDLE_ACTION" manual ;;
                    *) log "unknown teardown action '$arg' (delete-vm|power-off|unpeer-only)" ;;
                esac
                ;;
            stop)
                case "$arg" in
                    delete-vm|power-off|unpeer-only|nothing) STOP_REQUESTED="$arg" ;;
                    ""|"ask")
                        case "$END_ACTION" in
                            delete-vm|power-off|unpeer-only|nothing) STOP_REQUESTED="$END_ACTION" ;;
                            ask)  STOP_REQUESTED="$IDLE_ACTION"
                                  history "END_ACTION=ask resolved to IDLE_ACTION ($IDLE_ACTION)" ;;
                        esac ;;
                    *) log "unknown stop action '$arg'" ;;
                esac
                ;;
            *) log "unknown spool command '$verb' (ignored)" ;;
        esac
    done
    return 0
}

# ===== the tick =====
# Runs in a subshell from the main loop; a failure keeps the last persisted
# state file and the log carries the error.

tick() {
    load_state

    STOP_REQUESTED=""
    drain_spool
    if [[ -n "$STOP_REQUESTED" ]]; then
        end_session "$STOP_REQUESTED" || true
        return 42
    fi

    local cur; cur="$(stget '.state')"

    # --- in-flight actions ---

    if [[ "$cur" == "ACTIVATING" ]]; then
        local apid; apid="$(stget '.activation_pid')"
        if [[ -n "$apid" ]] && kill -0 "$apid" 2>/dev/null; then
            local alog; alog="$(stget '.activation_log')"
            set_note "activation in progress (${alog:+log: $(basename "$alog")})"
        elif virtual_node_ready; then
            st --argjson t "$(now)" --argjson s "$STABILIZE_SEC" \
                '.stabilize_until = ($t + $s)'
            clear_activation_problem "activation succeeded"
            set_state "READY" "activation complete; stabilizing ${STABILIZE_SEC}s"
            log "activation complete: $PROVIDER_CLUSTER_ID peered; unserved-demand check in ${STABILIZE_SEC}s"
        else
            local fails cool alog err
            fails="$(stget '.activation_failures // 0')"
            [[ "$fails" =~ ^[0-9]+$ ]] || fails=0
            fails=$((fails + 1))
            alog="$(stget '.activation_log // empty')"
            err="$(activation_error_snippet "$alog")"
            if (( TEARDOWN_COOLDOWN_SEC > 300 )); then cool=$TEARDOWN_COOLDOWN_SEC; else cool=300; fi
            st --argjson f "$fails" --argjson t "$(now)" --argjson c "$cool" \
                --arg e "$err" '.activation_pid = null | .activation_failures = $f |
                .cooldown_until = ($t + $c) | .last_activation_error = $e | .last_error_at = $t'
            st '.state = ""'
            st --arg n "last activation failed; auto-activation retries after ${cool}s" '.note = $n'
            history "activation failed (attempt $fails): ${err:0:120}"
            log "activation failed (pid $apid gone, node not Ready); attempt $fails; cooldown ${cool}s"
            log "activation failure reason (from log): ${err:0:300}"
        fi
    elif [[ "$cur" == "DEACTIVATING" ]]; then
        local dpid; dpid="$(stget '.deactivation_pid')"
        if [[ -n "$dpid" ]] && kill -0 "$dpid" 2>/dev/null; then
            set_note "teardown in progress ($(stget '.deactivation_action'))"
        else
            local did; did="$(stget '.deactivation_action')"
            st --argjson t "$(now)" --argjson c "$TEARDOWN_COOLDOWN_SEC" \
                '.deactivation_pid = null | .cooldown_until = ($t + $c) | .note = ""'
            history "teardown complete ($did)"
            log "teardown complete ($did); cooldown ${TEARDOWN_COOLDOWN_SEC}s"
            st '.state = ""  # let reconcile decide (EMPTY / DORMANT after power-off / deleting)'
        fi
    fi

    # --- reality ---
    reconcile
    cur="$(stget '.state')"

    # --- demand ---
    local ts; ts="$(now)"
    gather_demand

    # 1) suppression: stabilization window over + served demand still pending
    #    -> those pods cannot be served by the configured provider.
    if [[ "$cur" == "READY" || "$cur" == "BUSY" ]]; then
        local stab; stab="$(stget '.stabilize_until // 0')"
        if [[ "${stab:-0}" != "0" ]] && (( ts >= stab )); then
            local i sup=0 activated_for
            for i in "${!DEMAND_IDS[@]}"; do
                if ledger_suppressed "${DEMAND_IDS[$i]}"; then continue; fi
                activated_for="$(ledger_entry_activated "${DEMAND_IDS[$i]}")"
                if [[ -z "$activated_for" ]]; then continue; fi
                local reason
                if pod_missing_virtual_node_toleration "${DEMAND_IDS[$i]}"; then
                    reason="created before the provider existed (no virtual-node toleration) - it can never schedule onto ${activated_for}; recreate the workload, or install the offload admission policy: tools/consumer-setup.sh"
                else
                    reason="still unschedulable ${STABILIZE_SEC}s after activation of $activated_for - the configured provider type cannot serve it ('mcctl demand clear' to reset)"
                fi
                ledger_mark_suppressed "${DEMAND_IDS[$i]}" "$reason"
                log "demand suppressed: ${DEMAND_IDS[$i]} (unserved by $activated_for)"
                sup=$((sup + 1))
            done
            if (( sup > 0 )); then
                history "suppressed $sup demanded pod(s) the current provider cannot serve"
            else
                history "stabilization window ended; no leftover unserved demand"
            fi
            st '.stabilize_until = 0 | .activation_demand_ids = null'
        fi
    fi

    # 2) fresh (unsuppressed) demand -> ledger + persistence timer
    local fresh_ids=() i
    for i in "${!DEMAND_IDS[@]}"; do
        if ledger_suppressed "${DEMAND_IDS[$i]}"; then continue; fi
        ledger_see "${DEMAND_IDS[$i]}" "${DEMAND_UIDS[$i]}"
        fresh_ids+=("${DEMAND_IDS[$i]}")
    done
    ledger_prune

    local manual; manual="$(stget '.manual_demand // false')"

    if [[ "$manual" == "true" ]]; then
        # 'mcctl demand' is an explicit activation request: it must fire even
        # when the pod-level detector sees nothing (the workload may queue in
        # other namespaces or not have created its pods yet). Only an
        # in-flight action can defer it; stabilization, cooldowns and
        # AUTO_CREATE are bypassed. The flag is always cleared so a failed
        # activation does not retry-spam every tick (the failure is recorded
        # in last_activation_error instead).
        st '.manual_demand = false'
        if [[ "$cur" == "ACTIVATING" || "$cur" == "DEACTIVATING" ]]; then
            set_note "manual activation requested; ${cur^} already in progress"
        else
            if (( ${#fresh_ids[@]} > 0 )); then
                start_activation manual "${fresh_ids[@]}" || true
            else
                log "manual activation: no unschedulable pod detected in '${OFFLOAD_NAMESPACES}' (pods must be Pending and unschedulable); activating anyway"
                start_activation manual || true
            fi
        fi
    elif (( ${#fresh_ids[@]} > 0 )); then
        local dsince
        dsince="$(stget '.demand_since // 0')"
        if [[ "$dsince" == "0" || "$dsince" == "null" ]]; then
            st --argjson t "$ts" '.demand_since = $t'
            history "demand detected: ${fresh_ids[*]}"
            log "demand detected (grace ${DEMAND_GRACE_SEC}s): ${fresh_ids[*]}"
        elif (( ts - dsince >= DEMAND_GRACE_SEC )); then
            local cd
            cd="$(stget '.cooldown_until // 0')"
            if [[ "$cur" == "ACTIVATING" || "$cur" == "DEACTIVATING" ]]; then
                # Something is already in flight; never start overlapping work.
                set_note "demand present; ${cur^} already in progress"
            elif [[ "$(stget '.stabilize_until // 0')" != "0" ]] && (( ts < $(stget '.stabilize_until') )); then
                # The just-activated demand must not re-trigger before the
                # suppression decision (this is what breaks create loops).
                set_note "demand present; stabilizing after the previous activation ($(( $(stget '.stabilize_until') - ts ))s left)"
            elif [[ "$AUTO_CREATE" != "true" ]]; then
                set_note "demand present but AUTO_CREATE=false - activate manually with: tools/mcctl.sh demand"
            elif (( ts < cd )); then
                set_note "demand present; waiting out the post-teardown cooldown ($((cd - ts))s left)"
            else
                start_activation auto "${fresh_ids[@]}" || true
            fi
        fi
    else
        if [[ "$(stget '.demand_since // 0')" != "0" ]]; then
            st '.demand_since = 0'
        fi
    fi

    # 3) activity / idle (only meaningful when peered)
    if [[ "$ACTIVITY_UNKNOWN" == "1" ]]; then
        # kubectl failed: leave the state untouched and restart the idle timer
        # on the next successful "no pods" tick. A temporarily unreachable API
        # must not tear down a provider that may be running jobs.
        st '.idle_since = 0'
        set_note "$ACTIVITY_UNKNOWN_NOTE"
        log "activity unknown (kubectl failed); idle teardown paused"
    elif [[ "$cur" == "READY" ]]; then
        if [[ "$(stget '.note')" == "$ACTIVITY_UNKNOWN_NOTE" ]]; then
            st '.note = ""'
        fi
        local idle
        idle="$(stget '.idle_since // 0')"
        if [[ "$idle" == "0" || "$idle" == "null" ]]; then
            st --argjson t "$ts" '.idle_since = $t'
            idle=$ts
        fi
        if [[ "$MONITOR_ENABLED" == "true" ]] && (( ts - idle >= IDLE_SECONDS )); then
            history "idle teardown triggered (${MONITOR_IDLE_MINUTES}m idle)"
            log "idle threshold reached (${MONITOR_IDLE_MINUTES} min); action: $IDLE_ACTION"
            start_teardown "$IDLE_ACTION" auto
        fi
    elif [[ "$cur" == "BUSY" ]]; then
        if [[ "$(stget '.note')" == "$ACTIVITY_UNKNOWN_NOTE" ]]; then
            st '.note = ""'
        fi
        st '.idle_since = 0'
    elif [[ "$(stget '.note')" == "$ACTIVITY_UNKNOWN_NOTE" ]]; then
        # The provider is no longer in a state where activity matters
        # (EMPTY/DORMANT/...): do not leave the stale uncertainty note behind.
        st '.note = ""'
    fi

    # 4) stale notes + heartbeat + persist
    if [[ "$(stget '.note')" == *"cooldown"* && "$(stget '.cooldown_until // 0')" != "0" ]] \
        && (( ts >= $(stget '.cooldown_until') )); then
        st '.note = ""'
    fi
    if [[ "$(stget '.note')" == *"stabilizing"* ]] && (( $(stget '.stabilize_until // 0') <= ts )); then
        st '.note = ""'
    fi
    st --argjson t "$ts" --argjson pid "$$" '.last_tick = $t | .daemon_pid = $pid'
    set_state "$(stget '.state')"
    persist_state
    return 0
}

# ===== main =====

load_state

# A manager start always begins a NEW session. If the previous one ended with
# a stop (STOPPED persists by design - reconcile must not flip history), clear
# it here so the fresh session starts from reality, with a fresh state timer.
if [[ "$(stget '.state')" == "STOPPED" ]]; then
    st --argjson t "$(now)" --argjson s "$STABILIZE_SEC" \
        '.state = "" | .stopping = null | .note = "" |
         .activation_pid = null | .activation_started = null | .activation_log = null |
         .activation_trigger = null | .activation_demand_ids = null |
         .deactivation_pid = null | .deactivation_started = null | .deactivation_log = null |
         .deactivation_action = null | .deactivation_mode = null |
         .demand_since = 0 | .idle_since = 0 | .manual_demand = false |
         .stabilize_until = ($t + $s)'
    log "new manager session started; previous stop reset"
fi

# History covers the current manager session only: every fresh start begins
# with an empty history, whatever came before (stop, crash or kill).
st --argjson t "$(now)" '.history = [{t: $t, msg: "manager session started"}]'
st --argjson pid "$$" '.daemon_pid = $pid'
persist_state
reconcile
persist_state
log "manager loop started (tick ${TICK_INTERVAL_SEC}s; AUTO_CREATE=$AUTO_CREATE; \
MAX_PROVIDERS=$MAX_PROVIDERS; monitor: $MONITOR_ENABLED/$MONITOR_IDLE_MINUTES min/$IDLE_ACTION)"

while true; do
    # tick runs in a subshell: a failing tick keeps the daemon alive, and the
    # last persisted state file is what mcctl sees. rc 42 = clean stop.
    r=0
    ( tick ) || r=$?
    if [[ "$r" == "42" ]]; then
        log "stop command executed; exiting the loop"
        break
    fi
    if (( r != 0 )); then
        log "tick failed with rc $r (continuing; state file kept)"
    fi
    sleep "$TICK_INTERVAL_SEC"
done
exit 0
