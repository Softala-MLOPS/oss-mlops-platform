# Provider Manager (`multicloud-manager.sh` + `mcctl.sh`)

Related:  
[multicloud.md](./multicloud.md) (main guide and setup walkthrough)  
[multicloud-setup.sh](../tools/multicloud-setup.sh) (activation does the provisioning/peering)  
[consumer-setup.sh](../tools/consumer-setup.sh) (local consumer install required before activation)  
[liqo-cleanup.sh](../tools/liqo-cleanup.sh) (teardown does the unpeering/deleting)  
[easy-setup-info.md](./easy-setup-info.md) (script flags and defaults)

## Goal

Replace the "run several separate scripts by hand, at the right time" workflow
with **one long-running manager** that is started before a session and stopped
after one. In between it keeps the provider VM in the desired shape
automatically, with every consequential decision taken from
`tools/multicloud.conf` - participants only submit jobs; what may be created,
how much may exist and when things are torn down are organizer settings.

The manager does not reimplement provisioning or teardown: activation is
literally "run `multicloud-setup.sh`" (idempotent: reuses the VM by hostname,
starts it if powered off, peers and re-offloads) and teardown is "run
`liqo-cleanup.sh <action>`". The manager adds state, triggers and guards on top.

## Lifecycle

```
EMPTY ─── demand (persisted, allowed) ──▶ ACTIVATING ──▶ READY ◀──activity──▶ BUSY
  ▲                                        │ (reuse existing VM          │
  │                                        │  first, create only if      │ idle ≥ MONITOR_IDLE_MINUTES
  └──────── teardown(delete-vm) ──── DEACTIVATING ◀── teardown ◀─────────────┘
                                        │        (auto if MONITOR_ENABLED,
                                        ▼         manual via mcctl anytime)
                                    cooldown, then ready to re-activate
```

