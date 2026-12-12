# Troubleshooting

## `oc login` / browser: `x509: certificate signed by unknown authority`

Expected with a self-signed chain until clients trust your CA. Fix per client type:

- **RHEL/Fedora bastion or admin host:**

  ```console
  $ oc -n openshift-ingress get secret router-certs-selfsigned \
        -o jsonpath='{.data.tls\.crt}' | base64 -d > ingress-ca.crt   # or copy selfsigned-ca.crt
  # For the full chain, serve/extract the leaf+chain the router presents; for trust purposes
  # the root CA (selfsigned-ca-key-pair's tls.crt) is what clients need.
  $ sudo cp ingress-ca.crt /etc/pki/ca-trust/source/anchors/
  $ sudo update-ca-trust
  ```

- **Through an internal-LB kubeconfig where `oc rsh`/exec is unavailable:** extract `tls.crt`
  from the secret with `oc get secret ... -o jsonpath` (as above) and move the file into the
  anchors directory manually (KB resolution note).
- **Nodes / cluster-internal callers:** distribute via `proxy/cluster` trustedCA
  (`30-wire-ingress.sh --trust-nodes`). Remember the caveat: MCD restarts kubelet/CRI-O;
  nodes briefly go `NotReady`. Editing other `user-ca-bundle` fields reboots nodes instead.
- **Windows/macOS/browsers/monitors:** import the CA into each trust store.

## `RouterCertsDegraded` persists after wiring the new certificate

The ingress operator validates the default certificate against route hostnames. Checklist:

1. The leaf's SANs must cover every route hostname pattern — `*.apps.<domain>` plus the apex
   (`apps.<domain>`). Check: `scripts/40-verify.sh` step 2.
2. The certificate must be unexpired and the key must match the certificate
   (`scripts/40-verify.sh` checks both).
3. `spec.defaultCertificate.name` must name the secret **in `openshift-ingress`**:
   `oc -n openshift-ingress-operator get ingresscontroller default -o jsonpath='{.spec.defaultCertificate.name}'`.
4. Chain order inside `tls.crt` (if you ever hand-assemble it): leaf first, then
   intermediates, then root; every `-----END CERTIFICATE-----` line must end with a carriage
   return (OCP docs requirement). cert-manager writes this correctly for you.
5. Give the router a moment after the rollout; then re-check
   `oc describe clusteroperator/authentication` for cleared `RouterCerts_*` conditions.

See also the KB-linked requirements article: *RouterCertsDegraded with x509 certificate
signed by unknown authority in OpenShift 4*.

## `Certificate` stuck not Ready

```console
$ oc -n openshift-ingress describe certificate router-certs-selfsigned   # conditions + events
$ oc -n openshift-ingress get events --sort-by=.lastTimestamp | tail
$ oc get pods -A | grep cert-manager                                    # controller health/logs
```

Common causes:

| Cause | Symptom | Fix |
|---|---|---|
| CA secret missing/wrong namespace | `IssuerRef ... not ready` / failed order event | `10-create-ca.sh`; secret must be `kubernetes.io/tls` in `openshift-ingress` with `tls.crt` + `tls.key` |
| Malformed CA keypair | issuer reports unable to sign | re-run `10-create-ca.sh --force` (accepts leaf invalidation) |
| Issuer/Certificate name mismatch | certificate refers to unknown issuer | names here: Issuer `selfsigned-ca-issuer`, kind `Issuer`, group `cert-manager.io` |
| cert-manager operator too old | CRD/field rejected | need ≥ 1.13.0 (`00-prereq-check.sh`) |
| `spec.selfSigned` unsupported (old build) | bootstrap Certificate fails with `BadConfig` / issuer never signs | `10-create-ca.sh` auto-falls back to `--openssl`; probe: `00-prereq-check.sh` |

## `router-certs-default` / `router-ca` are gone — is that broken?

**No — expected.** Once an IngressController uses a custom default certificate,
`router-certs-default` is not created and its absence is documented behavior (KB page-5
note). Only delete/renew `router-ca` when an IngressController still consumes an
operator-generated chain; verify each IngressController's `spec.defaultCertificate.name`
first, and confirm the intended certificate is actually served (SNI probe + fingerprint
compare — `scripts/40-verify.sh`).

## Root CA rotated (`--force` or natural CA renewal) — clients suddenly untrusted

Existing leaves stay **valid under the old root** until their own renewal (≤ 90 days);
cert-manager re-signs them under the new root at that point. Clients still holding the old
anchor see `x509: certificate signed by unknown authority` in the interim. Fix forward:

1. Refresh the distributable copy: `./scripts/10-create-ca.sh` (no `--force` — keeps the CA,
   re-extracts `selfsigned-ca.crt`), then re-distribute per *Client trust* in the README.
2. To force immediate re-signing instead of waiting: delete `Certificate router-certs-selfsigned`
   and re-run `./scripts/20-issue-cert.sh` (brief window while the served secret is rewritten;
   rollback to operator defaults remains available if needed).

## Avoiding router downtime during cert swaps

- `oc rollout restart deployment/router-default` respects the deployment's RollingUpdate
  strategy (one pod at a time) — prefer it.
- `oc delete pod --all -n openshift-ingress` drops all router pods simultaneously; reserve it
  for when the router is already broken (expired cert) or accept the outage window.
- With cert-manager managing the secret, **renewals need no restart at all**: secret content
  changes propagate via kubelet and the router hot-reloads (OCP docs).

## Monitoring expiry until/unless cert-manager covers it

Quick check across secrets:

```console
$ oc -n openshift-ingress get secret router-certs-selfsigned \
      -o jsonpath='{.data.tls\.crt}' | base64 -d | openssl x509 -noout -enddate
```

For fleet-wide visibility, the KB recommends ACM's Certificate Policy Controller
(*How to use the Certificate Policy Controller to Identify Risks in RHACM*). Native OCP
alerting for ingress cert expiry is still tracked as RFE-4269.