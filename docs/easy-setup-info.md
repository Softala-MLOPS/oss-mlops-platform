# Setup Script Reference

Flags, defaults and the Verda CLI commands that produce valid values. For the
setup walkthrough, start with [multicloud.md](./multicloud.md).

Related:  
[multicloud.md](./multicloud.md) (main guide and setup walkthrough)  
[provider-manager.md](./provider-manager.md) (automated provider lifecycle)  
[multi-cloud-setup.md](./multi-cloud-setup.md) (the same setup done by hand)  
[verda-instance-setup.md](./verda-instance-setup.md) (provider VM in the web console)

## multicloud-setup.sh

[`../tools/multicloud-setup.sh`](../tools/multicloud-setup.sh) provisions (or
connects to) the provider VM, bootstraps k3s + Liqo on it and peers it with the
consumer. Every step is safe to re-run: the VM is reused by hostname, the
provider bootstrap is idempotent, and a matching Liqo version exits immediately.

```
./multicloud-setup.sh [verda-public-ip] [options]
```

- With a public IP: connect to an already provisioned Verda VM.
- Without: the VM is provisioned through the Verda API, which needs Cloud API
  credentials (`verda auth login`). Billing starts when the instance is created
  and continues until it is deleted.
- All options and defaults: `./multicloud-setup.sh --help`.

| Flag | Meaning |
| ---- | ------- |
| `--gpu` | provider has a GPU (installs the NVIDIA toolkit, patches Liqo) |
| `--no-inference` | skip offloading `istio-system` (auto-enabled when KServe is detected; needed by the KServe inference step) |
| `--with-inference` | force the `istio-system` offload on |
| `--location CODE` | Verda location (default: first one with the type in stock) |
| `--instance-type TYPE` | Verda instance type (default: cheapest >= 4 vCPU / 16 GB) |
| `--os SLUG` | OS image (default: Ubuntu 24.04 + newest CUDA with `--gpu`, plain Ubuntu 24.04 otherwise) |
| `--hostname NAME` | instance hostname (default: `cluster-b`; reused on re-runs) |
| `--spot` | spot instance instead of on-demand (evictable) |

### Defaults

- Cheapest on-demand instance type with at least 4 vCPU / 16 GB (`CPU_COUNT`,
  `MEM_GB`), in the first location that has the type in stock.
- 50 GB OS volume, Ubuntu 24.04 + the newest CUDA version available for the
  type with `--gpu` (the plain image, not the Docker variant), or plain Ubuntu
  24.04 without CUDA otherwise - matching
  [verda-instance-setup.md](./verda-instance-setup.md).
- Hostname `cluster-b`, reused on re-runs (the instance is looked up by it).
- The consumer's SSH public key is registered on Verda automatically.
  [`configure.sh`](../tools/configure.sh) offers to generate an ed25519 keypair
  (no passphrase, so unattended activation works) when `~/.ssh` has none.

All of these live in `tools/multicloud.conf`; precedence is
`built-in defaults < tools/multicloud.conf < environment < CLI flags`.

### Finding valid values

The values to pass come from three `verda` CLI commands (installed by
`consumer-setup.sh`):

| Flag | Find valid values with |
| ---- | ---------------------- |
| `--instance-type` | `verda instance-types` (add `--gpu` for GPU types) |
| `--location` | `verda availability` (add `--spot` when using `--spot`) |
| `--os` | `verda images --type TYPE` |

Spot and on-demand have **separate stock lists**, and a type can be in stock in
only one of them at a time. Check with the variant matching the `--spot` flag
you pass. The script prints the values it picks when it provisions, so the
easiest start is to run it once and adjust from there.

Examples:

```
./multicloud-setup.sh --instance-type CPU.4V.16G --location FIN-01
./multicloud-setup.sh --instance-type 1V100.4V --spot --gpu
```

## consumer-setup.sh

[`../tools/consumer-setup.sh`](../tools/consumer-setup.sh) installs the
consumer-side parts on the cPouta machine: `jq`, the Verda CLI, `liqoctl` at
the shared Liqo version (replacing a stale client such as 1.0.1, which breaks
against a 1.2.0 server with a confusing error), Liqo on the consumer cluster
with auto-detected CIDRs, and the offload admission policy that lets a GPU pod
wait for a provider that does not exist yet. It is idempotent and can be re-run
at any time:

```
./consumer-setup.sh            # install or repair
./consumer-setup.sh --check    # verify only (used by multicloud-setup.sh)
./consumer-setup.sh --force    # reinstall even when the version matches
```

`multicloud-setup.sh` never installs local tools: if this installation is
missing or out of date it stops with instructions before creating a billable
VM. `configure.sh` runs it as its first question.

## configure.sh

[`../tools/configure.sh`](../tools/configure.sh) asks the organizer-facing
questions (consumer installation, Verda API credentials, provider kind,
billing, automatic activation, idle teardown, `MAX_PROVIDERS`) and writes every
answer plus all developer-facing defaults to `tools/multicloud.conf`. Re-running
is safe; the file is regenerated.

- `--advanced` also walks the developer-facing settings.
- `--non-interactive` writes defaults/previous values without asking.
- `--file PATH` writes to a different config file.

Verda API credentials are never written to the config: they live via
`verda auth login` or `VERDA_CLIENT_ID`/`VERDA_CLIENT_SECRET`. The config file
is gitignored (it is per instance).

## Teardown

| Command | Effect |
| ------- | ------ |
| `./liqo-cleanup.sh` | unpeer and remove the Liqo state; the VM keeps running and billing |
| `./liqo-cleanup.sh --shutdown-vm` | also power the VM off (it keeps billing!) |
| `./liqo-cleanup.sh --delete-vm` | also delete the VM and its volumes - the only way to stop Verda billing |
| `./mcctl.sh teardown delete-vm` | the same teardown through the manager, without ending the session |
