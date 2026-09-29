#!/usr/bin/env bash

# --- Monitor Verda activity ---
# Checks for Running or Pending pods in Provider, cluster-b.
# When TIMEOUT_MINUTES is passed, executes decoupling script "liqo-cleanup.sh" from same directory.
# Requires an active scheduler for effective use.
#
# Run the script in the Consumer cluster, with no arguments.

# Configurable timeout in minutes (default=10)
TIMEOUT_MINUTES="${VERDA_IDLE_TIMEOUT_MIN:-10}"
STATE_FILE="/tmp/verda_idle_timestamp" # Where timestamp will be stored temporarily
DECOUPLE_SCRIPT="./liqo-cleanup.sh" # Path to decoupling script

echo "$(date): Checking Verda (cluster-b) inactivity..."

# 1. Look for user ML pods running or pending on 'cluster-b'
ACTIVE_PODS=$(kubectl get pods -n kubeflow -o wide --no-headers 2>/dev/null | \
  grep "cluster-b" | \
  awk '$3 == "Running" || $3 == "Pending" {print $1}')

# 2. If active pods exist, reset the inactivity timer
if [ -n "$ACTIVE_PODS" ]; then
  echo "Active workloads running on cluster-b: $ACTIVE_PODS"
  if [ -f "$STATE_FILE" ]; then
    rm -f "$STATE_FILE"
    echo "Inactivity timer reset."
  fi
  exit 0
fi

# 3. If no active pods exist on cluster-b, manage the timer
NOW=$(date +%s)

if [ ! -f "$STATE_FILE" ]; then
  echo "$NOW" > "$STATE_FILE"
  echo "No active pods found on cluster-b. Inactivity timer started."
else
  START_TIME=$(cat "$STATE_FILE")
  ELAPSED_SEC=$((NOW - START_TIME))
  ELAPSED_MIN=$((ELAPSED_SEC / 60))

  echo "Verda (cluster-b) has been idle for ${ELAPSED_MIN} / ${TIMEOUT_MINUTES} minute(s)."

  if [ "$ELAPSED_MIN" -ge "$TIMEOUT_MINUTES" ]; then
    echo "Inactivity threshold (${TIMEOUT_MINUTES} minutes) reached. Executing decoupling script."
    
    if [ -x "$DECOUPLE_SCRIPT" ]; then
      "$DECOUPLE_SCRIPT"
      rm -f "$STATE_FILE"
    else
      echo "ERROR: Decoupling script at $DECOUPLE_SCRIPT not found or not executable."
      exit 1
    fi
  fi
fi
