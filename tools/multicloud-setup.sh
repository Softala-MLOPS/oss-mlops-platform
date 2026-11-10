#!/usr/bin/env bash
set -euo pipefail

# ===== multicloud-setup.sh =====
# Easy multi-cloud setup: provisions (or connects to) the Verda provider VM,
# sets up k3s + Liqo on it and peers it with the consumer cluster, so
# kubeflow/mlflow workloads can offload to it. Replaces the manual steps in
# docs/multi-cloud-setup.md; details in docs/easy-setup-info.md.
#
# Usage:
#   ./multicloud-setup.sh [verda-public-ip] [options]
#
#   With a public IP:  connect to that existing VM.
#   Without:           create the VM through the Verda API - needs Cloud API
#                      credentials ('verda auth login'); the VM bills from
#                      creation until deleted; re-runs reuse it.
#
# Options (defaults are automatic; values come from 'verda instance-types',
# 'verda availability' and 'verda images' of the verda CLI; with --spot the
# stock comes from 'verda availability --spot' - spot and on-demand stock
# lists differ, so a type can be in stock in only one of them):
#   --gpu             provider has a GPU (installs the NVIDIA toolkit, patches Liqo)
#   --no-inference    skip offloading istio-system (auto-enabled when KServe is
#                     detected; needed by the KServe inference step)
#   --location CODE   Verda location (default: first one with the type in stock)
#   --instance-type   Verda instance type (default: cheapest >= 4 vCPU / 16 GB)
#   --os SLUG         OS image (default: Ubuntu 24.04 + newest CUDA with --gpu,
#                     plain Ubuntu 24.04 without CUDA otherwise)
#   --hostname NAME   instance hostname (default: cluster-b; reused on re-runs)
#   --spot            spot instance instead of on-demand (evictable)
#
# Every step is skipped when already done, so it is safe to re-run.
# Disconnect with tools/liqo-cleanup.sh --delete-vm (the VM bills until deleted).
# ===========================

# Adjust the following to change cluster IDs, versions, timeouts etc.
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
CLUSTER_ID="cluster-b"                     # Liqo cluster-id of the provider VM
CONSUMER_CLUSTER_ID="kind-mlops-platform"  # Liqo cluster-id of the consumer
LIQO_VERSION="${LIQO_VERSION:-v1.2.0}"
OUT="$HOME/cluster-b.yaml"                 # where the provider kubeconfig is stored
REMOTE_SETUP="${SCRIPT_DIR}/cluster-setup-verda.sh"
POD_CIDR=""                                # empty = auto-detect on the consumer
SERVICE_CIDR=""                            # empty = auto-detect on the consumer
GPU_COUNT=1
BOOTSTRAP_TIMEOUT=1200                     # seconds to wait for the provider setup
PEER_TIMEOUT=300                           # seconds to wait for the virtual node

# ===== what to provision (edit here, or override with the flags above) =====
# Empty/false values resolve automatically (see resolve_provider_specs and
# resolve_image); the instance is looked up by PROVIDER_HOSTNAME on re-runs.
PROVIDER_HOSTNAME="cluster-b"   # --hostname: instance hostname (reused on re-runs)
INSTANCE_TYPE=""                # --instance-type: empty = cheapest with CPU_COUNT/MEM_GB
LOCATION_CODE=""                # --location: empty = first location with stock
IMAGE_SLUG=""                   # --os: empty = Ubuntu 24.04 + newest CUDA
OS_VOLUME_SIZE=50               # OS volume size in GiB
SPOT=false                      # --spot: spot instance (evictable)
CPU_COUNT=4                     # minimum vCPUs when INSTANCE_TYPE is empty
MEM_GB=16                       # minimum RAM (GiB) when INSTANCE_TYPE is empty
SSH_PUBLIC_KEY_FILE=""          # empty = first key in ~/.ssh to register on Verda
VM_READY_WAIT=1200              # seconds until a created/started instance is running
PROVIDER_SSH_WAIT=900           # seconds until SSH answers on a freshly provisioned VM
VERDA_BIN=""                    # resolved by ensure_verda_cli
NEW_PROVIDER=0                  # 1 when this run created the instance
PROVIDED_VM=""                  # Verda instance id in use
SSH_OPTS=()
RUN_TYPE="" RUN_LOCATION="" RUN_PRICE=""

# Provider-side paths (written by the remote bootstrap)
REMOTE_SCRIPT="/tmp/cluster-setup-verda.sh"
REMOTE_LOG="/tmp/cluster-setup-verda.log"
REMOTE_EXIT="/tmp/cluster-setup-verda.exit"
MARKER="/var/lib/verda-liqo-start.done"

# ===== helpers =====

usage() {
    sed -n '/^# ===== multicloud-setup.sh =====$/,/^# =\{10,\}$/p' "${BASH_SOURCE[0]}" \
        | sed 's/^# \{0,1\}//'
}

die() {
    echo "ERROR: $*" >&2
    exit 1
}

GPU=false
advertised=false
WITH_INFERENCE=""                    # empty = auto-detect KServe
PROVISION=false
VERDA_HOST=""
STEP=0

log() {
    echo "[$(date '+%H:%M:%S')] $*"
}

note() {
    printf '> %s\n' "$*"
}

