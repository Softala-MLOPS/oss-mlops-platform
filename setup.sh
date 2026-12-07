#!/bin/bash

set -eoa pipefail

GITHUB_CONFIG_URL_ENV="${GITHUB_CONFIG_URL:-}"
GITHUB_PAT="${GITHUB_PAT:-}"

# Internal directory where to store platform settings
SCRIPT_DIR=$(dirname "$(readlink -f "$0")")
PLATFORM_DIR="$SCRIPT_DIR/.platform"
mkdir -p "$PLATFORM_DIR"
PLATFORM_CONFIG="$PLATFORM_DIR/.config"
cp "$SCRIPT_DIR/config.env" $PLATFORM_CONFIG

source $PLATFORM_CONFIG
GITHUB_CONFIG_URL="${GITHUB_CONFIG_URL_ENV:-$GITHUB_CONFIG_URL}"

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
echo "[1] Kubeflow (all components) (Kubeflow-ui/central-dashboard broken)"
echo "[2] Kubeflow (without monitoring) (Kubeflow-ui/central-dashboard broken)"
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

INSTALL_ARC=false
echo
read -p "Install the in-cluster GitHub Actions runner (ARC)? (y/n) (default is [n]): " choice
case "$choice" in
    y|Y ) INSTALL_ARC=true ;;
    * ) INSTALL_ARC=false ;;
esac

if [ "$INSTALL_ARC" = true ]; then
  if [ -z "$GITHUB_CONFIG_URL" ]; then
    read -p "GitHub repository or organization URL: " GITHUB_CONFIG_URL
  fi
  if [ -z "$GITHUB_PAT" ]; then
    read -s -p "GitHub PAT (classic, not saved to disk): " GITHUB_PAT
    echo
  fi
  if [ -z "$GITHUB_CONFIG_URL" ] || [ -z "$GITHUB_PAT" ]; then
    echo "ARC installation requires GITHUB_CONFIG_URL and GITHUB_PAT." >&2
    exit 1
  fi
fi

# Save selections to settings file
echo -e "\nDEPLOYMENT_OPTION=$DEPLOYMENT_OPTION" >> $PLATFORM_CONFIG
echo -e "\nINSTALL_LOCAL_REGISTRY=$INSTALL_LOCAL_REGISTRY" >> $PLATFORM_CONFIG
echo -e "\nINSTALL_RAY=$INSTALL_RAY" >> $PLATFORM_CONFIG
echo -e "\nINSTALL_ARC=$INSTALL_ARC" >> $PLATFORM_CONFIG
echo "GITHUB_CONFIG_URL=$GITHUB_CONFIG_URL" >> $PLATFORM_CONFIG
echo "ARC_RUNNER_SCALE_SET_NAME=$ARC_RUNNER_SCALE_SET_NAME" >> $PLATFORM_CONFIG
echo "ARC_MIN_RUNNERS=$ARC_MIN_RUNNERS" >> $PLATFORM_CONFIG
echo "ARC_MAX_RUNNERS=$ARC_MAX_RUNNERS" >> $PLATFORM_CONFIG
echo "ARC_CONTROLLER_VERSION=$ARC_CONTROLLER_VERSION" >> $PLATFORM_CONFIG
echo "ARC_RUNNER_VERSION=$ARC_RUNNER_VERSION" >> $PLATFORM_CONFIG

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

# KUBEFLOW BUILD HELPERS
# Builds the kustomize output, clears the Cg== caBundle placeholders,
# and splits CRDs (one file each) from everything else.
prepare_kubeflow_build() {
  local build_dir="$PLATFORM_DIR/kubeflow-build"
  local all_file="$build_dir/all.yaml"
  local crd_dir="$build_dir/crds"
  local rest_file="$build_dir/resources.yaml"

  rm -rf "$build_dir"
  mkdir -p "$crd_dir"

  echo "Building manifests..."
  kustomize build "$DEPLOYMENT_ROOT" > "$all_file"
  echo "Manifests built successfully."

  echo "Clearing empty caBundle placeholders..."
  sed -E 's/caBundle:[[:space:]]*"?Cg=="?/caBundle: ""/g' "$all_file" > "$all_file.tmp"
  mv "$all_file.tmp" "$all_file"

  echo "Splitting CRDs from other resources..."
  : > "$rest_file"
  awk -v crd_dir="$crd_dir" -v rest="$rest_file" '
    function flush(   f) {
      if (doc == "") return
      if (is_crd) {
        n_crd++
        f = sprintf("%s/crd_%03d.yaml", crd_dir, n_crd)
        printf "%s", doc > f
        close(f)
      } else {
        printf "%s", doc > rest
      }
      doc = ""
      is_crd = 0
    }
    /^---[ \t]*$/ { flush(); doc = $0 "\n"; next }
    /^kind:[ \t]*CustomResourceDefinition[ \t\r]*$/ { is_crd = 1 }
    { doc = doc $0 "\n" }
    END { flush() }
  ' "$all_file"

  echo "CRDs found: $(ls "$crd_dir" | wc -l | tr -d ' ')"
}
# Polls the CRD's Established condition by name until it is True.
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

# Applies CRDs one at a time with create (falling back to replace) so no
# last-applied-configuration annotation is written, then applies everything else.
apply_kubeflow_build() {
  local build_dir="$PLATFORM_DIR/kubeflow-build"
  local rest_file="$build_dir/resources.yaml"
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
  while true; do
    if kubectl apply -f "$rest_file"; then
        echo "Resources successfully applied."
        break
    else
        echo
        echo "Retrying to apply resources."
        echo "Be patient, this might take a while... (Errors are expected until all resources are available!)"
        echo
        echo "Help:"
        echo "  If the errors persists, please check the pods status with: kubectl get pods --all-namespaces"
        echo "  All pods should be either in Running state, or ContainerCreating if they are still starting up."
        echo "  Check specific pod errors with: kubectl describe pod -n [NAMESPACE] [POD_NAME]"
        echo "  For further help, see the Troubleshooting section in setup.md"
        echo

        sleep 10
    fi
  done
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

# DEPLOY IN-CLUSTER GITHUB ACTIONS RUNNER
if [ "$INSTALL_ARC" = true ]; then
  echo "Installing Actions Runner Controller"
  /bin/bash "$SCRIPT_DIR/scripts/install_helm.sh"
  GITHUB_PAT="$GITHUB_PAT" /bin/bash "$SCRIPT_DIR/scripts/install_arc_runner.sh"
fi

echo
echo "Installation completed!"
echo

# TESTS
if [ "$RUN_TESTS" = "true" ]; then
  /bin/bash "$SCRIPT_DIR/scripts/run_tests.sh"
fi

exit 0

