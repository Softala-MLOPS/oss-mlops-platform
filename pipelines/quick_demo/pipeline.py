# pipeline.py
# Quick demo pipeline: pull_data -> preprocess -> train (light).
#
# Three pods in total instead of the six of the full demo pipeline; no KServe
# deploy/inference and - unless --with-mlflow is used - no evaluate gate and
# no MLflow/MinIO round-trip. This keeps a full run down to a few minutes,
# most of it image pulls and pod scheduling, which is exactly what we want to
# observe when testing Liqo peering and offloading.
#
# The MLflow toggle is a *compile-time* choice (build_pipeline), because
# packages_to_install cannot be changed at runtime and no pipeline variant
# should carry the other's unused inputs: enabling MLflow swaps in a train
# step that also installs mlflow/boto3 and logs to the tracking server.
# The GPU toggle works the same way: --gpu swaps in train_gpu (torch training
# on the provider's CUDA GPU) and adds the extended-resource GPU request to
# that one step, see build_pipeline.
from kfp.aws import use_aws_secret

from kfp import dsl

from pipelines.quick_demo.components import (
    pull_data,
    preprocess,
    train_gpu,
    train_light,
    train_light_mlflow,
)

_PIPELINE_METADATA = dict(
    name='quick-demo-pipeline',
    description='Lightweight pipeline to test multi-cloud peering/offloading.'
)


def _run_steps(train_step, pull_data_url, target, alpha, l1_ratio, mlflow_args):
    """
    The three pipeline steps, shared by both compiled variants.

    mlflow_args is None in the no-MLflow variant and a dict of the MLflow
    pipeline arguments in the MLflow variant (the train step then needs the
    aws-secret for the MinIO artifact store, same as the full demo
    pipeline's train step).
    """
    pull_task = pull_data(url=pull_data_url)

    preprocess_task = preprocess(
        data=pull_task.outputs["data"],
        target=target,
    )

    train_kwargs = dict(
        train_set=preprocess_task.outputs["train_set"],
        test_set=preprocess_task.outputs["test_set"],
        target=target,
        alpha=alpha,
        l1_ratio=l1_ratio,
    )
    if mlflow_args is not None:
        train_kwargs.update(mlflow_args)
    train_task = train_step(**train_kwargs)

    if mlflow_args is not None:
        train_task.apply(use_aws_secret(secret_name="aws-secret"))

    return train_task


def build_pipeline(use_mlflow: bool = False, use_gpu: bool = False):
    """
    Return the pipeline function for the requested variant.

    use_mlflow=False -> train_light (sklearn only, no external services)
    use_mlflow=True  -> train_light_mlflow (same training plus MLflow logging)
    use_gpu=True     -> train_gpu (same ElasticNet objective, trained with
                        torch on the provider GPU)

    use_mlflow and use_gpu are mutually exclusive: train_gpu does not log to
    MLflow, and supporting both at once would mean maintaining a fourth train
    step for a rarely used combination.
    """
    if use_mlflow and use_gpu:
        raise ValueError("use_mlflow and use_gpu are mutually exclusive")
    if use_mlflow:
        @dsl.pipeline(**_PIPELINE_METADATA)
        def pipeline(
            url: str,
            target: str = "quality",
            alpha: float = 0.5,
            l1_ratio: float = 0.5,
            mlflow_experiment_name: str = "",
            mlflow_tracking_uri: str = "",
            mlflow_s3_endpoint_url: str = "",
        ):
            _run_steps(
                train_step=train_light_mlflow,
                pull_data_url=url, target=target, alpha=alpha, l1_ratio=l1_ratio,
                mlflow_args=dict(
                    mlflow_experiment_name=mlflow_experiment_name,
                    mlflow_tracking_uri=mlflow_tracking_uri,
                    mlflow_s3_endpoint_url=mlflow_s3_endpoint_url,
                ),
            )
    else:
        @dsl.pipeline(**_PIPELINE_METADATA)
        def pipeline(
            url: str,
            target: str = "quality",
            alpha: float = 0.5,
            l1_ratio: float = 0.5,
        ):
            train_task = _run_steps(
                train_step=train_gpu if use_gpu else train_light,
                pull_data_url=url, target=target, alpha=alpha, l1_ratio=l1_ratio,
                mlflow_args=None,
            )
            if use_gpu:
                # Extended resource request (Kubernetes 'nvidia.com/gpu'):
                # one GPU for the train pod. The consumer cluster has none,
                # so the scheduler can only place this pod on the Liqo
                # virtual node that advertises one (multicloud-setup.sh --gpu
                # patches the VirtualNode's resourceQuota) - the GPU request
                # doubles as per-step placement control.
                train_task.set_gpu_limit("1")

    return pipeline
