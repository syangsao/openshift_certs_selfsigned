# openshift_certs_selfsigned

Replace or renew the OpenShift Container Platform **default ingress certificate** with a
**fully cert-manager-managed, self-signed** chain: a `selfSigned` issuer bootstraps a private
root CA *inside the cluster* (no openssl, no external key material), a `ca` issuer built from
that CA signs the router's wildcard certificate (`*.apps.<domain>`), and cert-manager
**renews it automatically** before it expires — instead of the Ingress Operator's bootstrap
certificate, which is valid for 2 years and is never rotated.

Condensed from Red Hat solution
[*How to redeploy/renew an expired default ingress certificate in RHOCP?*](https://access.redhat.com/solutions/6458661)
(local copy: `How to redeploy_renew an expired default ingress certificate in RHOCP_.pdf`) and
the OCP documentation sections *[Create certificates for the Ingress
Controller](https://docs.redhat.com/en/documentation/red_hat_openshift/4.20/secure-cert_manager_certificate_ingress)*
and *[Replace the default ingress
certificate](https://docs.redhat.com/en/documentation/red_hat_openshift/4.20/networking-customize_certificates_replace_default_router)*.

## Why

- The Ingress Operator generates a placeholder default certificate (`router-certs-default`)
  signed by a bootstrap CA (`router-ca`). Both are valid for **2 years** and the operator
  **never rotates them**.
- There is **no built-in alert** when the certificate approaches expiry (tracked as RFE-4269;
  auto-rotation of the generated certs as RFE-4997).
- When it expires: the web console shows `NET::ERR_CERT_DATE_INVALID`, the `authentication`
  cluster operator goes Degraded (`RouterCertsDegraded ... x509: certificate has expired or is
  not yet valid`), OAuth routes and `oc login` through router hostnames fail.
- Red Hat guidance: **do not use operator-generated default certificates in production** —
  replace them with a custom certificate.

The KB's manual workaround (delete `router-ca`, then `router-certs-default`, restart router
pods) forces regeneration of *another* 2-year self-signed pair — it will expire again. This
repo removes the expiry cliff entirely:

| | KB workaround (regenerate) | cert-manager (this repo) |
|---|---|---|
| Expires again after ~2 years | yes | no — auto-renews (~30 days before expiry) |
| Manual intervention per cycle | yes (delete secrets, restart pods) | none |
| Router restart on renewal | `oc delete pod --all` (disruption risk) | none — secret content updates hot-reload |
| Trust anchor | `router-ca` (regenerated, uncontrollable) | your own CA secret; you own distribution |

```mermaid
flowchart LR
  ss["Issuer selfsigned-bootstrap<br/>(kind: selfSigned)"] --> cacert["Certificate selfsigned-ca<br/>isCA: true, 10-year root"]
  cacert --> ca["Secret selfsigned-ca-key-pair<br/>(root CA keypair)"]
  ca --> iss["Issuer selfsigned-ca-issuer<br/>(kind: ca)"]
  iss --> cert["Certificate router-certs-selfsigned<br/>apps domain + *.apps wildcard<br/>renew 30d before expiry"]
  cert --> sec["Secret router-certs-selfsigned<br/>tls.crt / tls.key"]
  sec --> ic["IngressController default<br/>spec.defaultCertificate.name"]
  ic --> rt["router pods<br/>(hot reload, no rollout)"]
```

This is the upstream cert-manager *"Bootstrapping CA issuers"* recipe
(selfSigned issuer → `isCA: true` Certificate → `ca` issuer → leaf Certificate), applied to
the OpenShift default ingress certificate. All objects live in `openshift-ingress` so the
namespaced `Issuer` reference matches the documented pattern, and the leaf secret lands where
the IngressController expects it.

Availability: `spec.selfSigned` is confirmed working on cert-manager Operator for Red Hat
OpenShift **1.18.0 / OCP 4.20**, where Red Hat lists **"Self-signed" among tested issuer
providers**; the `ca` issuer's `secretName` field is the documented form since upstream
cert-manager v1.13. `00-prereq-check.sh` probes your cluster's Issuer CRD, and
`10-create-ca.sh` falls back to local openssl generation automatically on older builds.

## Scope

- ✅ Router / ingress wildcard certificate (`*.apps.<domain>`), covering console, OAuth
  (`oauth-openshift.apps.<domain>`), CLI-through-router, and all application routes.
- ❌ **Not** kube-apiserver / service-network / machine certificates. The KB article lists an
  expired *apiserver* certificate (`oc login https://api...:6443` → x509 error) among its
  symptoms, but that is a separate recovery path
  ([Recovering from expired control plane certificates](https://docs.redhat.com/en/documentation/red_hat_openshift/4.20/administer-dr_recover_expired_control_plane_certs)).
  The API cert needs no management of its own — 30-day auto-renewing leaf under a CA pinned
  to 2036; see [`docs/default-certificates.md`](docs/default-certificates.md) § "Why the API
  cert is deliberately left alone".
- Hosted control planes (ROSA/OSD/HCP): the KB comment thread has an **unanswered** question
  about hosted-cluster specifics; validate on a non-production cluster first.

## Prerequisites

| Requirement | Check |
|---|---|
| OpenShift ≥ 4.13 | `oc get clusterversion` |
| cert-manager Operator for Red Hat OpenShift ≥ 1.13.0 | `oc get csv -A \| grep cert-manager` |
| `spec.selfSigned` in the Issuer CRD (default CA bootstrap; older builds fall back to `--openssl`) | probed by `00-prereq-check.sh` |
| `cluster-admin`-level access | `oc auth can-i create certificates.cert-manager.io -n openshift-ingress` |
| `oc` and `openssl` ≥ 1.1.1 on the admin host | `oc version`, `openssl version` |

If the operator is missing: **OperatorHub → cert-manager Operator for Red Hat OpenShift →
Install** (Red Hat-built channel; see the OCP docs chapter *cert-manager Operator for Red Hat
OpenShift*). Ingress Controller certificate management requires operator version **1.13.0 or
later**.

## Quick start

```console
$ git clone https://github.com/syangsao/openshift_certs_selfsigned
$ cd openshift_certs_selfsigned
$ ./scripts/00-prereq-check.sh      # verifies cluster state; backs up existing cert secrets
$ ./scripts/10-create-ca.sh         # cert-manager bootstraps the root CA (selfSigned -> isCA Certificate)
$ ./scripts/20-issue-cert.sh        # Issuer + wildcard Certificate; waits for Ready
$ ./scripts/30-wire-ingress.sh      # point IngressController 'default' at the new secret
$ ./scripts/40-verify.sh            # Ready status, SANs, key/cert match, served-cert check
```

`APP_DOMAIN` is auto-detected from `ingresses.config/cluster` (`.spec.domain`, e.g.
`apps.cluster-abc.example.com`). Override with `export APP_DOMAIN=apps.mycluster.example.com`.

Optional node-level trust distribution (see [Client trust](#client-trust-self-signed--you-own-distribution)):
`./scripts/30-wire-ingress.sh --trust-nodes` — patches `proxy/cluster` trustedCA; this makes
MachineConfigDaemon restart kubelet/CRI-O on every node (nodes briefly enter `NotReady`).

## Manual procedure

Commands mirror the OCP documentation; `<...>` are placeholders.

### 1. Bootstrap the self-signed root CA

Default (cert-manager-native — the upstream *"Bootstrapping CA issuers"* recipe):

```console
$ oc apply -f manifests/selfsigned-bootstrap.yaml
# Issuer selfsigned-bootstrap (selfSigned) mints Certificate selfsigned-ca (isCA: true);
# its Secret selfsigned-ca-key-pair becomes the CA keypair:
$ oc -n openshift-ingress wait --for=condition=Ready certificate/selfsigned-ca --timeout=120s
```

Fallback (operator builds without `spec.selfSigned`; `10-create-ca.sh --openssl` automates
this):

```console
$ openssl req -x509 -newkey rsa:4096 -sha256 -days 3650 -nodes \
      -keyout ca.key -out ca.crt \
      -subj "/CN=openshift-selfsigned-ca" \
      -addext "basicConstraints=critical,CA:TRUE,pathlen:0" \
      -addext "keyUsage=critical,keyCertSign,cRLSign,digitalSignature"
$ oc -n openshift-ingress create secret tls selfsigned-ca-key-pair \
      --cert=ca.crt --key=ca.key
```

### 2. Create the CA issuer

```console
$ oc apply -f manifests/issuer.yaml
```

### 3. Create the wildcard certificate and wait for it to be issued

```console
$ sed 's/__APP_DOMAIN__/apps.<cluster_base_domain>/g' manifests/certificate.yaml | oc apply -f -
$ oc -n openshift-ingress wait --for=condition=Ready certificate/router-certs-selfsigned --timeout=180s
```

The certificate requests CN `apps.<domain>` with SANs `apps.<domain>` and `*.apps.<domain>`
(covers every `<route>.apps.<domain>` host plus the apex), `server auth` extended key usage,
90-day validity, renewal 30 days before expiry, and a fresh private key on every renewal.

### 4. Point the IngressController at the secret

This is the only step that triggers a rolling update of the router pods (done once):

```console
$ oc -n openshift-ingress-operator patch ingresscontroller.operator default \
      --type=merge -p '{"spec":{"defaultCertificate":{"name":"router-certs-selfsigned"}}}'
```

### 5. (Recommended) Distribute the CA to nodes and cluster-internal callers

```console
$ oc -n openshift-config create configmap custom-ca --from-file=ca-bundle.crt=ca.crt
$ oc patch proxy/cluster --type=merge --patch='{"spec":{"trustedCA":{"name":"custom-ca"}}}'
```

Per the OCP docs: updating *only* the trusted CA makes MCD restart critical services
(kubelet, CRI-O) on each node — nodes briefly go `NotReady` until restarts complete. Changing
any other `openshift-config-user-ca-bundle.crt` parameter (e.g. `noproxy`) reboots nodes
instead.

## Building the configuration in cert-manager (object by object)

The same four objects as `manifests/`, shown inline with the reasoning behind each field —
use this as the reference when hand-building the chain or reviewing it for GitOps. Apply in
order; each stage verifies before the next. Everything lives in `openshift-ingress`:
namespaced `Issuer`s reading same-namespace secrets avoid the `ClusterIssuer`
cluster-resource-namespace requirement, and the leaf Secret lands exactly where the
IngressController reads `defaultCertificate` from.

### 1. `selfSigned` bootstrap Issuer — no pre-existing key material needed

```yaml
apiVersion: cert-manager.io/v1
kind: Issuer
metadata:
  name: selfsigned-bootstrap
  namespace: openshift-ingress
spec:
  selfSigned: {}
```

Mints root certificates on demand. Requires an operator build whose Issuer CRD exposes
`spec.selfSigned` (probe: `oc get crd issuers.cert-manager.io -o json | grep -c '"selfSigned"'`;
confirmed on RH op 1.18+ / OCP 4.20+, listed among Red Hat-tested issuer providers; older
builds fall back to `10-create-ca.sh --openssl`).

### 2. Root CA Certificate (`isCA: true`) — the trust anchor

```yaml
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
  duration: 87600h   # 10-year root
  renewBefore: 720h  # rotate ~30 days before expiry
  issuerRef:
    name: selfsigned-bootstrap
    kind: Issuer
    group: cert-manager.io
```

- `isCA: true` — cert-manager adds the CA basic constraints and key usage automatically.
- `duration: 87600h` minimizes root churn; when cert-manager does rotate it (~9.7 years out),
  redistribute the refreshed `selfsigned-ca.crt` (troubleshooting § "Root CA rotated").
- `rotationPolicy: Always` — fresh private key per root generation.
- Output: Secret `selfsigned-ca-key-pair` (`kubernetes.io/tls`).

Steps 1–2 live together in `manifests/selfsigned-bootstrap.yaml`:

```console
$ oc apply -f manifests/selfsigned-bootstrap.yaml
$ oc -n openshift-ingress wait --for=condition=Ready certificate/selfsigned-ca --timeout=120s
$ oc -n openshift-ingress get issuer,selfigned-bootstrap selfsigned-ca   # both READY True
```

### 3. `ca` Issuer — signs leaves from that Secret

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

- `secretName` is the documented field form since upstream cert-manager **v1.13**; some older
  material shows `secretRef.name`, which current builds prune away (Issuer then never reaches
  Ready — see troubleshooting).
- Same namespace as the Secret: no cluster-resource-namespace concerns.

```console
$ oc apply -f manifests/issuer.yaml
$ oc -n openshift-ingress get issuer selfsigned-ca-issuer   # READY True, "Signing CA verified"
```

### 4. Wildcard leaf Certificate — what the router serves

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

- SANs cover every route hostname (console, `oauth-openshift`, applications) plus the apex.
- `server auth` usage is required for strict TLS clients to accept the leaf for HTTPS serving.
- Short-lived leaf + early auto-renewal + fresh key per renewal: minimal exposure, zero manual
  cycles.

Render with your cluster's apps domain (`ingresses.config/cluster .spec.domain`):

```console
$ sed 's/__APP_DOMAIN__/apps.<domain>/g' manifests/certificate.yaml | oc apply -f -
$ oc -n openshift-ingress wait --for=condition=Ready certificate/router-certs-selfsigned --timeout=180s
$ oc -n openshift-ingress get secret router-certs-selfsigned \
      -o jsonpath='{.data.tls\.crt}' | base64 -d \
      | openssl x509 -noout -subject -issuer -dates -ext subjectAltName
```

### 5. Wire it into the IngressController — the only behavioral change

```console
$ oc -n openshift-ingress-operator patch ingresscontroller.operator default --type=merge \
      -p '{"spec":{"defaultCertificate":{"name":"router-certs-selfsigned"}}}'
$ oc -n openshift-ingress rollout status deployment/router-default --timeout=300s
```

One rolling update of the router pods, ever; later renewals hot-reload (see
[Renewal behaviour](#renewal-behaviour-why-this-does-not-expire-again)). Rollback and cleanup:
[Rollback](#rollback). Before wiring, arrange client trust for `selfsigned-ca.crt`
([Client trust](#client-trust-self-signed--you-own-distribution)) — browsers, bastions, and
nodes will otherwise report `unknown authority` immediately after cutover.

`./scripts/10-create-ca.sh` → `20-issue-cert.sh` → `30-wire-ingress.sh` execute exactly these
steps (plus waits, backups, and distributable-CA extraction); `40-verify.sh` checks the result.

## Renewal behaviour (why this does not expire again)

From the OCP docs, *Create certificates for the Ingress Controller*:

- On renewal, cert-manager updates **only the secret contents** (cert/key); the secret
  **name is unchanged**. Kubelet propagates the change into the router's mounted volume and
  the router **hot-reloads** the new material — no rolling update, no downtime.
- Changing `spec.defaultCertificate.name` on the IngressController **does** trigger a rolling
  update (step 4 above — executed once, at cutover).
- The root CA itself is a 10-year `Certificate`; cert-manager renews it ~30 days before its
  expiry and re-signs leaves at their next renewal (≤ 90 days later). When that happens,
  redistribute the refreshed `selfsigned-ca.crt` to trusting clients — see
  [`docs/troubleshooting.md`](docs/troubleshooting.md) § "Root CA rotated".

## Verification

```console
$ oc -n openshift-ingress get certificate router-certs-selfsigned        # READY: True
$ oc -n openshift-ingress get secret router-certs-selfsigned \
      -o jsonpath='{.data.tls\.crt}' | base64 -d \
      | openssl x509 -noout -subject -issuer -dates -ext subjectAltName
$ oc -n openshift-ingress-operator get ingresscontroller default -o yaml | grep -A2 defaultCertificate
```

Live probe from a host that can reach the router (what `scripts/40-verify.sh` automates):

```console
$ echo | openssl s_client -connect <router-ip>:443 -servername oauth-openshift.apps.<domain> 2>/dev/null \
      | openssl x509 -noout -fingerprint -sha256 -dates
```

Compare the served certificate's SHA-256 fingerprint with the secret's — they must match.
This is also the KB's recommended check that the certificate you *intended* to configure is
the one actually being served.

## Client trust (self-signed ⇒ you own distribution)

Unlike a public CA, every client must trust `selfsigned-ca-key-pair`:

- **Bastion / `oc` CLI**: copy `ca.crt` into `/etc/pki/ca-trust/source/anchors/` and run
  `update-ca-trust`. Without it, `oc login` reports
  `x509: certificate signed by unknown authority` (KB resolution step). If you work through
  an internal-LB kubeconfig where `oc rsh` is unavailable, extract `tls.crt` from the secret
  manually and move it into the anchors directory.
- **Nodes / cluster-internal callers**: step 5 above (`proxy/cluster` trustedCA).
- **Browsers / monitoring systems**: import `ca.crt` into each client's trust store.
- `scripts/10-create-ca.sh` writes a distributable copy to `selfsigned-ca.crt` (gitignored)
  in both modes (cert-manager bootstrap and `--openssl`).
  Re-running it **without `--force` never replaces an existing CA** — replacing the CA
  invalidates every already-issued leaf until cert-manager renews them, which would break
  trusting clients in the interim.

## Rollback

```console
$ oc -n openshift-ingress-operator patch ingresscontroller.operator default \
      --type=json -p '[{"op":"remove","path":"/spec/defaultCertificate"}]'
```

The Ingress Operator falls back to its generated `router-certs-default`. This procedure never
deletes `router-ca` / `router-certs-default`, so rollback is lossless. Full cleanup: delete
the `Certificate`, the `Issuer`, the CA secret, and the `custom-ca` configmap.

## Troubleshooting

See [`docs/troubleshooting.md`](docs/troubleshooting.md): unknown-authority errors,
`RouterCertsDegraded` requirements, a `Certificate` stuck not-Ready, and why
`router-certs-default` going missing is *expected* once a custom certificate is wired.

For what the cluster installs *before* you touch anything — including why the API cert
(30-day, auto-renewing) and the ingress cert (2-year, never rotated) fail differently — see
[`docs/default-certificates.md`](docs/default-certificates.md).

## Repository layout

```
manifests/   selfsigned-bootstrap.yaml (selfSigned Issuer + isCA Certificate),
             issuer.yaml (ca Issuer), certificate.yaml (leaf template with __APP_DOMAIN__)
scripts/     00-prereq-check, 10-create-ca, 20-issue-cert, 30-wire-ingress, 40-verify
docs/        background.md (symptoms / diagnostics / root cause from the KB),
             default-certificates.md (observed API vs Ingress default certs),
             troubleshooting.md
```

## References

- Red Hat solution [6458661](https://access.redhat.com/solutions/6458661) — *How to
  redeploy/renew an expired default ingress certificate in RHOCP?* (source of the problem
  statement, symptoms, diagnostics, and the regenerate-the-defaults workaround)
- OCP docs — [Create certificates for the Ingress Controller](https://docs.redhat.com/en/documentation/red_hat_openshift/4.20/secure-cert_manager_certificate_ingress)
  (cert-manager Operator chapter)
- OCP docs — [Replace the default ingress certificate](https://docs.redhat.com/en/documentation/red_hat_openshift/4.20/networking-customize_certificates_replace_default_router),
  [Understanding the default ingress certificate](https://docs.redhat.com/en/documentation/red_hat_openshift/4.20/networking-customize_certificates_understanding_default_router)
- OCP docs — [Recovering from expired control plane certificates](https://docs.redhat.com/en/documentation/red_hat_openshift/4.20/administer-dr_recover_expired_control_plane_certs)
  (apiserver certs — out of scope here)
- cert-manager docs — [CA issuers](https://cert-manager.io/docs/configuration/ca/) and
  [SelfSigned / Bootstrapping CA issuers](https://cert-manager.io/docs/configuration/selfsigned/)
  (the bootstrap recipe this repo applies; `ca.secretName` is the documented field form since v1.13)
- OCP docs — cert-manager Operator for Red Hat OpenShift *issuer providers* chapter lists
  **Self-signed** among tested issuer types (4.20)
- RFE-4269 (alerting on ingress certificate expiry), RFE-4997 (auto-rotation of
  operator-generated certificates)