# openshift_certs_selfsigned

Replace the OpenShift Container Platform **default ingress certificate** with a
**fully cert-manager-managed, self-signed** chain: a `selfSigned` issuer bootstraps a private
root CA *inside the cluster* (no openssl, no external key material), a `ca` issuer built from
it signs the router's wildcard certificate (`*.apps.<domain>`), and cert-manager **renews it
automatically** — instead of the Ingress Operator's placeholder, valid 2 years and never
rotated.

Condensed from Red Hat solution
[*6458661*](https://access.redhat.com/solutions/6458661) (local PDF copy in the source
workflow directory) and the OCP docs [*Create certificates for the Ingress Controller*](https://docs.redhat.com/en/documentation/red_hat_openshift/4.20/secure-cert_manager_certificate_ingress),
[*Replace the default ingress certificate*](https://docs.redhat.com/en/documentation/red_hat_openshift/4.20/networking-customize_certificates_replace_default_router).

## Why

- The default ingress certs (`router-certs-default` + `router-ca`) are install-time
  placeholders: **2-year validity, never rotated**, no expiry alert (RFE-4269 / RFE-4997).
- On expiry: web console `NET::ERR_CERT_DATE_INVALID`, `authentication` operator Degraded
  (`RouterCertsDegraded`), OAuth routes and `oc login` through router hostnames fail.
- Red Hat guidance: don't run operator-generated defaults in production — replace them.

| | KB workaround (regenerate) | cert-manager (this repo) |
|---|---|---|
| Expires again ~2 years | yes | no — auto-renews ~30 days early |
| Manual work per cycle | delete secrets, restart pods | none |
| Router restart on renewal | `oc delete pod --all` (disruption risk) | none — secret hot-reload |
| Trust anchor | regenerated, uncontrollable | your CA secret; you own distribution |

```mermaid
flowchart LR
  ss["Issuer selfsigned-bootstrap<br/>selfSigned"] --> cacert["Certificate selfsigned-ca<br/>isCA · 10-year root"]
  cacert --> ca[("Secret<br/>selfsigned-ca-key-pair")]
  ca --> iss["Issuer selfsigned-ca-issuer<br/>kind: ca"]
  iss --> cert["Certificate router-certs-selfsigned<br/>*.apps wildcard · renew 30d early"]
  cert --> sec[("Secret<br/>router-certs-selfsigned")]
  sec --> ic["IngressController default<br/>spec.defaultCertificate.name"]
```

Needs `spec.selfSigned` in the Issuer CRD — confirmed on RH op 1.18+ / OCP 4.20+ (a Red
Hat-tested issuer provider); older builds fall back to openssl generation automatically.
Symptoms/diagnostics/root cause: [docs/background.md](docs/background.md); default-cert
internals: [docs/default-certificates.md](docs/default-certificates.md).

## Scope

- ✅ Router wildcard certificate (`*.apps.<domain>`) — console, OAuth (`oauth-openshift`),
  CLI-through-router, all application routes.
- ❌ kube-apiserver / service-network / machine certs. The API cert auto-renews every 30
  days under a CA pinned to 2036 and needs nothing; OCP 4.22+ does expose a supported
  custom-API-cert hook (`spec.servingCerts.namedCertificates`) if ever needed —
  [rationale](docs/default-certificates.md). If rotation ever fails, use
  [Recovering from expired control plane certificates](https://docs.redhat.com/en/documentation/red_hat_openshift/4.20/administer-dr_recover_expired_control_plane_certs).
- Hosted control planes (ROSA/OSD/HCP): unvalidated by the KB thread's unanswered question —
  test on a non-production cluster first.

## Prerequisites

| Requirement | Check |
|---|---|
| OpenShift ≥ 4.13 | `oc get clusterversion` |
| cert-manager Operator for Red Hat OpenShift ≥ 1.13.0 | `oc get csv -A \| grep cert-manager` |
| `spec.selfSigned` in the Issuer CRD (else `--openssl` fallback) | `scripts/00-prereq-check.sh` |
| cluster-admin-level access | `oc auth can-i create certificates.cert-manager.io -n openshift-ingress` |
| `oc`, `openssl` ≥ 1.1.1 on the admin host | `oc version`, `openssl version` |

Operator missing: **OperatorHub → cert-manager Operator for Red Hat OpenShift → Install**.

## Quick start

```console
$ git clone https://github.com/syangsao/openshift_certs_selfsigned
$ cd openshift_certs_selfsigned
$ ./scripts/00-prereq-check.sh      # verifies cluster state; backs up existing certs
$ ./scripts/10-create-ca.sh         # cert-manager bootstraps the root CA (selfSigned -> isCA Certificate)
$ ./scripts/20-issue-cert.sh        # ca Issuer + wildcard Certificate; waits for Ready
$ ./scripts/30-wire-ingress.sh      # point IngressController 'default' at the secret [--trust-nodes]
$ ./scripts/40-verify.sh            # Ready, SANs, key match, served-cert fingerprint
```

`APP_DOMAIN` is auto-detected from `ingresses.config/cluster`; override with
`export APP_DOMAIN=apps.mycluster.example.com`.

## Cert-manager configuration (the objects)

The four objects making up the chain — identical to `manifests/`, shown inline with the
reasoning behind each field (hand-build / GitOps reference). All live in `openshift-ingress`:
namespaced `Issuer`s reading same-namespace secrets avoid the `ClusterIssuer`
cluster-resource-namespace requirement, and the leaf Secret lands where the IngressController
reads `defaultCertificate` from. Application order and commands:
[Manual procedure](#manual-procedure).

### 1. `selfSigned` bootstrap Issuer + root CA Certificate (`manifests/selfsigned-bootstrap.yaml`)

```yaml
apiVersion: cert-manager.io/v1
kind: Issuer
metadata:
  name: selfsigned-bootstrap
  namespace: openshift-ingress
spec:
  selfSigned: {}
---
apiVersion: cert-manager.io/v1
kind: Certificate
metadata:
  name: selfsigned-ca
  namespace: openshift-ingress
spec:
  secretName: selfsigned-ca-key-pair
  commonName: openshift-selfsigned-ca
  isCA: true
  privateKey:
    algorithm: RSA
    size: 4096
    rotationPolicy: Always
  duration: 87600h   # 10-year root; rotates ~30 days before expiry
  renewBefore: 720h
  issuerRef:
    name: selfsigned-bootstrap
    kind: Issuer
    group: cert-manager.io
```

- `isCA: true` — cert-manager adds the CA basic constraints and key usage automatically;
  `rotationPolicy: Always` gives a fresh key per root generation.
- Needs `spec.selfSigned` (probe: `oc get crd issuers.cert-manager.io -o json | grep -c
  '"selfSigned"'`). Older builds: `./scripts/10-create-ca.sh --openssl` produces the same
  Secret locally.

### 2. `ca` Issuer — signs leaves from that Secret (`manifests/issuer.yaml`)

```yaml
apiVersion: cert-manager.io/v1
kind: Issuer
metadata:
  name: selfsigned-ca-issuer
  namespace: openshift-ingress
spec:
  ca:
    secretName: selfsigned-ca-key-pair
```

`secretName` is the documented field form since upstream cert-manager **v1.13**; the
`secretRef.name` seen in older material is pruned by current builds (the Issuer then never
reaches Ready — see troubleshooting).

### 3. Wildcard leaf Certificate — what the router serves (`manifests/certificate.yaml`)

```yaml
apiVersion: cert-manager.io/v1
kind: Certificate
metadata:
  name: router-certs-selfsigned
  namespace: openshift-ingress
spec:
  secretName: router-certs-selfsigned
  commonName: apps.<domain>          # e.g. apps.cluster-abc.example.com
  dnsNames:
    - apps.<domain>
    - "*.apps.<domain>"
  isCA: false
  privateKey:
    algorithm: RSA
    size: 2048
    rotationPolicy: Always
  duration: 2160h   # 90 days
  renewBefore: 720h # renew 30 days before expiry
  usages:
    - digital signature
    - key encipherment
    - server auth
  issuerRef:
    name: selfsigned-ca-issuer
    kind: Issuer
    group: cert-manager.io
```

SANs cover every route hostname plus the apex; `server auth` is required for strict TLS
clients; short-lived leaf with early auto-renewal and a fresh key per renewal.

### 4. IngressController wiring (consumer side — not a cert-manager object)

`ingresscontroller/default` gets `spec.defaultCertificate.name: router-certs-selfsigned` —
one router rollout at cutover; renewals hot-reload afterward
([Renewal behaviour](#renewal-behaviour-why-this-does-not-expire-again)). Arrange client
trust **before** flipping it ([Client trust](#client-trust-self-signed--you-own-distribution))
or browsers/bastions/nodes report `unknown authority` immediately after. Commands:
[Manual procedure](#manual-procedure) step 5.

## Manual procedure

Ordered steps; each verifies before the next. The [Quick start](#quick-start) scripts execute
exactly these: `10-create-ca.sh` → 1, `20-issue-cert.sh` → 2–3, `30-wire-ingress.sh` → 4–5,
`40-verify.sh` → 6. `<domain>` = output of
`oc get ingresses.config/cluster -o jsonpath='{.spec.domain}'`.

1. **Bootstrap the root CA** — applies the `selfSigned` Issuer + isCA Certificate:

   ```console
   $ oc apply -f manifests/selfsigned-bootstrap.yaml
   $ oc -n openshift-ingress wait --for=condition=Ready certificate/selfsigned-ca --timeout=120s
   ```

2. **Create the `ca` Issuer**:

   ```console
   $ oc apply -f manifests/issuer.yaml
   $ oc -n openshift-ingress get issuer selfsigned-ca-issuer   # READY True, "Signing CA verified"
   ```

3. **Issue the wildcard leaf** and inspect it:

   ```console
   $ sed 's/__APP_DOMAIN__/apps.<domain>/g' manifests/certificate.yaml | oc apply -f -
   $ oc -n openshift-ingress wait --for=condition=Ready certificate/router-certs-selfsigned --timeout=180s
   $ oc -n openshift-ingress get secret router-certs-selfsigned \
         -o jsonpath='{.data.tls\.crt}' | base64 -d \
         | openssl x509 -noout -subject -issuer -dates -ext subjectAltName
   ```

4. **Distribute client trust before cutover** (details: [Client trust](#client-trust-self-signed--you-own-distribution)); node-level option:

   ```console
   $ oc -n openshift-config create configmap custom-ca --from-file=ca-bundle.crt=selfsigned-ca.crt
   $ oc patch proxy/cluster --type=merge --patch='{"spec":{"trustedCA":{"name":"custom-ca"}}}'
   ```

5. **Wire the IngressController** — the only behavioral change (one router rollout, ever):

   ```console
   $ oc -n openshift-ingress-operator patch ingresscontroller.operator default --type=merge \
         -p '{"spec":{"defaultCertificate":{"name":"router-certs-selfsigned"}}}'
   $ oc -n openshift-ingress rollout status deployment/router-default --timeout=300s
   ```

6. **Verify** — `./scripts/40-verify.sh`, or the commands under [Verification](#verification).

## Renewal behaviour (why this does not expire again)

- Renewal rewrites only the Secret **contents** (name unchanged) → kubelet propagates →
  router **hot-reloads**; no rollout, no downtime.
- Changing `spec.defaultCertificate.name` triggers a rolling update ([Manual procedure](#manual-procedure)
  step 5 — once, at cutover).
- The 10-year root renews ~30 days before its own expiry; leaves re-sign at their next
  renewal (≤ 90 days later) — redistribute `selfsigned-ca.crt` when that happens
  ([troubleshooting](docs/troubleshooting.md) § "Root CA rotated").

## Verification

```console
$ oc -n openshift-ingress get certificate router-certs-selfsigned           # READY: True
$ oc -n openshift-ingress get secret router-certs-selfsigned \
      -o jsonpath='{.data.tls\.crt}' | base64 -d \
      | openssl x509 -noout -subject -issuer -dates -ext subjectAltName
$ oc -n openshift-ingress-operator get ingresscontroller default \
      -o jsonpath='{.spec.defaultCertificate.name}'                        # router-certs-selfsigned
# KB method — the served certificate must match the secret (compare SHA-256 fingerprints):
$ echo | openssl s_client -connect <router-ip>:443 \
      -servername oauth-openshift.apps.<domain> 2>/dev/null \
      | openssl x509 -noout -fingerprint -sha256 -dates
```

`scripts/40-verify.sh` automates all of it plus key/cert modulus match, SAN check, and
`authentication` operator health.

## Client trust (self-signed ⇒ you own distribution)

Every client must trust the root CA — `selfsigned-ca.crt`, written by `10-create-ca.sh`
(gitignored) in both modes:

- **Bastion / `oc`**: copy into `/etc/pki/ca-trust/source/anchors/` + `update-ca-trust`,
  else `oc login` reports `x509: certificate signed by unknown authority`. Without exec
  access, extract `tls.crt` from the secret via jsonpath.
- **Nodes / cluster-internal callers** (`30-wire-ingress.sh --trust-nodes`, or manually):

  ```console
  $ oc -n openshift-config create configmap custom-ca --from-file=ca-bundle.crt=selfsigned-ca.crt
  $ oc patch proxy/cluster --type=merge --patch='{"spec":{"trustedCA":{"name":"custom-ca"}}}'
  ```

  Updating *only* the trusted CA makes MCD restart kubelet/CRI-O per node (brief `NotReady`);
  changing any other `user-ca-bundle` field reboots nodes instead.
- **Browsers / monitoring**: import `selfsigned-ca.crt` into each trust store.
- Re-running `10-create-ca.sh` **without `--force` never replaces an existing CA** — replacing
  it strands already-issued leaves on the old root until their next renewal.

## Rollback

```console
$ oc -n openshift-ingress-operator patch ingresscontroller.operator default --type=json \
    -p '[{"op":"remove","path":"/spec/defaultCertificate"}]'
```

The Ingress Operator falls back to its generated `router-certs-default` — this procedure never
deletes it, so rollback is lossless. Full cleanup: delete the Certificates, Issuers, CA
Secret, and `custom-ca` configmap.

## Troubleshooting

- [docs/troubleshooting.md](docs/troubleshooting.md) — unknown-authority fixes per client
  type, `RouterCertsDegraded` checklist, `Certificate` stuck not-Ready (incl. pruned
  `secretRef`, missing `spec.selfSigned`), Root CA rotated, downtime-safe router swaps,
  expiry monitoring.
- [docs/default-certificates.md](docs/default-certificates.md) — observed default API vs
  Ingress certs; why the API cert needs nothing and no kubeconfig update.
- [docs/background.md](docs/background.md) — KB problem statement, symptoms, diagnostics,
  root cause, and the regenerate-the-defaults workaround.

## Repository layout

```
manifests/   selfsigned-bootstrap.yaml, issuer.yaml, certificate.yaml (__APP_DOMAIN__ template)
scripts/     00-prereq-check, 10-create-ca, 20-issue-cert, 30-wire-ingress, 40-verify (+ lib.sh)
docs/        background.md, default-certificates.md, troubleshooting.md
```

## References

- Red Hat solution [6458661](https://access.redhat.com/solutions/6458661) — *How to
  redeploy/renew an expired default ingress certificate in RHOCP?*
- OCP docs — [Create certificates for the Ingress Controller](https://docs.redhat.com/en/documentation/red_hat_openshift/4.20/secure-cert_manager_certificate_ingress),
  [Replace the default ingress certificate](https://docs.redhat.com/en/documentation/red_hat_openshift/4.20/networking-customize_certificates_replace_default_router),
  [Understanding the default ingress certificate](https://docs.redhat.com/en/documentation/red_hat_openshift/4.20/networking-customize_certificates_understanding_default_router),
  [Recovering from expired control plane certificates](https://docs.redhat.com/en/documentation/red_hat_openshift/4.20/administer-dr_recover_expired_control_plane_certs)
- cert-manager docs — [CA issuers](https://cert-manager.io/docs/configuration/ca/),
  [SelfSigned / Bootstrapping CA issuers](https://cert-manager.io/docs/configuration/selfsigned/)
- RFE-4269 (expiry alerting), RFE-4997 (auto-rotation of operator-generated certificates)