step() {
    STEP=$((STEP + 1))
    log "($STEP) $*"
}

trap 'echo "ERROR: setup failed at line $LINENO" >&2' ERR

TENANT_NS="liqo-tenant-${CLUSTER_ID}"

# Run a command on the provider VM as root. Arguments are expanded locally on
# purpose (paths, flags).
# shellcheck disable=SC2029
run_remote() {
    ssh "${SSH_OPTS[@]}" "root@${VERDA_HOST}" "$@"
}

# ===== Verda CLI helpers =====

# Call the Verda CLI in agent mode (no prompts, JSON output, structured
# errors). Every command used below returns plain JSON arrays/objects in this
# mode. --timeout: some API calls (instance create) exceed the 30s default.
verda() {
    "$VERDA_BIN" --agent -o json --timeout 120s "$@"
}

# Install the Verda CLI into ~/.local/bin if it is not on the PATH.
ensure_verda_cli() {
    # PATH-only lookup: command -v would find the verda() shell function
    # defined in this script (recursion).
    if VERDA_BIN="$(type -aP verda 2>/dev/null | head -n1)" && [[ -n "$VERDA_BIN" ]]; then
        return 0
    fi
    local bin_dir="${HOME}/.local/bin" installer
    log "installing the Verda CLI to ${bin_dir} ..."
    mkdir -p "$bin_dir"
    installer="$(mktemp)"
    curl --fail -sSL \
        "https://raw.githubusercontent.com/verda-cloud/verda-cli/main/scripts/install.sh" \
        -o "$installer" \
        || { rm -f "$installer"; die "cannot download the Verda CLI installer (check network access)"; }
    VERDA_INSTALL_DIR="$bin_dir" bash "$installer" \
        || { rm -f "$installer"; die "Verda CLI installation failed (see the output above)"; }
    rm -f "$installer"
    [[ -x "$bin_dir/verda" ]] || die "Verda CLI was not installed to $bin_dir/verda"
    case ":${PATH}:" in *":${bin_dir}:"*) ;; *) export PATH="${bin_dir}:${PATH}" ;; esac
    # Make 'verda' available in future shells as well (idempotent).
    grep -qxF 'export PATH="$HOME/.local/bin:$PATH"' "${HOME}/.bashrc" 2>/dev/null \
        || echo 'export PATH="$HOME/.local/bin:$PATH"' >> "${HOME}/.bashrc"
    VERDA_BIN="$bin_dir/verda"
}

# Fail with actionable instructions if no Verda API credentials resolve.
require_verda_credentials() {
    [[ -n "${VERDA_CLIENT_ID:-}" && -n "${VERDA_CLIENT_SECRET:-}" ]] && return 0
    [[ -f "${VERDA_SHARED_CREDENTIALS_FILE:-${HOME}/.verda/credentials}" ]] && return 0
    die "no Verda Cloud API credentials (provisioning needs them):
  create once at https://console.verda.com > Credentials > Cloud API credentials
  then run:    ${VERDA_BIN} auth login
  or export:   VERDA_CLIENT_ID=<id> VERDA_CLIENT_SECRET=<secret>"
}

# Register our SSH public key on Verda (idempotent) and print the key id.
register_consumer_ssh_key() {
    local pub_file="${SSH_PUBLIC_KEY_FILE}" key_body keys key_id name candidate
    [[ -n "$pub_file" ]] || {
        for candidate in "${HOME}/.ssh/id_ed25519.pub" "${HOME}/.ssh/id_ecdsa.pub" \
                         "${HOME}/.ssh/id_rsa.pub"; do
            [[ -s "$candidate" ]] && { pub_file="$candidate"; break; }
        done
    }
    [[ -n "$pub_file" && -r "$pub_file" ]] \
        || die "no SSH public key found in \$HOME/.ssh (set SSH_PUBLIC_KEY_FILE) - generate one with: ssh-keygen"
    key_body="$(tr -d '\r\n' < "$pub_file")"
    [[ "$key_body" =~ ^(ssh-|ecdsa-|sk-)[A-Za-z0-9@+/_-]+\ + ]] \
        || die "${pub_file} does not look like a public SSH key"

    keys="$(verda ssh-key list)" || die "cannot list Verda SSH keys (check credentials)"
    key_id="$(jq -r --arg key "$key_body" '[.[] | select((.key // "") == $key) | .id][0] // empty' <<<"$keys")"
    if [[ -n "$key_id" ]]; then
        note "SSH key already registered on Verda (${key_id})" >&2
        printf '%s' "$key_id"
        return 0
    fi

    name="multicloud-setup"
    jq -e --arg n "$name" 'any(.[]?; (.name // "") == $n)' <<<"$keys" >/dev/null \
        && name="${name}-$(date +%Y%m%d-%H%M%S)"
    note "registering the consumer SSH public key on Verda as ${name}" >&2
    verda ssh-key add --name "$name" --public-key "$key_body" >/dev/null \
        || die "could not register the SSH key on Verda (see output)"
    keys="$(verda ssh-key list)" \
        || die "SSH key registered but the key list could not be read back"
    key_id="$(jq -r --arg key "$key_body" '[.[] | select((.key // "") == $key) | .id][0] // empty' <<<"$keys")"
    [[ -n "$key_id" ]] || die "SSH key registered but its id could not be read back"
    printf '%s' "$key_id"
}

