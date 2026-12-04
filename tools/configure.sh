#!/usr/bin/env bash
set -euo pipefail

# ===== configure.sh =====
# One-time configuration for the multi-cloud tools: asks a handful of
# organizer-facing questions and writes everything (the answers plus all
# developer-facing defaults) into tools/multicloud.conf. Every tool in
# tools/ sources that file; environment variables and per-run CLI flags
# still override it afterwards.
#
# Run this once per consumer (cPouta) instance. Re-running is safe: the file
# is rewritten wholesale at the end, the core questions always ask against
# the built-in defaults (Enter = documented default, e.g. MAX_PROVIDERS=1),
# and developer settings keep their stored values.
#
# Usage:
#   ./configure.sh [options]
#
# Options:
#   --file PATH        config file to write (default: tools/multicloud.conf,
#                      which is also where the other tools look; the
#                      MLOPS_MULTICLOUD_CONFIG env var overrides the path)
#   --advanced         also walk the developer-facing settings; everything is
#                      still editable in the config file afterwards
#   --non-interactive  skip all questions, write defaults/previous values
#
# Secrets are never written to the config: Verda API credentials live via
# 'verda auth login' or VERDA_CLIENT_ID / VERDA_CLIENT_SECRET.
#
# If no usable SSH public key is found in ~/.ssh, the wizard offers to generate
# an ed25519 keypair there (no passphrase, so unattended provider activation
# works). Existing keys are reused and never overwritten.
#
# The local consumer installation question comes first. With
# CONSUMER_INSTALL=true, tools/consumer-setup.sh runs immediately - before the
# remaining questions - so later parts of the wizard can rely on jq and the
# Verda CLI being present. Whether or not it ran, the wizard then requires the
# Verda CLI, optionally runs 'verda auth login' to store API credentials, and
# verifies them with 'verda status' before asking the remaining questions. The
# wizard then continues and writes the config. The script otherwise only
# writes files itself.
# ===========================

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
DEFAULT_CONFIG="${SCRIPT_DIR}/multicloud.conf"
CONFIG_FILE="${MLOPS_MULTICLOUD_CONFIG:-$DEFAULT_CONFIG}"
LIQO_VERSION_FILE="${SCRIPT_DIR}/liqo-version.conf"
# Explicit env override for one run; captured before an older config (which may
# still contain LIQO_VERSION) is sourced below.
_liqo_version_override="${LIQO_VERSION:-}"
ADVANCED=false
NONINTERACTIVE=false

# helpers =====

usage() {
    sed -n '/^# ===== configure.sh =====$/,/^# =\{10,\}$/p' "${BASH_SOURCE[0]}" \
        | sed 's/^# \{0,1\}//'
}

log()  { echo "[$(date '+%H:%M:%S')] $*"; }
die()  { printf '%sERROR: %s%s\n' "$C_ERR" "$*" "$C_RESET" >&2; exit 1; }
note() { printf '%s> %s%s\n' "$C_MARK" "$*" "$C_RESET"; }
warn() { printf '%s! %s%s\n' "$C_WARN" "$*" "$C_RESET"; }

# Palette: bold + magenta/cyan/red only - questions and answer spots are
# visually separate (magenta question, cyan answer hint), (recommended) tags
# and banners are bold cyan, and warnings/errors are bold red so they can
# never be confused with a question. Emitted only for interactive terminals;
# piped/redirected output and NO_COLOR (https://no-color.org) keep the output
# plain text.
if [[ -t 1 && -z "${NO_COLOR:-}" ]]; then
    C_RESET=$'\033[0m'
    C_HEAD=$'\033[1;36m'   # bold cyan    - banners, (recommended) tags, findings
    C_VAL=$'\033[1m'       # bold         - values/default settings in prompts/summary
    C_Q=$'\033[1;35m'      # bold magenta - question prompts
    C_MARK=$'\033[0;36m'   # cyan         - notes, answer spots, [Y/n] / [default = x] hints
    C_WARN=$'\033[1;31m'   # bold red     - warnings worth a second look
    C_ERR=$'\033[1;31m'    # bold red     - errors
else
    C_RESET="" C_HEAD="" C_VAL="" C_Q="" C_MARK="" C_WARN="" C_ERR=""
fi

# Values must be source-safe bash, so quotes, backslashes, command
# substitution and backticks are stripped from every answer.
sanitize() {
    local v=${1:-}
    v=${v//\"/} v=${v//\\/} v=${v//\`/} v=${v//\$/} v=${v//\'/}
    printf '%s' "$v" | sed -e 's/\r$//' -e 's/^[[:space:]]*//' -e 's/[[:space:]]*$//'
}

# Expand a leading ~ to $HOME; wizard-written paths are always absolute.
expand_path() {
    local v
    v="$(sanitize "$1")"
    case "$v" in "~"|"~/"*) v="${HOME}${v#\~}" ;; esac
    printf '%s' "$v"
}

# SSH key handling =====
# Provider provisioning registers a public key on Verda and then reaches the
# fresh VM as root with plain ssh/scp (no -i), so the matching private key must
# be in a standard ~/.ssh identity path. Mirror the candidate order used by
# tools/multicloud-setup.sh exactly.
ssh_public_key_path() {
    local candidate
    if [[ -n "${SSH_PUBLIC_KEY_FILE:-}" ]]; then
        [[ -r "$SSH_PUBLIC_KEY_FILE" && -s "$SSH_PUBLIC_KEY_FILE" ]] \
            && printf '%s' "$SSH_PUBLIC_KEY_FILE"
        return 0
    fi
    for candidate in "${HOME}/.ssh/id_ed25519.pub" \
                     "${HOME}/.ssh/id_ecdsa.pub" \
                     "${HOME}/.ssh/id_rsa.pub"; do
        [[ -s "$candidate" ]] && { printf '%s' "$candidate"; return 0; }
    done
    return 0
}

