# submit_quick.py
# Submit the quick demo pipeline to Kubeflow on the consumer (cPouta) VM and
# wait for the run to finish. Run from the repository root with:
#
#   python3 -m pipelines.quick_demo.submit_quick            # no MLflow
#   python3 -m pipelines.quick_demo.submit_quick --with-mlflow
#   python3 -m pipelines.quick_demo.submit_quick --gpu        # train on the provider GPU
#
# tools/run-quick-demo.sh is the usual entry point (it also does the
# preflight checks and prints the per-step placement report).
import argparse
import json
import os
import sys
import tempfile
import time
import warnings
from urllib.request import urlopen

import kfp
import yaml
from kfp import compiler

from pipelines.quick_demo import args as default_args
from pipelines.quick_demo.pipeline import build_pipeline

# The quick pipeline deliberately compiles in V2_COMPATIBLE mode (the kfp.v2
# components need it, see pipeline.py). On every submission kfp prints
# "V2_COMPATIBLE execution mode is at Beta quality. Some pipeline features
# may not work as expected." - that disclaimer is known-by-design, so filter
# it out here instead of pasting kfp source lines into the run output.
warnings.filterwarnings(
    "ignore", message=r"^V2_COMPATIBLE execution mode is at Beta quality\."
)

KFP_ENDPOINT = default_args.kfp_ui_url  # tools/multicloud.conf (tools/configure.sh)

# The GPU step must run under the provider's nvidia containerd runtime,
# otherwise the driver libraries are not injected and torch cannot see the
# GPU (verified on k3s: the pod starts, CUDA stays unavailable). kfp 1.8 has
# no DSL hook for runtime classes, so it is injected into the compiled
# workflow via Argo's per-template podSpecPatch (see inject_runtime_class).
GPU_STEP_TEMPLATE = "train-gpu"
GPU_RUNTIME_CLASS = "nvidia"


def inject_runtime_class(pipeline_file: str, template_name: str,
                         runtime_class: str) -> None:
    """
    Set runtimeClassName on one step of the compiled Argo workflow. Argo
    merges each template's podSpecPatch (a strategic merge patch) into the
    pod spec. The RuntimeClass object must exist on the consumer cluster
    (multicloud-setup.sh --gpu creates a stub); the pod itself only runs on
    the provider node.
    """
    with open(pipeline_file) as f:
        workflow = yaml.safe_load(f)
    templates = workflow.get("spec", {}).get("templates", [])
    matched = [t for t in templates if t.get("name") == template_name]
    if not matched:
        raise RuntimeError(
            f"compiled workflow has no template named {template_name!r} - "
            "cannot set the GPU runtime class")
    for template in matched:
        patch = json.loads(template.get("podSpecPatch") or "{}")
        patch["runtimeClassName"] = runtime_class
        template["podSpecPatch"] = json.dumps(patch)
    with open(pipeline_file, "w") as f:
        yaml.safe_dump(workflow, f)


def endpoint_reachable(url: str, timeout: float = 8.0) -> bool:
    try:
        with urlopen(url, timeout=timeout):
            return True
    except Exception:
        return False


def build_arguments(cli) -> dict:
    args = {
        "url": cli.url if cli.url is not None else default_args.url,
        "target": cli.target if cli.target is not None else default_args.target,
        "alpha": cli.alpha if cli.alpha is not None else default_args.alpha,
        "l1_ratio": cli.l1_ratio if cli.l1_ratio is not None else default_args.l1_ratio,
    }
    if cli.with_mlflow:
        args.update({
            "mlflow_experiment_name": default_args.mlflow_experiment_name,
            "mlflow_tracking_uri": default_args.mlflow_tracking_uri,
            "mlflow_s3_endpoint_url": default_args.mlflow_s3_endpoint_url,
        })
    return args