States (`state.json`): `EMPTY` (no VM), `DORMANT` (VM exists but unpeered /
powered off), `READY` (peered, no active pods), `BUSY` (real offloaded
workload pods running or pending on the provider's virtual node),
`ACTIVATING`, `DEACTIVATING`, `STOPPED`.

## The trigger rule: demand goes to the idle VM first

1. A VM exists but is unpeered/powered off (`DORMANT`) → start/re-peer it.
   A new VM is created **only** when no managed VM exists at all.
2. Nothing is created unless `AUTO_CREATE=true` and fewer than
   `MAX_PROVIDERS` managed instances exist on Verda (counted on the Verda
   API each activation attempt, so entries deleted outside the manager still
   count).
3. Even then, WHAT is created comes strictly from the config
   (`CREATE_KIND`, `CREATE_PRICING`, instance type/location/image, ...).
   A job only determines *when* a provider appears, never *what* appears -
   an 8-GPU request against a `1-GPU-per-VM` config still yields the
   configured 1-GPU VM.

### Demand source (pluggable)

Currently: pods in the offloaded namespaces that stay `Pending` **and**
unschedulable on the consumer for `DEMAND_GRACE_SEC` (sustained, so blips do
not fire). This is a per-pod signal today; a future per-job/pipeline detector
replaces only the `unschedulable_pods` function in the manager - the ledger,
timings and state machine are source-agnostic.

Pods created while no provider is peered lack Liqo's virtual-node toleration
(it is injected at admission time), so they can never schedule onto the
provider that their own `Pending` state triggers. `consumer-setup.sh` installs
[`../tools/offload-admission-policy.yaml`](../tools/offload-admission-policy.yaml),
which adds the toleration (and the `nvidia` runtime class) to GPU pods up
front; without it, recreate the workload once the provider is up.

### Anti-loop bookkeeping (the ledger)

Every demand that triggers an activation is recorded in `state.json`
(`ledger`): which pods wanted capacity and which VM answered them. If, after
`STABILIZE_SEC`, that demand is *still* unschedulable, it is marked
**suppressed** - the configured provider type demonstrably cannot serve it,
so it stops counting as demand. This is what prevents the classic
create/delete ping-pong caused by a too-large request (e.g. a pod asking for
more GPUs than any configured VM has). `mcctl.sh demand clear` removes
suppressed entries, which lets them count as demand again. Suppressed pods do
NOT keep a VM from being torn down when idle - otherwise an unsatisfiable
request would keep an idle VM billed forever.

### Cooldown: right after deletion, a small delay

After ANY teardown (automatic idle teardown or manual `mcctl.sh teardown`),
auto-activation is paused for `TEARDOWN_COOLDOWN_SEC` (seconds, so the delay
after a manual delete can be tuned small without losing loop protection,
which comes from the ledger, not the cooldown). Manual `mcctl.sh demand` bypasses
cooldowns and `AUTO_CREATE`, never `MAX_PROVIDERS`.

### Busy VMs are never torn down

The idle teardown only fires after `MONITOR_IDLE_MINUTES` of zero real
offloaded **workload pods**. A provider running jobs stays `BUSY` and
untouched by the timer, so jobs only ever see the VM disappear because of
inactivity (or an explicit manual teardown).

A pod counts as active only when all of these hold:

- its namespace is offloaded (Liqo `NamespaceOffloading` with phase `Ready`,
  unioned with `OFFLOAD_NAMESPACES` as a fallback);
- `spec.nodeName` is exactly the provider cluster ID;
- it is `Running` or `Pending`;
- its `status.reason` is not `OffloadingBackOff`.

The namespace restriction and the `OffloadingBackOff` exclusion matter
because Liqo also assigns system DaemonSets (`kindnet`, `kube-proxy`, ...) to
a virtual node. Those pods are `Pending` with reason `OffloadingBackOff` and
never run on the provider; counting them made an idle provider look busy
forever.

The check matches `spec.nodeName` exactly against the provider cluster ID.
It does not grep the whole `kubectl get pods -o wide` line: Liqo's own tenant
objects contain the provider ID in their namespace/name (`liqo-tenant-<id>`),
which also made an idle but correctly peered provider look busy. The
standalone `monitor-verda-activity.sh` uses the same shared rule from
`provider-activity.sh`.

If the `kubectl` pod query fails, activity is treated as **unknown**, not
idle: the manager keeps its current state, pauses the idle timer and records
a note, and the standalone monitor resets its timer. A temporarily
unreachable API therefore cannot tear down a provider that may be running
jobs.

## Monitoring off

`MONITOR_ENABLED=false` changes exactly one thing: the automatic idle teardown
never fires. The manager still tracks the lifecycle and shows billing
warnings in `mcctl.sh status` (idle time, dormant VM), everything else including
manual verbs and the guaranteed end state at `mcctl.sh stop` (`END_ACTION`)
keeps working. The standalone `tools/monitor-verda-activity.sh` remains
available unchanged for setups without the manager.

## Usage

Run from `tools/`:

```bash
# one-time configuration (asked: AUTO_CREATE, monitor, MAX_PROVIDERS, ...)
./configure.sh                     # writes tools/multicloud.conf

./mcctl.sh start                   # spawn the manager (verifies prerequisites)
./mcctl.sh status                  # state, ledger, cooldowns, billing warnings
./mcctl.sh demand                  # manual activation (always allowed)
./mcctl.sh demand clear            # reset suppressed demand
./mcctl.sh problem clear           # clear a recorded activation problem (stopped or running)
./mcctl.sh teardown delete-vm      # unpeer + delete now (power-off | unpeer)
./mcctl.sh log 100                 # tail the manager log (-f to follow)
./mcctl.sh stop                    # final teardown per END_ACTION / flag followed by exit
./mcctl.sh stop --delete-vm        # e.g. delete-vm | power-off | unpeer | nothing
```

`start` is one-shot and non-interactive; participants never touch it. When
`END_ACTION=ask` (default), `mcctl.sh stop` without flags asks which final VM
action to take (recommended: delete-vm, the only action that stops Verda
billing).

## When activation is not working (finding out WHY)

Provider VMs cannot always be created - Verda may be out of inventory in the
chosen zone, the quota may be exhausted, credentials may be wrong, or the
setup script may fail for another reason. The manager makes this visible
instead of leaving the demand pending silently:

- Every failed activation attempt is counted and the *reason is extracted
  from the setup script's own output log* into the state file
  (`last_activation_error`, `last_error_at`, `activation_failures`).
- `mcctl.sh status` shows a prominent `problem:` section while the recorded
  failure is still relevant, e.g.:

  ```
  problem:      ACTIVATION IS NOT WORKING - 3 failed attempt(s), last failure 2m30s ago
                reason: ERROR: create failed: no inventory available for zone fi-hel2 ...
                full setup output: cat ~/.local/state/mlops-multicloud/activation-20261110-....log
  ```

- `mcctl.sh log` contains the full daemon log, including the same failure
  reasons; the per-attempt output of the setup script is in
  `$STATE_DIR/activation-<timestamp>.log`.

The problem is not sticky:

- It clears automatically as soon as reconciliation sees the provider peered
  and ready (the activation clearly works now) or a new activation succeeds.
  `mcctl.sh status` does not show the problem section for a `READY`/`BUSY`
  provider even if an old state file still carries the fields.
- It also clears on a deliberate `mcctl.sh stop`, since that ends the session;
  the reason stays in the manager history/log.
- To clear it by hand after fixing the cause, run `mcctl.sh problem clear`. While
  the manager is running this goes through the command spool; when it is
  stopped, `mcctl.sh` updates `state.json` atomically itself.

Where the different failures come from:

| Symptom in `problem:` | Meaning / where it came from |
|---|---|
| `Verda API could not be contacted - cannot verify the provider slot count` | verda CLI missing/not on PATH, bad credentials, or Verda down. New VMs are NOT created in this case (the slot check protects the cap); the log in `manager.log` has the raw error. Install the local tools with `tools/consumer-setup.sh`. |
| `no inventory available` / zone errors in `reason:` | Verda has no capacity for the configured instance kind/zone/pricing (e.g. all spot GPUs taken). Fix: change `CREATE_KIND` / `CREATE_PRICING` / zone in `tools/multicloud.conf`, or wait - the manager retries automatically after a short cooldown (min 300 s per failure). |
| `no SSH public key found` in `reason:` | no usable keypair on the consumer machine. Re-run `tools/configure.sh` and accept the key generation offer, or create one with `ssh-keygen -t ed25519`; the public key is registered on Verda automatically. |
| `activation log missing or never written` | the setup script died before producing output - run `tools/multicloud-setup.sh` by hand and check `manager.log`. |

Manual `mcctl.sh demand` is an explicit activation request, not a demand *hint*:
it starts an activation on the next tick even when no unschedulable pod is
detectable (the manager's detector only sees Pending pods with the
`Unschedulable` condition in the `OFFLOAD_NAMESPACES` namespaces - workloads
that queue elsewhere, or that have not created their pods yet, are invisible
to it). It bypasses the demand-grace period, stabilization and the cooldown
(but never `MAX_PROVIDERS`), so you can force a retry at any time. If the
demand cannot be served at all, the ledger suppresses it after
`STABILIZE_SEC` (`mcctl.sh demand clear` resets).

`mcctl.sh status` shows the manager's demand ledger (`demand:` line and the
entries below it). That is the same view the manager acted on at its last
tick; there is no separate live pod scan. If it shows no waiting pods while
you know jobs are waiting, the jobs are either outside
`OFFLOAD_NAMESPACES` or not yet in a Pending/Unschedulable state - use
`mcctl.sh demand` to activate anyway.

