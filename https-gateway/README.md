# HTTPS Gateway

Adds an HTTPS gateway in front of the platform using the Istio ingress gateway, with certificates issued and auto-renewed by cert-manager and Let's Encrypt. Out of the box the platform services Kubeflow Pipelines, MLflow, Grafana, Prometheus and MinIO are served over plain HTTP. Locally that is acceptable, but once the platform is reached by multiple users or over a VM, HTTPS is needed.

## Architecture

```mermaid
flowchart LR
  client["Browser / API client"] -->|HTTPS 443| gw["Istio ingress gateway<br/>(TLS termination)"]
  client -. HTTP 80 → 301 redirect .-> gw
  gw --> ui["Kubeflow Pipelines UI (/)"]
  gw --> mlflow["MLflow (/mlflow/)"]
  gw --> graf["Grafana (/grafana/)"]
  gw --> prom["Prometheus (/prometheus/)"]
  gw --> minio["MinIO S3 API (/minio/)"]
  cm["cert-manager + Let's Encrypt"] -. issues & renews cert .-> gw
```

## Prerequisites

* The platform must be installed first with deployment option 5 (Standalone KFP and Kserve). This provides Istio and cert-manager, which the gateway depends on.
* A public domain that resolves to the node's public IP. `sslip.io` works with no DNS setup, e.g. `195.148.21.146.sslip.io`.
* Ports 80 and 443 open to the node. Port 80 is required for the Let's Encrypt ACME HTTP-01 challenge and port 443 for HTTPS access.

## Installation

Set your own domain:

```
cd https-gateway
export DOMAIN=<your-domain>
```

Install the HTTPS gateway with:

```
./setup-https.sh
```

The script asks for the Let's Encrypt email, the public domain and the issuer: `[1]` staging or `[2]` production. Run staging first to validate the setup, then run the script again and choose production for a browser-trusted certificate.

WARNING: Let's Encrypt production has a weekly rate limit per domain. Always validate with staging before switching to production.

The script applies the gateway and the HTTP-to-HTTPS redirect, binds the Istio ingress gateway to host ports 80/443, creates the chosen issuer and requests the certificate. It finishes when the certificate reaches `Ready` status.

## Routing

Apply the service routes:

```
kubectl apply -f routing/platform-routes.yaml
envsubst < routing/minio-s3-host.yaml | kubectl apply -f -
bash routing/service-subpath.sh
```

This exposes the services under one domain:

* `/` — Kubeflow Pipelines UI
* `/mlflow/` — MLflow
* `/grafana/` — Grafana
* `/prometheus/` — Prometheus
* `/minio/` — MinIO S3 API
* `minio.<domain>` — MinIO S3 API for S3 clients (host-based route, no path rewrite, keeps SigV4 signatures valid)

## Verify

Open `https://<your-domain>/` in a browser. The Kubeflow Pipelines dashboard should load with a trusted certificate. Check the sub-paths as well: `/mlflow/`, `/grafana/`, `/prometheus/`, `/minio/`.

## Running the demo over HTTPS

The demo pipeline is in `tutorials/demo_notebooks/demo_pipeline_standalone_kfp`. Its client connects to `KFP_ENDPOINT = "https://<domain>"`.

From any machine other than the gateway VM (laptop, another server, or a notebook pod in the cluster) this works directly. On the gateway VM itself, the VM cannot reach its own public IP (a standard cloud NAT hairpin limitation); add a loopback entry first so the client reaches the gateway over HTTPS:

```
printf '127.0.0.1 <domain>\n127.0.0.1 minio.<domain>\n' | sudo tee -a /etc/hosts
```

WARNING: Remove this entry before issuing or renewing the certificate. The ACME HTTP-01 self-check requires the domain to resolve to the real public IP.

Run the full pipeline (pull data → preprocess → train → evaluate → deploy → inference) with:

```
cd tutorials/demo_notebooks/demo_pipeline_standalone_kfp
jupyter nbconvert --to notebook --execute demo-pipeline.ipynb --output executed-demo.ipynb --ExecutePreprocessor.timeout=1200
```

The run succeeds when the workflow reaches `Succeeded` and the `wine-quality` InferenceService is `Ready`:

```
kubectl get workflow -n kubeflow
kubectl get inferenceservice -n kserve-inference
```

## Troubleshooting

### Certificate stuck in `pending`, self-check connection refused to 127.0.0.1:80

A stale `/etc/hosts` entry maps the domain to `127.0.0.1`, so cert-manager's self-check hits the pod's own loopback. Remove the line, flush DNS, and delete the challenges to retry:

```
sudo sed -i '/<domain>/d' /etc/hosts
sudo resolvectl flush-caches
kubectl delete challenge --all -n istio-system
```

### Self-check connection refused to the real IP:80

The platform ships `istio-ingressgateway` as a ClusterIP, so nothing listens on node ports 80/443. Apply the host-port binding (this is automated in `setup-https.sh`):

```
kubectl patch deploy istio-ingressgateway -n istio-system --type strategic --patch-file gateway/ingressgateway-hostport.yaml
```

### Cannot reach the site from outside

The firewall or security group is blocking the port. Open port 443 (to your client IP, or `0.0.0.0/0`) and port 80 (for ACME).

### `rate limit` from Let's Encrypt

Too many production certificates were issued for the same domain in one week. Validate with staging first and only switch to production once it succeeds.

## Known limitations and future work

* Only tested with deployment option 5 (Standalone KFP and Kserve). Other deployment options were not available during development and are not verified.
* Certificate renewal is automatic, but on the gateway VM it requires the loopback `/etc/hosts` entry to be absent during the ACME self-check. A fully hands-off setup could use a CoreDNS split-horizon override or a DNS-01 challenge.
* An nginx-ingress route exists as a second option from an earlier proof of concept, but this implementation uses Istio, which the platform already runs.
* In-cluster traffic stays on plain HTTP, which is acceptable inside the trusted cluster boundary. Service-mesh mTLS is a separate future step.