def main() -> int:
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--with-mlflow", action="store_true",
                        help="train step also logs to MLflow (tracking server "
                             "+ MinIO artifacts), like the full demo pipeline")
    parser.add_argument("--gpu", action="store_true",
                        help="GPU variant: the train step trains on the "
                             "provider GPU (requests nvidia.com/gpu; needs a "
                             "provider from multicloud-setup.sh --gpu)")
    parser.add_argument("--run-name", default=None,
                        help="run name as shown in the KFP UI "
                             "(default: quick-demo[-gpu]-<timestamp>)")
    parser.add_argument("--experiment-name", default="quick-demo-experiment")
    parser.add_argument("--timeout-minutes", type=int, default=20,
                        help="give up waiting for the run after this long")
    parser.add_argument("--url", default=None, help="dataset URL override")
    parser.add_argument("--target", default=None, help="target column override")
    parser.add_argument("--alpha", type=float, default=None)
    parser.add_argument("--l1-ratio", type=float, default=None)
    cli = parser.parse_args()

    if cli.gpu and cli.with_mlflow:
        parser.error("--gpu and --with-mlflow are mutually exclusive "
                     "(the GPU train step does not log to MLflow)")
    if cli.run_name is None:
        cli.run_name = (f"quick-demo-{'gpu-' if cli.gpu else ''}"
                        f"{time.strftime('%Y%m%d-%H%M%S')}")

    if not endpoint_reachable(KFP_ENDPOINT):
        print(f"ERROR: KFP UI not reachable at {KFP_ENDPOINT}.\n"
              "Port-forward it in another terminal first:\n"
              "  kubectl port-forward svc/ml-pipeline-ui -n kubeflow 8080:80",
              file=sys.stderr)
        return 1

    client = kfp.Client(host=KFP_ENDPOINT)

    pipeline_func = build_pipeline(use_mlflow=cli.with_mlflow, use_gpu=cli.gpu)
    variant = ("GPU training" if cli.gpu
               else f"MLflow {'on' if cli.with_mlflow else 'off'}")
    print(f"Submitting '{cli.run_name}' ({variant}) to {KFP_ENDPOINT} ...")

    # Compile here instead of create_run_from_pipeline_func (same compiler
    # call) so the GPU run can have its runtime class injected before
    # submission.
    with tempfile.TemporaryDirectory() as tmpdir:
        pipeline_file = os.path.join(tmpdir, "pipeline.yaml")
        compiler.Compiler(
            mode=kfp.dsl.PipelineExecutionMode.V2_COMPATIBLE,
        ).compile(pipeline_func=pipeline_func, package_path=pipeline_file)
        if cli.gpu:
            inject_runtime_class(
                pipeline_file, GPU_STEP_TEMPLATE, GPU_RUNTIME_CLASS)
        run = client.create_run_from_pipeline_package(
            pipeline_file=pipeline_file,
            arguments=build_arguments(cli),
            run_name=cli.run_name,
            experiment_name=cli.experiment_name,
            enable_caching=False,
        )
    run_id = run.run_id
    # No KFP UI pointer here: run-quick-demo.sh prints it in its preflight and
    # again in the final takeaway line, so waiting only says what is happening.
    print(f"Run submitted: {run_id}")
    print("Waiting for the run to finish ...")

    started = time.monotonic()
    try:
        # kfp 1.8.22 signature: wait_for_run_completion(run_id, timeout)
        client.wait_for_run_completion(run_id, cli.timeout_minutes * 60)
    except Exception as exc:  # kfp raises TimeoutError-shaped exceptions
        print(f"ERROR: run {run_id} did not finish within "
              f"{cli.timeout_minutes} minutes ({exc})", file=sys.stderr)
        print(f"Check the run in the KFP UI at {KFP_ENDPOINT}.",
              file=sys.stderr)
        return 1

    run_detail = client.get_run(run_id)
    status = run_detail.run.status
    elapsed = time.monotonic() - started
    # No run id on the success line: it is already above ("Run submitted: ...").
    print(f"Run finished with status '{status}' in "
          f"{elapsed:.0f}s ({elapsed / 60:.1f} min).")
    if status != "Succeeded":
        print(f"Run {run_id} failed with status '{status}' in "
              f"{elapsed:.0f}s ({elapsed / 60:.1f} min) - inspect the steps "
              f"in the KFP UI at {KFP_ENDPOINT}.", file=sys.stderr)
        return 1
    return 0


if __name__ == "__main__":
    sys.exit(main())