# Set SSH_KEY_SUMMARY for the final summary. Interactive runs are offered a
# keypair when none exists; --non-interactive only warns because generating a
# private key is a side effect, not a configuration value.
ensure_ssh_key() {
    local existing
    existing="$(ssh_public_key_path)"
    if [[ -n "$existing" ]]; then
        note "SSH public key: ${C_VAL}${existing}${C_RESET} (registered on Verda automatically at activation)"
        SSH_KEY_SUMMARY="$existing"
        return 0
    fi
    if [[ -n "${SSH_PUBLIC_KEY_FILE:-}" ]]; then
        warn "WARNING: SSH_PUBLIC_KEY_FILE '${SSH_PUBLIC_KEY_FILE}' is missing, empty or not readable;"
        warn "provider provisioning will fail until it exists."
        SSH_KEY_SUMMARY="MISSING (${SSH_PUBLIC_KEY_FILE})"
        return 0
    fi
    if $NONINTERACTIVE; then
        warn "WARNING: no SSH public key found in \${HOME}/.ssh;"
        warn "provider activation will fail until you create one with:"
        warn "  ssh-keygen -t ed25519"
        SSH_KEY_SUMMARY="MISSING - create one with ssh-keygen"
        return 0
    fi

    ask_yn GEN_SSH_KEY \
        "No SSH keypair found in ~/.ssh. Generate an ed25519 keypair now (no passphrase, needed for unattended setup)?" \
        true
    if [[ "$GEN_SSH_KEY" != true ]]; then
        warn "no SSH keypair: 'mcctl demand' will fail until you create one with:"
        warn "  ssh-keygen -t ed25519"
        SSH_KEY_SUMMARY="MISSING - create one with ssh-keygen"
        return 0
    fi

    command -v ssh-keygen >/dev/null 2>&1 \
        || die "ssh-keygen not found; install the OpenSSH client and re-run"
    mkdir -p "${HOME}/.ssh" && chmod 700 "${HOME}/.ssh" \
        || die "cannot create/secure ${HOME}/.ssh"
    [[ ! -e "${HOME}/.ssh/id_ed25519" ]] \
        || die "${HOME}/.ssh/id_ed25519 exists but its .pub is missing; fix that keypair first"
    log "generating an ed25519 SSH keypair in ${HOME}/.ssh (no passphrase)"
    if ! ssh-keygen -q -t ed25519 -N '' \
            -C "mlops-multicloud@$(hostname)" -f "${HOME}/.ssh/id_ed25519"; then
        die "ssh-keygen failed; create a key manually with: ssh-keygen -t ed25519"
    fi
    note "generated SSH keypair: ${C_VAL}${HOME}/.ssh/id_ed25519${C_RESET} (+ .pub)"
    SSH_KEY_SUMMARY="${HOME}/.ssh/id_ed25519.pub (generated)"
}

# Prompt helpers. Every question prints current/default value; --advanced
# walks more settings; --non-interactive takes the defaults as-is.

ask_text() { # VAR prompt default   (empty default => a value is required)
    local __var=$1 __prompt=$2 __default=${3-} a
    if $NONINTERACTIVE; then
        printf -v "$__var" '%s' "$__default"
        return 0
    fi
    while true; do
        if [[ -z "${__default}" ]]; then
            read -r -p "  ${C_Q}${__prompt}${C_RESET}: " a || die "no input (rc: $?)"
        else
            read -r -p "  ${C_Q}${__prompt}${C_RESET} ${C_MARK}[default = ${__default}]${C_RESET}: " a || die "no input (rc: $?)"
        fi
        a="$(sanitize "$a")"
        if [[ -n "$a" ]]; then
            printf -v "$__var" '%s' "$a"
            return 0
        fi
        if [[ -z "${__default}" ]]; then
            echo "${C_WARN}  a value is required${C_RESET}" >&2
            continue
        fi
        printf -v "$__var" '%s' "$__default"
        return 0
    done
}

ask_num() { # VAR prompt default min
    local __var=$1
    while true; do
        ask_text "$@"
        local __v=${!__var}
        if [[ "$__v" =~ ^[0-9]+$ ]] && (( __v >= $4 )); then
            return 0
        fi
        echo "${C_WARN}  please enter a whole number >= ${4}${C_RESET}" >&2
    done
}

ask_yn() { # VAR prompt default(true|false)
    local __var=$1 __prompt=$2 __default=$3 hint a
    if $NONINTERACTIVE; then
        printf -v "$__var" '%s' "$__default"
        return 0
    fi
    if [[ "$__default" == true ]]; then hint="Y/n"; else hint="y/N"; fi
    while true; do
        read -r -p "  ${C_Q}${__prompt}${C_RESET} ${C_MARK}[${hint}]${C_RESET}: " a || die "no input (rc: $?)"
        case "${a,,}" in
            ""|"") printf -v "$__var" '%s' "$__default"; return 0 ;;
            y|yes) printf -v "$__var" true; return 0 ;;
            n|no)  printf -v "$__var" false; return 0 ;;
        esac
        echo "${C_WARN}  please answer y or n${C_RESET}" >&2
    done
}

