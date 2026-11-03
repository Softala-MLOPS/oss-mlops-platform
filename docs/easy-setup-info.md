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
before the setup scripts. It asks a handful of organizer-facing questions -
what kind of provider instances should be created (CPU/GPU), how they are
billed (on-demand/spot), whether an idle monitor should tear providers down
(and after how long, and how), how many provider VMs may exist and whether
the consumer platform install should run - and writes everything, including
all developer-facing defaults, to `tools/multicloud.conf`. Every tool in
`tools/` reads that file; precedence is

    built-in defaults < tools/multicloud.conf < environment < CLI flags

so any single flag or exported variable still overrides the config. Secrets
(Verda API credentials) are never written to the config, they stay via
`verda auth login` or `VERDA_CLIENT_ID`/`VERDA_CLIENT_SECRET`. The file is
gitignored (it is per instance); re-running the wizard regenerates it.

### Provisioning the VM automatically

- Needs Verda Cloud API credentials: create them once in the Verda console
  (**Credentials > Cloud API credentials**), then either run `verda auth login`
  or export `VERDA_CLIENT_ID` / `VERDA_CLIENT_SECRET`. The Verda CLI is installed
  automatically to `~/.local/bin` if missing.
- Defaults: cheapest on-demand instance type with at least 4 vCPU / 16 GB, in
  the first location that has the type in stock, with a 50 GB OS volume running
  Ubuntu 24.04 + the newest CUDA version (no Jupyter/PyTorch extras), matching
  [verda-instance-setup.md](./verda-instance-setup.md).
- Want a different VM? All flags are listed in `./multicloud-setup.sh --help`.
  The values to pass come from three `verda` CLI commands (installed on the
  first run):

  | Flag              | Find valid values with |
  |-------------------|------------------------|
  | `--instance-type` | `verda instance-types` |
  | `--location`      | `verda availability`   |
  | `--os`            | `verda images`         |

  Example: `./multicloud-setup.sh --instance-type CPU.4V.16G --location FIN-01`

  The script prints the values it picks when it provisions, so the easiest
  start is to run it once and adjust from there. Defaults (instance type,
  location, image, key, timeouts) live in `tools/multicloud.conf`.
- Provisioning is fully non-interactive. This is done using the [verda cli tool](https://docs.verda.com/cli/).
- The consumer's SSH public key is registered on Verda automatically. You may need to create a keypair first with `ssh-keygen` if you don't have one.
- The instance is reused when you re-run the script (looked up by its hostname,
  `cluster-b` by default). Billing starts when the instance is created.

### Teardown / disconnect

- `tools/liqo-cleanup.sh` unpeers and removes the Liqo state, but **does not** delete the VM.
- `tools/liqo-cleanup.sh --delete-vm` also **deletes** the Verda VM and its
  volumes - the only way to stop Verda billing.
- `tools/liqo-cleanup.sh --shutdown-vm` just powers the VM off (it keeps
  billing!).