# Print the instance id with PROVIDER_HOSTNAME hostname (or nothing).
# Callers MUST use the "if ! id=$(find_provider_instance); then die" pattern:
# a failed listing has to abort the run, never silently fall through to
# creating a second instance.
find_provider_instance() {
    local listing
    listing="$(verda vm list)" || die "cannot list Verda instances (check credentials: ${VERDA_BIN} auth show)"
    jq -r --arg h "$PROVIDER_HOSTNAME" '[.[] | select(.hostname == $h) | .id][0] // empty' <<<"$listing"
}

# Wait until the instance is running and has a public IP; print its JSON.
# (Informational output goes to stderr so a captured stdout stays pure JSON.)
# Mirrors the status handling of 'verda vm ... --wait': only error/notfound/
# no_capacity/discontinued/deleting are terminal failures; every other status
# (new, ordered, provisioning, validating, pending, offline, ...) is transient
# and keeps polling.
wait_instance_ready() {
    local id=$1 timeout=$2 elapsed=0 json="" status="" ip=""
    log "waiting for the instance to become running (timeout ${timeout}s)..." >&2
    while (( elapsed < timeout )); do
        if json="$(verda vm describe "$id" 2>/dev/null)"; then
            status="$(jq -r '.status // empty' <<<"$json")"
            ip="$(jq -r '.ip // empty' <<<"$json")"
            if [[ "$status" == "running" && -n "$ip" ]]; then
                note "instance ${id} is running at ${ip}" >&2
                cat <<<"$json"
                return 0
            fi
            case "$status" in
                error|notfound|no_capacity|discontinued|deleting)
                    echo "$json" >&2
                    die "instance ${id} entered state '${status}' - inspect it in the Verda console, or re-run with --instance-type / --location" ;;
            esac
        fi
        sleep 10
        elapsed=$((elapsed + 10))
    done
    [[ -n "$json" ]] && echo "$json" >&2
    die "instance ${id} is not running with a public IP after ${timeout}s (status: ${status:-unknown})"
}