# ask_choice VAR prompt default value desc [value desc ...]
# With a non-empty default, Enter accepts it; otherwise a choice is required.
ask_choice() {
    local __var=$1 __prompt=$2 __default=$3
    shift 3
    if $NONINTERACTIVE; then
        # no default given => take the first (recommended) option
        printf -v "$__var" '%s' "${__default:-$1}"
        return 0
    fi
    local -a __vals=() __descs=()
    while (( $# )); do
        __vals+=("$1") __descs+=("$2")
        shift 2
    done
    local pick i
    while true; do
        echo "  ${C_Q}${__prompt}${C_RESET}"
        for i in "${!__vals[@]}"; do
            printf '   %s%d%s) %-12s %s\n' "$C_VAL" "$((i + 1))" "$C_RESET" \
                "${__vals[$i]}" "${__descs[$i]}"
        done
        if [[ -n "$__default" ]]; then
            read -r -p "  ${C_MARK}choice${C_RESET} ${C_MARK}[default = ${__default}]${C_RESET}: " pick \
                || die "no input (rc: $?)"
            [[ -z "$pick" ]] && pick="$__default"
        else
            read -r -p "  ${C_MARK}choice${C_RESET}: " pick \
                || die "no input (rc: $?)"
        fi
        for i in "${!__vals[@]}"; do
            if [[ "$pick" == "$((i + 1))" || "$pick" == "${__vals[$i]}" ]]; then
                printf -v "$__var" '%s' "${__vals[$i]}"
                return 0
            fi
        done
        echo "${C_WARN}  please choose one of: ${__vals[*]}${C_RESET}" >&2
    done
}

# arguments =====

while [[ $# -gt 0 ]]; do
    case "$1" in
        -h|--help)            usage; exit 0 ;;
        --file)               CONFIG_FILE="$2"; shift 2 ;;
        --advanced)           ADVANCED=true; shift ;;
        --non-interactive)    NONINTERACTIVE=true; shift ;;
        -*)                   die "unknown option: $1 (see --help)" ;;
        *)                    die "unexpected argument: $1 (see --help)" ;;
    esac
done
mkdir -p "$(dirname "$CONFIG_FILE")" || die "cannot create $(dirname "$CONFIG_FILE")"

# Pre-fill from an existing config so re-runs keep the previous answers.
if [[ -f "$CONFIG_FILE" ]]; then
    # shellcheck source=/dev/null
    . "$CONFIG_FILE"
    note "found existing config ${CONFIG_FILE} - regenerating it"
    echo
    # Core questions are asked against the built-in defaults EVERY time:
    # a previous run's answers must not come back as prompt defaults, so
    # Enter always means the documented default (e.g. MAX_PROVIDERS=1).
    CREATE_KIND="" CREATE_PRICING="" MONITOR_ENABLED="" MONITOR_IDLE_MINUTES=""
    IDLE_ACTION="" MAX_PROVIDERS="" CONSUMER_INSTALL="" AUTO_CREATE=""
fi

# Liqo version: one source of truth shared by the consumer and provider.
# Applying it after the config means a LIQO_VERSION in an older generated
# config is ignored; only an explicit environment value overrides it.
[[ -f "$LIQO_VERSION_FILE" ]] \
    || die "missing Liqo version file: $LIQO_VERSION_FILE"
# shellcheck source=/dev/null
. "$LIQO_VERSION_FILE"
if [[ -n "$_liqo_version_override" ]]; then
    LIQO_VERSION="$_liqo_version_override"
fi
unset _liqo_version_override
[[ -n "${LIQO_VERSION:-}" ]] \
    || die "LIQO_VERSION is empty in $LIQO_VERSION_FILE"

# defaults for everything the core questions do not cover =====

PROVIDER_CLUSTER_ID="${PROVIDER_CLUSTER_ID:-cluster-b}"
PROVIDER_HOSTNAME="${PROVIDER_HOSTNAME:-cluster-b}"
CONSUMER_CLUSTER_ID="${CONSUMER_CLUSTER_ID:-kind-mlops-platform}"
CONSUMER_INSTALL_SCRIPT="${CONSUMER_INSTALL_SCRIPT:-${SCRIPT_DIR}/consumer-setup.sh}"
PROVIDER_KUBECONFIG="${PROVIDER_KUBECONFIG:-${HOME}/cluster-b.yaml}"
GPU_COUNT="${GPU_COUNT:-1}"
SSH_PUBLIC_KEY_FILE="${SSH_PUBLIC_KEY_FILE:-}"
SSH_KEY_SUMMARY=""
INSTANCE_TYPE="${INSTANCE_TYPE:-}"
LOCATION_CODE="${LOCATION_CODE:-}"
IMAGE_SLUG="${IMAGE_SLUG:-}"
OS_VOLUME_SIZE="${OS_VOLUME_SIZE:-50}"
CPU_COUNT="${CPU_COUNT:-4}"
MEM_GB="${MEM_GB:-16}"
POD_CIDR="${POD_CIDR:-}"
SERVICE_CIDR="${SERVICE_CIDR:-}"
BOOTSTRAP_TIMEOUT="${BOOTSTRAP_TIMEOUT:-1200}"
PEER_TIMEOUT="${PEER_TIMEOUT:-300}"
VM_READY_WAIT="${VM_READY_WAIT:-1200}"
PROVIDER_SSH_WAIT="${PROVIDER_SSH_WAIT:-900}"
OFFLOAD_NAMESPACES="${OFFLOAD_NAMESPACES:-kubeflow mlflow}"
OFFLOAD_LOCAL_POD_NAMESPACES="${OFFLOAD_LOCAL_POD_NAMESPACES:-mlflow}"
OFFLOAD_ISTIO="${OFFLOAD_ISTIO:-auto}"
KFP_UI_URL="${KFP_UI_URL:-http://localhost:8080}"
VENV_DIR="${VENV_DIR:-}"
PIPELINE_TIMEOUT_MINUTES="${PIPELINE_TIMEOUT_MINUTES:-20}"
MLFLOW_TRACKING_URI="${MLFLOW_TRACKING_URI:-http://mlflow.mlflow.svc.cluster.local:5000}"
MLFLOW_S3_ENDPOINT_URL="${MLFLOW_S3_ENDPOINT_URL:-http://mlflow-minio-service.mlflow.svc.cluster.local:9000}"
MLFLOW_EXPERIMENT_NAME="${MLFLOW_EXPERIMENT_NAME:-quick-demo}"
DATASET_URL="${DATASET_URL:-http://archive.ics.uci.edu/ml/machine-learning-databases/wine-quality/winequality-red.csv}"
DATASET_TARGET="${DATASET_TARGET:-quality}"
MONITOR_CHECK_INTERVAL_SEC="${MONITOR_CHECK_INTERVAL_SEC:-15}"

