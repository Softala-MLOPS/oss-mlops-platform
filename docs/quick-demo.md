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
./tools/run-quick-demo.sh --help         # all options (data URL, run name, ...)
```

The script:

1. preflights kubectl and the KFP port-forward (fails with the exact
   `kubectl port-forward` command to run if it is not active),
2. checks the python environment (`kfp~=1.8.14`, same version family the
   cluster's V2-compatible mode expects),
3. submits `pipelines.quick_demo.submit_quick` and waits for the run to
   finish, reporting the KFP run id and final status,
4. prints the **per-step placement report**:
   - every pipeline pod of this run with its node and phase, marked
     `LOCAL` or `OFFLOADED (cluster-b)`,
   - the Liqo virtual node Ready state (peering health),
   - when a provider kubeconfig exists (default `~/cluster-b.yaml`, as saved
     by `multicloud-setup.sh`): the same pods as seen from the provider
     (Verda) k3s cluster - the proof that the pods actually execute there,
5. warns when the virtual node was Ready but nothing was scheduled onto it
   (that usually just means the consumer had spare capacity; Liqo schedules
   opportunistically within the default pod offloading strategy), and exits
   non-zero when the run fails so it can be used in scripts.

Example output (per-step table):

```
POD                                                            NODE                  PHASE       PLACEMENT
quick-demo-pipeline-...-pull-data-...                          kind-mlops-platform   Succeeded   LOCAL
quick-demo-pipeline-...-preprocess-...                         cluster-b             Succeeded   OFFLOADED
quick-demo-pipeline-...-train-light-...                        cluster-b             Succeeded   OFFLOADED
```

## MLflow toggle

`packages_to_install` cannot change at runtime, so the toggle is a
*compile-time* choice made by `run-quick-demo.sh --with-mlflow`
(see `pipelines/quick_demo/pipeline.py::build_pipeline`):

- default: `train_light`, sklearn-only, no external services - fastest,
  and ideal when you only care about peering/offloading;
- `--with-mlflow`: `train_light_mlflow` also installs mlflow/boto3 and logs
  params/metrics/model to the tracking server via MinIO, like the full demo
  pipeline - use it to test MLflow connectivity from both clusters as well.

## Files

- [`pipelines/quick_demo/components.py`](../pipelines/quick_demo/components.py)
  (pull_data / preprocess mirror `workPouta`'s components; train_light /
  train_light_mlflow are the two train variants)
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
