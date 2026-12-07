# submit_run.py
import kfp
import os
import sys
from pathlib import Path

sys.path.insert(0, str(Path(__file__).resolve().parent))
from kfp_config import get_kfp_endpoint
from pipelines.pipeline_definitions.pipeline_definition import pipeline
from pipelines.pipeline_arg.pipeline_arg import arguments

def submit_pipeline():
    client = kfp.Client(host=get_kfp_endpoint())

    if os.environ.get("GITHUB_ACTIONS") == "true":
        ci_platform = "github-actions"
    elif os.environ.get("CI") == "true":
        ci_platform = "gitlab-ci"
    else:
        ci_platform = "local"

    # Branch name: GitLab uses CI_COMMIT_BRANCH, GitHub uses GITHUB_REF_NAME
    branch = (
        os.environ.get("CI_COMMIT_BRANCH")       # GitLab
        or os.environ.get("GITHUB_REF_NAME")      # GitHub
        or "unknown-branch"
    )

    # Define your experiment and run name
    experiment_name = "demo-experiment"
    run_name = f"demo-run-through-{ci_platform}-on-OSS-MLOps-platform-in-{branch}-environment"
    print(f"Experiment Name: {experiment_name}")
    print(f"Run Name: {run_name}")

    # The namespace argument is omitted on purpose: the in-cluster runners use
    # standalone KFP (single-user mode), which rejects namespaced requests.
    created_run = client.create_run_from_pipeline_func(
        pipeline_func=pipeline,
        arguments=arguments,
        run_name=run_name,
        experiment_name=experiment_name,
        mode=kfp.dsl.PipelineExecutionMode.V2_COMPATIBLE,
        enable_caching=False,
    )
    print(f"Submitted demo pipeline run: {created_run.run_id}")

    if os.getenv("KFP_WAIT_FOR_RUN_COMPLETION", "").lower() == "true":
        timeout = int(os.getenv("KFP_RUN_TIMEOUT_SECONDS", "5400"))
        run_detail = created_run.wait_for_run_completion(timeout=timeout)
        finished_run = run_detail.to_dict()["run"]
        status = finished_run["status"]
        print(f"Demo pipeline run {created_run.run_id} finished with status: {status}")
        if status != "Succeeded":
            raise RuntimeError(
                f"Demo pipeline run {created_run.run_id} did not succeed: {status}"
            )

if __name__ == "__main__":
    submit_pipeline()
