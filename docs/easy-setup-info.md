# Easy Multi-Cloud Setup: Info

Related:  
[multi-cloud-setup.md](./multi-cloud-setup.md) (manual reference)  
[verda-instance-setup.md](./verda-instance-setup.md)  

## Goal

Replace the manual multi-cloud setup with one command and ultimately have cluster-b provision and connect itself when external compute is needed, then disappear when idle.

## Usage

```
./multicloud-setup.sh <verda-public-ip> [--gpu] [--with-inference]
```

- `--gpu` & `--with-inference` are optional. More details in the header of the script.
- The script currently requires creating the Verda VM first through the Verda web UI. The next step is to automate this as well.
- **IMPORTANT:** you must add the SSH public key of the cPouta VM you're running the script from during Verda instance creation. This should be in `~/.ssh`. You can generate a keypair with `ssh-keygen` if you don't have one.

## Planned

1. **Connect (done)**: `tools/multicloud-setup.sh`, run on cPouta: bootstraps the Verda VM over SSH (`cluster-setup-verda.sh`, skipped if already done), pulls `cluster-b.yaml`, installs Liqo on the consumer, peers (stale-nonce safe), offloads `kubeflow` + `mlflow` (`istio-system` with `--with-inference`), GPU extras with `--gpu`. Idempotent: safe to re-run after any failure or VM recreation.
2. **Provision**: add `--provision` to create/delete the Verda VM via the Verda CLI (`verda vm create --from template --wait`, startup script = `cluster-setup-verda.sh`). No console click-ops.
3. **On demand (end goal)**: a watcher on cPouta polls `kubeflow` for `FailedScheduling` demand, provisions and connects cluster-b, and on idle timeout tears it down (cleanup + delete VM = zero idle cost). Grows out of `monitor-verda-activity.sh` + `liqo-cleanup.sh`.
