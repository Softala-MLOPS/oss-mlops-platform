# components.py
# Function-based KFP components for the quick demo pipeline.
#
# pull_data and preprocess are functionally identical to the ones in
# workPouta/src/components_py (same base image, same minimal packages), so a
# cluster that already ran the full demo pipeline reuses the cached image.
# train_light is a faster variant of train: sklearn-only, no MLflow/MinIO
# round-trip. train_light_mlflow keeps the MLflow logging for runs started
# with --with-mlflow.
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