## Configuration

Core wizard (`tools/configure.sh`): `AUTO_CREATE` (asked), plus the existing
`CREATE_*`, `MONITOR_*`, `IDLE_ACTION`, `MAX_PROVIDERS`.

Advanced wizard (`--advanced`) / config file:

| Key | Default | Meaning |
|---|---|---|
| `DEMAND_GRACE_SEC` | 60 | sustained demand before auto-activation |
| `STABILIZE_SEC` | 120 | post-activation window before suppressed-unservable check |
| `TEARDOWN_COOLDOWN_SEC` | 30 | auto-activation pause after any teardown |
| `TICK_INTERVAL_SEC` | 30 | manager reconciliation loop poll |
| `END_ACTION` | ask | final VM action for `mcctl.sh stop` |
| `STATE_DIR` | `~/.local/state/mlops-multicloud` | created on start; not prompted anywhere (writable by non-root; `XDG_STATE_HOME` is honored) |

All durations are seconds. Environment variables override the config, as
usual (`built-in defaults < config < environment < per-run flags`).

## Files

```
$STATE_DIR/                (default: ~/.local/state/mlops-multicloud -
                            writable without root; /var/run is not an option
                            on cPouta consumers)
  state.json      lifecycle, vm record, demand ledger, current-session history (chmod 600)
  spool/*.cmd     one-line commands; written by mcctl.sh, drained by the manager
  manager.log     daemon log; activation/teardown runs get their own
  manager.lock    flock-held singleton lock (also the "is it running?" probe)
```

`state.json` reloads from disk every tick: the manager can be killed at any
point and a fresh `mcctl.sh start` reconciles reality (Verda listing + virtual
node + kubeconfig) into the state machine.
