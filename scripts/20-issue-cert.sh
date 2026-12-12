#!/usr/bin/env bash
# Step 2: apply the CA Issuer and the wildcard Certificate, then wait for Ready.
source "$(dirname "${BASH_SOURCE[0]}")/lib.sh"

require_oc_login

DOMAIN="$(app_domain)"

if oc -n "$INGRESS_NS" get certificate "$BOOTSTRAP_CA_CERT" >/dev/null 2>&1; then
  oc -n "$INGRESS_NS" wait --for=condition=Ready "certificate/$BOOTSTRAP_CA_CERT" --timeout=120s \
    || die "root CA Certificate $BOOTSTRAP_CA_CERT not Ready — run ./scripts/10-create-ca.sh"
fi
oc -n "$INGRESS_NS" get secret "$CA_SECRET" >/dev/null 2>&1 \
  || die "CA secret $INGRESS_NS/$CA_SECRET missing — run ./scripts/10-create-ca.sh (adds --openssl on builds without spec.selfSigned)"

log "applying Issuer $INGRESS_NS/$ISSUER"
oc apply -f "$REPO_ROOT/manifests/issuer.yaml"

log "rendering Certificate '$CERT' for domain '$DOMAIN'"
sed "s/__APP_DOMAIN__/${DOMAIN}/g" "$REPO_ROOT/manifests/certificate.yaml" | oc apply -f -

log "waiting for Certificate $CERT to become Ready (cert-manager issues + stores the secret)"
if ! oc -n "$INGRESS_NS" wait --for=condition=Ready "certificate/$CERT" --timeout=180s; then
  warn "Certificate not Ready within timeout; diagnostics:"
  oc -n "$INGRESS_NS" describe "certificate/$CERT" || true
  oc -n "$INGRESS_NS" get events --field-selector "involvedObject.name=$CERT" --sort-by=.lastTimestamp 2>/dev/null | tail -n 20 || true
  die "see docs/troubleshooting.md ('Certificate stuck not Ready')"
fi

log "issued certificate details:"
oc -n "$INGRESS_NS" get secret "$CERT" -o jsonpath='{.data.tls\.crt}' \
  | base64 -d | openssl x509 -noout -subject -issuer -dates -ext subjectAltName

log "Done. Next: ./scripts/30-wire-ingress.sh"