# components.py
# Function-based KFP components for the quick demo pipeline.
#
# pull_data and preprocess are functionally identical to the ones in
# workPouta/src/components_py (same base image, same minimal packages), so a
# cluster that already ran the full demo pipeline reuses the cached image.
# train_light is a faster variant of train: sklearn-only, no MLflow/MinIO
# round-trip. train_light_mlflow keeps the MLflow logging for runs started
# with --with-mlflow. train_gpu is the --gpu variant: the same ElasticNet
# objective trained with torch on the provider's CUDA GPU (it requests one
# nvidia.com/gpu, see pipeline.py).
import os

from kfp.v2.dsl import component, Input, Output, Dataset, Artifact, Model
from typing import NamedTuple

# Compiled component definitions land next to this file (the decorator writes
# them at import time).
_COMPONENTS_YAML_DIR = os.path.join(
    os.path.dirname(os.path.abspath(__file__)), "components_yaml"
)
os.makedirs(_COMPONENTS_YAML_DIR, exist_ok=True)


def _output_component_file(name: str) -> str:
    return os.path.join(_COMPONENTS_YAML_DIR, name)


@component(
    base_image="python:3.10",
    packages_to_install=["numpy~=1.26.4", "pandas~=1.4.2"],
    output_component_file=_output_component_file("pull_data_component.yaml"),
)
def pull_data(url: str, data: Output[Dataset]):
    """
    Pull data component.
    """
    import pandas as pd

    df = pd.read_csv(url, sep=";")
    df.to_csv(data.path, index=None)


@component(
    base_image="python:3.10",
    packages_to_install=["numpy~=1.26.4", "pandas~=1.4.2", "scikit-learn~=1.0.2"],
    output_component_file=_output_component_file("preprocess_component.yaml"),
)
def preprocess(
    data: Input[Dataset],
    scaler_out: Output[Artifact],
    train_set: Output[Dataset],
    test_set: Output[Dataset],
    target: str = "quality",
):
    """
    Preprocess component.
    """
    import pandas as pd
    import pickle
    from sklearn.model_selection import train_test_split
    from sklearn.preprocessing import StandardScaler

    data = pd.read_csv(data.path)

    # Split the data into training and test sets. (0.75, 0.25) split.
    train, test = train_test_split(data)

    scaler = StandardScaler()

    train[train.drop(target, axis=1).columns] = scaler.fit_transform(train.drop(target, axis=1))
    test[test.drop(target, axis=1).columns] = scaler.transform(test.drop(target, axis=1))

    with open(scaler_out.path, 'wb') as fp:
        pickle.dump(scaler, fp, pickle.HIGHEST_PROTOCOL)

    train.to_csv(train_set.path, index=None)
    test.to_csv(test_set.path, index=None)


@component(
    base_image="python:3.10",
    packages_to_install=["numpy~=1.26.4", "pandas~=1.4.2", "scikit-learn~=1.0.2"],
    output_component_file=_output_component_file("train_light_component.yaml"),
)
def train_light(
    train_set: Input[Dataset],
    test_set: Input[Dataset],
    saved_model: Output[Model],
    target: str = "quality",
    alpha: float = 0.5,
    l1_ratio: float = 0.5,
) -> NamedTuple("Output", [('rmse', float), ('mae', float), ('r2', float),]):
    """
    Light train component: fits ElasticNet and logs metrics to the pod log,
    without any MLflow / MinIO round-trip.
    """
    import numpy as np
    import pandas as pd
    import logging
    import pickle
    from collections import namedtuple
    from sklearn.linear_model import ElasticNet
    from sklearn.metrics import mean_squared_error, mean_absolute_error, r2_score

    logging.basicConfig(level=logging.INFO)
    logger = logging.getLogger(__name__)

    train = pd.read_csv(train_set.path)
    test = pd.read_csv(test_set.path)

    train_x = train.drop([target], axis=1)
    test_x = test.drop([target], axis=1)
    train_y = train[[target]]
    test_y = test[[target]]

    model = ElasticNet(alpha=alpha, l1_ratio=l1_ratio, random_state=42)

    logger.info("Fitting model...")
    model.fit(train_x, train_y)

    logger.info("Predicting...")
    predicted = model.predict(test_x)

    rmse = np.sqrt(mean_squared_error(test_y, predicted))
    mae = mean_absolute_error(test_y, predicted)
    r2 = r2_score(test_y, predicted)

    logger.info("Elasticnet model (alpha=%f, l1_ratio=%f):", alpha, l1_ratio)
    logger.info("  RMSE: %s", rmse)
    logger.info("  MAE: %s", mae)
    logger.info("  R2: %s", r2)

    # save model as KFP artifact; real logging (MLflow/MinIO) is what
    # train_light_mlflow does in --with-mlflow runs.
    logger.info("Saving model to: %s", saved_model.path)
    with open(saved_model.path, 'wb') as fp:
        pickle.dump(model, fp, pickle.HIGHEST_PROTOCOL)

    output = namedtuple('Output', ['rmse', 'mae', 'r2'])
    return output(float(rmse), float(mae), float(r2))


