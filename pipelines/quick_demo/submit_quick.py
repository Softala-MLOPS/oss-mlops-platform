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
from urllib.request import urlopen

import kfp

from pipelines.quick_demo import args as default_args
from pipelines.quick_demo.pipeline import build_pipeline

KFP_ENDPOINT = "http://localhost:8080"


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
    print(f"Run submitted: {run_id}")
    print("Watch it in the KFP UI at http://localhost:8080 "
          "(open in a browser with the port-forward active).\n"
          "Waiting for the run to finish ...")

    started = time.monotonic()
    try:
        # kfp 1.8.22 signature: wait_for_run_completion(run_id, timeout)
        client.wait_for_run_completion(run_id, cli.timeout_minutes * 60)
    except Exception as exc:  # kfp raises TimeoutError-shaped exceptions
        print(f"ERROR: run {run_id} did not finish within "
              f"{cli.timeout_minutes} minutes ({exc})", file=sys.stderr)
        print("Check the run in the KFP UI at http://localhost:8080.",
              file=sys.stderr)
        return 1

    run_detail = client.get_run(run_id)
    status = run_detail.run.status
    elapsed = time.monotonic() - started
    print(f"Run {run_id} finished with status '{status}' "
          f"in {elapsed:.0f}s ({elapsed / 60:.1f} min).")
    if status != "Succeeded":
        print("Run failed - inspect the steps in the KFP UI at "
              "http://localhost:8080.", file=sys.stderr)
        return 1
    return 0


if __name__ == "__main__":
    sys.exit(main())
