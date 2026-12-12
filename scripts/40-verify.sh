#!/usr/bin/env bash
# Step 4: verify the whole chain — Certificate Ready, secret contents sane,
# IngressController wired, authentication operator recovering, and (optionally)
# the certificate actually served by a router matches the secret.
#
# Optional live-probe env vars:
#   TLS_PROBE_HOST  routable address of the router (IP or hostname) — enables probe
#   TLS_PROBE_PORT  defaults to 443
#   TLS_PROBE_SNI   SNI/hostname to request; defaults to oauth-openshift.$APP_DOMAIN
source "$(dirname "${BASH_SOURCE[0]}")/lib.sh"

require_oc_login
require_cmd openssl

FAIL=0
pass() { printf 'PASS  %s\n' "$*"; }
fail() { printf 'FAIL  %s\n' "$*"; FAIL=1; }

DOMAIN="$(app_domain)"

log "1) Certificate status"
READY="$(oc -n "$INGRESS_NS" get certificate "$CERT" -o jsonpath='{.status.conditions[?(@.type=="Ready")].status}' 2>/dev/null || true)"
if [[ "$READY" == "True" ]]; then pass "Certificate $CERT is Ready"; else fail "Certificate $CERT Ready='$READY' (oc describe certificate/$CERT -n $INGRESS_NS)"; fi

log "2) Secret contents ($INGRESS_NS/$CERT)"
WORKDIR="$(mktemp -d)"; trap 'rm -rf "$WORKDIR"' EXIT
if ! oc -n "$INGRESS_NS" get secret "$CERT" >/dev/null 2>&1; then
  fail "Secret $INGRESS_NS/$CERT not found — run 20-issue-cert.sh, then 30-wire-ingress.sh"
else
  oc -n "$INGRESS_NS" get secret "$CERT" -o jsonpath='{.data.tls\.crt}' | base64 -d > "$WORKDIR/tls.crt"
  oc -n "$INGRESS_NS" get secret "$CERT" -o jsonpath='{.data.tls\.key}' | base64 -d > "$WORKDIR/tls.key"
  oc -n "$INGRESS_NS" get secret "$CERT" -o jsonpath='{.data.tls\.crt}' | base64 -d \
    | openssl x509 -noout -subject -issuer -dates -ext subjectAltName

  openssl x509 -in "$WORKDIR/tls.crt" -noout -checkend 0 >/dev/null 2>&1 \
    && pass "leaf certificate is currently valid (not expired)" \
    || fail "leaf certificate is EXPIRED"

  if openssl x509 -in "$WORKDIR/tls.crt" -noout -checkend 2592000 >/dev/null 2>&1; then
    pass "leaf expires more than 30 days from now (renewBefore headroom OK)"
  else
    warn "leaf expires within 30 days — check cert-manager renewal (renewBefore/renewal window)"
  fi

  CERT_MOD="$(openssl x509 -in "$WORKDIR/tls.crt" -noout -modulus 2>/dev/null || echo PARSE_ERROR)"
  KEY_MOD="$(openssl rsa -in "$WORKDIR/tls.key" -noout -modulus 2>/dev/null || echo PARSE_ERROR)"
  if [[ "$CERT_MOD" == "$KEY_MOD" && "$CERT_MOD" != "PARSE_ERROR" && -n "$CERT_MOD" ]]; then
    pass "private key matches certificate"
  else
    fail "private key does NOT match certificate (or cert/key unparseable)"
  fi

  SAN_LINE="$(openssl x509 -in "$WORKDIR/tls.crt" -noout -ext subjectAltName 2>/dev/null | tail -1)"
  if [[ "$SAN_LINE" == "*.${DOMAIN}"* ]]; then
    pass "SAN covers *.${DOMAIN}"
  else
    fail "SAN line does not contain *.${DOMAIN}: ${SAN_LINE:-<none>}"
  fi
fi

log "3) IngressController wiring"
WIRED="$(oc -n "$IC_NS" get ingresscontroller default -o jsonpath='{.spec.defaultCertificate.name}' 2>/dev/null || true)"
[[ "$WIRED" == "$CERT" ]] \
  && pass "IngressController 'default' uses secret '$CERT'" \
  || fail "IngressController defaultCertificate='${WIRED:-<unset>}' (expected '$CERT') — run 30-wire-ingress.sh"

log "4) Authentication operator health (informational)"
oc get clusteroperator authentication \
  -o jsonpath='{range .status.conditions[?(@.type=="Degraded")]}Degraded={.status} message={.message}{"\n"}{end}' 2>/dev/null \
  || warn "could not read authentication clusteroperator status"

log "5) Live TLS probe"
if [[ -n "${TLS_PROBE_HOST:-}" ]]; then
  PORT="${TLS_PROBE_PORT:-443}"
  SNI="${TLS_PROBE_SNI:-oauth-openshift.${DOMAIN}}"
  SERVED="$(echo | openssl s_client -connect "${TLS_PROBE_HOST}:${PORT}" -servername "$SNI" 2>/dev/null \
    | openssl x509 -noout -fingerprint -sha256 2>/dev/null | cut -d= -f2)"
  if [[ ! -s "$WORKDIR/tls.crt" ]]; then
    log "fingerprint comparison skipped — leaf secret unavailable (see step 2)"
  else
    SECRET_FP="$(openssl x509 -in "$WORKDIR/tls.crt" -noout -fingerprint -sha256 | cut -d= -f2)"
    if [[ -n "$SERVED" ]]; then
      if [[ "$SERVED" == "$SECRET_FP" ]]; then
        pass "router serves the expected certificate (SNI $SNI, sha256 $SERVED)"
      else
        fail "served fingerprint $SERVED != secret fingerprint $SECRET_FP"
      fi
    else
      fail "no certificate retrieved from ${TLS_PROBE_HOST}:${PORT} (SNI $SNI) — check reachability/DNS"
    fi
  fi
else
  log "skipped (set TLS_PROBE_HOST=<router-ip> to enable; e.g. TLS_PROBE_HOST=10.0.0.5 ./scripts/40-verify.sh)"
fi

echo
if (( FAIL )); then
  die "one or more checks FAILED — see docs/troubleshooting.md"
fi
log "all checks passed"