# --- provider manager (tools/multicloud-manager.sh, tools/mcctl.sh) ---
AUTO_CREATE="${AUTO_CREATE:-true}"
DEMAND_GRACE_SEC="${DEMAND_GRACE_SEC:-60}"
STABILIZE_SEC="${STABILIZE_SEC:-120}"
TEARDOWN_COOLDOWN_SEC="${TEARDOWN_COOLDOWN_SEC:-30}"
END_ACTION="${END_ACTION:-ask}"
TICK_INTERVAL_SEC="${TICK_INTERVAL_SEC:-15}"
STATE_DIR="${STATE_DIR:-${XDG_STATE_HOME:-$HOME/.local/state}/mlops-multicloud}"

# Run the local consumer installation. Called immediately after the first
# question (and before the rest of the wizard): later questions/features may
# use the Verda CLI or jq that this installs.
run_consumer_install() {
    [[ -f "$CONSUMER_INSTALL_SCRIPT" ]] \
        || die "local consumer install script not found: $CONSUMER_INSTALL_SCRIPT"
    log "installing the local consumer tools before continuing..."
    if ! MLOPS_MULTICLOUD_CONFIG="$CONFIG_FILE" bash "$CONSUMER_INSTALL_SCRIPT"; then
        die "local consumer installation failed (see the output above); fix the error and re-run:
  MLOPS_MULTICLOUD_CONFIG='$CONFIG_FILE' bash '$CONSUMER_INSTALL_SCRIPT'"
    fi
    # The installer runs in its own process, so its PATH export does not reach
    # this wizard. The Verda CLI lands in ~/.local/bin; add that directory here
    # so later questions/features can use 'verda' immediately.
    case ":${PATH}:" in
        *":${HOME}/.local/bin:"*) ;;
        *) [[ -d "${HOME}/.local/bin" ]] && export PATH="${HOME}/.local/bin:${PATH}" ;;
    esac
    note "local consumer installation complete; continuing with configuration"
}

# ===== Verda CLI / API credentials =====

VERDA_BIN=""

# Print the Verda CLI path, accepting both PATH and the ~/.local/bin install
# location used by tools/consumer-setup.sh. type -aP skips a shell function
# named "verda" and only searches PATH.
verda_bin() {
    local bin
    if bin="$(type -aP verda 2>/dev/null | head -n1)" && [[ -n "$bin" ]]; then
        printf '%s' "$bin"
        return 0
    fi
    if [[ -x "${HOME}/.local/bin/verda" ]]; then
        printf '%s' "${HOME}/.local/bin/verda"
        return 0
    fi
    return 1
}

# The Verda CLI is required even when the user does not want to configure API
# credentials: the local installation is incomplete without it. Stop before
# asking/writing anything so the user can install it first.
require_verda_cli() {
    VERDA_BIN="$(verda_bin)" || die "the Verda CLI is not installed; install it before configuring:
  run:  ${CONSUMER_INSTALL_SCRIPT}
  then re-run: ${BASH_SOURCE[0]}"
    case ":${PATH}:" in
        *":${HOME}/.local/bin:"*) ;;
        *) if [[ "$VERDA_BIN" == "${HOME}/.local/bin/verda" ]]; then
               export PATH="${HOME}/.local/bin:${PATH}"
           fi ;;
    esac
    note "Verda CLI found: ${VERDA_BIN}"
}

# Return 0 when 'verda status' shows the real account dashboard. Its output is
# printed either way so the user can see why it failed. Some CLI builds exit 0
# while printing an auth error, so the text is checked as well.
verda_status_ok() {
    local out rc
    if out="$("$VERDA_BIN" status 2>&1)"; then
        rc=0
    else
        rc=$?
    fi
    printf '%s\n' "$out"
    (( rc == 0 )) || return 1
    case "${out,,}" in
        *"no credentials configured"*|*"auth_error"*|*"unauthorized"*|*"authentication failed"*|*"not logged in"*)
            return 1 ;;
    esac
    return 0
}

# Run the interactive 'verda auth login' wizard (profile name, API base URL,
# client ID, client secret), then verify the result with 'verda status'. When
# the existing credentials already work, keep them and skip the wizard.
setup_verda_credentials() {
    if verda_status_ok; then
        note "an existing working Verda API key is already in use; skipping 'verda auth login'"
        return 0
    fi
    note "starting 'verda auth login'; create an API key in the Verda console first:"
    note "  https://console.verda.com > Credentials > Cloud API credentials"
    note "the wizard asks for a profile name, the API base URL, the client ID and the client secret"
    if ! "$VERDA_BIN" auth login; then
        warn "'verda auth login' did not complete successfully"
    fi
    if verda_status_ok; then
        note "Verda API credentials are working ('verda status' succeeded)"
        return 0
    fi
    warn "Verda API credentials are still not working ('verda status' failed; see output above)"
    return 1
}

