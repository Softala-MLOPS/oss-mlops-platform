#!/usr/bin/env bash
set -euo pipefail

# ===== mcctl.sh =====
# Minimal control interface for the long-running provider manager
# (tools/multicloud-manager.sh). The manager decides what to do from
# tools/multicloud.conf and its own state file; mcctl is the human's window
# and override surface:
#
#   mcctl.sh start                       verify prerequisites, spawn the manager
#   mcctl.sh status                      lifecycle state, demand ledger, billing warnings
#   mcctl.sh log [N] [-f]                manager log tail (default: 40 lines)
#   mcctl.sh demand                      activate the provider now (manual; bypasses
#                                        AUTO_CREATE and teardown cooldowns)
#   mcctl.sh demand clear                reset suppressed (unsatisfiable) demand
#   mcctl.sh problem clear               clear a recorded activation problem from
#                                        status (auto-cleared once it is resolved)
#   mcctl.sh teardown [ACTION]           unpeer + optional VM teardown now
#                                        (ACTION: delete-vm | power-off | unpeer;
#                                        default: the configured IDLE_ACTION)
#   mcctl.sh stop [FLAGS]                end the session; final VM action comes from
#                                        END_ACTION unless given:
#                                        --delete-vm --power-off --unpeer --nothing
#
# Commands reach the manager through a spool directory (STATE_DIR/spool).
# The only direct state write is 'problem clear' while the manager is stopped
# (atomic temp file + mv). Details: docs/provider-manager.md
# ===========================

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
CONF="${MLOPS_MULTICLOUD_CONFIG:-${SCRIPT_DIR}/multicloud.conf}"

_raw_fail() { printf 'ERROR: %s\n' "$*" >&2; exit 1; }
_config_problem() {
    printf 'ERROR: Config %s\n' "$*" >&2
    printf '  create it first:        tools/configure.sh\n' >&2
    printf '  or export MLOPS_MULTICLOUD_CONFIG=<path> to point at an existing one\n' >&2
    printf '  (hand-edited garbage needs a fix or a regen; the file is a shell script)\n' >&2
    exit 1
}
# The config file is mandatory for everything that acts (start/demand/
# teardown/stop) - running on silent built-in defaults could create or delete
# VMs with the wrong settings. Read-only paths and local state maintenance
# (status/log/problem clear/usage) warn and fall back to defaults instead of
# locking the operator out.
case "${1:-}" in
    ""|status|log|problem|-h|--help|help) : ;;
    *)
        if [[ ! -f "$CONF" ]]; then _config_problem "not found: $CONF"
        elif [[ ! -r "$CONF" ]]; then _config_problem "not readable: $CONF"
        elif ! . "$CONF" 2>/dev/null; then
            printf 'ERROR: could not source the config file: %s\n' "$CONF" >&2
            printf 'details (syntax check):\n' >&2
            bash -n "$CONF" 2>&1 | head -5 >&2 || true
            printf '  fix it by hand, or regenerate with: tools/configure.sh\n' >&2
            exit 1
        fi
        ;;
esac
if [[ ! -f "$CONF" ]]; then
    printf 'WARNING: config file not found (%s) - status/log use built-in defaults\n' "$CONF" >&2
elif ! . "$CONF" 2>/dev/null; then
    printf 'WARNING: config file is broken (%s) - status/log use built-in defaults (fix with tools/configure.sh)\n' "$CONF" >&2
    bash -n "$CONF" 2>&1 | head -3 >&2 || true
fi

# Writeable by a non-root user: /var/run is root-owned on cPouta consumers.
STATE_DIR="${STATE_DIR:-${XDG_STATE_HOME:-$HOME/.local/state}/mlops-multicloud}"
STATE_FILE="${STATE_DIR}/state.json"
SPOOL_DIR="${STATE_DIR}/spool"
LOCK_FILE="${STATE_DIR}/manager.lock"
LOG_FILE="${STATE_DIR}/manager.log"
END_ACTION="${END_ACTION:-ask}"
MONITOR_ENABLED="${MONITOR_ENABLED:-true}"
MONITOR_IDLE_MINUTES="${MONITOR_IDLE_MINUTES:-10}"
IDLE_ACTION="${IDLE_ACTION:-delete-vm}"

