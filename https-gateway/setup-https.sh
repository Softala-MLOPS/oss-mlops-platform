#!/bin/bash
set -eo pipefail
DIR="$(dirname "$(readlink -f "$0")")"

# envsubst
command -v envsubst >/dev/null 2>&1 || { echo "Installing gettext-base..."; sudo apt-get update -qq && sudo apt-get install -y gettext-base; }

# Inputs + validation
read -p "Let's Encrypt email: " EMAIL
read -p "Public domain (e.g. 195.148.21.146.sslip.io): " DOMAIN
if [ -z "$EMAIL" ] || [ -z "$DOMAIN" ]; then
  echo "Error: email and domain are required."; exit 1
fi

read -p "Issuer: [1] staging (default)  [2] prod: " CHOICE
if [ "$CHOICE" = "2" ]; then
  ISSUER=letsencrypt-prod
  read -p "WARNING: prod is rate-limited. Did you already run staging successfully? [y/N]: " OK
  [ "$OK" = "y" ] || { echo "Aborted — run staging first."; exit 1; }
else
  ISSUER=letsencrypt-staging
fi
export EMAIL DOMAIN

echo "==> Gateway + redirect"
kubectl apply -f "$DIR/gateway/kubeflow-gateway-tls.yaml"
kubectl apply -f "$DIR/gateway/virtualservice-redirect.yaml"

echo "==> Binding ingress gateway to host ports 80/443"
kubectl patch deploy istio-ingressgateway -n istio-system --type strategic --patch-file "$DIR/gateway/ingressgateway-hostport.yaml"
kubectl rollout status deploy istio-ingressgateway -n istio-system --timeout=120s

echo "==> Issuer: $ISSUER"
envsubst < "$DIR/issuers/clusterissuer-$ISSUER.yaml" | kubectl apply -f -

echo "==> Certificate (domain: $DOMAIN)"
sed "s/letsencrypt-staging/$ISSUER/" "$DIR/certificates/certificate-letsencrypt.yaml" | envsubst | kubectl apply -f -

echo "==> Waiting for certificate..."
kubectl wait --for=condition=Ready certificate/mlops-tls -n istio-system --timeout=300s
echo "Done: mlops-tls Ready (issuer: $ISSUER, domain: $DOMAIN)."
