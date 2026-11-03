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

### Provisioning the VM automatically

- Needs Verda Cloud API credentials: create them once in the Verda console
  (**Credentials > Cloud API credentials**), then either run `verda auth login`
  or export `VERDA_CLIENT_ID` / `VERDA_CLIENT_SECRET`. The Verda CLI is installed
  automatically to `~/.local/bin` if missing.
- Defaults: cheapest on-demand instance type with at least 4 vCPU / 16 GB, in
  the first location that has the type in stock, with a 50 GB OS volume
  running Ubuntu 24.04 + the newest CUDA version available for the type with
  `--gpu` (the plain image, not the Docker variant), or plain Ubuntu 24.04
  without CUDA otherwise (no Jupyter/PyTorch extras), matching
  [verda-instance-setup.md](./verda-instance-setup.md).
- Want a different VM? All flags are listed in `./multicloud-setup.sh --help`.
  The values to pass come from three `verda` CLI commands (installed on the
  first run):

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
  start is to run it once and adjust from there. You can also change the
  defaults in the **what to provision** block at the top of the script.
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
