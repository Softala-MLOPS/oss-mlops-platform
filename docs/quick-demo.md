# Quick Demo Pipeline: run on demand

A lightweight way to test that Liqo peering and offloading work between the
consumer (cPouta) and provider (Verda) clusters, without a git commit and
without waiting for the GitHub Actions runner and the full demo pipeline
(which takes 5-15 minutes end to end).

## Why

The current way to fully test the setup is to change something in
`workPouta/notebooks` (or `workPouta/src`), push it, and wait for the
self-hosted Actions runner to submit the full 6-step demo pipeline
(`pull_data → preprocess → train → evaluate → deploy_model → inference`).
Most of that runtime is not peering-related: the Actions round-trip, MLflow /
MinIO round-trips and the heavy KServe deploy/inference steps.

The quick demo keeps only what peering testing needs: **3 pods** in the
offloaded `kubeflow` namespace:

    pull_data → preprocess → train (light)

so a full run finishes in a few minutes, dominated by pod scheduling and
image pulls - exactly the things that change when clusters are (or are not)
peered.

## What you need (consumer VM, cPouta)

- `kubectl`, `curl`, `jq`
- Python 3 with `kfp 1.8.22` (the script reuses the interpreter when it
  already has it, otherwise it creates a cached venv in
  `<repo>/.venv-quick-demo`); the version is pinned on purpose: kfp 1.8.23+
  removed the `kfp.v2` subpackage that the component code (and the rest of
  `workPouta`) imports, so a looser `~=` pin would break on fresh installs
- A consumer cluster with Kubeflow and, for the submission, an active
  port-forward:

  ```sh
  kubectl port-forward svc/ml-pipeline-ui -n kubeflow 8080:80
  ```

- Peered cluster (set up once with [tools/multicloud-setup.sh](../tools/multicloud-setup.sh)):
  the Liqo virtual node (`cluster-b` by default) must show up in
  `kubectl get nodes`, and the `kubeflow` namespace must be offloaded - the
  setup script does both.

## Usage

From the consumer VM:

```sh
./tools/run-quick-demo.sh                # fast variant, no MLflow
./tools/run-quick-demo.sh --with-mlflow  # train step also logs to MLflow/MinIO
./tools/run-quick-demo.sh --gpu          # train step trains on the provider GPU
./tools/run-quick-demo.sh --help         # all options (data URL, run name, ...)
```

The script:

1. preflights kubectl and the KFP port-forward (fails with the exact
   `kubectl port-forward` command to run if it is not active),
