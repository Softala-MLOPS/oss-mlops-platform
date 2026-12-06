#!/bin/bash

set -eoa pipefail

# Internal directory where to store platform settings
SCRIPT_DIR=$(dirname "$(readlink -f "$0")")
PLATFORM_DIR="$SCRIPT_DIR/.platform"
mkdir -p "$PLATFORM_DIR"
PLATFORM_CONFIG="$PLATFORM_DIR/.config"
cp "$SCRIPT_DIR/config.env" $PLATFORM_CONFIG

source $PLATFORM_CONFIG

RUN_TESTS=false
LOG_LEVEL_TESTS="WARNING"

while true; do
if [ "$1" = "--test" -o "$1" = "-t" ]; then
    RUN_TESTS=true
    shift 1
elif [ "$1" = "--debug" -o "$1" = "-d" ]; then
    LOG_LEVEL_TESTS="INFO"
    shift 1
else
    break
fi
done

echo Cluster name set to: "$CLUSTER_NAME"
echo Host IP set to: "$HOST_IP"
echo Run tests after installation set to: "$RUN_TESTS"

DEFAULT_DEPLOYMENT_OPTION="kubeflow-monitoring"
echo
echo "Please choose the deployment option:"
echo "[1] Kubeflow (all components) (!dose not work!)"
echo "[2] Kubeflow (without monitoring) (!dose not work!)"
echo "[3] Standalone KFP"
echo "[4] Standalone KFP (without monitoring)"
echo "[5] Standalone KFP and Kserve"
echo "[6] Standalone KFP and Kserve (without monitoring)"
read -p "Enter the number of your choice [1-6] (default is [1]): " choice
case "$choice" in
    1 ) DEPLOYMENT_OPTION="kubeflow-monitoring" ;;
    2 ) DEPLOYMENT_OPTION="kubeflow" ;;
    3 ) DEPLOYMENT_OPTION="standalone-kfp-monitoring" ;;
    4 ) DEPLOYMENT_OPTION="standalone-kfp" ;;
    5 ) DEPLOYMENT_OPTION="standalone-kfp-kserve-monitoring" ;;
    6 ) DEPLOYMENT_OPTION="standalone-kfp-kserve" ;;
    * ) DEPLOYMENT_OPTION="$DEFAULT_DEPLOYMENT_OPTION" ;;
esac

INSTALL_LOCAL_REGISTRY=true
echo
read -p "Install local Docker registry? (y/n) (default is [y]): " choice
case "$choice" in
    n|N ) INSTALL_LOCAL_REGISTRY=false ;;
    * ) INSTALL_LOCAL_REGISTRY=true ;;
esac

INSTALL_RAY=false
echo
read -p "Install Ray? (It requires ~4 additional CPUs) (y/n) (default is [n]): " choice
case "$choice" in
    y|Y ) INSTALL_RAY=true ;;
    * ) INSTALL_RAY=false ;;
esac

# Save selections to settings file
echo -e "\nDEPLOYMENT_OPTION=$DEPLOYMENT_OPTION" >> $PLATFORM_CONFIG
echo -e "\nINSTALL_LOCAL_REGISTRY=$INSTALL_LOCAL_REGISTRY" >> $PLATFORM_CONFIG
echo -e "\nINSTALL_RAY=$INSTALL_RAY" >> $PLATFORM_CONFIG

# CHECK DISK SPACE
RECOMMENDED_DISK_SPACE_KUBEFLOW=26214400
RECOMMENDED_DISK_SPACE_KUBEFLOW_GB=$(($RECOMMENDED_DISK_SPACE_KUBEFLOW / 1024 / 1024))
RECOMMENDED_DISK_SPACE_KFP=18874368
RECOMMENDED_DISK_SPACE_KFP_GB=$(($RECOMMENDED_DISK_SPACE_KFP / 1024 / 1024))

if [[ $DEPLOYMENT_OPTION == *"kfp"* ]]; then
    RECOMMENDED_DISK_SPACE=$RECOMMENDED_DISK_SPACE_KFP
    RECOMMENDED_DISK_SPACE_GB=$RECOMMENDED_DISK_SPACE_KFP_GB
else
    RECOMMENDED_DISK_SPACE=$RECOMMENDED_DISK_SPACE_KUBEFLOW
    RECOMMENDED_DISK_SPACE_GB=$RECOMMENDED_DISK_SPACE_KUBEFLOW_GB
fi

DISK_SPACE=$(df -k . | awk -F ' ' '{print $4}' | sed -n '2 p')
DISK_SPACE_GB=$(($DISK_SPACE / 1024 / 1024))

# TODO: Set required depending on the deployment, ray, etc.

