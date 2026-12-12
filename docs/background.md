# Background: the expired default ingress certificate problem

Condensed from Red Hat solution
[6458661](https://access.redhat.com/solutions/6458661) — *How to redeploy/renew an expired
default ingress certificate in RHOCP?* (VERIFIED, updated 2026-11-13; local PDF copy in the
source workflow directory). This file preserves the problem statement, symptoms, diagnostics,
and root cause so the runbook stands alone.

## Symptoms

- No alert exists when the default ingress certificate is about to expire (RFE-4269 tracks
  adding one; ACM's Certificate Policy Controller is the documented interim option).
- Web console unreachable: `NET::ERR_CERT_DATE_INVALID`.
- `authentication` cluster operator Degraded, e.g.:

  ```text
  OAuthServerRouteEndpointAccessibleController_SyncError::RouterCertsDomainValidationController_SyncError::RouterCerts_InvalidServerCert
  OAuthServerRouteEndpointAccessibleController_Degraded: Get "https://oauth-openshift.apps.example.com/healthz":
    x509: certificate has expired or is not yet valid ...
  RouterCertsDegraded: secret/v4-0-config-system-router-certs.spec.data[apps.example.com] -n openshift-authentication:
    certificate could not validate route hostname oauth-openshift.apps.example.com: x509 ...
  ```

- `oc login` through a router hostname fails with `x509: certificate has expired or is not
  yet valid`.

> **Caution (review finding):** the KB article also lists `oc login -u kubeadmin
> https://api.<cluster>:6443` failing with an x509 expiry error. That is the
> **kube-apiserver** serving certificate expiring — a distinct scenario recovered via
> [Recovering from expired control plane certificates](https://docs.redhat.com/en/documentation/red_hat_openshift/4.20/administer-dr_recover_expired_control_plane_certs),
> not by this repo's procedure. Observed default characteristics of both cert families
> (30-day auto-renewing API cert vs 2-year static ingress cert) are recorded in
> [default-certificates.md](default-certificates.md).

## Root cause

Per the OCP *Ingress certificates — Renewal* documentation: the Ingress Operator does **not**
rotate its own signing certificate (`router-ca`) or the default certificates it generates
(`router-certs-default`). Both are valid for **2 years**. The generated certificates are
explicitly documented as placeholders: *"Do not use Operator-generated default certificates in
production clusters."* Auto-rotation was requested as RFE-4997 (a Jan 2026 KB comment reports
it closed as "done" with no shipped-version detail — verify against release notes before
relying on it).

## Cert-manager-native self-signed chain (this repo's approach)

Rather than regenerating the operator's placeholders (below) or importing externally generated
keys, the CA is bootstrapped **inside the cluster** with cert-manager, per the upstream
[Bootstrapping CA issuers](https://cert-manager.io/docs/configuration/selfsigned/#bootstrapping-ca-issuers)
recipe:

1. `Issuer` with `spec.selfSigned: {}` — mints a root certificate.
2. `Certificate` with `isCA: true` from that issuer — the root CA, stored as a TLS secret.
3. `ca`-type `Issuer` referencing that secret — signs leaves.
4. Wildcard `Certificate` for `*.apps.<domain>` wired into the IngressController's
   `spec.defaultCertificate.name` — auto-renewed forever.

Version facts verified 2026-12: `spec.selfSigned` confirmed working on cert-manager Operator
for Red Hat OpenShift 1.18.0 (OCP 4.20), where Red Hat lists **Self-signed** among tested
issuer providers; the `ca` issuer field is `secretName` in upstream docs from v1.13 onward
(the `secretRef` form seen in some older material is not part of the supported range). Older
builds lacking `spec.selfSigned` fall back to local openssl generation (`10-create-ca.sh
--openssl`).

## Diagnostics (commands completed where the PDF export truncated them)

```console
# Is a custom certificate configured? Empty output => operator-generated default in use.
$ oc -n openshift-ingress-operator get ingresscontroller default \
      -o jsonpath='{.spec.defaultCertificate.name}'

# Validity of the operator-generated default certificate
$ oc -n openshift-ingress get secret router-certs-default \
      -o jsonpath='{.data.tls\.crt}' | base64 -d \
      | openssl x509 -noout -subject -issuer -dates -ext subjectAltName

# Validity of the bootstrap CA
$ oc -n openshift-ingress-operator get secret router-ca \
      -o jsonpath='{.data.tls\.crt}' | base64 -d \
      | openssl x509 -noout -subject -dates

# Authentication operator conditions (look for RouterCertsDegraded / RouterCerts_InvalidServerCert)
$ oc describe clusteroperator/authentication
```

## The KB workaround (regenerate the operator defaults) — and why this repo goes further

Order matters: the CA first, then the leaf, otherwise the regenerated leaf is signed by an
expired CA ("CA mismatch"):

```console
# 1. renew the ingress CA
$ oc -n openshift-ingress-operator get secret router-ca -o yaml > router-ca.yaml   # backup
$ oc -n openshift-ingress-operator delete secret router-ca
$ oc -n openshift-ingress-operator delete pod --all                                # operator regenerates router-ca

# 2. regenerate the wildcard certificate under the new CA
$ oc -n openshift-ingress get secret router-certs-default -o yaml > router-certs-default.yaml   # backup
$ oc -n openshift-ingress delete secret router-certs-default
$ oc -n openshift-ingress rollout restart deployment/router-default   # prefer this over
                                                                   # "delete pod --all" when the
                                                                   # cert is not yet expired
```

Then, if `oc login` from the bastion reports `x509: certificate signed by unknown authority`,
install the new CA into the host trust store:

```console
$ oc -n openshift-ingress-operator get secret router-ca -o jsonpath='{.data.tls\.crt}' | base64 -d > /root/ingress-ca.crt
$ cp /root/ingress-ca.crt /etc/pki/ca-trust/source/anchors/
$ update-ca-trust
```

(If working through an internal-LB kubeconfig where `oc rsh` is unavailable, extract
`tls.crt` from the secret manually instead.)

Caveats carried over from the KB review:

1. This only produces **another 2-year pair** — the same expiry cliff returns. Use this repo's
   cert-manager flow to eliminate the cycle.
2. When a custom default certificate is configured, the absence of `router-certs-default` is
   **expected**; do not blindly delete `router-ca` in that state. Before deciding renewal is
   unnecessary, confirm which certificate each IngressController actually references
   (`spec.defaultCertificate.name`) and that it is truly served (SNI probe + SHA-256
   fingerprint comparison — automated here by `scripts/40-verify.sh`).
3. Community feedback in the KB thread: `router-default` uses the RollingUpdate strategy, so
   restarting the deployment takes routers down one pod at a time — safer than
   `oc delete pod --all`, which bypasses those semantics.
4. The 2-year validity cannot be extended for operator-generated certs; a public/custom-CA
   certificate is the only way to control validity (and public CA validity is trending toward
   ≤ 398 days anyway).
5. Hosted control plane (HCP/ROSA/OSD) specifics were asked in the KB thread but never
   answered — validate separately.

## Scope reminder

This procedure family covers the **router/ingress** certificate only. Day-2 custom
certificates configured after installation are *replaced* (not renewed) per
[Replacing the default ingress certificate](https://docs.redhat.com/en/documentation/red_hat_openshift/4.20/networking-customize_certificates_replace_default_router).