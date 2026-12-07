# args.py
# Default arguments for the quick demo pipeline, optionally overridden from
# tools/multicloud.conf (written once by tools/configure.sh). Precedence:
# built-in defaults < tools/multicloud.conf < environment variables < CLI
# flags passed to submit_quick.
# The data / MLflow entries mirror workPouta/src/pipelines/pipeline_arg so
# both test the same cluster services; only --with-mlflow runs use them.
import os
import re

# tools/ lives two levels above pipelines/quick_demo/args.py.
_REPO_TOOLS_DIR = os.path.join(
    os.path.dirname(os.path.dirname(os.path.dirname(os.path.abspath(__file__)))), "tools"
)
_CONF_PATH = os.environ.get(
    "MLOPS_MULTICLOUD_CONFIG", os.path.join(_REPO_TOOLS_DIR, "multicloud.conf")
)


def _read_config(path: str) -> dict:
    """Parse the bash config format written by tools/configure.sh.

    Our config lines look like ': "${KEY:=value}"   # optional comment';
    everything else (comments, blank lines) is ignored. Paths are written
    pre-expanded, so no shell evaluation is needed.
    """
    if not os.path.isfile(path):
        return {}
    values = {}
    with open(path, encoding="utf-8") as fh:
        for line in fh:
            line = line.strip()
            if not line or line.startswith("#"):
                continue
            m = re.match(r'^:\s*"\$\{([A-Za-z_][A-Za-z0-9_]*)?:?=([^"\\]*)\}"', line)
            if m:
                values[m.group(1)] = m.group(2)
    return values


_CONFIG = _read_config(_CONF_PATH)


def config_value(key: str, default: str = "") -> str:
    """Environment variable > tools/multicloud.conf > default."""
    return os.environ.get(key) or _CONFIG.get(key) or default


url = config_value(
    "DATASET_URL",
    "http://archive.ics.uci.edu/ml/machine-learning-databases/wine-quality/winequality-red.csv",
)
target = config_value("DATASET_TARGET", "quality")
alpha = 0.5
l1_ratio = 0.5

mlflow_experiment_name = config_value("MLFLOW_EXPERIMENT_NAME", "quick-demo")
mlflow_tracking_uri = config_value(
    "MLFLOW_TRACKING_URI", "http://mlflow.mlflow.svc.cluster.local:5000"
)
mlflow_s3_endpoint_url = config_value(
    "MLFLOW_S3_ENDPOINT_URL", "http://mlflow-minio-service.mlflow.svc.cluster.local:9000"
)

kfp_ui_url = config_value("KFP_UI_URL", "http://localhost:8080")
