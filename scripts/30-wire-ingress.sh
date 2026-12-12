#!/usr/bin/env bash
# Step 3: point the default IngressController at the cert-manager-managed secret.
#
# Usage: 30-wire-ingress.sh [--trust-nodes]
#   --trust-nodes  also distribute the CA cluster-wide via proxy/cluster trustedCA
#                  (MCD restarts kubelet/CRI-O on each node; nodes briefly NotReady)
source "$(dirname "${BASH_SOURCE[0]}")/lib.sh"

require_oc_login

TRUST_NODES=0
for arg in "$@"; do
  case "$arg" in
    --trust-nodes) TRUST_NODES=1 ;;
    *) die "unknown option: $arg (usage: 30-wire-ingress.sh [--trust-nodes])" ;;
  esac
done

oc -n "$INGRESS_NS" get secret "$CERT" >/dev/null 2>&1 \
  || die "certificate Secret $INGRESS_NS/$CERT missing — run ./scripts/20-issue-cert.sh first"

log "patching IngressController 'default': spec.defaultCertificate.name=$CERT"
oc -n "$IC_NS" patch ingresscontroller.operator default --type=merge \
  -p "{\"spec\":{\"defaultCertificate\":{\"name\":\"$CERT\"}}}"

log "waiting for the router rollout (this is the one rolling update; later renewals hot-reload)"
oc -n "$INGRESS_NS" rollout status deployment/router-default --timeout=300s

if (( TRUST_NODES )); then
  log "distributing CA to nodes via proxy/cluster trustedCA"
  if ! oc -n openshift-config get configmap custom-ca >/dev/null 2>&1; then
    CA_CRT="$(mktemp)"
    trap 'rm -f "$CA_CRT"' EXIT
    oc -n "$INGRESS_NS" get secret "$CA_SECRET" -o jsonpath='{.data.tls\.crt}' | base64 -d > "$CA_CRT"
    oc -n openshift-config create configmap custom-ca --from-file=ca-bundle.crt="$CA_CRT"
  else
    log "configmap custom-ca already exists in openshift-config — reusing it"
    warn "verify its ca-bundle.crt matches the current CA secret ($CA_SECRET)"
  fi
  oc patch proxy/cluster --type=merge --patch='{"spec":{"trustedCA":{"name":"custom-ca"}}}'
  warn "MachineConfigDaemon will restart kubelet/CRI-O on every node (brief NotReady)."
  warn "Watch: oc get co && oc get mcp"
fi

log "IngressController state:"
oc -n "$IC_NS" get ingresscontroller default -o jsonpath='{.spec.defaultCertificate.name}' && echo

cat <<EOF

Done. Rollback (fall back to the operator-generated certificate):
  oc -n $IC_NS patch ingresscontroller.operator default --type=json \\
      -p '[{"op":"remove","path":"/spec/defaultCertificate"}]'

Next: ./scripts/40-verify.sh
EOF