# core questions =====

echo
echo "${C_HEAD}=== multi-cloud setup configuration ===${C_RESET}"
note "writes all shared defaults to ${C_VAL}${CONFIG_FILE}${C_RESET}"
note "run this once per consumer instance; Enter accepts any [default]"
echo

# Numbered core questions so they stay easy to tell apart from notes/warnings.
ask_yn CONSUMER_INSTALL "(1/7) Run the consumer installation now, before continuing with this wizard?" \
    "${CONSUMER_INSTALL:-false}"
if [[ "$CONSUMER_INSTALL" == true ]]; then
    note "the local installation runs now, before the remaining questions:"
    note "  ${C_VAL}${CONSUMER_INSTALL_SCRIPT}${C_RESET}"
    note "it installs/updates jq, the Verda CLI and liqoctl, then Liqo on the consumer cluster"
    run_consumer_install
fi

# The Verda CLI is needed regardless of the installation answer.
require_verda_cli

if $NONINTERACTIVE; then
    VERDA_SETUP_CREDENTIALS=false
else
    ask_yn VERDA_SETUP_CREDENTIALS \
        "(2/7) Set up Verda API credentials now? (recommended; needed for provider provisioning)" \
        true
fi
if [[ "$VERDA_SETUP_CREDENTIALS" == true ]]; then
    while true; do
        setup_verda_credentials && break
        ask_yn VERDA_RETRY "Try 'verda auth login' again?" true
        if [[ "$VERDA_RETRY" != true ]]; then
            warn "continuing without verified Verda API credentials;"
            warn "provider provisioning will need them later (re-run 'verda auth login')."
            break
        fi
    done
fi

ask_choice CREATE_KIND "(3/7) What kind of provider instances should be created?" "" \
    gpu "GPU accelerator provider (real workloads; also installs the NVIDIA toolkit)" \
    cpu "CPU provider (cheap all-purpose / testing)"

ask_choice CREATE_PRICING "(4/7) How should provider VMs be billed?" "" \
    on-demand "reliable; billed for as long as it exists ${C_HEAD}(recommended)${C_RESET}" \
    spot "cheapest; may be evicted by Verda at any time"

ask_yn AUTO_CREATE "(5/7) Activate the provider instances automatically on demand when needed? (false = manual 'mcctl demand' only)" \
    true
if [[ "$AUTO_CREATE" == true ]]; then
    note "demands that the created provider cannot serve are suppressed automatically"
    note "('tools/mcctl.sh demand clear' resets them); a teardown cooldown applies after teardown"
else
    note "manual-only: provider VM's must be created manually with 'tools/mcctl.sh demand'"
fi

ask_yn MONITOR_ENABLED "(6/7) Run the idle teardown (VMs come down automatically after a certain duration of idleness)?" \
    "${MONITOR_ENABLED:-true}"
if [[ "$MONITOR_ENABLED" == true ]]; then
    ask_num MONITOR_IDLE_MINUTES "Idle minutes before acting" \
        "${MONITOR_IDLE_MINUTES:-10}" 1
    ask_choice IDLE_ACTION "What to do when a provider has been idle long enough?" "" \
        delete-vm "DELETE the provider VM and its volumes - billing stops ${C_HEAD}(recommended)${C_RESET}" \
        power-off "power the VM off - quicker reuse, but the VM KEEPS billing" \
        unpeer-only "only unpeer; the VM is left as it is and must be manually deleted"
else
    MONITOR_IDLE_MINUTES="${MONITOR_IDLE_MINUTES:-10}"
    IDLE_ACTION="${IDLE_ACTION:-delete-vm}"
fi

ask_num MAX_PROVIDERS "(7/7) How many provider VMs may exist at the same time" \
    "${MAX_PROVIDERS:-1}" 1
if (( MAX_PROVIDERS > 1 )); then
    warn "MAX_PROVIDERS=${MAX_PROVIDERS}: running several providers at once is not supported yet;"
    warn "the current scripts peer exactly one provider VM (the limit is enforced later)."
fi

# advanced questions (only with --advanced) =====

