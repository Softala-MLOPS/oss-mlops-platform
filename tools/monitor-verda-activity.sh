#!/usr/bin/env bash

# --- Monitor Verda activity ---
# Checks for Running or Pending pods in provider cluster "cluster-b".
# When TIMEOUT_MINUTES is passed, executes decoupling script "liqo-cleanup.sh" from DECOUPLE_SCRIPT.
# If provided command is used to run the script, logs will be saved in /var/log/verda-monitor.log
#
# This script should be ran last in the instance creation script.
#
# --- How to run (consumer) ---
# nohup ./monitor-verda-activity.sh "$USER_TIMEOUT_MIN" > /var/log/verda-monitor.log 2>&1 &
# "$USER_TIMEOUT_MIN" is the amount of max inactivity before shutdown. If no value is provided, default is used.
#
# Example (15 minute timeout):
# nohup ./monitor-verda-activity.sh 15 > /var/log/verda-monitor.log 2>&1 &
#
# --- Manual teardown ---
# Was provider cluster torn down before timer expired? Run:
# pkill -f monitor-verda-activity.sh

TIMEOUT_MINUTES="${1:-10}" # Configurable timeout in minutes (default=10)
CHECK_INTERVAL_SEC=15 # How often the check is done in seconds
DECOUPLE_SCRIPT="./liqo-cleanup.sh" # Path to decoupling script

IDLE_START=0

echo "[$(date)]: Starting Verda inactivity monitor (Timeout: ${TIMEOUT_MINUTES}m, Poll: ${CHECK_INTERVAL_SEC}s)"

while true; do
  # Query active ML pods on 'cluster-b'
  ACTIVE_PODS=$(kubectl get pods -n kubeflow -o wide --no-headers 2>/dev/null | \
    grep "cluster-b" | \
    awk '$3 == "Running" || $3 == "Pending" {print $1}')

  NOW=$(date +%s)

  if [ -n "$ACTIVE_PODS" ]; then
    # Reset timer if active workloads exist
    if [ "$IDLE_START" -ne 0 ]; then
      echo "[$(date)]: Active pod detected ($ACTIVE_PODS). Resetting timer."
      IDLE_START=0
    fi
  else
    # Start tracking idle time
    if [ "$IDLE_START" -eq 0 ]; then
      IDLE_START=$NOW
      echo "[$(date)]: No active workloads on cluster-b. Timer started."
    else
      ELAPSED_SEC=$((NOW - IDLE_START))
      ELAPSED_MIN=$((ELAPSED_SEC / 60))

      if [ "$ELAPSED_MIN" -ge "$TIMEOUT_MINUTES" ]; then
        echo "[$(date)]: Idle threshold reached (${ELAPSED_MIN}m / ${TIMEOUT_MINUTES}m). Decoupling..."
        
        # Execute cleanup script
        if [ -x "$DECOUPLE_SCRIPT" ]; then
          "$DECOUPLE_SCRIPT"
        else
          echo "[$(date)]: ERROR: Decoupling script not found at $DECOUPLE_SCRIPT"
        fi
        
        # Self-terminate once teardown begins
        echo "Exiting inactivity monitor."
        exit 0
      fi
    fi
  fi

  sleep "$CHECK_INTERVAL_SEC"
done