# Resolve PROVIDER_KIND and RUN_TYPE / RUN_LOCATION / RUN_PRICE.
# With overrides given, use them as-is; otherwise pick the cheapest in-stock
# type that meets CPU_COUNT / MEM_GB (GPU types with --gpu), in the requested
# or first available location.
resolve_provider_specs() {
    if $GPU; then PROVIDER_KIND="gpu"; else PROVIDER_KIND="cpu"; fi
    # Spot and on-demand have separate stock lists ('verda availability'
    # shows on-demand stock, 'verda availability --spot' the spot stock), and
    # a type can be in stock in only one of them at a time. Always check the
    # list matching --spot, or in-stock types get rejected and types missing
    # from the on-demand list are never auto-picked.
    local contract="on-demand" avail_args=(availability)
    if $SPOT; then contract="spot"; avail_args+=(--spot); fi
    if [[ -n "$INSTANCE_TYPE" ]]; then
        RUN_TYPE="$INSTANCE_TYPE"
        RUN_PRICE=""
        if [[ -n "$LOCATION_CODE" ]]; then
            RUN_LOCATION="$LOCATION_CODE"
            note "instance type: ${RUN_TYPE} at ${RUN_LOCATION} (as requested)" >&2
            return 0
        fi
        RUN_LOCATION="$(verda "${avail_args[@]}" | jq -r --arg t "$RUN_TYPE" \
            '[.[] | select((.instance_types // []) | index($t)) | .location_code][0] // empty')" \
            || die "cannot list Verda availability (check credentials)"
        [[ -n "$RUN_LOCATION" ]] \
            || die "instance type ${RUN_TYPE} is not in ${contract} stock anywhere (see: ${VERDA_BIN} ${avail_args[*]} -o json)
  note: spot and on-demand stock are separate lists - check the one matching
        your --spot flag (a type can be in stock in only one of them)"
        note "instance type: ${RUN_TYPE} at ${RUN_LOCATION} (as requested)" >&2
        return 0
    fi

    log "finding an instance type (>= ${CPU_COUNT} vCPU / ${MEM_GB} GB)..." >&2
    local types stock pick
    types="$(verda instance-types "$($GPU && echo --gpu || echo --cpu)")" \
        || die "cannot list Verda instance types (check credentials)"
    stock="$(verda "${avail_args[@]}")" || die "cannot list Verda availability (check credentials)"
    # Both docs are piped via stdin (jq -s slurps them): the catalog is too big
    # for jq's --argjson command line (E2BIG).
    pick="$({ printf '%s\n' "$types"; printf '%s\n' "$stock"; } | jq -rs \
        --arg want_loc "$LOCATION_CODE" \
        --argjson min_cpu "$CPU_COUNT" --argjson min_mem "$MEM_GB" \
        --argjson want_gpu "$($GPU && echo 1 || echo 0)" \
        --argjson want_spot "$($SPOT && echo 1 || echo 0)" '
        . as [$raw_types, $raw_stock]
        | [ $raw_types[]
            | {type:  .instance_type,
               cpu:   (.cpu.number_of_cores // 0),
               mem:   (.memory.size_in_gigabytes // 0),
               gpu:   (.gpu.number_of_gpus // 0),
               price: (if $want_spot == 1
                       then ((.spot_price // .price_per_hour) // 0)
                       else (.price_per_hour // 0) end)}
            | select((if $want_gpu == 1 then .gpu > 0 else .gpu == 0 end)
                     and .cpu >= $min_cpu and .mem >= $min_mem) ] as $types
        | [ $raw_stock[] | .location_code as $l | (.instance_types // [])[]?
            | {type: ., location: $l} ] as $stock
        | [ $types[] as $t | $stock[] | select(.type == $t.type)
            | select($want_loc == "" or .location == $want_loc)
            | $t * {location: .location} ]
        | sort_by([.price, .location])          # cheapest first
        | first
        | if . == null then empty else [ .type, .location, .price ] | @tsv end')"
    if [[ -z "$pick" ]]; then
        die "no in-stock Verda instance type matches cpu>=${CPU_COUNT}, mem>=${MEM_GB}
  catalog:     ${VERDA_BIN} instance-types $(if $GPU; then echo --gpu; else echo --cpu; fi) -o json
  in stock at: ${VERDA_BIN} ${avail_args[*]} -o json
  (spot and on-demand stock differ - ${contract} was checked)
  or pass --instance-type and/or --location explicitly"
    fi
    IFS=$'\t' read -r RUN_TYPE RUN_LOCATION RUN_PRICE <<<"$pick"
    note "instance type: ${RUN_TYPE} at ${RUN_LOCATION} (${RUN_PRICE}/h)" >&2
}

# Resolve the OS image slug for 'verda vm create --os'. Default: with --gpu,
# Ubuntu 24.04 with the newest CUDA version available for the instance type
# (the plain image, not the Docker variant, matching the default image in the
# Verda console, see docs/verda-instance-setup.md); without --gpu, plain
# Ubuntu 24.04 without CUDA (no GPU driver/toolkit needed). Jupyter/PyTorch/
# conda extras are never picked. Override with --os.
# The catalog names images by display name and slug (e.g. name "Ubuntu50GiB",
# slug "ubuntu.cuda.13.4.open", details ["Ubuntu 24.04", "CUDA 13.4 Open"]),
# so candidates are matched on their combined text. Override with --os.
resolve_image() {
    if [[ -n "$IMAGE_SLUG" ]]; then
        note "image: ${IMAGE_SLUG} (as requested)" >&2
        printf '%s' "$IMAGE_SLUG"
        return 0
    fi
    local images pick
    images="$(verda images --type "$RUN_TYPE")" \
        || die "cannot list Verda images (check credentials)"
    pick="$(jq -r --argjson want_gpu "$($GPU && echo 1 || echo 0)" '
        def cuda_ver:
            (capture("cuda[^0-9]*(?<maj>[0-9]+)[.](?<min>[0-9]+)")? // {maj: "0", min: "0"})
            | ((.maj | tonumber) * 1000 + (.min | tonumber));
        [ .[] | select(.is_cluster != true)
          | (((.name // "") + " " + (.image_type // "") + " " + ((.details // []) | join(" ")))
             | ascii_downcase) as $t
          | select(($t | test("jupyter|pytorch|tensorflow|conda")) | not)
          | select($t | contains("ubuntu"))
          | {slug: .image_type,
             # GPU: newest CUDA first (plain Ubuntu is the fallback when the
             # type has no CUDA images); CPU: no CUDA. The plain image wins
             # over its Docker variant whenever both exist.
             rank: [if ($t | contains("24.04")) then 0 else 1 end,
                    (if $want_gpu == 1
                     then (0 - ($t | cuda_ver))
                     else (if ($t | test("cuda")) then 1 else 0 end) end),
                    (if ($t | test("docker")) then 1 else 0 end)]} ]
        | sort_by(.rank)
        | first | .slug // empty' <<<"$images")"
    if [[ -z "$pick" ]]; then
        die "no plain Ubuntu image found for ${RUN_TYPE} - list the options with
  ${VERDA_BIN} images --type ${RUN_TYPE} -o json
  and pass one explicitly with --os SLUG"
    fi
    note "image: ${pick}" >&2
    printf '%s' "$pick"
}

# Create (or reuse) the provider VM. Sets PROVIDED_VM / NEW_PROVIDER / VERDA_HOST.
provision_provider() {
    step "provider VM (Verda)"
    ensure_verda_cli
    require_verda_credentials

    local key_id json status out
    key_id="$(register_consumer_ssh_key)"

    # Look the instance up by hostname first. The lookup failure path is
    # checked here in the main shell on purpose: if the listing failed we must
    # abort, never fall through to creating a second (billed) instance.
    if ! PROVIDED_VM="$(find_provider_instance)"; then
        die "could not look up the provider instance on Verda (see above)"
    fi

    if [[ -n "$PROVIDED_VM" ]]; then
        note "reusing Verda instance ${PROVIDER_HOSTNAME} (${PROVIDED_VM})"
        status="$(verda vm describe "$PROVIDED_VM" | jq -r '.status // empty')" \
            || die "cannot describe instance ${PROVIDED_VM}"
        if [[ "$status" == "offline" ]]; then
            note "instance is offline, starting it"
            verda vm action --id "$PROVIDED_VM" --action start --yes >/dev/null \
                || die "could not start instance ${PROVIDED_VM} (see output)"
        fi
        json="$(wait_instance_ready "$PROVIDED_VM" "$VM_READY_WAIT")"
    else
        NEW_PROVIDER=1
        resolve_provider_specs
        local image
        image="$(resolve_image)"

        local spot_note=""
        if $SPOT; then spot_note=", spot"; fi
        log "creating a ${PROVIDER_KIND} VM: ${RUN_TYPE} at ${RUN_LOCATION}${spot_note} (image ${image}, ${OS_VOLUME_SIZE} GB OS volume)"
        # Fully non-interactive: every wizard question is answered by a flag,
        # so no prompt runs and no confirmation is asked. ('verda vm create'
        # has no --yes flag - adding one makes the command fail.)
        local -a args=(vm create
            --kind "$PROVIDER_KIND" --instance-type "$RUN_TYPE" --location "$RUN_LOCATION"
            --os "$image" --os-volume-size "$OS_VOLUME_SIZE"
            --hostname "$PROVIDER_HOSTNAME" --ssh-key "$key_id")
        if $SPOT; then args+=(--is-spot); fi
        if out="$(verda "${args[@]}")"; then
            PROVIDED_VM="$(jq -r '.id // empty' <<<"$out" || true)"
        fi
        # The instance may exist even if the CLI call or the JSON parsing
        # failed: look it up by hostname before giving up (create is never run
        # twice in one run).
        if [[ -z "$PROVIDED_VM" ]]; then
            [[ -n "${out:-}" ]] && echo "$out" >&2
            PROVIDED_VM="$(verda vm list 2>/dev/null | jq -r --arg h "$PROVIDER_HOSTNAME" \
                '[.[] | select(.hostname == $h) | .id][0] // empty' || true)"
            [[ -n "$PROVIDED_VM" ]] \
                && note "the create call failed but the instance exists on Verda (created server-side) - continuing with it"
        fi
        [[ "$PROVIDED_VM" =~ ^[A-Za-z0-9_-]+$ ]] \
            || die "instance creation failed (see output above; try --instance-type / --location)"
        note "instance created: ${PROVIDED_VM}"
        json="$(wait_instance_ready "$PROVIDED_VM" "$VM_READY_WAIT")"
        # A recreated host key breaks accept-new SSH; the file is script-owned.
        rm -f "${HOME}/.ssh/multicloud-setup-known_hosts"
    fi

    VERDA_HOST="$(jq -r '.ip // empty' <<<"$json")"
    [[ -n "$VERDA_HOST" ]] || die "instance ${PROVIDED_VM} has no public IP"
    if [[ "$NEW_PROVIDER" == 1 ]]; then
        note "the VM bills while it exists; delete it later with: ${SCRIPT_DIR}/liqo-cleanup.sh --delete-vm (or: ${VERDA_BIN} vm delete ${PROVIDED_VM} --yes --with-volumes)"
    fi
}

# ===== consumer helpers =====

# Consumer pod CIDR (first node), e.g. 10.244.0.0/24 on kind.
detect_pod_cidr() {
    kubectl get nodes -o jsonpath='{.items[*].spec.podCIDR}' 2>/dev/null \
        | tr ' ' '\n' | awk 'NF { print; exit }' || true
}

# Consumer service CIDR, e.g. 10.96.0.0/16 on kind.
detect_service_cidr() {
    kubectl cluster-info dump 2>/dev/null \
        | grep -m1 -E 'service-cluster-ip-range|serviceSubnet' \
        | grep -oE '([0-9]{1,3}\.){3}[0-9]{1,3}/[0-9]{1,2}' | head -1 || true
}

# Wait until the provider bootstrap writes its exit code; report success or die.
wait_for_provider_bootstrap() {
    local elapsed=0 rc
    log "waiting for the provider bootstrap (timeout ${BOOTSTRAP_TIMEOUT}s)..."
    while (( elapsed < BOOTSTRAP_TIMEOUT )); do
        if run_remote "test -f ${REMOTE_EXIT}" 2>/dev/null; then
            rc=$(run_remote "cat ${REMOTE_EXIT}" | tr -d '[:space:]')
            if [[ "$rc" == "0" ]] && run_remote "test -f ${MARKER}" 2>/dev/null; then
                log "provider bootstrap complete"
                return 0
            fi
            run_remote "tail -n 25 ${REMOTE_LOG}" || true
            die "provider bootstrap failed (exit code ${rc:-?}), see log above"
        fi
        sleep 15
        elapsed=$((elapsed + 15))
    done
    run_remote "tail -n 25 ${REMOTE_LOG}" || true
    die "provider bootstrap timed out after ${BOOTSTRAP_TIMEOUT}s"
}

# Wait until the Liqo virtual node is Ready.
wait_for_virtual_node() {
    local elapsed=0 ready
    while (( elapsed < PEER_TIMEOUT )); do
        ready=$(kubectl get node "$CLUSTER_ID" 2>/dev/null \
            -o jsonpath='{.status.conditions[?(@.type=="Ready")].status}' || true)
        [[ "$ready" == "True" ]] && {
            log "virtual node $CLUSTER_ID is Ready"
            return 0
        }
        sleep 5
        elapsed=$((elapsed + 5))
    done
    die "virtual node $CLUSTER_ID not Ready after ${PEER_TIMEOUT}s (check 'liqoctl info')"
}

# Offload a namespace if it exists on the consumer.
offload_namespace() {
    local ns=$1; shift
    if ! kubectl get ns "$ns" >/dev/null 2>&1; then
        note "namespace $ns not present on the consumer, skipping offload"
        return 0
    fi
    liqoctl offload namespace "$ns" "$@"
}

# A replaced/dead provider VM leaves a NotReady Liqo virtual node behind; the
# peering step would then skip ("already present") and never connect to the
# new one. Such stale state is removed with liqo-cleanup.sh before peering.
clear_stale_provider_state() {
    kubectl get node "$CLUSTER_ID" >/dev/null 2>&1 || return 0
    if [[ "$(kubectl get node "$CLUSTER_ID" \
            -o jsonpath='{.metadata.labels.liqo\.io/type}' 2>/dev/null)" != "virtual-node" ]]; then
        return 0
    fi
    local ready
    ready="$(kubectl get node "$CLUSTER_ID" \
        -o jsonpath='{.status.conditions[?(@.type=="Ready")].status}' 2>/dev/null || true)"
    [[ "$ready" == "True" ]] && return 0
    log "virtual node $CLUSTER_ID is stale (Ready=${ready:-unknown}) - cleaning old peering state"
    [[ -x "${SCRIPT_DIR}/liqo-cleanup.sh" ]] \
        || die "stale Liqo state detected but ${SCRIPT_DIR}/liqo-cleanup.sh is missing"
    "${SCRIPT_DIR}/liqo-cleanup.sh"
    kubectl get node "$CLUSTER_ID" >/dev/null 2>&1 \
        && die "virtual node $CLUSTER_ID still present after cleanup - inspect it manually"
    note "stale peering state removed"
}

# ===== arguments =====
PROVISION_OPTS=false
while [[ $# -gt 0 ]]; do
    case "$1" in
        "")                    shift ;;
        -h|--help)             usage; exit 0 ;;
        --location)            LOCATION_CODE="$2"; PROVISION_OPTS=true; shift 2 ;;
        --instance-type)       INSTANCE_TYPE="$2"; PROVISION_OPTS=true; shift 2 ;;
        --os)                  IMAGE_SLUG="$2"; PROVISION_OPTS=true; shift 2 ;;
        --hostname)            PROVIDER_HOSTNAME="$2"; PROVISION_OPTS=true; shift 2 ;;
        --spot)                SPOT=true; PROVISION_OPTS=true; shift ;;
        --gpu)                 GPU=true; shift ;;
        --with-inference)      WITH_INFERENCE=true; shift ;;   # force on
        --no-inference)        WITH_INFERENCE=false; shift ;;  # force off
        -*)                    die "unknown option: $1 (see --help)" ;;
        *)
            [[ -z "$VERDA_HOST" ]] \
                || die "unexpected argument: $1 (only one verda-public-ip is allowed)"
            VERDA_HOST="$1"; shift
            ;;
    esac
done
if [[ -n "$VERDA_HOST" ]] && $PROVISION_OPTS; then
    die "--location/--instance-type/--os/--hostname/--spot only apply when the script provisions the VM (no public IP given)"
fi

# ===== (1) preflight (consumer; before anything that creates billing) =====
step "checking prerequisites (consumer)"
for cmd in kubectl ssh curl; do
    command -v "$cmd" >/dev/null 2>&1 || die "'$cmd' not found on this machine"
done
kubectl get nodes >/dev/null 2>&1 \
    || die "cannot reach the consumer cluster (check KUBECONFIG / current context)"

if [[ -z "$VERDA_HOST" ]]; then
    PROVISION=true   # no IP given -> provision the VM through the Verda API
fi
if $PROVISION; then
    command -v jq >/dev/null 2>&1 \
        || die "'jq' is required for provisioning mode (install with: sudo apt install jq)"
fi

# Install liqoctl when missing, or replace it when its version does not match
# LIQO_VERSION (liqoctl install deploys the chart matching the binary's own
# version, so a stale binary yields a stale Liqo install).
if ! command -v liqoctl >/dev/null 2>&1 \
    || [[ "$(liqoctl version 2>/dev/null | awk '/Client version/{print $3}')" != "${LIQO_VERSION}" ]]; then
    step "installing liqoctl ${LIQO_VERSION} (consumer)"
    tmp_dir=$(mktemp -d)
    curl --fail -LS \
        "https://github.com/liqotech/liqo/releases/download/${LIQO_VERSION}/liqoctl-linux-amd64.tar.gz" \
        | tar -xz -C "$tmp_dir"
    if [[ $EUID -eq 0 ]]; then
        install -o root -g root -m 0755 "$tmp_dir/liqoctl" /usr/local/bin/liqoctl
    else
        sudo install -o root -g root -m 0755 "$tmp_dir/liqoctl" /usr/local/bin/liqoctl
    fi
    rm -rf "$tmp_dir"
fi

# ===== (2) provider VM =====
if $PROVISION; then
    provision_provider
elif [[ -n "$VERDA_HOST" ]]; then
    step "using the existing provider VM at ${VERDA_HOST}"
fi

# ===== (3) SSH access =====
step "checking SSH access to the provider (root@${VERDA_HOST})"
mkdir -p "${HOME}/.ssh"
SSH_OPTS=(-o ConnectTimeout=10
          -o StrictHostKeyChecking=accept-new
          -o "UserKnownHostsFile=${HOME}/.ssh/multicloud-setup-known_hosts")
if [[ "$NEW_PROVIDER" == 1 ]]; then
    # Fresh VMs need a while to boot before sshd answers.
    elapsed=0
    while ! run_remote true >/dev/null 2>&1; do
        (( elapsed >= PROVIDER_SSH_WAIT )) \
            && die "no SSH access to root@${VERDA_HOST} after ${PROVIDER_SSH_WAIT}s (check the Verda console)"
        sleep 15
        elapsed=$((elapsed + 15))
    done
else
    run_remote true >/dev/null 2>&1 \
        || die "cannot SSH to root@${VERDA_HOST} (check the IP and that your public key is registered on Verda; if the VM was recreated, delete ${HOME}/.ssh/multicloud-setup-known_hosts)"
fi

# ===== (4) provider environment (k3s + Liqo) =====
step "setting up the provider VM"
if run_remote "test -f ${MARKER}" 2>/dev/null; then
    note "provider bootstrap already done (${MARKER})"
else
    [[ -f "$REMOTE_SETUP" ]] || die "cluster-setup-verda.sh not found at $REMOTE_SETUP"
    scp "${SSH_OPTS[@]}" "$REMOTE_SETUP" "root@${VERDA_HOST}:${REMOTE_SCRIPT}" >/dev/null
    run_remote "rm -f ${REMOTE_EXIT}" || true
    run_remote "nohup bash -c 'ENABLE_NVIDIA_TOOLKIT=${GPU} LIQO_VERSION=${LIQO_VERSION} bash ${REMOTE_SCRIPT}; echo \$? > ${REMOTE_EXIT}' > ${REMOTE_LOG} 2>&1 < /dev/null & echo launched" >/dev/null
    wait_for_provider_bootstrap
fi

# ===== (5) provider kubeconfig =====
step "fetching the provider kubeconfig"
run_remote "cat /root/cluster-b.yaml" > "$OUT"
chmod 600 "$OUT"
grep -q "server: https://" "$OUT" || die "$OUT does not look like a kubeconfig"
kubectl --kubeconfig "$OUT" get nodes >/dev/null 2>&1 \
    || die "cannot reach the provider API with $OUT"
note "saved to $OUT"

# ===== (6) Liqo on the consumer =====
step "installing Liqo (consumer)"
# Check for the actual Liqo deployment, not just the namespace: 'liqoctl
# uninstall' removes the components but leaves an empty 'liqo' namespace
# behind, which would be mistaken for a working install and make 'liqoctl
# peer' fail later (the cluster-id configmap is missing).
if kubectl -n liqo get deploy liqo-controller-manager >/dev/null 2>&1; then
    note "Liqo already installed"
else
    if kubectl get ns liqo >/dev/null 2>&1; then
        note "removing leftover 'liqo' namespace from a previous uninstall"
        kubectl delete ns liqo --ignore-not-found --wait=true --timeout=180s >/dev/null \
            || die "could not remove the leftover 'liqo' namespace (inspect with: kubectl get all -n liqo; if it is stuck Terminating, remove its finalizers)"
    fi
    # Helm installs chart CRDs only when missing and never upgrades existing
    # ones, so CRDs kept behind by 'liqoctl uninstall' would reject resources
    # that use fields added in newer Liqo versions (e.g. the v1.2.0 firewall
    # action 'tcpmssclamp'). A fresh install starts from a clean slate.
    stale_crds=$(kubectl get crds -o name 2>/dev/null | grep -c '\.liqo\.io$' || true)
    if [[ "$stale_crds" -gt 0 ]]; then
        note "removing ${stale_crds} stale Liqo CRDs left by a previous install"
        kubectl get crds -o name | grep '\.liqo\.io$' | xargs -r kubectl delete >/dev/null
    fi
    [[ -n "$POD_CIDR" ]]     || POD_CIDR=$(detect_pod_cidr)
    [[ -n "$SERVICE_CIDR" ]] || SERVICE_CIDR=$(detect_service_cidr)
    [[ -n "$POD_CIDR" ]]     || die "could not detect the consumer pod CIDR (set POD_CIDR in this script)"
    [[ -n "$SERVICE_CIDR" ]] || die "could not detect the consumer service CIDR (set SERVICE_CIDR in this script)"
    note "pod CIDR:     $POD_CIDR"
    note "service CIDR: $SERVICE_CIDR"
    liqoctl install --cluster-id "$CONSUMER_CLUSTER_ID" \
        --pod-cidr "$POD_CIDR" --service-cidr "$SERVICE_CIDR"
fi

# ===== (7) peering =====
clear_stale_provider_state
step "peering the clusters"
if kubectl get node "$CLUSTER_ID" >/dev/null 2>&1; then
    note "virtual node $CLUSTER_ID already present, skipping peering"
else
    # A recreated provider VM leaves a stale nonce secret behind, which makes
    # peering fail at the authentication step. Always drop it before peering.
    kubectl delete secret liqo-signed-nonce -n "$TENANT_NS" --ignore-not-found >/dev/null 2>&1 || true
    # With --gpu, negotiate the GPU into the peering quota up front. The
    # quota is enforced twice (scheduler + the provider's ShadowPod webhook)
    # and the webhook rejects reflected pods asking for a resource the quota
    # does not list ("... quota limit not found for this peering"). Keys not
    # listed here still get the provider's default quota values.
    if $GPU; then
        liqoctl peer --remote-kubeconfig "$OUT" \
            --resource="nvidia.com/gpu=${GPU_COUNT}"
    else
        liqoctl peer --remote-kubeconfig "$OUT"
    fi
    wait_for_virtual_node
fi

# ===== (8) namespace offloading =====
step "offloading namespaces"
offload_namespace kubeflow --namespace-mapping-strategy EnforceSameName
offload_namespace mlflow --namespace-mapping-strategy EnforceSameName \
    --pod-offloading-strategy Local
if [[ -z "$WITH_INFERENCE" ]]; then
    # Auto: the demo pipeline's inference step calls the Istio ingress gateway,
    # which pods on the provider can only resolve when istio-system is mirrored
    # too. Detect KServe so the default demo works end to end.
    if kubectl get crd inferenceservices.serving.kserve.io >/dev/null 2>&1; then
        WITH_INFERENCE=true
        note "KServe detected: offloading istio-system for the inference step (--no-inference to skip)"
    else
        WITH_INFERENCE=false
    fi
fi
if $WITH_INFERENCE; then
    offload_namespace istio-system --namespace-mapping-strategy EnforceSameName \
        --pod-offloading-strategy Local
fi

# ===== (9) GPU extras =====
if $GPU; then
    step "advertising the provider GPU through Liqo"
    # Liqo does not automatically advertise GPUs; the peering quota must list
    # nvidia.com/gpu. That quota is negotiated in the ResourceSlice
    # (spec.resources -> status.resources) and mirrored into the VirtualNode's
    # resourceQuota and the provider-side Quota that the ShadowPod webhook
    # enforces. Patch the ResourceSlice (the source of truth): patching only
    # the VirtualNode is reverted by its controller and still leaves the
    # webhook rejecting GPU pods. The peering above already requests the GPU
    # via 'liqoctl peer --resource'; this patch covers re-runs on an
    # already-peered cluster. (Bare 'resourceslice' resolves to the unrelated
    # Kubernetes DRA ResourceSlice, hence the full group name.)
    for _ in $(seq 1 24); do
        kubectl get resourceslices.authentication.liqo.io "$CLUSTER_ID" -n "$TENANT_NS" >/dev/null 2>&1 && break
        sleep 5
    done
    kubectl get resourceslices.authentication.liqo.io "$CLUSTER_ID" -n "$TENANT_NS" >/dev/null 2>&1 \
        || die "ResourceSlice $CLUSTER_ID not found in $TENANT_NS"
    kubectl patch resourceslices.authentication.liqo.io "$CLUSTER_ID" -n "$TENANT_NS" --type=merge \
        -p "{\"spec\":{\"resources\":{\"nvidia.com/gpu\":\"${GPU_COUNT}\"}}}"
    kubectl label node "$CLUSTER_ID" nvidia.com/gpu=true --overwrite
    # GPU pods run with runtimeClassName: nvidia so the provider's containerd
    # injects the driver libraries (without it torch cannot see the GPU -
    # verified on k3s). Pods are admitted on the consumer before Liqo
    # reflects them, and the consumer rejects pods naming a RuntimeClass it
    # does not have - so create a stub here as well. The stub is never
    # executed on the consumer; the pod only runs on the provider node.
    kubectl apply -f - >/dev/null <<EOF
apiVersion: node.k8s.io/v1
kind: RuntimeClass
metadata:
  name: nvidia
handler: nvidia
EOF
    # The virtual-kubelet propagates the quota to the node's allocatable with
    # a short delay; wait for it so the setup ends in a verified state.
    for _ in $(seq 1 12); do
        kubectl get node "$CLUSTER_ID" -o jsonpath='{.status.allocatable}' \
            | grep -q 'nvidia.com/gpu' && advertised=true && break
        sleep 5
    done
    if ${advertised:-false}; then
        note "${CLUSTER_ID} now advertises nvidia.com/gpu=${GPU_COUNT}"
    else
        die "node ${CLUSTER_ID} does not advertise nvidia.com/gpu after 60s (check the virtual-kubelet pod in $TENANT_NS)"
    fi
fi

# ===== done =====
echo
log "=== multi-cloud setup complete ==="
kubectl get nodes -o wide
echo
note "run the demo pipeline as usual; pods in kubeflow can now schedule onto ${CLUSTER_ID}"
note "verify peering with: liqoctl info"
note "disconnect with:     ${SCRIPT_DIR}/liqo-cleanup.sh"
if [[ "$NEW_PROVIDER" == 1 ]]; then
    note "the provider VM ${PROVIDED_VM} was provisioned on Verda; when done: ${SCRIPT_DIR}/liqo-cleanup.sh --delete-vm"
fi
note "re-run this script any time; completed steps are skipped"