if $ADVANCED && ! $NONINTERACTIVE; then
    echo
    echo "${C_HEAD}--- advanced settings (every value is also editable in the config file) ---${C_RESET}"
    ask_text PROVIDER_CLUSTER_ID "Provider Liqo cluster-id" "$PROVIDER_CLUSTER_ID"
    ask_text PROVIDER_HOSTNAME "Provider VM hostname on Verda" "$PROVIDER_HOSTNAME"
    ask_text CONSUMER_CLUSTER_ID "Consumer Liqo cluster-id" "$CONSUMER_CLUSTER_ID"
    ask_text PROVIDER_KUBECONFIG "Provider kubeconfig path" "$PROVIDER_KUBECONFIG"
    ask_num GPU_COUNT "GPUs advertised per GPU provider (1, 2, 4, 8)" "$GPU_COUNT" 1
    ask_text SSH_PUBLIC_KEY_FILE "SSH public key to register (empty = first key in ~/.ssh)" \
        "$SSH_PUBLIC_KEY_FILE"
    ask_text INSTANCE_TYPE "Verda instance type (empty = cheapest >= vCPU/RAM below)" \
        "$INSTANCE_TYPE"
    ask_text LOCATION_CODE "Verda location code (empty = first one in stock)" "$LOCATION_CODE"
    ask_text IMAGE_SLUG "Verda OS image slug (empty = Ubuntu 24.04 + newest CUDA)" "$IMAGE_SLUG"
    ask_num OS_VOLUME_SIZE "OS volume size (GiB)" "$OS_VOLUME_SIZE" 1
    ask_num CPU_COUNT "Minimum vCPUs (when instance type is left empty)" "$CPU_COUNT" 1
    ask_num MEM_GB "Minimum RAM GiB (when instance type is left empty)" "$MEM_GB" 1
    ask_text POD_CIDR "Consumer pod CIDR (empty = auto-detect)" "$POD_CIDR"
    ask_text SERVICE_CIDR "Consumer service CIDR (empty = auto-detect)" "$SERVICE_CIDR"
    ask_num BOOTSTRAP_TIMEOUT "Provider bootstrap timeout (seconds)" "$BOOTSTRAP_TIMEOUT" 1
    ask_num PEER_TIMEOUT "Liqo peering + virtual-node wait timeout (seconds)" "$PEER_TIMEOUT" 1
    ask_num VM_READY_WAIT "VM-creation wait timeout (seconds)" "$VM_READY_WAIT" 1
    ask_num PROVIDER_SSH_WAIT "SSH answer wait timeout (seconds)" "$PROVIDER_SSH_WAIT" 1
    ask_text OFFLOAD_NAMESPACES "Namespaces to offload (space-separated)" "$OFFLOAD_NAMESPACES"
    ask_text OFFLOAD_LOCAL_POD_NAMESPACES \
        "Namespaces offloaded with pods Local (services mirrored)" \
        "$OFFLOAD_LOCAL_POD_NAMESPACES"
    ask_choice OFFLOAD_ISTIO "Offload istio-system (KServe inference)?" \
        "${OFFLOAD_ISTIO:-auto}" \
        auto "detect KServe on the consumer and offload then" \
        always "always offload istio-system" \
        never "never offload istio-system"
    ask_text KFP_UI_URL "KFP UI URL (with port-forward)" "$KFP_UI_URL"
    ask_text VENV_DIR "Quick-demo venv path (empty = <repo>/.venv-quick-demo)" "$VENV_DIR"
    ask_num PIPELINE_TIMEOUT_MINUTES "Quick-demo run timeout (minutes)" \
        "$PIPELINE_TIMEOUT_MINUTES" 1
    ask_text MLFLOW_TRACKING_URI "MLflow tracking URI" "$MLFLOW_TRACKING_URI"
    ask_text MLFLOW_S3_ENDPOINT_URL "MLflow MinIO endpoint URL" "$MLFLOW_S3_ENDPOINT_URL"
    ask_text MLFLOW_EXPERIMENT_NAME "MLflow experiment name" "$MLFLOW_EXPERIMENT_NAME"
    ask_text DATASET_URL "Demo dataset URL" "$DATASET_URL"
    ask_text DATASET_TARGET "Demo dataset target column" "$DATASET_TARGET"
    ask_num MONITOR_CHECK_INTERVAL_SEC "Idle monitor check interval (seconds)" \
        "$MONITOR_CHECK_INTERVAL_SEC" 1
    echo
    echo "${C_HEAD}--- provider manager timing (tools/multicloud-manager.sh) ---${C_RESET}"
    ask_num DEMAND_GRACE_SEC "Sustained job demand before the provider activates (seconds)" \
        "$DEMAND_GRACE_SEC" 1
    ask_num STABILIZE_SEC "Wait after an activation before unserved demand is suppressed (seconds)" \
        "$STABILIZE_SEC" 1
    ask_num TEARDOWN_COOLDOWN_SEC "Pause auto-activation after a teardown (seconds)" \
        "$TEARDOWN_COOLDOWN_SEC" 1
    ask_num TICK_INTERVAL_SEC "Manager poll interval (seconds)" \
        "$TICK_INTERVAL_SEC" 1
    ask_choice END_ACTION "Final action when the manager is stopped (mcctl stop)" \
        "${END_ACTION:-ask}" \
        delete-vm "unpeer + DELETE the VM and volumes - billing stops ${C_HEAD}(recommended)${C_RESET}" \
        power-off "unpeer + power the VM off (it keeps billing)" \
        unpeer-only "only unpeer; the VM stays running and billing" \
        ask "ask interactively at stop time" \
        nothing "leave the VM exactly as it is"
fi

# fall back to plain assignment when the advanced prompt path was skipped
PROVIDER_KUBECONFIG="$(expand_path "$PROVIDER_KUBECONFIG")"

# validation =====

case "$CREATE_KIND"   in gpu|cpu) ;; *) die "CREATE_KIND must be gpu or cpu" ;; esac
case "$CREATE_PRICING" in on-demand|spot) ;; *) die "CREATE_PRICING must be on-demand or spot" ;; esac
case "$IDLE_ACTION"   in delete-vm|power-off|unpeer-only) ;; *) die "IDLE_ACTION must be delete-vm, power-off or unpeer-only" ;; esac
case "$OFFLOAD_ISTIO" in auto|always|never) ;; *) die "OFFLOAD_ISTIO must be auto, always or never" ;; esac
case "$MONITOR_ENABLED" in true|false) ;; *) die "MONITOR_ENABLED must be true or false" ;; esac
case "$CONSUMER_INSTALL" in true|false) ;; *) die "CONSUMER_INSTALL must be true or false" ;; esac
case "$AUTO_CREATE" in true|false) ;; *) die "AUTO_CREATE must be true or false" ;; esac
case "$END_ACTION" in delete-vm|power-off|unpeer-only|ask|nothing) ;; *) die "END_ACTION must be delete-vm, power-off, unpeer-only, ask or nothing" ;; esac

