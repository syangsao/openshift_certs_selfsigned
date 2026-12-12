# Default certificates: API vs Ingress — observed defaults

What OpenShift actually installs as its **default** serving certificates, recorded from a
real fresh install. The two families behave *very* differently, which is why the KB symptom
list conflates them (an expired `:6443` cert is a different failure mode than an expired
ingress cert — see [background.md](background.md)).

| | API serving cert | Ingress default cert |
|---|---|---|
| Served at | `https://api.<domain>:6443` | `https://<route>.apps.<domain>` via routers |
| Secret / location | managed on control-plane nodes (static pod resources) | `router-certs-default` in `openshift-ingress`, signed by `router-ca` in `openshift-ingress-operator` |
| Subject | `CN=api.<domain>` | `CN=*.apps.<domain>` |
| Issuer | `OU=openshift, CN=kube-apiserver-lb-signer` | `CN=ingress-operator@<unix-timestamp>` (self-signed CA) |
| Validity | **30 days** | **2 years** |
| Rotation | **automatic** — renews itself weeks before expiry | **none** — placeholder, never rotated (RFE-4997 history) |
| Action needed | none unless rotation breaks (`oc get co kube-apiserver`) | replace with this repo's cert-manager chain to remove the expiry cliff |

## Observed on a fresh install (evidence)

Single-node OpenShift **sno2**, install completed `2026-12-12T01:01:55Z`, node kubelet
version `v1.35.10`, observed ~3 h after install (2026-12-11 local / 2026-12-12 UTC):

```text
API — probed live at api.sno2.syangsao.net:6443:
  subject=CN = api.sno2.syangsao.net
  issuer =OU = openshift, CN = kube-apiserver-lb-signer
  notBefore=Dec 12 00:38:15 2026 GMT
  notAfter =Jan 11 00:38:16 2027 GMT        # 30-day lifetime, minted at install
  SAN: DNS:api.sno2.syangsao.net            # external API hostname; SAN set varies per cluster

Ingress — secrets present ~3 h after install:
  openshift-ingress/router-certs-default:
    subject=CN = *.apps.sno2.syangsao.net
    issuer =CN = ingress-operator@1797036170
    notBefore=Dec 12 00:42:50 2026 GMT
    notAfter =Dec 11 00:42:51 2028 GMT      # 2-year lifetime
  openshift-ingress-operator/router-ca:
    subject=issuer=CN = ingress-operator@1797036170   # self-signed
    notBefore=Dec 12 00:42:49 2026 GMT
    notAfter =Dec 11 00:42:50 2028 GMT      # 2-year lifetime
```

Notes from the same observation:

- Both ingress certs are generated **at install time** and share one timestamped self-signed
  CA (`ingress-operator@…`). They are explicitly documented placeholders — *"Do not use
  Operator-generated default certificates in production clusters."*
