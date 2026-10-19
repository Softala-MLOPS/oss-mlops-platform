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
./multicloud-setup.sh <verda-public-ip> [--gpu] [--with-inference]
```

- `--gpu` & `--with-inference` are optional. More details in the header of the script.
- Pass a public IP to connect to an already provisioned Verda VM.

### Provisioning the VM automatically

```
./multicloud-setup.sh            # no public IP -> the VM is provisioned via the Verda API
```

- Needs Verda Cloud API credentials: create them once in the Verda console
  (**Credentials > Cloud API credentials**), then either run `verda auth login`
  or export `VERDA_CLIENT_ID` / `VERDA_CLIENT_SECRET`. The Verda CLI is installed
  automatically to `~/.local/bin` if missing.
- Defaults: cheapest on-demand instance type with at least 4 vCPU / 16 GB, in
  the first location that has the type in stock, with a 50 GB OS volume running
  Ubuntu 24.04 + the newest CUDA version (no Jupyter/PyTorch extras), matching
  [verda-instance-setup.md](./verda-instance-setup.md).
- Want a different VM? Pass `--instance-type`, `--location`, `--os`,
  `--hostname` or `--spot` (see `--help`), or edit the **what to provision**
  block at the top of the script.
- Provisioning is fully non-interactive - no wizard, no web console needed.
- The consumer's SSH public key is registered on Verda automatically (no manual
  key adding, unlike the manual flow below).
- The instance is reused when you re-run the script (looked up by its hostname,
  `cluster-b` by default). Billing starts when the instance is created.

### Teardown / disconnect

- `tools/liqo-cleanup.sh` unpeers and removes the Liqo state (as before).
- `tools/liqo-cleanup.sh --delete-vm` also **deletes** the Verda VM and its
  volumes - the only way to stop Verda billing.
- `tools/liqo-cleanup.sh --shutdown-vm` just powers the VM off (it keeps
  billing!).
- `tools/monitor-verda-activity.sh` periodically checks for idle pods and runs
  the cleanup script (run it from cron/systemd timer).