for __numvar in MAX_PROVIDERS OS_VOLUME_SIZE CPU_COUNT MEM_GB GPU_COUNT \
                BOOTSTRAP_TIMEOUT PEER_TIMEOUT VM_READY_WAIT PROVIDER_SSH_WAIT \
                MONITOR_IDLE_MINUTES PIPELINE_TIMEOUT_MINUTES MONITOR_CHECK_INTERVAL_SEC \
                DEMAND_GRACE_SEC STABILIZE_SEC TEARDOWN_COOLDOWN_SEC TICK_INTERVAL_SEC; do
    __val=${!__numvar}
    [[ "$__val" =~ ^[0-9]+$ ]] || die "${__numvar} must be a whole number (got '${__val}')"
done

# A usable keypair is a provisioning prerequisite: without it, 'mcctl demand'
# fails later in the background. Tell the user now while the wizard can still
# fix it.
ensure_ssh_key

# credentials sanity note (only relevant when provisioning):
if [[ -n "${VERDA_CLIENT_ID:-}" && -n "${VERDA_CLIENT_SECRET:-}" ]] \
    || [[ -f "${VERDA_SHARED_CREDENTIALS_FILE:-${HOME}/.verda/credentials}" ]]; then
    echo "${C_MARK}> Verda API credentials: ${C_HEAD}found${C_RESET}"
else
    echo "${C_WARN}! Verda API credentials: NOT found (only needed when the VM is provisioned here)"
    echo "${C_WARN}!   create once at https://console.verda.com > Credentials > Cloud API credentials"
    echo "${C_WARN}!   then run 'verda auth login' or export VERDA_CLIENT_ID / VERDA_CLIENT_SECRET${C_RESET}"
fi

# summary =====

# sumline LABEL VALUE: cyan key (plain-text padded), bold value.
sumline() {
    printf '  %s%-26s%s %s%s%s\n' "$C_MARK" "$1" "$C_RESET" "$C_VAL" "$2" "$C_RESET"
}

echo
echo "${C_HEAD}=== configuration summary ===${C_RESET}"
sumline "CREATE_KIND" "$CREATE_KIND"
sumline "CREATE_PRICING" "$CREATE_PRICING"
sumline "MONITOR_ENABLED" "$MONITOR_ENABLED"
if [[ "$MONITOR_ENABLED" == true ]]; then
    sumline "MONITOR_IDLE_MINUTES" "$MONITOR_IDLE_MINUTES"
    sumline "IDLE_ACTION" "$IDLE_ACTION"
fi
sumline "AUTO_CREATE" "$AUTO_CREATE"
sumline "MAX_PROVIDERS" "$MAX_PROVIDERS"
if [[ "$CONSUMER_INSTALL" == true ]]; then
    sumline "CONSUMER_INSTALL" "true (completed at the start)"
    sumline "local install script" "$CONSUMER_INSTALL_SCRIPT"
else
    sumline "CONSUMER_INSTALL" "false"
fi
sumline "Liqo version" "$LIQO_VERSION (tools/liqo-version.conf)"
sumline "SSH public key" "$SSH_KEY_SUMMARY"
sumline "config file" "$CONFIG_FILE"
echo

if ! $NONINTERACTIVE; then
    read -r -p "${C_Q}Write this config to ${C_VAL}${CONFIG_FILE}${C_Q}? ${C_MARK}[Y/n]${C_RESET}: " answer \
        || die "no input (rc: $?)"
    case "$(printf '%s' "$answer" | tr '[:upper:]' '[:lower:]')" in
        n|no) echo "${C_WARN}cancelled - nothing written${C_RESET}" >&2; exit 1 ;;
    esac
fi

# card writer: ': "${KEY:=VALUE}"' keeps environment variables winning over
# the file while the file still supplies every default.
kv() { # key value [comment]
    printf ': "${%s:=%s}"%s\n' "$1" "$2" "${3:+    # $3}"
}