@component(
    base_image="python:3.10",
    packages_to_install=["numpy~=1.26.4", "pandas~=1.4.2", "scikit-learn~=1.0.2", "mlflow~=2.4.1", "boto3~=1.21.0"],
    output_component_file=_output_component_file("train_light_mlflow_component.yaml"),
)
def train_light_mlflow(
    train_set: Input[Dataset],
    test_set: Input[Dataset],
    saved_model: Output[Model],
    mlflow_experiment_name: str,
    mlflow_tracking_uri: str,
    mlflow_s3_endpoint_url: str,
    target: str = "quality",
    alpha: float = 0.5,
    l1_ratio: float = 0.5,
    model_name: str = "wine-quality",
) -> NamedTuple("Output", [('storage_uri', str), ('run_id', str),]):
    """
    Light train component with MLflow logging, for --with-mlflow runs.
    Otherwise the same training as train_light.
    """
    import numpy as np
    import pandas as pd
    import logging
    import pickle
    import os
    from collections import namedtuple
    from sklearn.linear_model import ElasticNet
    from sklearn.metrics import mean_squared_error, mean_absolute_error, r2_score
    import mlflow
    import mlflow.sklearn

    logging.basicConfig(level=logging.INFO)
    logger = logging.getLogger(__name__)

    def eval_metrics(actual, pred):
        rmse = np.sqrt(mean_squared_error(actual, pred))
        mae = mean_absolute_error(actual, pred)
        r2 = r2_score(actual, pred)
        return rmse, mae, r2

    os.environ['MLFLOW_S3_ENDPOINT_URL'] = mlflow_s3_endpoint_url

    # load data
    train = pd.read_csv(train_set.path)
    test = pd.read_csv(test_set.path)

    train_x = train.drop([target], axis=1)
    test_x = test.drop([target], axis=1)
    train_y = train[[target]]
    test_y = test[[target]]

    logger.info(f"Using MLflow tracking URI: {mlflow_tracking_uri}")
    mlflow.set_tracking_uri(mlflow_tracking_uri)

    logger.info(f"Using MLflow experiment: {mlflow_experiment_name}")
    mlflow.set_experiment(mlflow_experiment_name)

    with mlflow.start_run() as run:
        run_id = run.info.run_id
        logger.info(f"Run ID: {run_id}")

        model = ElasticNet(alpha=alpha, l1_ratio=l1_ratio, random_state=42)

        logger.info("Fitting model...")
        model.fit(train_x, train_y)

        logger.info("Predicting...")
        predicted_qualities = model.predict(test_x)

        (rmse, mae, r2) = eval_metrics(test_y, predicted_qualities)

        logger.info("Elasticnet model (alpha=%f, l1_ratio=%f):" % (alpha, l1_ratio))
        logger.info("  RMSE: %s" % rmse)
        logger.info("  MAE: %s" % mae)
        logger.info("  R2: %s" % r2)

        logger.info("Logging parameters to MLflow")
        mlflow.log_param("alpha", alpha)
        mlflow.log_param("l1_ratio", l1_ratio)
        mlflow.log_metric("rmse", rmse)
        mlflow.log_metric("r2", r2)
        mlflow.log_metric("mae", mae)

        logger.info("Logging trained model")
        mlflow.sklearn.log_model(
            model,
            model_name,
            registered_model_name="ElasticnetWineModel",
            serialization_format="pickle"
        )

        # save model as KFP artifact
        logger.info(f"Saving model to: {saved_model.path}")
        with open(saved_model.path, 'wb') as fp:
            pickle.dump(model, fp, pickle.HIGHEST_PROTOCOL)

        output = namedtuple('Output', ['storage_uri', 'run_id'])
        return output(mlflow.get_artifact_uri(), run_id)


