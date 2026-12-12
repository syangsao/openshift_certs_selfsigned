#!/usr/bin/env bash
# Step 1: generate a self-signed root CA and store it as a TLS secret consumed by
# the cert-manager CA Issuer (manifests/issuer.yaml).
#
# Idempotent: keeps an existing CA secret unless --force is passed. Replacing the
# CA invalidates every already-issued leaf until cert-manager renews them, so only
# force-replace on purpose.
source "$(dirname "${BASH_SOURCE[0]}")/lib.sh"

require_oc_login
require_cmd openssl
OSsl_VER="$(openssl version | awk '{print $2}')"
if [[ "$(printf '%s\n1.1.1\n' "$OSsl_VER" | sort -V | head -1)" != "1.1.1" ]]; then
  die "openssl >= 1.1.1 required (found ${OSsl_VER:-unknown}); -addext is unsupported on older releases"
fi

FORCE=0
[[ "${1:-}" == "--force" ]] && FORCE=1

if oc -n "$INGRESS_NS" get secret "$CA_SECRET" >/dev/null 2>&1; then
  if (( FORCE )); then
    warn "--force: deleting existing CA secret $INGRESS_NS/$CA_SECRET"
    oc -n "$INGRESS_NS" delete secret "$CA_SECRET"
  else
    log "CA secret $INGRESS_NS/$CA_SECRET already exists — keeping it."
    log "Distributable copy: $(ls "$REPO_ROOT/selfsigned-ca.crt" 2>/dev/null || echo 'selfsigned-ca.crt missing; re-extract from the secret (see README)')"
    log "Use --force only if you intentionally want a new trust anchor."
    exit 0
  fi
fi

WORKDIR="$(mktemp -d)"
trap 'rm -rf "$WORKDIR"' EXIT

log "generating self-signed CA (RSA 4096, SHA-256, 10-year validity)"
openssl req -x509 -newkey rsa:4096 -sha256 -days 3650 -nodes \
  -keyout "$WORKDIR/ca.key" -out "$WORKDIR/ca.crt" \
  -subj "/CN=openshift-selfsigned-ca" \
  -addext "basicConstraints=critical,CA:TRUE,pathlen:0" \
  -addext "keyUsage=critical,keyCertSign,cRLSign,digitalSignature"

log "creating Secret $INGRESS_NS/$CA_SECRET (kubernetes.io/tls)"
oc -n "$INGRESS_NS" create secret tls "$CA_SECRET" \
  --cert="$WORKDIR/ca.crt" --key="$WORKDIR/ca.key"

# Distributable public copy for client/bastion/node trust (gitignored).
cp "$WORKDIR/ca.crt" "$REPO_ROOT/selfsigned-ca.crt"

log "CA summary:"
oc -n "$INGRESS_NS" get secret "$CA_SECRET" -o jsonpath='{.data.tls\.crt}' \
  | base64 -d | openssl x509 -noout -subject -issuer -dates -fingerprint -sha256

log "Done. Distribute selfsigned-ca.crt to clients per README 'Client trust'."
log "Next: ./scripts/20-issue-cert.sh"