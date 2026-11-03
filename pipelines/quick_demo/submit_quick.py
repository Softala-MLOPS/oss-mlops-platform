# submit_quick.py
# Submit the quick demo pipeline to Kubeflow on the consumer (cPouta) VM and
# wait for the run to finish. Run from the repository root with:
#
#   python3 -m pipelines.quick_demo.submit_quick            # no MLflow
#   python3 -m pipelines.quick_demo.submit_quick --with-mlflow
#
# tools/run-quick-demo.sh is the usual entry point (it also does the
# preflight checks and prints the per-step placement report).
import argparse
import sys
import time
import warnings
from urllib.request import urlopen

import kfp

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
    parser.add_argument("--run-name", default=f"quick-demo-{time.strftime('%Y%m%d-%H%M%S')}",
                        help="run name as shown in the KFP UI")
    parser.add_argument("--experiment-name", default="quick-demo-experiment")
    parser.add_argument("--timeout-minutes", type=int, default=20,
                        help="give up waiting for the run after this long")
    parser.add_argument("--url", default=None, help="dataset URL override")
    parser.add_argument("--target", default=None, help="target column override")
    parser.add_argument("--alpha", type=float, default=None)
    parser.add_argument("--l1-ratio", type=float, default=None)
    cli = parser.parse_args()

    if not endpoint_reachable(KFP_ENDPOINT):
        print(f"ERROR: KFP UI not reachable at {KFP_ENDPOINT}.\n"
              "Port-forward it in another terminal first:\n"
              "  kubectl port-forward svc/ml-pipeline-ui -n kubeflow 8080:80",
              file=sys.stderr)
        return 1

    client = kfp.Client(host=KFP_ENDPOINT)

    pipeline_func = build_pipeline(use_mlflow=cli.with_mlflow)
    print(f"Submitting '{cli.run_name}' "
          f"(MLflow {'on' if cli.with_mlflow else 'off'}) to {KFP_ENDPOINT} ...")

    run = client.create_run_from_pipeline_func(
        pipeline_func=pipeline_func,
        arguments=build_arguments(cli),
        run_name=cli.run_name,
        experiment_name=cli.experiment_name,
        mode=kfp.dsl.PipelineExecutionMode.V2_COMPATIBLE,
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
