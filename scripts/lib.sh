#!/usr/bin/env bash
# Shared helpers for the openshift_certs_selfsigned scripts. Sourced, not executed.

set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_ROOT="$(dirname "$SCRIPT_DIR")"

log()  { printf '\033[1;34m==>\033[0m %s\n' "$*"; }
warn() { printf '\033[1;33mWARN:\033[0m %s\n' "$*" >&2; }
die()  { printf '\033[1;31mERROR:\033[0m %s\n' "$*" >&2; exit 1; }

require_cmd() { command -v "$1" >/dev/null 2>&1 || die "required command not found: $1"; }

require_oc_login() {
  require_cmd oc
  oc whoami >/dev/null 2>&1 || die "not logged in to a cluster (run: oc login ...)"
}

# Cluster apps domain, e.g. apps.cluster-abc.example.com. Honors $APP_DOMAIN override.
# Diagnostics go to stderr so "$(app_domain)" captures only the domain.
app_domain() {
  if [[ -z "${APP_DOMAIN:-}" ]]; then
    APP_DOMAIN="$(oc get ingresses.config/cluster -o jsonpath='{.spec.domain}')"
    [[ -n "$APP_DOMAIN" ]] || die "could not detect apps domain; set APP_DOMAIN env var"
    printf '\033[1;34m==>\033[0m detected APP_DOMAIN=%s\n' "$APP_DOMAIN" >&2
  fi
  printf '%s' "$APP_DOMAIN"
}

# Object names used across the runbook (override via environment if desired).
INGRESS_NS="openshift-ingress"
IC_NS="openshift-ingress-operator"
CA_SECRET="${CA_SECRET:-selfsigned-ca-key-pair}"
ISSUER="${ISSUER:-selfsigned-ca-issuer}"
CERT="${CERT:-router-certs-selfsigned}"
BOOTSTRAP_CA_CERT="${BOOTSTRAP_CA_CERT:-selfsigned-ca}"