#!/usr/bin/env bash
# Step 1: establish the self-signed root CA consumed by the cert-manager CA Issuer
# (manifests/issuer.yaml).
#
# Default — cert-manager-native bootstrap (the upstream cert-manager "Bootstrapping CA
# issuers" recipe): manifests/selfsigned-bootstrap.yaml holds a selfSigned Issuer plus
# Certificate selfsigned-ca (isCA: true); cert-manager mints the root and stores the
# keypair in Secret selfsigned-ca-key-pair, which manifests/issuer.yaml signs leaves with.
# Requires spec.selfSigned in the Issuer CRD — 00-prereq-check.sh probes for it; confirmed
# on cert-manager Operator for Red Hat OpenShift 1.18.0 / OCP 4.20, where "Self-signed"
# is listed among tested issuer providers.
#
# Fallback — --openssl: generate the CA locally and store it as the Secret directly, for
# operator builds whose Issuer CRD predates spec.selfSigned. This script also switches to
# openssl mode automatically when the CRD probe finds no spec.selfSigned.
#
# Idempotent: keeps an existing CA unless --force is passed. Replacing the CA leaves
# already-issued leaves on the old root until their next renewal (<= 90 days), so only
# force-replace on purpose.
source "$(dirname "${BASH_SOURCE[0]}")/lib.sh"

require_oc_login
require_cmd openssl

FORCE=0
MODE="cert-manager"
for arg in "$@"; do
  case "$arg" in
    --force)   FORCE=1 ;;
    --openssl) MODE="openssl" ;;
    *) die "unknown option: $arg (usage: 10-create-ca.sh [--force] [--openssl])" ;;
  esac
done

if [[ "$MODE" == "cert-manager" ]] \
   && ! oc get crd issuers.cert-manager.io -o json 2>/dev/null | grep -q '"selfSigned"'; then
  warn "Issuer CRD does not expose spec.selfSigned — falling back to openssl mode"
  MODE="openssl"
fi

if [[ "$MODE" == "cert-manager" ]]; then
  NEED_APPLY=1
  if oc -n "$INGRESS_NS" get certificate "$BOOTSTRAP_CA_CERT" >/dev/null 2>&1; then
    READY="$(oc -n "$INGRESS_NS" get certificate "$BOOTSTRAP_CA_CERT" \
      -o jsonpath='{.status.conditions[?(@.type=="Ready")].status}' 2>/dev/null || true)"
    if (( FORCE )); then
      warn "--force: deleting Certificate $INGRESS_NS/$BOOTSTRAP_CA_CERT (its Secret $CA_SECRET goes with it)"
      oc -n "$INGRESS_NS" delete certificate "$BOOTSTRAP_CA_CERT" --wait=true --timeout=120s || true
      oc -n "$INGRESS_NS" delete secret "$CA_SECRET" --ignore-not-found
    elif [[ "$READY" == "True" ]]; then
      NEED_APPLY=0
      log "Root CA Certificate $INGRESS_NS/$BOOTSTRAP_CA_CERT already Ready — keeping it."
      log "Use --force only if you intentionally want a new trust-anchor replacement."
    else
      warn "Certificate $BOOTSTRAP_CA_CERT exists but Ready='$READY' — re-applying to nudge issuance"
    fi
  fi
  if (( NEED_APPLY )); then
    log "applying bootstrap chain (Issuer selfsigned-bootstrap + Certificate $BOOTSTRAP_CA_CERT)"
    oc apply -f "$REPO_ROOT/manifests/selfsigned-bootstrap.yaml"
    if ! oc -n "$INGRESS_NS" wait --for=condition=Ready "certificate/$BOOTSTRAP_CA_CERT" --timeout=120s; then
      oc -n "$INGRESS_NS" describe "certificate/$BOOTSTRAP_CA_CERT" || true
      die "root CA Certificate not Ready — see docs/troubleshooting.md"
    fi
  fi
else
  # ---- openssl fallback (operator builds without spec.selfSigned) ----
  OPENSSL_VER="$(openssl version | awk '{print $2}')"
  if [[ "$(printf '%s\n1.1.1\n' "$OPENSSL_VER" | sort -V | head -1)" != "1.1.1" ]]; then
    die "openssl >= 1.1.1 required for --openssl mode (found ${OPENSSL_VER:-unknown}); -addext is unsupported on older releases"
  fi
  if oc -n "$INGRESS_NS" get secret "$CA_SECRET" >/dev/null 2>&1; then
    if (( FORCE )); then
      warn "--force: deleting existing CA secret $INGRESS_NS/$CA_SECRET"
      oc -n "$INGRESS_NS" delete secret "$CA_SECRET"
    fi
  fi
  if ! oc -n "$INGRESS_NS" get secret "$CA_SECRET" >/dev/null 2>&1; then
    WORKDIR="$(mktemp -d)"
    trap 'rm -rf "$WORKDIR"' EXIT
    log "generating self-signed CA with openssl (RSA 4096, SHA-256, 10-year validity)"
    openssl req -x509 -newkey rsa:4096 -sha256 -days 3650 -nodes \
      -keyout "$WORKDIR/ca.key" -out "$WORKDIR/ca.crt" \
      -subj "/CN=openshift-selfsigned-ca" \
      -addext "basicConstraints=critical,CA:TRUE,pathlen:0" \
      -addext "keyUsage=critical,keyCertSign,cRLSign,digitalSignature"
    log "creating Secret $INGRESS_NS/$CA_SECRET (kubernetes.io/tls)"
    oc -n "$INGRESS_NS" create secret tls "$CA_SECRET" \
      --cert="$WORKDIR/ca.crt" --key="$WORKDIR/ca.key"
  else
    log "CA secret $INGRESS_NS/$CA_SECRET already exists — keeping it."
    log "Use --force only if you intentionally want a new trust-anchor replacement."
  fi
fi

if oc -n "$INGRESS_NS" get secret "$CA_SECRET" >/dev/null 2>&1; then
  oc -n "$INGRESS_NS" get secret "$CA_SECRET" -o jsonpath='{.data.tls\.crt}' | base64 -d > "$REPO_ROOT/selfsigned-ca.crt"
  log "CA summary:"
  oc -n "$INGRESS_NS" get secret "$CA_SECRET" -o jsonpath='{.data.tls\.crt}' \
    | base64 -d | openssl x509 -noout -subject -issuer -dates -fingerprint -sha256
  log "Distributable copy written to selfsigned-ca.crt (gitignored) — distribute per README 'Client trust'."
else
  warn "CA secret $INGRESS_NS/$CA_SECRET not found after bootstrap — investigation required"
fi

log "Next: ./scripts/20-issue-cert.sh"