die()  { echo "ERROR: $*" >&2; exit 1; }

usage() {
    sed -n '/^# ===== mcctl.sh =====$/,/^# =\{10,\}$/p' "${BASH_SOURCE[0]}" | sed 's/^# \{0,1\}//'
}

spool_send() {
    command -v jq >/dev/null 2>&1 || die "'jq' not found (install it with: tools/consumer-setup.sh)"
    mkdir -p "$SPOOL_DIR" || die "cannot create $SPOOL_DIR"
    printf '%s\n' "$*" > "${SPOOL_DIR}/$(date +%s)-$$.cmd"
    echo "queued command: $*"
}

# rc 0 when the manager is running (the lock is held by its process).
manager_running() {
    if [[ ! -f "$LOCK_FILE" ]]; then
        return 1
    fi
    ! flock -n "$LOCK_FILE" true 2>/dev/null
}

# ---- problem clear ----
# While the manager runs it owns state.json, so a clear goes through the spool
# and is applied on the next tick. When it is stopped, edit the file
# atomically (jq to a temp file + mv), like the manager's own persist_state.
problem_clear_state_file() {
    [[ -s "$STATE_FILE" ]] || die "no state file at $STATE_FILE - nothing to clear"
    local tmp="${STATE_FILE}.tmp.$$"
    if ! jq --argjson t "$(date +%s)" '
        .activation_failures = 0
        | .last_activation_error = null
        | .last_error_at = null
        | .history = (((.history // []) +
              [{t:$t, msg:"activation problem cleared manually (mcctl problem clear)"}]) | .[-25:])
    ' "$STATE_FILE" > "$tmp" 2>/dev/null; then
        rm -f "$tmp"
        die "could not update $STATE_FILE (is it valid JSON?)"
    fi
    chmod 600 "$tmp" 2>/dev/null || true
    mv "$tmp" "$STATE_FILE"
}

# ---- status ----

show_status() {
    [[ -s "$STATE_FILE" ]] || die "no state file at $STATE_FILE (the manager has never been started on this machine; see 'mcctl.sh start')"
    command -v jq >/dev/null 2>&1 || die "'jq' not found (install it with: tools/consumer-setup.sh)"

    local state since note stopping nowts
    state="$(jq -r '.state // "?"' "$STATE_FILE")"
    since="$(jq -r '.state_since // 0' "$STATE_FILE")"
    note="$(jq -r '.note // ""' "$STATE_FILE")"
    stopping="$(jq -r '.stopping // ""' "$STATE_FILE")"
    nowts="$(date +%s)"

    # elapsed time in the current state: "2h05m" style, "" when unknown
    local dur="" dur_secs=0
    if [[ "$since" =~ ^[0-9]+$ && "$since" != "0" ]]; then
        dur_secs=$(( nowts - since ))
        if (( dur_secs < 0 )); then dur_secs=0; fi
        local m=$(( dur_secs / 60 ))
        if (( m >= 60 )); then dur="$(( m / 60 ))h$(( m % 60 ))m"; else dur="${m}m"; fi
    fi

    echo "=== provider manager status ==="

    # 1) is anything watching/managing at all?
    if manager_running; then
        local last tsec
        last="$(jq -r '.last_tick // 0' "$STATE_FILE")"
        tsec="${TICK_INTERVAL_SEC:-30}"
        if [[ "$last" =~ ^[0-9]+$ ]] && (( nowts - last <= 2 * tsec + 5 )); then
            printf 'manager:      ON (last check %ss ago, checks every %ss)\n' "$(( nowts - last ))" "$tsec"
        else
            printf 'manager:      ON but NOT RESPONDING (last check %ss ago; see: mcctl.sh log)\n' "$(( nowts - last ))"
        fi
    else
        echo "manager:      OFF (start it with: tools/mcctl.sh start)"
    fi

    # 2) is the billable provider VM on? one plain-language line per state
    local vm_status vmhost
    vm_status="$(jq -r '.vm.status // ""' "$STATE_FILE")"
    vmhost="$(jq -r '.vm.hostname // "-"' "$STATE_FILE")"
    case "$state" in
        EMPTY)
            echo "provider VM:  OFF - no VM exists (nothing is billing)" ;;
        DORMANT)
            echo "provider VM:  OFF - the VM exists but is disconnected/powered down (state: DORMANT ${dur:+for $dur}; the VM may still bill on Verda)" ;;
        ACTIVATING)
            echo "provider VM:  TURNING ON - starting up and connecting (state: ACTIVATING ${dur:+for $dur})"
            if (( dur_secs > 600 )); then
                echo "              this usually takes a few minutes; taking longer? look: mcctl.sh log 80"
            fi ;;
        READY)
            echo "provider VM:  ON - connected, waiting for jobs (state: READY ${dur:+for $dur}; it bills until it is stopped)" ;;
        BUSY)
            echo "provider VM:  ON - offloaded workload pods are running or pending on it (state: BUSY ${dur:+for $dur})" ;;
        DEACTIVATING)
            echo "provider VM:  TURNING OFF - unpeering/cleaning up (state: DEACTIVATING ${dur:+for $dur})" ;;
        STOPPED)
            if [[ -n "$dur" ]]; then
                echo "provider VM:  OFF - the manager was stopped ${dur} ago (final action: ${stopping:-unspecified})"
            else
                echo "provider VM:  OFF - the manager is stopped (final action: ${stopping:-unspecified})"
            fi ;;
        *)
            echo "provider VM:  unknown state '$state' (look: mcctl.sh log)" ;;
    esac
    if [[ "$vmhost" != "-" || -n "$vm_status" ]]; then
        printf '              detail: hostname=%s verda-status=%s\n' "$vmhost" "${vm_status:--}"
    fi

    # 2b) problems - the thing a user cannot afford to miss
    local fails err err_at alog
    fails="$(jq -r '.activation_failures // 0' "$STATE_FILE")"
    err="$(jq -r '.last_activation_error // ""' "$STATE_FILE")"
    err_at="$(jq -r '.last_error_at // 0' "$STATE_FILE")"
    alog="$(jq -r '.activation_log // ""' "$STATE_FILE")"
    local how_long_ago=""
    if [[ "$err_at" =~ ^[0-9]+$ && "$err_at" != "0" ]]; then
        how_long_ago=", last failure $(fmt_secs "$(( nowts - err_at ))") ago"
    fi
    if [[ "$fails" =~ ^[0-9]+$ && "$fails" != "0" \
        && "$state" != "READY" && "$state" != "BUSY" ]]; then
        echo "problem:      ACTIVATION IS NOT WORKING - $fails failed attempt(s)$how_long_ago"
        if [[ -n "$err" ]]; then
            echo "              reason: $err"
        fi
        if [[ -n "$alog" ]]; then
            echo "              full setup output: cat $alog   (or: mcctl.sh log)"
        fi
        if [[ "$state" == "ACTIVATING" ]]; then
            echo "              (a new activation attempt is currently running)"
        fi
        echo "              clear it manually: mcctl.sh problem clear"
    elif [[ -n "$err" && "$state" != "READY" && "$state" != "BUSY" ]]; then
        echo "problem:      recent activation problem (state: $state$how_long_ago)"
        echo "              last reason: $err"
        if [[ -n "$alog" ]]; then
            echo "              full setup output: cat $alog   (or: mcctl.sh log)"
        fi
        echo "              clear it manually: mcctl.sh problem clear"
    fi

    # 3) operator-visible extras (idle/billing, cooldown)
    if [[ "$state" == "READY" || "$state" == "DORMANT" || "$state" == "BUSY" ]]; then
        local idle idle_s
        idle="$(jq -r '.idle_since // 0' "$STATE_FILE")"
        if [[ "$state" == "DORMANT" ]]; then
            echo "idle:         dormant - the VM exists (and may bill) but is not peered"
        elif [[ "$idle" =~ ^[0-9]+$ && "$idle" != "0" ]]; then
            idle_s=$(( nowts - idle ))
            if [[ "$MONITOR_ENABLED" != "true" ]]; then
                printf 'idle:         %s and counting (auto-teardown OFF - the VM keeps billing until a manual teardown)\n' "$(fmt_secs "$idle_s")"
            else
                printf 'idle:         %s (auto-teardown after %s min, action: %s)\n' \
                    "$(fmt_secs "$idle_s")" "$MONITOR_IDLE_MINUTES" "$IDLE_ACTION"
            fi
        fi
    fi

    local cd
    cd="$(jq -r '.cooldown_until // 0' "$STATE_FILE")"
    if [[ "$cd" =~ ^[0-9]+$ && "$cd" != "0" && "$nowts" -lt "$cd" ]]; then
        printf 'cooldown:     auto-activation paused for another %s after the last teardown\n' "$(fmt_secs "$(( cd - nowts ))")"
    fi

    # 4) demand ledger - how many jobs are asking for capacity
    local nwait nsupp
    nwait="$(jq '[.ledger[]? | select(.status == "demand")] | length' "$STATE_FILE")"
    nsupp="$(jq '[.ledger[]? | select(.status == "suppressed")] | length' "$STATE_FILE")"
    echo "demand:       $nwait waiting, $nsupp suppressed"
    jq -r '.ledger[]? | if .status == "suppressed"
        then "  suppressed  \(.id)  (\(.suppressed_reason))"
        elif .activated_vm != null then "  served      \(.id)  (by \(.activated_vm))"
        else "  waiting     \(.id)" end' "$STATE_FILE"

    # 4b) is removed on purpose: the ledger above is the demand view. Showing
    #     a second live kubectl scan duplicated 'demand' and could disagree
    #     with what the manager actually saw on its last tick.

    # 5) note (skip the old "final action:" leftovers and empty ones)
    if [[ -n "$note" && "$note" != "final action: "* ]]; then
        printf 'note:         %s\n' "$note"
    fi

    jq -r '.history[-5:][]? | "session:      " + (.t | strftime("%Y-%m-%d %H:%M:%S")) + "  " + .msg' "$STATE_FILE" 2>/dev/null || true
}