2. checks the python environment (`kfp 1.8.x`, the version family the
   cluster's V2-compatible mode expects),
3. submits `pipelines.quick_demo.submit_quick` and waits for the run to
   finish, reporting the KFP run id and final status,
4. prints the **per-step placement report**:
   - the Liqo virtual node Ready state (peering health),
   - every pipeline pod of this run with its node and phase, marked
     `LOCAL` or `OFFLOADED`,
   - and, when a provider kubeconfig exists (default `~/cluster-b.yaml`, as
     saved by `multicloud-setup.sh`), a `PROVIDER` column confirming that
     the same pod is visible on the provider (Verda) k3s cluster - the
     cross-cluster proof that the pod really executed there, without
     listing the pods a second time,
5. ends with a one-line takeaway (`N/M steps offloaded via cluster-b, X
   confirmed on the provider`), warns when the virtual node was Ready but
   nothing was scheduled onto it (that usually just means the consumer had
   spare capacity; Liqo schedules opportunistically within the default pod
   offloading strategy), and exits non-zero when the run fails so it can be
   used in scripts.

Example output (placement report):

```
[13:37:46] (4/4) placement report: which cluster ran each step
[13:37:46] > virtual node cluster-b: Ready (peering up)
POD                                                       NODE                  PHASE       PLACEMENT  PROVIDER
quick-demo-pipeline-...-pull-data-...                     cluster-b             Succeeded   OFFLOADED  yes
quick-demo-pipeline-...-preprocess-...                    cluster-b             Succeeded   OFFLOADED  yes
quick-demo-pipeline-...-train-light-...                   cluster-b             Succeeded   OFFLOADED  yes
[13:37:46] === quick demo done: 3/3 steps offloaded via cluster-b, 3 confirmed on the provider ===
[13:37:46] > pipelinerun details in the KFP UI at http://localhost:8080
```

Console formatting: step banners, notes and the placement cells are colored
when stdout is a terminal (bold/cyan/magenta/red - a palette chosen to stay
readable on dark and light backgrounds alike). Piped or redirected output,
and `NO_COLOR` (https://no-color.org), fall back to plain text. The kfp
`V2_COMPATIBLE execution mode is at Beta quality` warning is silenced in
`submit_quick.py`: the mode is required by the `kfp.v2` components and
chosen on purpose, so the disclaimer would only bury the useful output.

## MLflow toggle

`packages_to_install` cannot change at runtime, so the toggle is a
*compile-time* choice made by `run-quick-demo.sh --with-mlflow`
(see `pipelines/quick_demo/pipeline.py::build_pipeline`):

- default: `train_light`, sklearn-only, no external services - fastest,
  and ideal when you only care about peering/offloading;
- `--with-mlflow`: `train_light_mlflow` also installs mlflow/boto3 and logs
  params/metrics/model to the tracking server via MinIO, like the full demo
  pipeline - use it to test MLflow connectivity from both clusters as well.

## GPU variant: training on the provider GPU

`--gpu` swaps `train_light` for `train_gpu`, which fits the same ElasticNet
model with PyTorch **on the provider's GPU** (a real CUDA workload - the log
shows `Training on GPU: <device name>` and the loss decreasing).

The step requests one GPU as a Kubernetes
[extended resource](https://kubernetes.io/docs/concepts/configuration/manage-resources-containers/#extended-resources)
(`set_gpu_limit("1")` -> `nvidia.com/gpu: 1`). The consumer has no GPU, so the
request also pins the train pod to the virtual node.

The step also runs with `runtimeClassName: nvidia`: without it the provider's
container runtime does not inject the driver libraries and torch cannot see
the GPU (verified on k3s). `submit_quick.py` injects this into the compiled
workflow and `multicloud-setup.sh --gpu` creates the `RuntimeClass` stub the
consumer's API server requires.

The image is pinned to `pytorch/pytorch:2.7.1-cuda12.8-cudnn9-runtime`. The GPU
must be in the image's compiled arch list: the older 2.4.x/cuda12.1 image has
no Blackwell (sm_120) kernels and fails at the first kernel launch. 2.7.1
covers sm_90 (H100) and sm_120.

Needs a provider from [`multicloud-setup.sh --gpu`](../tools/multicloud-setup.sh).
The script checks the virtual node advertises `nvidia.com/gpu` before
submitting and fails fast with the fix - without it the pod would just stay
`Pending`. `--gpu` and `--with-mlflow` are mutually exclusive.

Expected: `train-gpu` shows `OFFLOADED` on `cluster-b` in the placement report.

Troubleshooting:

- pod `Pending`, events show `FailedReflection ... quota limit not found for
  this peering`: the peering quota was negotiated without a GPU. It must list
  `nvidia.com/gpu` (the provider's ShadowPod webhook rejects pods asking for
  resources outside the quota). `multicloud-setup.sh --gpu` requests it at
  peering time; on an existing peering, re-run the setup script - its GPU
  step patches the quota `ResourceSlice`.
- `peering nvidia.com/gpu quota usage exceeded - free 0` on the train pod:
  finished pods of a previous run still hold the quota - Liqo's ShadowPod
  webhook does not free it for Succeeded/Failed pods.
  `run-quick-demo.sh --gpu` deletes finished quick-demo pods before
  submitting; by hand: `kubectl delete pod -n kubeflow <name>`.
- `CUDA error: no kernel image is available for execution on the device`:
  the GPU is newer than the PyTorch build's compiled archs (Blackwell sm_120
  with an old cuda12.1 image). Use a cu128 build; the pinned 2.7.1 image
  covers sm_90 and sm_120.
- pod `Pending` with `Insufficient nvidia.com/gpu`: the virtual node doesn't
  advertise the GPU. Check
  `kubectl get node cluster-b -o jsonpath='{.status.allocatable.nvidia\.com/gpu}'`.
- `CUDA is not available inside this pod`: the GPU was allocated, but the nvidia
  container runtime didn't inject the driver libraries. The pipeline sets
  `runtimeClassName: nvidia` on the train pod to prevent this; for hand-written
  pods on k3s do the same (and create a `RuntimeClass` of that name on the
  consumer).

## Files

- [`pipelines/quick_demo/components.py`](../pipelines/quick_demo/components.py)
  (pull_data / preprocess mirror `workPouta`'s components; train_light /
  train_light_mlflow / train_gpu are the three train variants)
- [`pipelines/quick_demo/pipeline.py`](../pipelines/quick_demo/pipeline.py)
  (the 3-step pipeline)
- [`pipelines/quick_demo/args.py`](../pipelines/quick_demo/args.py)
  (defaults, mirroring `workPouta`'s pipeline arguments)
- [`pipelines/quick_demo/submit_quick.py`](../pipelines/quick_demo/submit_quick.py)
  (submission + wait)
- [`tools/run-quick-demo.sh`](../tools/run-quick-demo.sh)
  (entry point: preflight, submit, wait, placement report)

## Future work: choosing which steps offload

Today the offloading of pipeline pods is fully up to Liqo's scheduling of the
offloaded namespace (default pod offloading strategy: everything may go
wherever capacity is). The idea for the next iteration is per-step control:
keep some steps on the consumer and let others run on the provider.

Each pipeline step is its own pod and each virtual node is labeled
(`liqo.io/type: virtual-node`, cluster-id `cluster-b`), so the planned hook is
per-step **node affinity**: pin a chosen step away from (or onto) the virtual
node. The steps are individually addressable in the
`pipelines/quick_demo` workflow pods, which makes the quick pipeline the
testbed for that feature once it exists.
