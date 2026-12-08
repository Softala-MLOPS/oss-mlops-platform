#!/bin/bash
# Serve Grafana and Prometheus under the HTTPS sub-path used by platform-routes.
# Usage: DOMAIN=<your-domain> ./service-subpath.sh
set -eo pipefail
: "${DOMAIN:?set DOMAIN, e.g. DOMAIN=195.148.21.146.sslip.io}"
kubectl set env deployment/grafana -n monitoring GF_SERVER_ROOT_URL="https://${DOMAIN}/grafana/" GF_SERVER_SERVE_FROM_SUB_PATH=true
kubectl patch deployment prometheus-deployment -n monitoring --type=json -p "[{\"op\":\"replace\",\"path\":\"/spec/template/spec/containers/0/args\",\"value\":[\"--config.file=/etc/prometheus/prometheus.yml\",\"--storage.tsdb.path=/prometheus/\",\"--storage.tsdb.retention.time=15d\",\"--web.external-url=https://${DOMAIN}/prometheus/\"]}]"