# seconds -> human string ("45s", "3m20s", "1h04m")
fmt_secs() {
    local s=$1
    if (( s < 60 )); then
        printf '%ss' "$s"
    elif (( s < 3600 )); then
        printf '%dm%02ds' $(( s / 60 )) $(( s % 60 ))
    else
        printf '%dh%02dm' $(( s / 3600 )) $(( (s % 3600) / 60 ))
    fi
}

# ---- stop: interactive END_ACTION resolution ----
# Sets the global STOP_ACTION (no command substitution: the menu must print
# to the terminal, not be captured as the return value).

choose_stop_action() {
    local pick
    echo "What should happen to the provider VM when the manager stops?"
    echo "   1) nothing      leave the VM exactly as it is"
    echo "   2) unpeer       disconnect Liqo; the VM stays running and billing"
    echo "   3) power-off    unpeer + power the VM off (it KEEPS billing)"
    echo "   4) delete-vm    unpeer + delete the VM and volumes (stops billing)"
    while true; do
        read -r -p "  choice (Enter = delete-vm, stops billing) [1-4]: " pick || die "no input"
        case "$pick" in
            ""|4) STOP_ACTION="delete-vm";   return 0 ;;
            1)    STOP_ACTION="nothing";     return 0 ;;
            2)    STOP_ACTION="unpeer-only"; return 0 ;;
            3)    STOP_ACTION="power-off";   return 0 ;;
            *)    echo "please answer 1-4" ;;
        esac
    done
}

