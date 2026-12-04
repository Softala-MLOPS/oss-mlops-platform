# Easy Multi-Cloud Setup: Info

Related:  
[multi-cloud-setup.md](./multi-cloud-setup.md) (manual reference)  
[verda-instance-setup.md](./verda-instance-setup.md)  
  
The script:  
[multicloud-setup.sh](../tools/multicloud-setup.sh)

## Goal

Replace the manual multi-cloud setup with one command and ultimately have cluster-b provision and connect itself when external compute is needed, then disappear when idle.

## Usage

```
./multicloud-setup.sh [verda-public-ip] [options]
```

- With a public IP: connect to an already provisioned Verda VM.
- Without a public IP: the VM is provisioned automatically through the Verda
  API (see below).
- All options and defaults: `./multicloud-setup.sh --help`.

### One-time configuration

Run [`tools/configure.sh`](../tools/configure.sh) once per consumer instance
before the setup scripts. Its first question is whether to run the local
consumer installation (jq, the Verda CLI, `liqoctl` and Liqo); answering yes
runs [`tools/consumer-setup.sh`](../tools/consumer-setup.sh) immediately,
before the remaining questions, so later steps can rely on the Verda CLI being
available. Whether or not that installation ran, the wizard then requires the
Verda CLI and asks whether to set up its API credentials (default yes):
answering yes runs the interactive `verda auth login` wizard (create an API
key under **Credentials > Cloud API credentials** in the Verda console, then
enter the profile name, API base URL, client ID and client secret) and verifies
the result with `verda status`. If the existing credentials already work, the
wizard keeps them and skips `verda auth login`. It then asks the organizer-facing
questions -
what kind of provider instances should be created (CPU/GPU), how they are
billed (on-demand/spot), whether an idle monitor should tear providers down
(and after how long, and how), and how many provider VMs may exist - and writes
everything, including all developer-facing defaults, to
`tools/multicloud.conf`. Every tool in `tools/` reads that file; precedence is

    built-in defaults < tools/multicloud.conf < environment < CLI flags

so any single flag or exported variable still overrides the config. Secrets
(Verda API credentials) are never written to the config, they stay via
`verda auth login` or `VERDA_CLIENT_ID`/`VERDA_CLIENT_SECRET`. The file is
gitignored (it is per instance); re-running the wizard regenerates it.

### Local consumer installation

[`tools/consumer-setup.sh`](../tools/consumer-setup.sh) installs the
consumer-side parts described in the manual guide: it checks the local
prerequisites, installs `jq` and the [Verda CLI](https://docs.verda.com/cli/)
when missing, installs `liqoctl` at the shared Liqo version (replacing a stale
client such as 1.0.1, which breaks against the 1.2.0 server with a confusing
error), and installs/upgrades Liqo on the consumer cluster with auto-detected
pod and service CIDRs. It is idempotent and can be re-run at any time:

```
./consumer-setup.sh            # install or repair
./consumer-setup.sh --check    # verify only (used by multicloud-setup.sh)
./consumer-setup.sh --force    # reinstall even when the version matches
```

> **Version source:** [tools/liqo-version.conf](../tools/liqo-version.conf) is
> the single place that sets the Liqo release for both ends. The consumer
> `liqoctl` client and consumer Liqo server, and the provider Liqo server all
> install that version. Change it there and re-run the consumer and provider
> setup; do not edit versions in individual scripts. `multicloud-setup.sh`
> re-runs the provider's version check/repair and verifies the provider Liqo
> server after fetching its kubeconfig, so a stale provider is upgraded rather
> than silently reused.

The local consumer installation is the **first** question in
`tools/configure.sh`; answering yes runs it immediately, before the rest of
the wizard. You can also run it once by hand before `multicloud-setup.sh`.
After it (or when it is skipped), the wizard stops if the Verda CLI is missing
so the local installation can be completed first. The second question offers
to configure Verda API credentials with `verda auth login`; answering no keeps
the current credentials and continues. `multicloud-setup.sh` no longer installs
consumer tools: if the local installation is missing or out of date it stops
with instructions before creating a billable provider VM.

### Provisioning the VM automatically

- Needs Verda Cloud API credentials: create them once in the Verda console
  (**Credentials > Cloud API credentials**), then either run `verda auth login`
  or export `VERDA_CLIENT_ID` / `VERDA_CLIENT_SECRET`. The Verda CLI is installed
  by `tools/consumer-setup.sh` (to `~/.local/bin`) if missing.
- Defaults: cheapest on-demand instance type with at least 4 vCPU / 16 GB, in
  the first location that has the type in stock, with a 50 GB OS volume
  running Ubuntu 24.04 + the newest CUDA version available for the type with
  `--gpu` (the plain image, not the Docker variant), or plain Ubuntu 24.04
  without CUDA otherwise (no Jupyter/PyTorch extras), matching
  [verda-instance-setup.md](./verda-instance-setup.md).
- Want a different VM? All flags are listed in `./multicloud-setup.sh --help`.
  The values to pass come from three `verda` CLI commands (installed by
  `consumer-setup.sh`):

  | Flag              | Find valid values with |
  |-------------------|------------------------|
  | `--instance-type` | `verda instance-types` (add `--gpu` for GPU types) |
  | `--location`      | `verda availability` (add `--spot` when using `--spot`) |
  | `--os`            | `verda images --type TYPE` |

  Example: `./multicloud-setup.sh --instance-type CPU.4V.16G --location FIN-01`

  Spot and on-demand have **separate stock lists**, and a type can be in stock
  in only one of them at a time (e.g. the cheap GPU type `1V100.4V` currently
  shows up in `verda availability --spot` but not in the on-demand list). Check
  with the variant matching the `--spot` flag you pass to the script.

  Example: `./multicloud-setup.sh --instance-type 1V100.4V --spot --gpu`
  (cheapest GPU provider; spot instances can be evicted by Verda)

  The script prints the values it picks when it provisions, so the easiest
  start is to run it once and adjust from there. Defaults (instance type,
  location, image, key, timeouts) live in `tools/multicloud.conf`.
- Provisioning is fully non-interactive. This is done using the [verda cli tool](https://docs.verda.com/cli/).
- The consumer's SSH public key is registered on Verda automatically. `tools/configure.sh` offers to generate an ed25519 keypair (no passphrase, so unattended activation works) when none exists; an existing key is reused. To create one manually: `ssh-keygen -t ed25519`.
- The instance is reused when you re-run the script (looked up by its hostname,
  `cluster-b` by default). Billing starts when the instance is created.

### Teardown / disconnect

- `tools/liqo-cleanup.sh` unpeers and removes the Liqo state, but **does not** delete the VM.
- `tools/liqo-cleanup.sh --delete-vm` also **deletes** the Verda VM and its
  volumes - the only way to stop Verda billing.
- `tools/liqo-cleanup.sh --shutdown-vm` just powers the VM off (it keeps
  billing!).
