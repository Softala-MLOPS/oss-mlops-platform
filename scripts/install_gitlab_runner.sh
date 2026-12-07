#!/usr/bin/env bash

set -euo pipefail

GITLAB_URL="${GITLAB_URL:-https://gitlab.com}"
GITLAB_RUNNER_TOKEN="${GITLAB_RUNNER_TOKEN:-}"
GITLAB_RUNNER_NAMESPACE="${GITLAB_RUNNER_NAMESPACE:-gitlab-runner}"
GITLAB_RUNNER_CHART_VERSION="${GITLAB_RUNNER_CHART_VERSION:-0.94.3}"
GITLAB_RUNNER_RELEASE="${GITLAB_RUNNER_RELEASE:-gitlab-runner}"
GITLAB_RUNNER_SECRET="${GITLAB_RUNNER_SECRET:-gitlab-runner-auth}"

if ! command -v kubectl >/dev/null 2>&1; then
  echo "kubectl is required to install GitLab Runner." >&2
  exit 1
fi

if ! command -v helm >/dev/null 2>&1; then
  echo "helm is required to install GitLab Runner." >&2
  exit 1
fi

if [[ -z "$GITLAB_RUNNER_TOKEN" ]]; then
  if [[ ! -t 0 ]]; then
    echo "Run this script interactively or set GITLAB_RUNNER_TOKEN in the environment." >&2
    exit 1
  fi
  read -r -s -p "GitLab runner authentication token (glrt-...): " GITLAB_RUNNER_TOKEN
  echo
fi

if [[ "$GITLAB_RUNNER_TOKEN" != glrt-* ]]; then
  echo "Expected a GitLab runner authentication token starting with 'glrt-'." >&2
  exit 1
fi

kubectl create namespace "$GITLAB_RUNNER_NAMESPACE" \
  --dry-run=client -o yaml | kubectl apply -f -

printf '%s' "$GITLAB_RUNNER_TOKEN" | kubectl create secret generic "$GITLAB_RUNNER_SECRET" \
  --namespace "$GITLAB_RUNNER_NAMESPACE" \
  --from-file=runner-token=/dev/stdin \
  --from-literal=runner-registration-token= \
  --dry-run=client -o yaml | kubectl apply -f -

helm repo add gitlab https://charts.gitlab.io --force-update
helm repo update gitlab

# The Kubernetes executor defaults to the x86_64 helper image. Pick the helper
# image that matches the cluster node architecture so jobs also work on arm64
# nodes (for example kind on Apple Silicon), not only on amd64 Linux/WSL hosts.
node_arch=$(kubectl get nodes -o jsonpath='{.items[0].status.nodeInfo.architecture}')
case "$node_arch" in
  amd64) helper_arch="x86_64" ;;
  arm64) helper_arch="arm64" ;;
  *)
    echo "Unsupported cluster node architecture: '$node_arch' (expected amd64 or arm64)." >&2
    exit 1
    ;;
esac

runner_version=$(helm show chart gitlab/gitlab-runner --version "$GITLAB_RUNNER_CHART_VERSION" \
  | awk '/^appVersion:/ {print $2}')
if [[ -z "$runner_version" ]]; then
  echo "Could not read the GitLab Runner version from chart $GITLAB_RUNNER_CHART_VERSION." >&2
  exit 1
fi

runner_config=$(mktemp)
trap 'rm -f "$runner_config"' EXIT
cat > "$runner_config" <<EOF
[[runners]]
  [runners.kubernetes]
    namespace = "{{ default .Release.Namespace .Values.runners.jobNamespace }}"
    image = "python:3.10"
    helper_image = "registry.gitlab.com/gitlab-org/gitlab-runner/gitlab-runner-helper:${helper_arch}-v${runner_version#v}"
EOF

echo "Using GitLab Runner $runner_version with the $helper_arch helper image (node architecture: $node_arch)."

helm upgrade --install "$GITLAB_RUNNER_RELEASE" gitlab/gitlab-runner \
  --namespace "$GITLAB_RUNNER_NAMESPACE" \
  --version "$GITLAB_RUNNER_CHART_VERSION" \
  --set-string "gitlabUrl=$GITLAB_URL" \
  --set-string "runners.secret=$GITLAB_RUNNER_SECRET" \
  --set-file "runners.config=$runner_config" \
  --set "rbac.create=true" \
  --wait \
  --timeout 5m

kubectl rollout status "deployment/$GITLAB_RUNNER_RELEASE" \
  --namespace "$GITLAB_RUNNER_NAMESPACE" \
  --timeout=5m

echo "GitLab Runner '$GITLAB_RUNNER_RELEASE' is installed in namespace '$GITLAB_RUNNER_NAMESPACE'."