- The API cert's short 30-day life is **by design**: the control plane renews it long before
  expiry. Only intervene if renewal fails — recovery path:
  [Recovering from expired control plane certificates](https://docs.redhat.com/en/documentation/red_hat_openshift/4.20/administer-dr_recover_expired_control_plane_certs).
  Do **not** apply this repo's procedure to it; different mechanism, different owner.
- Once a custom `spec.defaultCertificate.name` is wired (this repo's step 4),
  `router-certs-default` is no longer created — its absence afterwards is expected.
- `router-ca` lives in **`openshift-ingress-operator`**, not `openshift-ingress`; checking
  the wrong namespace yields a misleading `NotFound`.

## Why the 30-day API rotation does NOT require a new kubeconfig

Clients pin **CAs**, not leaf certificates. Observed on sno2: the install-time
`auth/kubeconfig` `certificate-authority-data` is a 5-cert bundle —

| Entry | Subject | Role | Expires |
|---|---|---|---|
| 0–1 | `*.apps.<domain>` + `ingress-operator@<ts>` CA | ingress (unused for API auth) | Dec 2028 |
| 2 | `kube-apiserver-localhost-signer` | localhost services | Dec 2036 |
| 3 | `kube-apiserver-service-network-signer` | service network | Dec 2036 |
| 4 | **`kube-apiserver-lb-signer`** | **signs the API serving cert** | **Dec 2036** |

The rotating 30-day leaf is re-minted under entry 4's CA, so leaf churn is invisible to
clients; verified with `openssl verify` (served chain vs kubeconfig bundle → OK) and a live
authenticated session. The kubeconfig's embedded client credential (`system:admin`, signed by
`admin-kubeconfig-signer`) is likewise valid to 2036.

A new kubeconfig is needed only when a **signing CA itself** is replaced — e.g. after
[recovering from expired control plane certificates](https://docs.redhat.com/en/documentation/red_hat_openshift/4.20/administer-dr_recover_expired_control_plane_certs)
or a cluster rebuild. Consequently, the KB's `:6443 x509 ... expired` symptom means rotation
*failed*, not that it occurred — routine renewal requires no client-side action.

## Why the API cert is deliberately left alone (no cert-manager chain for it)

| | API serving cert | Ingress default (before this repo's runbook) |
|---|---|---|
| Managed by | kube-apiserver operator (control-plane static-pod resources) | generated once at install; nothing rotates it |
| Leaf lifetime | 30 days, **auto-renews** | 2 years, **never rotates** |
| Signing CA | `kube-apiserver-lb-signer`, to 2036, pinned in every kubeconfig | `ingress-operator@<ts>`, 2 years |
| Renewal impact on clients | none — leaf churn invisible (verified: `openssl verify` OK, live session authenticated) | expiry cliff → console/OAuth/auth-operator breakage |

Replacing the API cert with a cert-manager-managed one would be strictly worse:

1. **Nothing to fix.** The leaf re-mints monthly under a CA pinned to 2036, and the kubeconfig
   client credential (`system:admin`) runs to 2036 as well. There is no expiry cliff.
2. **A supported hook exists (OCP 4.22+) — but adopting it costs more than it saves.**
   `apiservers.config.openshift.io/cluster` carries `spec.servingCerts.namedCertificates[]`:
   a tls Secret in `openshift-config` bound to an FQDN; the apiserver serves it when the
   client's SNI matches, else falls back to the operator-managed default (field verified on
   sno2 `4.22.25`, currently unset). Cert-manager can issue into that Secret and renewal
   hot-reloads without a pod revision
   ([add](https://docs.redhat.com/en/documentation/red_hat_openshift/4.22/secure-customize_certificates_api_add_named),
   [renew](https://docs.redhat.com/en/documentation/red_hat_openshift/4.22/secure-customize_certificates_api_renew_named)).
   The costs: first adoption rolls a new API server revision (brief control-plane churn,
   pronounced on SNO); never name `api-int.<cluster>.<base>` — the docs warn it degrades the
   cluster; and every client pinning the `lb-signer` CA breaks until it trusts yours.
   Hand-swapping files in the static-pod paths remains unsupported — that stays
   recovery-runbook territory.
3. **Scope.** This repo covers the router/ingress certificate only (README § Scope); the
   ingress placeholder was the only unmanaged-expiry piece.

When you *would* act on the API side:

- **Rotation fails** (rare): watch `oc get co kube-apiserver` for `Degraded=True`; recovery
  path is [Recovering from expired control plane
  certificates](https://docs.redhat.com/en/documentation/red_hat_openshift/4.20/administer-dr_recover_expired_control_plane_certs)
  — not cert-manager.
- **Accessing the API under a different name**: the served cert's SANs cover exactly
  `api.<domain>` (observed on sno2: `DNS:api.sno2.syangsao.net` only). Any other hostname or
  IP yields an x509 name mismatch. OCP 4.22+ supports a named certificate for extra FQDNs via
  `spec.servingCerts.namedCertificates` (see point 2 above — mind the `api-int` prohibition
  and the trust-redistribution cost); otherwise fix the DNS/hostname choice.

## Checking your own cluster

```console
# API serving certificate (any host that can reach the API endpoint):
$ echo | openssl s_client -connect api.<domain>:6443 2>/dev/null \
      | openssl x509 -noout -subject -issuer -dates -ext subjectAltName

# Ingress default certificate and its signing CA:
$ oc -n openshift-ingress get secret router-certs-default \
      -o jsonpath='{.data.tls\.crt}' | base64 -d \
      | openssl x509 -noout -subject -issuer -dates
$ oc -n openshift-ingress-operator get secret router-ca \
      -o jsonpath='{.data.tls\.crt}' | base64 -d \
      | openssl x509 -noout -subject -dates

# Which certificate is the router actually configured to serve?
$ oc -n openshift-ingress-operator get ingresscontroller default \
      -o jsonpath='{.spec.defaultCertificate.name}'   # empty => operator-generated default
```

Days-remaining quick math (GNU date):

```console
$ exp=$(echo | openssl s_client -connect api.<domain>:6443 2>/dev/null \
        | openssl x509 -noout -enddate | cut -d= -f2)
$ echo $(( ( $(date -d "$exp" +%s) - $(date +%s) ) / 86400 )) days remaining
```