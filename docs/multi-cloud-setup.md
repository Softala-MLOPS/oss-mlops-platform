# Multi-cloud Setup Guide

This is a guide for connecting a k8s cluster (CSC cPouta) running the OSS-MLOps Platform to an external k3s cluster (Verda), then offloading ML workloads from the platform's development pipeline to the external cluster. This guide serves as a proof of concept for offloading workloads from the platform to a cluster on a different cloud provider.

It is the manual reference: the automated equivalent is
[multicloud.md](./multicloud.md), and the setup scripts are documented in
[easy-setup-info.md](./easy-setup-info.md).

Related:  
[provider-manager.md](./provider-manager.md) (automated provider lifecycle)  
[verda-instance-setup.md](./verda-instance-setup.md) (provider VM in the web console)

## Contents

1. [Architecture overview](#1-architecture-overview)
2. [Prerequisites](#2-prerequisites)
3. [Set up the clusters](#3-set-up-the-clusters)
4. [Install Liqo on both clusters](#4-install-liqo-on-both-clusters)
5. [Connect the clusters](#5-connect-the-clusters)
6. [Offload workloads to cluster-b](#6-offload-workloads-to-cluster-b)

## 1. Architecture overview

![MLOps cluster federation](./assets/clustering-overview.svg)

### 1.1 The two environments

Consumer VM: k8s **OSS-MLOps Platform** (CSC cPouta)

| Component | Value |
| --------- | ----- |
| Cloud provider | CSC cPouta |
| RAM | 32 GB |
| vCPUs | 8 |
| Disk | 80 GB |
| Network | Floating IP (NAT) |
| OS | Ubuntu 24.04 LTS |
| Kubernetes distribution | k8s kind |

Provider VM: k3s **cluster-b** (Verda)

| Component | Value |
| --------- | ----- |
| Cloud provider | Verda |
| RAM | 16 GB (minimum for testing) |
| vCPUs | 4 (minimum for testing) |
| Disk | 50 GB |
| Network | Public IP (IPv4) |
| OS | Ubuntu 24.04 LTS |
| Kubernetes distribution | k3s |

> **Note:** One of the VMs must have a public IP address. If both machines are behind NAT, the connection cannot be established. The CSC cPouta VM is behind NAT, so the Verda VM provides the public IP.

### 1.2 Technologies

The key software addition is [Liqo](https://docs.liqo.io/en/v1.2.0/), which manages the connection between the two clusters. It also takes care of:

- VPN tunneling for inter-cluster connections
- Setup and management of a virtual node
- Namespace extension between nodes
- Offloading strategy for pods under said namespace

These are all the technologies added for multi-cloud support:

| Technology | Role |
| ---------- | ---- |
| k3s | Kubernetes distribution on the provider VM |
| Liqo | Cross-cluster peering, scheduling and VPN |
| liqoctl | Liqo CLI (multicluster networking + scheduling) |
| Helm | Installed indirectly by liqoctl |
| WireGuard (built-in) | Cross-cluster VPN tunnel, created automatically by Liqo |

## 2. Prerequisites

- The consumer VM (cPouta) has the OSS-MLOps Platform correctly installed, see: [OSS-MLOps Platform installation guide](https://github.com/OSS-MLOPS-PLATFORM/oss-mlops-platform/blob/main/tools/CLI-tool/Installations%2C%20setups%20and%20usage.md).
- The provider VM (Verda) instance is set up correctly and has a public IP, see: [Verda Instance Setup Guide](./verda-instance-setup.md).
- Both environments are reachable over SSH.

## 3. Set up the clusters

### 3.1 Consumer cluster (cPouta VM)

No additional cluster setup. Only requirement: the OSS-MLOPS Platform repository is cloned and installed (see [Prerequisites](#2-prerequisites)).

The local consumer installation (jq and the Verda CLI, plus liqoctl + Liqo in sections 4.1 and 4.2 below) is automated by [`../tools/consumer-setup.sh`](../tools/consumer-setup.sh). Run it before `multicloud-setup.sh`, or answer yes to the first question in `tools/configure.sh`, which runs it immediately before asking the remaining configuration questions. The same wizard then offers to configure Verda API credentials with `verda auth login` and verifies them with `verda status`.

### 3.2 Provider cluster (Verda VM)

#### Option A: Automated setup (recommended)

You may have already run the setup script if you followed the [Verda Instance Setup Guide](./verda-instance-setup.md), in which case **skip to section 4**.

Run the bootstrap from a clone of this repository after logging in via SSH:

```bash
git clone https://github.com/Softala-MLOPS/WT26H2-Multi-Cloud-Support.git
bash WT26H2-Multi-Cloud-Support/tools/cluster-setup-verda.sh
```

If you paste it into a Verda startup script instead, add
[`../tools/liqo-version.conf`](../tools/liqo-version.conf) next to it: the
bootstrap refuses to run without the Liqo version file (or an explicit
`LIQO_VERSION` override), so both ends install the same release. For GPU
support, prefix the command with `ENABLE_NVIDIA_TOOLKIT=true`.

See [`../tools/cluster-setup-verda.sh`](../tools/cluster-setup-verda.sh) for the full script.

#### Option B: Manual setup

The provider runs only k3s + Liqo; the OSS-MLOps Platform stays on the
consumer.

```bash
apt update
```

Install k3s:

```bash
curl -sfL https://get.k3s.io | sh -
```

Export the kubeconfig:

```bash
sudo cat /etc/rancher/k3s/k3s.yaml > ~/cluster-b.yaml
chmod 600 ~/cluster-b.yaml
mkdir -p /root/.kube
sudo cat /etc/rancher/k3s/k3s.yaml > /root/.kube/config
```

The automated bootstrap additionally installs the base packages, the NVIDIA
toolkit (GPU providers) and Liqo itself; a manual provider continues with
sections 4.1 and 4.3.

## 4. Install Liqo on both clusters

> **Note:** The Verda setup script may already install some of these tools, but verify that they're installed on **both** machines before skipping any sections.

### 4.1 Install liqoctl (on both VMs)

> **Consumer (cPouta):** run [`../tools/consumer-setup.sh`](../tools/consumer-setup.sh) instead. It installs `liqoctl` at the shared Liqo version from [`../tools/liqo-version.conf`](../tools/liqo-version.conf) and forces a stale client (for example 1.0.1 against a 1.2.0 server) to be replaced, then installs Liqo (section 4.2) at the same version. The manual commands below remain the provider-side reference, using v1.2.0 as an example.

```bash
LIQO_VERSION="v1.2.0"   # example; use the value from tools/liqo-version.conf

curl --fail -LS \
  "https://github.com/liqotech/liqo/releases/download/${LIQO_VERSION}/liqoctl-linux-amd64.tar.gz" \
  | tar -xz

sudo install -o root -g root -m 0755 liqoctl /usr/local/bin/liqoctl
```

Verify the client (no cluster needed):

```bash
liqoctl version --client
```

Expected output:

```
Client version: v1.2.0
```

`liqoctl version` without `--client` additionally reads the Liqo server from
the **current kubeconfig** (the local/consumer cluster, or the provider when
`--kubeconfig cluster-b.yaml` is used). It does not report the peer's version;
do not treat that line as the provider version unless you pointed it there.

### 4.2 Install Liqo (OSS-MLOps Platform)

> `consumer-setup.sh` auto-detects both CIDRs and installs Liqo for you; the
> commands below are the manual equivalent.

Get the platform-specific CIDRs

Pod CIDR:

```bash
kubectl get nodes -o jsonpath='{.items[0].spec.podCIDR}'
echo
```

Service CIDR:

```bash
kubectl cluster-info dump | grep -m1 -E "service-cluster-ip-range|serviceSubnet"
```

Install Liqo, use the CIDRs you got from the previous commands:

```bash
liqoctl install --cluster-id kind-mlops-platform --pod-cidr 10.244.0.0/24 --service-cidr 10.96.0.0/16
```

### 4.3 Install Liqo (cluster-b)

```bash
liqoctl install k3s --cluster-id cluster-b
```

Verify on both clusters:

```bash
liqoctl info
```

Expected: "Installation health: Liqo is healthy"

## 5. Connect the clusters

### 5.1 Transfer the cluster-b kubeconfig to the consumer

Here it is served via `http.server`, but SCP works too.

On **cluster-b**:

```bash
python3 -m http.server 8080
```

Expected: `Serving HTTP on 0.0.0.0 port 8080...`

On **OSS-MLOps Platform** (use the public IP of cluster-b):

```bash
wget http://<cluster-b-public-ip>:8080/cluster-b.yaml -O cluster-b.yaml
```

Verify:

```bash
ls -l cluster-b.yaml
```

### 5.2 Fix certificate validation (rewrite server IP in cluster-b.yaml)


On **OSS-MLOps Platform**, edit `cluster-b.yaml` and change the server address to the public IP:

```bash
nano cluster-b.yaml
```

```
server: https://<cluster-b-public-ip>:6443
```

> **Note:** This might already be correct if you used the latest `cluster-setup-verda.sh` install script.

Verify the connection:

```bash
kubectl --kubeconfig cluster-b.yaml get nodes
```

You should see the provider VM node appear.

### 5.3 Establish the Liqo peering

On **OSS-MLOps Platform**:

```bash
liqoctl peer --kubeconfig ~/.kube/config --remote-kubeconfig cluster-b.yaml
```

> **Note:** If cluster-b was recreated (new VM) with the same cluster-id, peering may fail at the authentication step with `Unable to ensure signed nonce secret: nonce secret already exists with a different nonce`. This is a stale nonce left over from the previous peering. Delete it on **OSS-MLOps Platform**:
>
> ```bash
> kubectl delete secret liqo-signed-nonce -n liqo-tenant-cluster-b
> ```
>
> Then re-run the previous command (`liqoctl peer...`)

Validate peering on **both** VMs:

```bash
liqoctl info
```

You should see the other cluster appear in the "Active Peerings" section.

## 6. Offload workloads to cluster-b

Liqo requires namespaces to be offloaded before scheduling. The OSS-MLOps Platform schedules training workloads under the `kubeflow` namespace. Liqo's default offloading strategy is **LocalAndRemote**, which schedules future pods on the node with the most available resources.

**Offloading simplification:**

![Offloading chart](./assets/offloading.svg)

### 6.1 Offload the `kubeflow` namespace

On **OSS-MLOps Platform**:

```bash
liqoctl offload namespace kubeflow --namespace-mapping-strategy EnforceSameName
```

This:

* Enables cross-cluster scheduling
* Creates the Kubeflow namespace on **cluster-b**
* Removes the Liqo protective taint
* Enables automatic remote scheduling

> **GPU workloads:** Liqo injects the virtual-node toleration at admission
> time, so a GPU pod created before a provider is peered would stay `Pending`
> forever. [`../tools/consumer-setup.sh`](../tools/consumer-setup.sh) installs
> [`../tools/offload-admission-policy.yaml`](../tools/offload-admission-policy.yaml),
> which adds it up front; verify with
> `kubectl get mutatingadmissionpolicy offload-gpu-pods`.

### 6.2 Enable cross-cluster service discovery

The demo pipeline reaches MLflow and MinIO through internal DNS names (`mlflow.mlflow.svc.cluster.local`, `mlflow-minio-service.mlflow.svc.cluster.local`). These services run in the `mlflow` namespace on cPouta and aren't visible from cluster-b by default.

Offload the `mlflow` namespace with the **Local pod strategy**, which keeps the MLflow pods on cPouta while Liqo's **Service Reflection** mirrors only the Service and EndpointSlice resources to cluster-b. `EnforceSameName` keeps the namespace name identical on both clusters, so `svc.cluster.local` DNS resolution works as expected.

```bash
liqoctl offload namespace mlflow --namespace-mapping-strategy EnforceSameName --pod-offloading-strategy Local
```

Refer to [Liqo service offloading](https://docs.liqo.io/en/stable/examples/service-offloading.html) documentation for more details.

### 6.3 Offload `istio-system` for the inference step

If the pipeline also uses the inference step (KServe via Istio), offload the namespace the same way. This is needed because the inference step calls `istio-ingressgateway.istio-system.svc.cluster.local`, which pods on cluster-b can only resolve once the service is mirrored too:

```bash
liqoctl offload namespace istio-system --namespace-mapping-strategy EnforceSameName --pod-offloading-strategy Local
```

> `multicloud-setup.sh` does this automatically when it detects KServe (pass `--no-inference` to skip it).

### 6.4 Run the test workload (Wine Quality / demo pipeline)

If you're just doing a quick baseline test, you can use a repo you've run the pipeline from successfully before. The goal is to trigger the pipeline and watch the platform offload its steps to cluster-b. For a fuller guide on running the platform, see: [OSS-MLOps Platform installation guide](https://github.com/OSS-MLOPS-PLATFORM/oss-mlops-platform/blob/main/tools/CLI-tool/Installations%2C%20setups%20and%20usage.md).

1. **Install** [JupyterLab Desktop](https://github.com/jupyterlab/jupyterlab-desktop) on your local machine
   - The JupyterLab CLI (`jupyter lab`) or Jupyter Notebook may also be used.

2. **Port-forward the services** (one terminal window per service):

   ```bash
   kubectl -n mlflow port-forward svc/mlflow 5000:5000
   ```

   ```bash
   kubectl -n kubeflow port-forward svc/ml-pipeline-ui 8080:80
   ```

   The Kubeflow interface is now available at `http://localhost:8080/`.

3. **Clone the OSS-MLOPS Platform repository:**

   ```bash
   git clone https://github.com/OSS-MLOPS-PLATFORM/oss-mlops-platform.git
   ```

4. **Open the repository in JupyterLab Desktop** and run the demo pipeline notebook:
   * Open the cloned `oss-mlops-platform` folder directly in JupyterLab Desktop
   * Restart the kernel
   * Ensure the correct Python environment is selected

### 6.5 Verify scheduling

On **OSS-MLOps Platform**:

```bash
kubectl get pods -n kubeflow -o wide
```

Seeing the `kubeflow` pods show a status of `Running` or `Completed` and `cluster-b` appearing in the `Node` column means the run succeeded. Your number of pods and what is being offloaded may vary based on your specific workload.

You can check **cluster-b** as well:

```bash
kubectl get pods --all-namespaces -o wide
```

> **Note:** If the pipeline is run multiple times, it may fail at the **deploy-model** step due to a stale ISVC (InferenceService). If this happens, run `kubectl -n kserve-inference delete isvc wine-quality`, then re-trigger the pipeline.

## Authors

Brown Ikechukwu Aniebonam, Kosti Kangasmaa, Jouni Tuomela & Eemil Airaksinen (WT 25H2)

Qi Zhen & Emanuela Luciani (WT 26H1)

Leevi Vehviläinen (WT 26H2)

Original charts by Jouni Tuomela. Updated by Leevi Vehviläinen.
