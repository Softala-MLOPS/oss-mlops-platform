# Multi-Cloud Support

The main purpose of the Multi-Cloud functionality is being able to connect a second cluster to the MLOps Platform from an external cloud provider, so that more intensive workloads that require more compute can be offloaded to that external cluster when needed (for example GPU workloads).

The external cluster is a `k3s` cluster on a [Verda](https://verda.com/) VM. The two clusters are joined by [Liqo](https://docs.liqo.io/en/v1.2.0/). The only dependency tied to the Verda provider is the usage of the [Verda CLI tool](https://docs.verda.com/developer-tools/verda-cli/) for automating VM management instead of doing it manually in the Verda web-UI. The underlying multi-cloud functionality can be made to work with any two kubernetes clusters.

## Tooling Overview

The main tool used to manage the Multi-Cloud functionality is `mcctl.sh`, which serves as a user-friendly interface for a handful of shell scripts related to VM monitoring and management. The tool is used from the machine where the main MLOps Platform Kubernetes cluster resides.

Adjacent tools:

- `configure.sh`: One-time setup wizard that writes `multicloud.conf` (VM type, idle duration before teardown, other provisioning details)
- `consumer-setup.sh`: Installs local dependencies (Verda CLI, Liqo, `liqoctl`, `jq`)
    - Included within `configure.sh` by default

Once set up, typical usage could look something like this:

```bash
./configure.sh        # once: write your desired configuration
./mcctl.sh start      # start the VM manager that waits for demand
./mcctl.sh status     # monitor lifecycle state, waiting jobs, billing warnings
./mcctl.sh demand     # spawn and connect a VM now without waiting for demand
./run-quick-demo.sh   # run your workload
./mcctl.sh stop       # end the session (deletes the VM by default)
```

The underlying scripts utilized by `mcctl.sh` include:
- `multicloud-manager.sh`: Background manager that handles VM lifecycles
- `multicloud-setup.sh`: Sets up the external VM (Liqo, k3s) and peers it with the main cluster
- `liqo-cleanup.sh`: Remove and clean up peering, optionally delete the external VM

More detailed explanations and usage options for each tool can be found at the beginning of each file or by passing the `--help` flag.

## Prerequisites

- The MLOps platform installed correctly, with Kubeflow Pipelines reachable, per the
  [install guide](https://github.com/OSS-MLOPS-PLATFORM/oss-mlops-platform/blob/main/tools/CLI-tool/Installations%2C%20setups%20and%20usage.md).
- A Verda account with API credentials (Verda console → *Credentials → Cloud API credentials*).
- An SSH keypair in `~/.ssh`; the wizard offers to create one if it is missing.

Check that your MLOps platform cluster is up and running:

```bash
kubectl get nodes
kubectl get pods -A
```

## Step 1: Configure

```bash
./configure.sh
```

The wizard numbers its questions; these are the answers for a first run:

1. Run the consumer installation now: **yes**
2. Set up Verda API credentials now: **yes**
3. Provider type: `gpu` if you need GPUs, `cpu` otherwise
4. Billing: `on-demand` (spot is cheaper but can be evicted mid-run)
5. Activate a provider automatically when jobs are pending: **yes**
6. Idle teardown: **yes**, 10 minutes, `delete-vm`
7. How many provider VMs: `1`

Re-running is safe, and flags or environment variables override the file per run.

## Step 2: Install the consumer-side pieces

Skip this if you answered yes to question 1. Otherwise:

```bash
./consumer-setup.sh
```

Check the result:

```bash
./consumer-setup.sh --check   # silent means all set
kubectl -n liqo get pods
```

Nothing is peered yet at this point: there is no `cluster-b` node.

## Step 3: Start the manager

```bash
./mcctl.sh start
```

To skip the wait for real demand, activate a provider now instead:

```bash
./mcctl.sh demand
```

`mcctl.sh` always defaults to the cheapest VM option available for your configured type to avoid unexpected billing. Specific instance types can be created manually using the `multicloud-setup.sh` tool on its own. Use `verda availability` to list currently available instances with the Verda CLI tool.

The activation and setup takes a few minutes as the provider VM provisions and installs its required tooling. `status` shows `ACTIVATING` while that happens, then `READY` (or `BUSY` while work is running). Watch it with `./mcctl.sh status` or `./mcctl.sh log -f`.

```bash
kubectl get nodes   # cluster-b, Ready
```

## Step 4: Run a demo workload

You can either run the full demo pipeline as described in the base installation of the MLOps platform (CPU workloads only), or the quick demo pipeline that comes with the Multi-Cloud tooling.

When started, `mcctl.sh` spawns a provider VM when a pod has nowhere to run. A GPU pipeline does that on its own, because a cluster without GPUs has nowhere to run the workload. CPU steps usually fit on your own cluster, so a CPU demo runs locally and no provider appears. To offload a CPU workload, run `./mcctl.sh demand`, wait for `READY` in `./mcctl.sh status`, and then start it.

Port forward the Kubeflow pipelines UI:

```bash
kubectl port-forward svc/ml-pipeline-ui -n kubeflow 8080:80
```

Run the demo based on your configuration:

```
./run-quick-demo.sh         # a stripped back, CPU only version of the full demo
./run-quick-demo.sh --gpu   # similar, but with a GPU training step
```

Progress can be monitored using `./mcctl.sh status`, by checking the Kubeflow UI, and with `kubectl get pods -A -o wide`.

Expected output from `./run-quick-demo.sh --gpu` after a successful run:

![Quick demo output: the placement report shows the GPU train step offloaded to cluster-b and confirmed on the provider](./assets/demo-output.png)

## Step 5: Stop

```bash
./mcctl.sh stop
```

Choose `delete-vm` to stop billing. `power-off` and `unpeer-only` leave the VM on the bill. To delete the VM without stopping the session, use

```bash
./mcctl.sh teardown delete-vm
```

## Troubleshooting

The manager's own view usually says what is wrong:

```bash
./mcctl.sh status   # state, waiting jobs, why the last activation failed
./mcctl.sh log -f   # the detail behind it
```

`status` also prints the path to the full setup output. Once the cause is fixed,
`./mcctl.sh problem clear` removes the recorded failure.

- **No provider appears:** the manager only reacts to pods that cannot be
  scheduled. Force one with `./mcctl.sh demand` (the manager must be running).
- **Pods stay `Pending`:** usually the GPU quota; see
  [`quick-demo.md`](quick-demo.md).

For anything else, [`provider-manager.md`](provider-manager.md) covers activation
failures and [`multi-cloud-setup.md`](multi-cloud-setup.md) covers peering by hand.

## Where to read more

- [`provider-manager.md`](provider-manager.md): states, demand detection, idle teardown, failures
- [`quick-demo.md`](quick-demo.md): the demo pipeline and its `--gpu` variant
- [`multi-cloud-setup.md`](multi-cloud-setup.md): the same setup done by hand
- [`easy-setup-info.md`](easy-setup-info.md): script flags and defaults
- [`verda-instance-setup.md`](verda-instance-setup.md): creating the VM in the web console
- [Liqo documentation](https://docs.liqo.io/en/v1.2.0/)
