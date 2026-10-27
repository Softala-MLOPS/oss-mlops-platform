# args.py
# Default arguments for the quick demo pipeline.
# The data / MLflow entries mirror workPouta/src/pipelines/pipeline_arg so
# both test the same cluster services; only --with-mlflow runs use them.

url = "http://archive.ics.uci.edu/ml/machine-learning-databases/wine-quality/winequality-red.csv"
target = "quality"
alpha = 0.5
l1_ratio = 0.5

mlflow_experiment_name = "quick-demo"
mlflow_tracking_uri = "http://mlflow.mlflow.svc.cluster.local:5000"
mlflow_s3_endpoint_url = "http://mlflow-minio-service.mlflow.svc.cluster.local:9000"
