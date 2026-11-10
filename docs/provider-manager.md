# Provider Manager (`multicloud-manager.sh` + `mcctl.sh`)

Related:
[multicloud-setup.sh](../tools/multicloud-setup.sh) (activation does the provisioning/peering)
[liqo-cleanup.sh](../tools/liqo-cleanup.sh) (teardown does the unpeering/deleting)
[easy-setup-info.md](./easy-setup-info.md)

## Goal

Replace the "run several separate scripts by hand, at the right time" workflow
with **one long-running manager** that is started before a session and stopped
after one. In between it keeps the provider VM in the desired shape
automatically, with every consequential decision taken from
`tools/multicloud.conf` - participants only submit jobs; what may be created,
how much may exist and when things are torn down are organizer settings.

The manager does not reinstate VMware management logic: activation is literally
"run `multicloud-setup.sh`" (idempotent: reuses the VM by hostname, starts it
if powered off, peers and re-offloads) and teardown is "run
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
powered off), `READY` (peered, no active pods), `BUSY` (active pods),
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

### Anti-loop bookkeeping (the ledger)

Every demand that triggers an activation is recorded in `state.json`
(`ledger`): which pods wanted capacity and which VM answered them. If, after
`STABILIZE_SEC`, that demand is *still* unschedulable, it is marked
**suppressed** - the configured provider type demonstrably cannot serve it,
so it stops counting as demand. This is what prevents the classic
create/delete ping-pong caused by a too-large request (e.g. a pod asking for
more GPUs than any configured VM has). `mcctl demand clear` removes
suppressed entries, which lets them count as demand again. Suppressed pods do
NOT keep a VM from being torn down when idle - otherwise an unsatisfiable
request would keep an idle VM billed forever.

### Cooldown: right after deletion, a small delay

After ANY teardown (automatic idle teardown or manual `mcctl teardown`),
auto-activation is paused for `TEARDOWN_COOLDOWN_SEC` (seconds, so the delay
after a manual delete can be tuned small without losing loop protection,
which comes from the ledger, not the cooldown). Manual `mcctl demand` bypasses
cooldowns and `AUTO_CREATE`, never `MAX_PROVIDERS`.

### Busy VMs are never torn down

The idle teardown only fires after `MONITOR_IDLE_MINUTES` of zero
Running/Pending pods on the provider. A provider running jobs stays `BUSY`
and untouched by the timer, so jobs only ever see the VM disappear because of
inactivity (or an explicit manual teardown).

## Monitoring off

`MONITOR_ENABLED=false` changes exactly one thing: the automatic idle teardown
never fires. The manager still tracks the lifecycle and shows billing
warnings in `mcctl status` (idle time, dormant VM), everything else including
manual verbs and the guaranteed end state at `mcctl stop` (`END_ACTION`)
keeps working. The standalone `tools/monitor-verda-activity.sh` remains
available unchanged for setups without the manager.

## Usage

```bash
# one-time configuration (asked: AUTO_CREATE, monitor, MAX_PROVIDERS, ...)
tools/configure.sh                 # writes tools/multicloud.conf

mcctl start                        # spawn the manager (verifies prerequisites)
mcctl status                       # state, ledger, cooldowns, billing warnings
mcctl demand                       # manual activation (always allowed)
mcctl demand clear                 # reset suppressed demand
mcctl teardown delete-vm           # unpeer + delete now (power-off | unpeer)
mcctl log 100                      # tail the manager log (-f to follow)
mcctl stop                         # final teardown per END_ACTION / flag followed by exit
mcctl stop --delete-vm             # e.g. delete-vm | power-off | unpeer | nothing
```

`start` is one-shot and non-interactive; participants never touch it. When
`END_ACTION=ask` (default), `mcctl stop` without flags asks which final VM
action to take (recommended: delete-vm, the only action that stops Verda
billing).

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
| `END_ACTION` | ask | final VM action for `mcctl stop` |
| `STATE_DIR` | `~/.local/state/mlops-multicloud` | created on start; not prompted anywhere (writable by non-root; `XDG_STATE_HOME` is honored) |

All durations are seconds. Environment variables override the config, as
usual (`built-in defaults < config < environment < per-run flags`).

## Files

```
$STATE_DIR/                (default: ~/.local/state/mlops-multicloud -
                            writable without root; /var/run is not an option
                            on cPouta consumers)
  state.json      lifecycle, vm record, demand ledger, current-session history (chmod 600)
  spool/*.cmd     one-line commands; written by mcctl, drained by the manager
  manager.log     daemon log; activation/teardown runs get their own
  manager.lock    flock-held singleton lock (also the "is it running?" probe)
```

`state.json` reloads from disk every tick: the manager can be killed at any
point and a fresh `mcctl start` reconciles reality (Verda listing + virtual
node + kubeconfig) into the state machine.