if [[ $DISK_SPACE -lt $RECOMMENDED_DISK_SPACE ]]; then
    echo "WARNING: Not enough disk space detected!"
    echo "The recommended is > ${RECOMMENDED_DISK_SPACE_GB} GB of disk space. You have ${DISK_SPACE_GB} GB."
    while true; do
        read -p "Do you want to continue with the installation? (y/n): " yn
        case $yn in
            [Yy]* ) break;;
            [Nn]* ) exit 1;;
            * ) echo "Please answer yes or no.";;
        esac
      done
fi

# CHECK CPU COUNT
RECOMMENDED_CPUS_KUBEFLOW=12
RECOMMENDED_CPUS_KFP=8
EXTRA_RAY_CPUS=4

if [[ $DEPLOYMENT_OPTION == *"kfp"* ]]; then
    RECOMMENDED_CPUS=$RECOMMENDED_CPUS_KFP
else
    RECOMMENDED_CPUS=$RECOMMENDED_CPUS_KUBEFLOW
fi

if [ "$INSTALL_RAY" = true ]; then
    RECOMMENDED_CPUS=$(($RECOMMENDED_CPUS + $EXTRA_RAY_CPUS))
fi

# Detect the OS
OS=$(uname)

if [ "$OS" = "Darwin" ]; then
    # For macOS
    CPU_COUNT=$(sysctl -n hw.ncpu)
else
    # For Linux
    CPU_COUNT=$(nproc)
fi

if [[ $CPU_COUNT -lt $RECOMMENDED_CPUS ]]; then
    echo "WARNING: Not enough CPU cores detected!"
    echo "The recommended is >= ${RECOMMENDED_CPUS} CPU cores for this deployment configuration. You have ${CPU_COUNT} cores."
    while true; do
        read -p "Do you want to continue with the installation? (y/n): " yn
        case $yn in
            [Yy]* ) break;;
            [Nn]* ) exit 1;;
            "" ) echo "Please enter a response.";;
            * ) echo "Please answer yes or no.";;
        esac
    done
fi

# INSTALL TOOLS
if [[ "$(uname)" == "Darwin" ]]; then
  bash "$SCRIPT_DIR/scripts/install_tools_mac.sh"  # Using default bash because /bin/bash is an old version (3)
else
  /bin/bash "$SCRIPT_DIR/scripts/install_tools.sh"
fi

# CREATE CLUSTER
function fail {
    printf "If the previous error is caused because the cluster already exists, you can deleted it with the following command: kind delete cluster --name $CLUSTER_NAME \n" "$1" >&2
    exit "${2-1}" ## Return a code specified by $2, or 1 by default.
}

# Check if the kind cluster already exists
if kind get clusters | grep -q "^$CLUSTER_NAME$"; then
  echo
  echo "Kind cluster with name \"$CLUSTER_NAME\" already exists. It can be deleted with the following command: kind delete cluster --name $CLUSTER_NAME"
  while true; do
    read -p "Do you want to continue the installation on the existing cluster? (y/n): " choice
    case "$choice" in
        y|Y ) echo "Using existing kind cluster..."; break;;
        n|N ) exit 0 ;;
        * ) echo "Invalid response. Please enter y or n." ;;
        "" ) echo "Please enter a response." ;;
    esac
  done
else
    echo "Creating kind cluster..."
    /bin/bash "$SCRIPT_DIR/scripts/create_cluster.sh"
fi

kubectl cluster-info --context kind-$CLUSTER_NAME

# DEPLOY LOCAL DOCKER REGISTRY
if [ "$INSTALL_LOCAL_REGISTRY" = true ]; then
  /bin/bash "$SCRIPT_DIR/scripts/install_local_registry.sh"
fi

# vKUBEFLOW BUILD HELPERS
# Builds the kustomize output, clears the Cg== caBundle placeholders,
# and splits CRDs (one file each) from everything else.

# Namespace created by the Kubeflow profiles controller, not by the manifests.
PROFILE_NAMESPACE="kubeflow-user-example-com"