tmp_conf="$CONFIG_FILE.tmp.$$"
{
    printf '# ===== multicloud.conf - generated by tools/configure.sh (%s) =====\n' "$(date '+%Y-%m-%d %H:%M:%S')"
    printf '#\n'
    printf '# Shared defaults for every tool in tools/. Precedence:\n'
    printf '#   built-in defaults < this file < environment < per-run CLI flags\n'
    printf '#\n'
    printf '# Re-run tools/configure.sh to regenerate (existing values are kept as the new\n'
    printf '# defaults). Hand edits survive until the next regeneration.\n'
    printf '#\n'
    printf '# Secrets are never stored here: Verda Cloud API credentials go via\n'
    printf "# 'verda auth login' (or export VERDA_CLIENT_ID / VERDA_CLIENT_SECRET).\n"
    printf '#\n'
    printf '# The Liqo version is not stored here: it is centralized in\n'
    printf '# tools/liqo-version.conf so both ends always use the same release.\n'
    printf '\n'
    printf '# --- core: organizer answers (tools/configure.sh) ---\n'
    kv CREATE_KIND "$CREATE_KIND" "gpu | cpu - instance kind of newly created provider VMs"
    kv CREATE_PRICING "$CREATE_PRICING" "on-demand | spot - billing of new provider VMs"
    kv AUTO_CREATE "$AUTO_CREATE" "pending jobs (demand) may auto-activate; false = manual-only via mcctl demand"
    kv MONITOR_ENABLED "$MONITOR_ENABLED" "auto-start the idle teardown (VM stops on inactivity)"
    kv MONITOR_IDLE_MINUTES "$MONITOR_IDLE_MINUTES" "idle minutes before the after-idle action"
    kv IDLE_ACTION "$IDLE_ACTION" "delete-vm | power-off | unpeer-only"
    kv MAX_PROVIDERS "$MAX_PROVIDERS" "hard limit of concurrently existing provider VMs"
    kv CONSUMER_INSTALL "$CONSUMER_INSTALL" "run the local consumer installation before the wizard's other questions"
    printf '\n'
    printf '# --- clusters ---\n'
    kv PROVIDER_CLUSTER_ID "$PROVIDER_CLUSTER_ID" "Liqo cluster-id of the provider"
    kv PROVIDER_HOSTNAME "$PROVIDER_HOSTNAME" "Verda instance hostname (reused on re-runs)"
    kv CONSUMER_CLUSTER_ID "$CONSUMER_CLUSTER_ID" "Liqo cluster-id of this consumer"
    kv CONSUMER_INSTALL_SCRIPT "$CONSUMER_INSTALL_SCRIPT" "local installation script (consumer)"
    kv PROVIDER_KUBECONFIG "$PROVIDER_KUBECONFIG" "where the provider kubeconfig is stored"
    printf '\n'
    printf '# --- offloading ---\n'
    kv OFFLOAD_NAMESPACES "$OFFLOAD_NAMESPACES" "namespaces offloaded to the provider"
    kv OFFLOAD_LOCAL_POD_NAMESPACES "$OFFLOAD_LOCAL_POD_NAMESPACES" "those with pods Local (services mirrored)"
    kv OFFLOAD_ISTIO "$OFFLOAD_ISTIO" "auto | always | never - istio-system for KServe inference"
    printf '\n'
    printf '# --- provider provisioning ---\n'
    kv GPU_COUNT "$GPU_COUNT" "GPUs advertised per GPU provider"
    kv INSTANCE_TYPE "$INSTANCE_TYPE" "empty = cheapest type >= CPU_COUNT/MEM_GB"
    kv LOCATION_CODE "$LOCATION_CODE" "empty = first location with stock"
    kv IMAGE_SLUG "$IMAGE_SLUG" "empty = Ubuntu 24.04 + newest CUDA"
    kv OS_VOLUME_SIZE "$OS_VOLUME_SIZE" "OS volume size (GiB)"
    kv CPU_COUNT "$CPU_COUNT" "minimum vCPUs when INSTANCE_TYPE is empty"
    kv MEM_GB "$MEM_GB" "minimum RAM (GiB) when INSTANCE_TYPE is empty"
    kv SSH_PUBLIC_KEY_FILE "$SSH_PUBLIC_KEY_FILE" "empty = first key in ~/.ssh"
    printf '\n'
    printf '# --- networking (empty = auto-detect on the consumer) ---\n'
    kv POD_CIDR "$POD_CIDR"
    kv SERVICE_CIDR "$SERVICE_CIDR"
    printf '\n'
    printf '# --- timeouts (seconds) ---\n'
    kv BOOTSTRAP_TIMEOUT "$BOOTSTRAP_TIMEOUT" "provider k3s+Liqo bootstrap"
    kv PEER_TIMEOUT "$PEER_TIMEOUT" "Liqo peering + virtual node becoming Ready (bounds liqoctl peer)"
    kv VM_READY_WAIT "$VM_READY_WAIT" "created VM reaching running state"
    kv PROVIDER_SSH_WAIT "$PROVIDER_SSH_WAIT" "SSH answering on a fresh VM"
    printf '\n'
    printf '# --- quick demo (tools/run-quick-demo.sh, pipelines/quick_demo) ---\n'
    kv KFP_UI_URL "$KFP_UI_URL" "KFP UI behind the port-forward"
    kv VENV_DIR "$VENV_DIR" "empty = <repo>/.venv-quick-demo"
    kv PIPELINE_TIMEOUT_MINUTES "$PIPELINE_TIMEOUT_MINUTES"
    kv MLFLOW_TRACKING_URI "$MLFLOW_TRACKING_URI"
    kv MLFLOW_S3_ENDPOINT_URL "$MLFLOW_S3_ENDPOINT_URL"
    kv MLFLOW_EXPERIMENT_NAME "$MLFLOW_EXPERIMENT_NAME"
    kv DATASET_URL "$DATASET_URL"
    kv DATASET_TARGET "$DATASET_TARGET"
    printf '\n'
    printf '# --- idle monitor (tools/monitor-verda-activity.sh) ---\n'
    kv MONITOR_CHECK_INTERVAL_SEC "$MONITOR_CHECK_INTERVAL_SEC" "poll interval"
    printf '\n'
    printf '# --- provider manager (tools/multicloud-manager.sh + tools/mcctl.sh) ---\n'
    kv DEMAND_GRACE_SEC "$DEMAND_GRACE_SEC" "sustained job demand before the provider activates (seconds)"
    kv STABILIZE_SEC "$STABILIZE_SEC" "wait after an activation before unserved demand is suppressed (seconds)"
    kv TEARDOWN_COOLDOWN_SEC "$TEARDOWN_COOLDOWN_SEC" "pause auto-activation after any teardown (seconds)"
    kv END_ACTION "$END_ACTION" "delete-vm | power-off | unpeer-only | ask | nothing (mcctl stop)"
    kv TICK_INTERVAL_SEC "$TICK_INTERVAL_SEC" "manager poll interval (seconds)"
    kv STATE_DIR "$STATE_DIR" "manager state/spool/log directory (default: ~/.local/state/mlops-multicloud)"
} > "$tmp_conf"

mv "$tmp_conf" "$CONFIG_FILE"
chmod 600 "$CONFIG_FILE"
log "config written to ${C_VAL}${CONFIG_FILE}${C_RESET}"

echo
if [[ "$CONSUMER_INSTALL" == true ]]; then
    note "the local consumer installation was completed at the start of this wizard"
else
    note "local installation not requested; run tools/consumer-setup.sh before the setup scripts."
fi
note "re-run tools/configure.sh any time to change answers."

exit 0
