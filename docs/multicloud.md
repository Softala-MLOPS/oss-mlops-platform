# Multi-Cloud Support

> **(WIP)** This doc is meant as an intro and setup guide that can ultimately be added to the oss-mlops-platform repo. Missing some charts and more detailed explanations of the architecture.

The main purpose of the Multi-Cloud functionality is to add the capability to connect a second cluster (or in the future, multiple) to the MLOps Platform from an external cloud provider, for the sake of offloading more intensive workloads that require more compute to that cluster when needed (for example GPU workloads).

In the reference environment the platform runs on a CSC [cPouta](https://docs.csc.fi/cloud/pouta/) VM, and the extra capacity comes from a `k3s` cluster on a [Verda](https://verda.com/) VM. The two clusters are joined by [Liqo](https://docs.liqo.io/en/v1.2.0/). The only dependency tied to these providers is the usage of the [Verda CLI tool](https://docs.verda.com/developer-tools/verda-cli/) for automating VM management instead of doing it manually in the Verda web-UI, but the underlying functionality can be made to work with any two kubernetes clusters.

This document explains the multi-cloud feature and how to get it running. More detailed references are linked at the end.

## Tooling Overview

The main tool is `mcctl.sh`, which is used to run a handful of shell scripts related to VM management. The tool is used from the machine where the main MLOps Platform cluster resides.

Adjacent tools:

- `configure.sh`: One-time setup wizard that writes `multicloud.conf` (VM type, idle duration before teardown + provisioning details)
- `consumer-setup.sh`: Installs local dependencies (Verda CLI, Liqo, `liqoctl`, `jq`)
    - Included as an option within `configure.sh` by default

Once set up, a typical session could look something like this:

```bash
./configure.sh        # once: write your desired configuration
./mcctl.sh start      # start the VM manager that waits for demand
./mcctl.sh status     # monitor lifecycle state, waiting jobs, billing warnings
./mcctl.sh demand     # spawn and connect a VM now without waiting for demand
./run-quick-demo.sh   # run your workload
./mcctl.sh stop       # end the session (deletes the VM by default)
```

The `mcctl.sh` tool serves as a human-friendly interface to various scripts based on the arguments passed to it:
- `multicloud-manager.sh`
- `multicloud-setup.sh`
- `liqo-cleanup.sh`
- `consumer-setup.sh`

More detailed usage options can be found by passing the `--help` flag to each tool.

## Setting up

- 📦 [How the peering works](#how-the-peering-works)
- ✅ [Before you start](#before-you-start)
- ⚙️ [Step 0: A working platform installation](#step-0-a-working-platform-installation)
- 🧭 [Step 1: Configure once](#step-1-configure-once)
- 🔧 [Step 2: Install the consumer-side pieces](#step-2-install-the-consumer-side-pieces)
- ▶️ [Step 3: Start the manager](#step-3-start-the-manager)
- 🔍 [Step 4: Check it with the quick demo](#step-4-check-it-with-the-quick-demo)
- 🚀 [Step 5: Run real work](#step-5-run-real-work)
- 🏁 [Step 6: End the session and stop billing](#step-6-end-the-session-and-stop-billing)
- 📜 [The tools, and what they are for](#the-tools-and-what-they-are-for)
- 🔥 [When something goes wrong](#when-something-goes-wrong)
- 📚 [Where to read more](#where-to-read-more)

## How the peering works

This section explains what the tools do for you. You don't need it to get
started, but it makes the output of the commands much easier to read.

![Offloading: the kubeflow namespace extends to the provider](assets/offloading.svg)

1. **The clusters are peered.** Liqo builds an encrypted tunnel (WireGuard)
   between the two, and the provider appears in the consumer as a node called
   `cluster-b`. It is not a real machine in the consumer - it is Liqo's virtual
   kubelet - but Kubernetes schedules onto it like any other node.
2. **Namespaces are extended.** Liqo only sends pods to the provider from
   namespaces that have been *offloaded*. This setup offloads `kubeflow` (where
   pipeline steps run), `mlflow` and, when KServe is present, `istio-system`.
3. **Offloaded pods keep their environment.** `mlflow` and `istio-system` are
   offloaded with the *Local* pod strategy: their pods stay on the consumer and
   only the Services are mirrored to the provider. That is why a training step
   running on the provider can still reach MLflow and MinIO by their usual
   internal DNS names and log results as if nothing happened.
4. **The scheduler chooses.** Liqo's default strategy is `LocalAndRemote`: a pod
   may run wherever there is room. A step staying on the consumer when there is
   spare capacity is normal, not a failure.
5. **GPUs are advertised explicitly.** Liqo does not report GPUs by itself, so
   the setup negotiates `nvidia.com/gpu` into the peering quota and labels the
   virtual node. GPU pods also run with `runtimeClassName: nvidia`, and a small
   admission policy on the consumer lets a GPU pod *wait* for a provider that
   does not exist yet instead of having to be recreated after it appears.

## Before you start

- [ ] **A platform installation** on a VM (8 vCPU / 32 GB / 80 GB recommended,
      Ubuntu 24.04), reachable over SSH. See
      [step 0](#step-0-a-working-platform-installation).
- [ ] **A Verda account** with Cloud API credentials
      (Verda console → *Credentials → Cloud API credentials*). The tools create
      and delete the provider VM through the Verda API.
- [ ] **An SSH keypair** on the platform machine. The public key is registered
      on Verda automatically; `configure.sh` offers to generate an ed25519
      keypair if none exists, and reuses an existing key.
- [ ] **`kubectl`, `git`, `curl`, `python3`** on the platform machine, with
      `kubectl` pointed at the platform cluster.
- [ ] **Awareness of billing.** The provider VM costs money from creation until
      deletion; powering it off does not stop billing.

You do not need to install Liqo, `liqoctl`, `jq` or the Verda CLI by hand -
[step 2](#step-2-install-the-consumer-side-pieces) does that, and the provider VM
sets itself up.

## Step 0: A working platform installation

Install the platform following the
[installation and usage guide](https://github.com/OSS-MLOPS-PLATFORM/oss-mlops-platform/blob/main/tools/CLI-tool/Installations%2C%20setups%20and%20usage.md).
The standalone Kubeflow Pipelines install, the port-forwards and (optionally) the
GitHub Actions runner are all you need from it.

The multi-cloud part does not care how pipelines are triggered. It only needs the
platform's `kubeflow` namespace to exist and pods to run there.

**Check:** the cluster is up and Kubeflow answers.

```bash
kubectl get nodes
kubectl get pods -n kubeflow
```

## Step 1: Configure once

On the platform machine:

```bash
./configure.sh
```

The wizard asks six questions and writes the answers - plus every other default
the tools need - into `multicloud.conf`. Suggested answers for a first run:

| Question | Suggested answer | Why |
|---|---|---|
| (1/6) What kind of provider? | `gpu` if you need GPUs, `cpu` otherwise | Decides which instance type gets created |
| (2/6) How is it billed? | `on-demand` | Spot is cheaper but can be evicted mid-run |
| (3/6) Activate a provider automatically when jobs are pending? | yes | This is what makes the setup hands-off |
| (4/6) Run the idle teardown? | yes, 10 minutes, `delete-vm` | Stops billing when the provider is no longer used |
| (5/6) How many provider VMs at once? | `1` | The current scripts peer exactly one provider |
| (6/6) Run the local consumer installation now? | yes | Does [step 2](#step-2-install-the-consumer-side-pieces) for you |

Run it once per consumer instance; re-running regenerates the file. Settings can
still be overridden per run with environment variables or flags - the precedence
is `defaults < multicloud.conf < environment < CLI flags`.

## Step 2: Install the consumer-side pieces

If you answered *yes* to question 6 in the wizard, this already happened.
Otherwise run it now, and re-run it whenever something looks out of date:

```bash
./consumer-setup.sh
```

It installs `jq`, the Verda CLI and `liqoctl`, installs (or upgrades) Liqo on the
consumer cluster with the right pod/service CIDRs, and installs the GPU offload
admission policy. It is idempotent, so running it twice is harmless.

Then log in to Verda once, so the tools can reach the API without prompting:

```bash
verda auth login
```

**Check:**

```bash
./consumer-setup.sh --check   # silent success means everything is in place
kubectl -n liqo get pods      # Liqo is running on the consumer
```

At this point the consumer is ready but nothing is peered - there is no
`cluster-b` node yet.

## Step 3: Start the manager

```bash
./mcctl.sh start
```

`start` checks the prerequisites and then runs in the background for the rest of
your session. It does not create the VM immediately: it waits until pods in the
offloaded namespaces have been unschedulable long enough to be real demand, then
creates the provider, waits for it to boot, peers it, offloads the namespaces, and
re-checks the result every 30 seconds.

If you don't want to wait for demand, ask for a provider directly:

```bash
./mcctl.sh demand
```

Watch it happen:

```bash
./mcctl.sh status     # lifecycle state, waiting jobs, billing warnings
./mcctl.sh log 50     # tail the manager log (-f to follow)
```

The first activation takes several minutes - the VM boots, installs `k3s` and
Liqo, and only then can the tunnel come up. `status` shows `ACTIVATING` while that
happens, and `READY` (or `BUSY`, when work is running) afterwards.

**Check:** the manager is running and the virtual node exists.

```bash
kubectl get nodes      # cluster-b is listed and Ready
liqoctl info           # the other cluster appears under Active Peerings
```

## Step 4: Check it with the quick demo

The quick demo is a three-step pipeline (pull data → preprocess → train) that
exists only to test peering and offloading. It finishes in a few minutes, unlike
the full demo pipeline, and it needs no git commit and no Actions runner.

Forward the Kubeflow UI in one terminal (it is also where you can watch the run):

```bash
kubectl port-forward svc/ml-pipeline-ui -n kubeflow 8080:80
```

Run the demo in another:

```bash
./run-quick-demo.sh           # CPU provider
./run-quick-demo.sh --gpu     # GPU provider: trains on the provider's GPU
```

It ends with a placement report saying which cluster ran each step:

```
POD                                        NODE       PHASE      PLACEMENT  PROVIDER
quick-demo-...-pull-data-...               cluster-b  Succeeded  OFFLOADED  yes
quick-demo-...-preprocess-...              cluster-b  Succeeded  OFFLOADED  yes
quick-demo-...-train-light-...             cluster-b  Succeeded  OFFLOADED  yes
=== quick demo done: 3/3 steps offloaded via cluster-b, 3 confirmed on the provider ===
```

`OFFLOADED` means the pod ran on the virtual node, and `PROVIDER: yes` means the
same pod was found on the provider cluster - the actual proof that it executed
there. Seeing `LOCAL` for some steps is normal when the consumer had room.

## Step 5: Run real work

Nothing special is needed here. Trigger a pipeline the way you normally do -
commit to the working repository and let the runner submit it, or run the demo
notebook - and the steps will be placed by Liqo:

- they run on the consumer when it has capacity,
- they run on the provider when it does not,
- and when a step cannot be scheduled at all, its Pending state is what makes the
  manager bring up a provider in the first place.

To see where things landed:

```bash
kubectl get pods -n kubeflow -o wide      # NODE column shows cluster-b for offloaded pods
```

The only workload that needs a provider GPU is a pod that requests
`nvidia.com/gpu`, such as the `--gpu` variant of the quick demo.

## Step 6: End the session and stop billing

```bash
./mcctl.sh stop
```

By default this asks what to do with the VM (or follows `END_ACTION` in the
config) and then shuts the manager down. The difference between the options
matters:

| Action | Unpeered | VM still exists | Still billing |
|---|---|---|---|
| `delete-vm` (recommended) | yes | no | no |
| `power-off` | yes | yes, powered off | **yes** |
| `unpeer-only` | yes | yes, running | **yes** |

Deleting the VM is the only way to stop paying. If you need to free the provider
mid-session without ending it, use `./mcctl.sh teardown delete-vm`; if you are
unsure whether something is still around, `./mcctl.sh status` reports idle time
and billing warnings, and the Verda console is always the ground truth.

## The tools, and what they are for

The multi-cloud tooling splits into the tools used in the workflow above and the
older manual ones that remain for reference and for when something needs fixing
by hand.

| Tool | Used in | What it does |
|---|---|---|
| `configure.sh` | step 1 | One-time wizard; writes `multicloud.conf` |
| `consumer-setup.sh` | step 2 | Local install (jq, Verda CLI, `liqoctl`) + Liqo on the consumer |
| `mcctl.sh` | steps 3 and 6 | The control interface: `start`, `status`, `log`, `demand`, `teardown`, `stop` |
| `multicloud-manager.sh` | behind `mcctl` | The long-running manager; decides when to create, keep or delete the provider |
| `run-quick-demo.sh` | step 4 | Submits the quick demo pipeline and reports where each step ran |
| `liqo-version.conf` | always | The single place that sets the Liqo version for both ends |

Manual fallbacks, for when you want to do a step yourself or the manager is not the
right tool (these predate `mcctl` and are documented in more detail in the older
guides):

| Tool | What it does |
|---|---|
| `multicloud-setup.sh` | Creates and peers the provider once, in the foreground; what the manager runs internally |
| `cluster-setup-verda.sh` | The provider VM bootstrap (k3s, `liqoctl`, Liqo); also usable as a Verda startup script |
| `liqo-cleanup.sh` | Unpeers (and optionally powers off or deletes the VM) without the manager |
| `monitor-verda-activity.sh` | Standalone idle monitor for setups that do not run the manager |

## When something goes wrong

| Symptom | Likely cause and fix |
|---|---|
| `mcctl status` reports `ACTIVATION IS NOT WORKING` with `no inventory available` | Verda has no capacity for the configured type/zone/pricing. Change `CREATE_KIND` / `CREATE_PRICING` in `multicloud.conf`, or wait - the manager retries. |
| `mcctl status` still shows waiting jobs but nothing happens | The pods are outside the offloaded namespaces, or not yet `Pending`/`Unschedulable`. Use `./mcctl.sh demand` to activate anyway. |
| Pods stay `Pending` with `FailedReflection ... quota limit not found` | The peering has no GPU quota. Re-run `./multicloud-setup.sh --gpu`. |
| Pods stay `Pending` with `quota usage exceeded - free 0` | Finished pods from an earlier run still hold the GPU. `run-quick-demo.sh --gpu` cleans these up; by hand: `kubectl delete pod -n kubeflow <name>`. |
| Peering fails on the nonce step after the provider VM was recreated | Stale peering state. `kubectl delete secret liqo-signed-nonce -n liqo-tenant-cluster-b`, then retry. |
| A Liqo command fails with a confusing version error | A stale `liqoctl` client. `./consumer-setup.sh --force` reinstalls the pinned version. |
| Virtual node is `Ready` but every step ran locally | The consumer had spare capacity. Not an error. |
| Pipeline fails at `deploy-model` on a second run | A stale InferenceService. `kubectl -n kserve-inference delete isvc wine-quality`, then re-trigger. |
| `kubectl --kubeconfig ~/cluster-b.yaml` cannot reach the provider | The kubeconfig points at an old IP (recreated VM). Re-run `./multicloud-setup.sh`. |

When the table is not enough: `./mcctl.sh log 200` for the manager, the
per-attempt setup output in `~/.local/state/mlops-multicloud/`, and the setup
scripts' own output for the provider bootstrap.

## Where to read more

| Document | What it covers |
|---|---|
| [`provider-manager.md`](provider-manager.md) | The manager in detail: states, demand detection, idle teardown, failure reporting |
| [`quick-demo.md`](quick-demo.md) | The demo pipeline, the `--gpu` variant and its troubleshooting |
| [`multi-cloud-setup.md`](multi-cloud-setup.md) | The same setup done by hand - useful for understanding what the scripts automate |
| [`easy-setup-info.md`](easy-setup-info.md) | Flags and defaults of the setup script, provisioning and teardown |
| [`verda-instance-setup.md`](verda-instance-setup.md) | Creating the provider VM manually in the Verda web console |
| [Liqo documentation](https://docs.liqo.io/en/v1.2.0/) | The technology doing the cross-cluster work |

The manual guides were written before `mcctl` existed and still describe running
things by hand. That makes them the best explanation of the underlying steps, and
the place to look when the manager reports a problem.