prepare_kubeflow_build() {
  local build_dir="$PLATFORM_DIR/kubeflow-build"
  local all_file="$build_dir/all.yaml"
  local crd_dir="$build_dir/crds"
  local rest_file="$build_dir/resources.yaml"
  local profile_file="$build_dir/profile-namespace.yaml"

  rm -rf "$build_dir"
  mkdir -p "$crd_dir"

  echo "Building manifests..."
  kustomize build "$DEPLOYMENT_ROOT" > "$all_file"
  echo "Manifests built successfully."

  echo "Clearing empty caBundle placeholders..."
  sed -E 's/caBundle:[[:space:]]*"?Cg=="?/caBundle: ""/g' "$all_file" > "$all_file.tmp"
  mv "$all_file.tmp" "$all_file"

  echo "Splitting CRDs, profile namespace resources, and other resources..."
  : > "$rest_file"
  : > "$profile_file"
  awk -v crd_dir="$crd_dir" -v rest="$rest_file" -v profile="$profile_file" -v ns="$PROFILE_NAMESPACE" '
    function flush(   f) {
      if (doc == "") return
      if (is_crd) {
        n_crd++
        f = sprintf("%s/crd_%03d.yaml", crd_dir, n_crd)
        printf "%s", doc > f
        close(f)
      } else if (is_profile) {
        printf "%s", doc > profile
      } else {
        printf "%s", doc > rest
      }
      doc = ""
      is_crd = 0
      is_profile = 0
    }
    /^---[ \t]*$/ { flush(); doc = $0 "\n"; next }
    /^kind:[ \t]*CustomResourceDefinition[ \t\r]*$/ { is_crd = 1 }
    $0 ~ ("^  namespace:[ \t]*\"?" ns "\"?[ \t\r]*$") { is_profile = 1 }
    { doc = doc $0 "\n" }
    END { flush() }
  ' "$all_file"

  echo "CRDs found: $(ls "$crd_dir" | wc -l | tr -d ' ')"
  if [ -s "$profile_file" ]; then
    echo "Resources in $PROFILE_NAMESPACE will be applied after the namespace exists."
  fi
}

# Retries kubectl apply on a file for up to 90 attempts (about 15 minutes).
apply_with_retry() {
  local file="$1"
  local label="$2"
  local attempt

  for attempt in $(seq 1 90); do
    if kubectl apply -f "$file"; then
      echo "$label successfully applied."
      return 0
    fi
    echo "Retrying $label (attempt $attempt/90)..."
    sleep 10
  done

  echo "ERROR: $label could not be applied after 90 attempts." >&2
  return 1
}

# Waits until the profiles controller has created the namespace.
wait_for_namespace() {
  local ns="$1"
  local attempt

  for attempt in $(seq 1 90); do
    if kubectl get namespace "$ns" >/dev/null 2>&1; then
      echo "Namespace $ns exists."
      return 0
    fi
    echo "Waiting for namespace $ns (created by the profiles controller)..."
    sleep 10
  done

  echo "ERROR: namespace $ns was not created. Check: kubectl get profiles -A" >&2
  echo "and the profiles controller pod in the kubeflow namespace." >&2
  return 1
}
wait_for_crd_established() {
  local crd_file="$1"
  local name status attempt

  name=$(awk '/^metadata:/{m=1; next} m && /^  name:/{print $2; exit}' "$crd_file" | tr -d "\"'")
  if [ -z "$name" ]; then
    echo "ERROR: could not read CRD name from $crd_file" >&2
    return 1
  fi

  for attempt in $(seq 1 60); do
    status=$(kubectl get crd "$name" -o jsonpath='{.status.conditions[?(@.type=="Established")].status}' 2>/dev/null || true)
    if [ "$status" = "True" ]; then
      echo "CRD $name established."
      return 0
    fi
    sleep 2
  done

  echo "ERROR: CRD $name was not established after 120 seconds." >&2
  return 1
}
apply_kubeflow_build() {
  local build_dir="$PLATFORM_DIR/kubeflow-build"
  local rest_file="$build_dir/resources.yaml"
  local profile_file="$build_dir/profile-namespace.yaml"
  local crd

  echo "Applying CRDs..."
  for crd in "$build_dir"/crds/*.yaml; do
    if ! kubectl create -f "$crd" 2>/dev/null; then
      kubectl replace -f "$crd"
    fi
    wait_for_crd_established "$crd"
  done
  echo "CRDs successfully applied."

  echo "Applying resources..."
  apply_with_retry "$rest_file" "Resources"

  if [ -s "$profile_file" ]; then
    wait_for_namespace "$PROFILE_NAMESPACE"
    echo "Applying resources in $PROFILE_NAMESPACE..."
    apply_with_retry "$profile_file" "Profile namespace resources"
  fi
}


# DEPLOY STACK
kubectl config use-context kind-$CLUSTER_NAME

DEPLOYMENT_ROOT="$SCRIPT_DIR/deployment/envs/$DEPLOYMENT_OPTION"
echo "Deployment root set to: $DEPLOYMENT_ROOT"
echo

prepare_kubeflow_build
echo
apply_kubeflow_build

# DEPLOY RAY
if [ "$INSTALL_RAY" = true ]; then
  echo "Installing Ray"
  /bin/bash "$SCRIPT_DIR/scripts/install_helm.sh"
  /bin/bash "$SCRIPT_DIR/scripts/install_ray.sh"
fi

echo
echo "Installation completed!"
echo

# TESTS
if [ "$RUN_TESTS" = "true" ]; then
  /bin/bash "$SCRIPT_DIR/scripts/run_tests.sh"
fi

exit 0