# ---- command dispatch ----

[[ $# -gt 0 ]] || { usage; exit 0; }
case "$1" in
    -h|--help|help) usage; exit 0 ;;
esac
command="$1"; shift || true

case "$command" in
    start)
        command -v kubectl >/dev/null 2>&1 || die "'kubectl' not found"
        kubectl get nodes >/dev/null 2>&1 || die "cannot reach the consumer cluster (check KUBECONFIG)"
        [[ -f "${SCRIPT_DIR}/multicloud-manager.sh" ]] || die "manager script not found"
        mkdir -p "$STATE_DIR" || die "cannot create $STATE_DIR"
        if manager_running; then
            die "manager already running (state: $STATE_FILE; see: mcctl.sh status)"
        fi
        mkdir -p "$STATE_DIR"
        echo "starting the provider manager (log: $LOG_FILE)..."
        nohup bash "${SCRIPT_DIR}/multicloud-manager.sh" >>"$LOG_FILE" 2>&1 </dev/null &
        local_pid=$!
        sleep 2
        if manager_running; then
            echo "manager is running (pid ${local_pid}); watch: mcctl.sh status / mcctl.sh log -f"
        else
            die "manager exited immediately - check $LOG_FILE"
        fi
        ;;
    status)        show_status ;;
    log)
        n=40; follow=""
        for a in "$@"; do
            case "$a" in
                -f) follow="-f" ;;
                [0-9]*) n="$a" ;;
                *) die "unknown option for log: $a" ;;
            esac
        done
        [[ -f "$LOG_FILE" ]] || die "no log yet at $LOG_FILE"
        tail_args=(-"$n")
        if [[ -n "$follow" ]]; then tail_args+=("$follow"); fi
        tail "${tail_args[@]}" "$LOG_FILE"
        ;;
    demand)
        [[ "${1:-}" == "" ]] || [[ "${1:-}" == "clear" ]] || die "usage: mcctl.sh demand [clear]"
        if [[ "${1:-}" == "clear" ]]; then
            spool_send "demand-clear"
        else
            if manager_running; then
                spool_send "demand"
                echo "the manager activates the provider at its next tick (bypasses AUTO_CREATE and cooldown)"
            else
                die "manager not running - start it with: mcctl.sh start"
            fi
        fi
        ;;
    problem)
        [[ "${1:-}" == "clear" ]] || die "usage: mcctl.sh problem clear"
        command -v jq >/dev/null 2>&1 || die "'jq' not found (install it with: tools/consumer-setup.sh)"
        if manager_running; then
            spool_send "problem-clear"
            echo "the manager clears the recorded activation problem at its next tick"
        else
            [[ -s "$STATE_FILE" ]] || die "no state file at $STATE_FILE - nothing to clear"
            if [[ "$(jq -r '.activation_failures // 0' "$STATE_FILE")" == "0" \
                && -z "$(jq -r '.last_activation_error // empty' "$STATE_FILE")" ]]; then
                echo "no recorded activation problem to clear"
                exit 0
            fi
            problem_clear_state_file
            echo "cleared the recorded activation problem in $STATE_FILE"
        fi
        ;;
    teardown)
        action=""
        for a in "$@"; do
            case "$a" in
                delete-vm|--delete-vm)   action="delete-vm" ;;
                power-off|--shutdown-vm|--power-off) action="power-off" ;;
                unpeer|--unpeer|unpeer-only) action="unpeer" ;;
                *) die "unknown teardown flag: $a (delete-vm | power-off | unpeer)" ;;
            esac
        done
        if [[ -n "$action" ]]; then spool_send "teardown $action"; else spool_send "teardown"; fi
        echo "the manager unpeers (and optionally tears the VM down) at its next tick; status: mcctl.sh status"
        ;;
    stop)
        action=""
        for a in "$@"; do
            case "$a" in
                --delete-vm)   action="delete-vm" ;;
                --power-off|--shutdown-vm) action="power-off" ;;
                --unpeer)      action="unpeer-only" ;;
                --nothing)     action="nothing" ;;
                *) die "unknown stop flag: $a (--delete-vm | --power-off | --unpeer | --nothing)" ;;
            esac
        done
        if [[ -z "$action" ]]; then
            case "$END_ACTION" in
                delete-vm|power-off|unpeer-only|nothing) action="$END_ACTION"
                                                         echo "END_ACTION from config: $action" ;;
                *)
                    if [[ -t 0 ]]; then
                        choose_stop_action
                        action="$STOP_ACTION"
                        echo "chosen action: $action"
                    else
                        # No interactive terminal: fall back to the configured
                        # default instead of hanging on read.
                        action="delete-vm"
                        echo "no interactive terminal - defaulting to delete-vm (stops billing)"
                    fi ;;
            esac
        fi
        spool_send "stop $action"
        echo "the manager performs the final teardown and exits; check: mcctl.sh status"
        ;;
    *)
        echo "unknown command: $command" >&2
        usage
        exit 1
        ;;
esac