@component(
    # torch + CUDA come with the image; installing them via packages_to_install
    # would download hundreds of MB on every run. The image is pulled once per
    # node and cached. The CSVs are read with the stdlib csv module, so there
    # is nothing to pip install at pod start. cu128 is required: 2.4.x
    # (cuda12.1) has no sm_120 kernels for Blackwell GPUs. 2.7.1 covers both
    # sm_90 (H100) and sm_120 (RTX PRO 6000).
    base_image="pytorch/pytorch:2.7.1-cuda12.8-cudnn9-runtime",
    output_component_file=_output_component_file("train_gpu_component.yaml"),
)
def train_gpu(
    train_set: Input[Dataset],
    test_set: Input[Dataset],
    saved_model: Output[Model],
    target: str = "quality",
    alpha: float = 0.5,
    l1_ratio: float = 0.5,
) -> NamedTuple("Output", [('rmse', float), ('mae', float), ('r2', float),]):
    """
    GPU train component: the same ElasticNet objective as train_light (MSE +
    L1/L2 penalties from alpha/l1_ratio), optimized with full-batch Adam on
    the CUDA GPU instead of sklearn's CPU coordinate descent. Like
    train_light it only logs metrics to the pod log - no MLflow / MinIO.
    """
    import csv
    import logging
    from collections import namedtuple

    import torch

    logging.basicConfig(level=logging.INFO)
    logger = logging.getLogger(__name__)

    # A hard failure here is the clearest diagnosis when the pod got a GPU
    # allocated but the NVIDIA container runtime did not inject the driver
    # libraries (on k3s that usually means the pod needs runtimeClassName:
    # nvidia - see docs/quick-demo.md, "GPU variant").
    if not torch.cuda.is_available():
        raise RuntimeError(
            "CUDA is not available inside this pod although it requested a "
            "GPU. Likely the NVIDIA container runtime did not inject the "
            "driver libraries (on k3s the pod may need runtimeClassName: "
            "nvidia) or the provider node has no GPU driver - see "
            "docs/quick-demo.md (GPU variant) for the fallbacks."
        )
    device = torch.device("cuda")
    logger.info("Training on GPU: %s", torch.cuda.get_device_name(0))

    # The image's PyTorch build must contain kernels for this GPU. A real
    # mismatch only surfaces later as the opaque "CUDA error: no kernel image
    # is available for execution on the device", so check it up front - but
    # the way CUDA works: a cubin for sm_X.y runs on sm_X.z for z >= y, so
    # sm_86 kernels are fine on Ada/L40S sm_89 and sm_100 on sm_103. Only a
    # different major version is a genuine incompatibility (e.g. Volta
    # sm_70, which current cu12x wheels no longer include).
    def arch_covered(device_arch, arch_list):
        major, minor = device_arch
        for entry in arch_list:
            if not entry.startswith("sm_"):
                continue  # 'compute_XX' entries are PTX only; cubins decide
            digits = entry[3:]
            if digits.isdigit() and int(digits[:-1]) == major \
                    and int(digits[-1]) <= minor:
                return True
        return False

    capability = torch.cuda.get_device_capability(0)
    arch_list = torch.cuda.get_arch_list()
    if not arch_covered(capability, arch_list):
        raise RuntimeError(
            "%s is sm_%d%d but this image's PyTorch build only has kernels "
            "for %s, none of which is compatible (CUDA runs sm_X.y kernels "
            "on sm_X.z for z >= y, e.g. sm_86 covers sm_89). See "
            "docs/quick-demo.md (GPU variant)."
            % (torch.cuda.get_device_name(0), capability[0], capability[1],
               arch_list)
        )

    def load_xy(path):
        with open(path, newline="") as fp:
            reader = csv.reader(fp)
            header = next(reader)
            rows = [[float(value) for value in row] for row in reader]
        target_idx = header.index(target)
        x = [[v for i, v in enumerate(row) if i != target_idx] for row in rows]
        y = [row[target_idx] for row in rows]
        return (
            torch.tensor(x, dtype=torch.float32, device=device),
            torch.tensor(y, dtype=torch.float32, device=device).reshape(-1, 1),
        )

    train_x, train_y = load_xy(train_set.path)
    test_x, test_y = load_xy(test_set.path)

    # ElasticNet loss: MSE + alpha*l1_ratio*|w|_1
    #                     + 0.5*alpha*(1-l1_ratio)*|w|_2^2
    # (the same objective train_light's sklearn ElasticNet minimizes).
    model = torch.nn.Linear(train_x.shape[1], 1).to(device)
    optimizer = torch.optim.Adam(model.parameters(), lr=0.05)
    l1_penalty = alpha * l1_ratio
    l2_penalty = 0.5 * alpha * (1.0 - l1_ratio)

    logger.info("Fitting model on the GPU (%d samples, %d features)...",
                train_x.shape[0], train_x.shape[1])
    for epoch in range(300):
        optimizer.zero_grad()
        loss = torch.mean((model(train_x) - train_y) ** 2)
        loss = loss + l1_penalty * model.weight.abs().sum()
        loss = loss + l2_penalty * (model.weight ** 2).sum()
        loss.backward()
        optimizer.step()
        if (epoch + 1) % 100 == 0:
            logger.info("  epoch %d: loss %.4f", epoch + 1, loss.item())

    logger.info("Predicting...")
    with torch.no_grad():
        error = model(test_x) - test_y
        rmse = torch.sqrt(torch.mean(error ** 2))
        mae = torch.mean(error.abs())
        r2 = 1.0 - torch.sum(error ** 2) / torch.sum((test_y - test_y.mean()) ** 2)

    logger.info("GPU ElasticNet model (alpha=%f, l1_ratio=%f):", alpha, l1_ratio)
    logger.info("  RMSE: %s", rmse.item())
    logger.info("  MAE: %s", mae.item())
    logger.info("  R2: %s", r2.item())

    # save model as KFP artifact (the state_dict is enough to reload it with
    # torch; no MLflow logging here, same as train_light).
    logger.info("Saving model to: %s", saved_model.path)
    torch.save(model.state_dict(), saved_model.path)

    output = namedtuple('Output', ['rmse', 'mae', 'r2'])
    return output(rmse.item(), mae.item(), r2.item())
