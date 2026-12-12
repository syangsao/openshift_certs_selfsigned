#!/usr/bin/env bash
# Step 0: verify prerequisites and back up the currently used certificate secrets.
source "$(dirname "${BASH_SOURCE[0]}")/lib.sh"

require_oc_login
require_cmd openssl

log "cluster version:"
oc get clusterversion -o jsonpath='{.items[0].status.desired.version}' && echo

log "cert-manager CRDs:"
for crd in certificates.cert-manager.io issuers.cert-manager.io clusterissuers.cert-manager.io; do
  oc get crd "$crd" >/dev/null 2>&1 || die "CRD $crd not found — install the cert-manager Operator for Red Hat OpenShift first"
  log "  ok: $crd"
done

log "selfSigned issuer support (cert-manager-native CA bootstrap):"
if oc get crd issuers.cert-manager.io -o json 2>/dev/null | grep -q '"selfSigned"'; then
  log "  ok: spec.selfSigned present — 10-create-ca.sh will bootstrap the CA via cert-manager"
else
  warn "spec.selfSigned absent — 10-create-ca.sh will fall back to '--openssl' mode automatically"
fi

log "cert-manager Operator for Red Hat OpenShift version:"
CSV="$(oc get csv -A --no-headers 2>/dev/null | awk '$2 ~ /cert-manager/ {print $1, $2; exit}')"
[[ -n "$CSV" ]] || die "no cert-manager CSV found; install 'cert-manager Operator for Red Hat OpenShift' from OperatorHub"
read -r CSV_NS CSV_NAME <<<"$CSV"
CM_VER="$(oc -n "$CSV_NS" get csv "$CSV_NAME" -o jsonpath='{.spec.version}')"
CM_VER="${CM_VER#v}"
log "  $CSV_NAME version $CM_VER"
if [[ "$(printf '%s\n1.13.0\n' "$CM_VER" | sort -V | head -1)" != "1.13.0" ]]; then
  die "cert-manager Operator $CM_VER < 1.13.0 — Ingress Controller certificate management requires >= 1.13.0"
fi

log "permissions:"
oc auth can-i create certificates.cert-manager.io -n "$INGRESS_NS" >/dev/null \
  || die "cannot create Certificates in $INGRESS_NS (need cluster-admin-level access)"
oc auth can-i create secrets -n "$INGRESS_NS" >/dev/null \
  || die "cannot create Secrets in $INGRESS_NS"
oc auth can-i patch ingresscontrollers.operator.openshift.io -n "$IC_NS" >/dev/null \
  || die "cannot patch IngressController in $IC_NS"
log "  ok"

log "current IngressController defaultCertificate:"
CURRENT="$(oc -n "$IC_NS" get ingresscontroller default -o jsonpath='{.spec.defaultCertificate.name}')"
if [[ -z "$CURRENT" ]]; then
  log "  (unset — the operator-generated default certificate is in use)"
else
  log "  a custom certificate is already configured: $CURRENT"
fi

log "backing up existing certificate material to backup/<timestamp>/:"
BACKUP_DIR="$REPO_ROOT/backup/$(date +%Y%m%d-%H%M%S)"
mkdir -p "$BACKUP_DIR"
shopt -s nullglob
for pair in "$IC_NS router-ca" "$INGRESS_NS router-certs-default"; do
  set -- $pair
  ns="$1"; name="$2"
  if oc -n "$ns" get secret "$name" >/dev/null 2>&1; then
    oc -n "$ns" get secret "$name" -o yaml > "$BACKUP_DIR/${ns}--${name}.yaml"
    log "  backed up $ns/$name"
  else
    log "  $ns/$name not present (expected when a custom default certificate is already wired)"
  fi
done
if [[ -n "$CURRENT" ]] && oc -n "$INGRESS_NS" get secret "$CURRENT" >/dev/null 2>&1; then
  oc -n "$INGRESS_NS" get secret "$CURRENT" -o yaml > "$BACKUP_DIR/${INGRESS_NS}--current-defaultCertificate.yaml"
  log "  backed up current default certificate secret $CURRENT"
fi
rmdir "$BACKUP_DIR" 2>/dev/null || true   # remove if nothing was backed up

log "prerequisite check complete — proceed with 10-create-ca.sh"