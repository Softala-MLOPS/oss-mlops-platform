#!/usr/bin/env bash

# --- Monitor Verda provider activity (consumer side) ---
# Watches the provider (Verda) node for Running or Pending workload pods.
# When no active workload is seen for the idle timeout, the provider VM is
# handed over to liqo-cleanup.sh with the after-idle action from
# tools/multicloud.conf (delete-vm stops Verda billing, power-off does not).
#
# This script should be started last in the instance setup. Limits normally
# come from tools/multicloud.conf (written once by tools/configure.sh).
#
# --- Usage (consumer) ---
# nohup ./monitor-verda-activity.sh [options] > ./verda-monitor.log 2>&1 &
#
# Options (all optional; defaults in parentheses):
#   -t, --timeout-minutes MIN  idle minutes before acting (MONITOR_IDLE_MINUTES, 10)
#   -p, --provider NAME        provider node to watch (PROVIDER_CLUSTER_ID, cluster-b)
#   -i, --interval SEC         check interval (MONITOR_CHECK_INTERVAL_SEC, 15)
#       --action ACTION        delete-vm | power-off | unpeer-only (IDLE_ACTION)
#       --script PATH          cleanup script to run (liqo-cleanup.sh next to this file)
#   -h, --help                 this help
#
# Example (15 minute timeout):
# nohup ./monitor-verda-activity.sh -t 15 > ./verda-monitor.log 2>&1 &
#
# --- Teardown behavior (tools/multicloud.conf -> IDLE_ACTION) ---
#   delete-vm   delete VM + volumes (billing stops; a new VM is provisioned
#               automatically the next time one is needed)
#   power-off   power the VM off (faster reuse; it keeps billing!)
#   unpeer-only only disconnect the peering, touch the VM
#
# --- Manual abort ---
# Was the provider torn down before the timer expired? Run:
# pkill -f monitor-verda-activity.sh

# ===== shared config (tools/configure.sh) =====
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
CONF="${MLOPS_MULTICLOUD_CONFIG:-${SCRIPT_DIR}/multicloud.conf}"
if [[ -f "$CONF" ]]; then
    # shellcheck source=/dev/null
    . "$CONF"
fi

CONFIG_TIMEOUT="${MONITOR_IDLE_MINUTES:-10}"      # idle minutes before acting
CONFIG_PROVIDER="${PROVIDER_CLUSTER_ID:-cluster-b}"
CONFIG_CHECK_INTERVAL_SEC="${MONITOR_CHECK_INTERVAL_SEC:-15}"
CONFIG_IDLE_ACTION="${IDLE_ACTION:-delete-vm}"
CONFIG_OFFLOAD_NAMESPACES="${OFFLOAD_NAMESPACES:-kubeflow mlflow}"
CONFIG_DECOUPLE_SCRIPT="${SCRIPT_DIR}/liqo-cleanup.sh"

usage() {
    sed -n '/^# --- Monitor Verda provider/,/^# --- Manual teardown/p' \
        "$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)/$(basename "${BASH_SOURCE[0]}")" \
        | sed 's/^# \{0,1\}//;  s/# \{1,\}//'
}

TIMEOUT_MINUTES="${CONFIG_TIMEOUT}"
CHECK_INTERVAL_SEC="${CONFIG_CHECK_INTERVAL_SEC}"
PROVIDER="${CONFIG_PROVIDER}"
IDLE_ACTION="${CONFIG_IDLE_ACTION}"
DECOUPLE_SCRIPT="${CONFIG_DECOUPLE_SCRIPT}"

while [[ $# -gt 0 ]]; do
    case "$1" in
        -t|--timeout-minutes) TIMEOUT_MINUTES="$2"; shift 2 ;;
        -p|--provider)        PROVIDER="$2"; shift 2 ;;
        -i|--interval)        CHECK_INTERVAL_SEC="$2"; shift 2 ;;
        --action)             IDLE_ACTION="$2"; shift 2 ;;
        --script)             DECOUPLE_SCRIPT="$2"; shift 2 ;;
        -h|--help)            usage; exit 0 ;;
        *) echo "unknown option: $1 (see --help)" >&2; exit 1 ;;
    esac
done

case "$IDLE_ACTION" in
    delete-vm)   CLEANUP_ARGS=(--delete-vm) ;;
    power-off)   CLEANUP_ARGS=(--shutdown-vm) ;;
    unpeer-only) CLEANUP_ARGS=() ;;
    *) echo "unknown --action: ${IDLE_ACTION} (delete-vm | power-off | unpeer-only)" >&2; exit 1 ;;
esac

if [[ ! -f "$DECOUPLE_SCRIPT" ]]; then
    echo "cleanup script not found at ${DECOUPLE_SCRIPT} (fix with --script)" >&2
    exit 1
fi

IDLE_START=0

echo "[$(date)]: Starting provider inactivity monitor (provider: ${PROVIDER}, timeout: ${TIMEOUT_MINUTES}m, poll: ${CHECK_INTERVAL_SEC}s, action: ${IDLE_ACTION})"

while true; do
  # Workload pods (Running/Pending) visible on the provider: they schedule
  # under the offloaded namespaces and show the provider virtual node in the
  # NODE column only (8th with --all-namespaces): matching the whole line
  # would also hit the liqo-tenant-<id> namespace and its gw-/vk-<id>-* pods,
  # which run on the consumer forever and would keep this monitor from ever
  # seeing the provider idle.
  ACTIVE_PODS=$(kubectl get pods --all-namespaces -o wide 2>/dev/null | \
    awk -v node="${PROVIDER}" \
        '($4 == "Running" || $4 == "Pending") && $8 == node {print $2}')

  NOW=$(date +%s)

  if [ -n "$ACTIVE_PODS" ]; then
    # Reset timer if active workloads exist
    if [ "$IDLE_START" -ne 0 ]; then
      echo "[$(date)]: Active pod detected ($ACTIVE_PODS). Timer reset."
      IDLE_START=0
    fi
  else
    # Start tracking idle time
    if [ "$IDLE_START" -eq 0 ]; then
      IDLE_START=$NOW
      echo "[$(date)]: No active workloads on ${PROVIDER}. Timer started."
    else
      ELAPSED_SEC=$((NOW - IDLE_START))
      ELAPSED_MIN=$((ELAPSED_SEC / 60))

      if [ "$ELAPSED_MIN" -ge "$TIMEOUT_MINUTES" ]; then
        echo "[$(date)]: Idle threshold reached (${ELAPSED_MIN}m / ${TIMEOUT_MINUTES}m). Action: ${IDLE_ACTION}..."

        # Execute the cleanup script with the configured/after-idle action
        bash "$DECOUPLE_SCRIPT" ${CLEANUP_ARGS[@]+"${CLEANUP_ARGS[@]}"}

        # Self-terminate once teardown begins
        echo "Exiting inactivity monitor."
        exit 0
      fi
    fi
  fi

  sleep "$CHECK_INTERVAL_SEC"
done
