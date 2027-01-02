# pnex

![Version: 0.11.1](https://img.shields.io/badge/Version-0.11.1-informational?style=flat-square) ![Type: application](https://img.shields.io/badge/Type-application-informational?style=flat-square) ![AppVersion: 0.4.0-beta.1](https://img.shields.io/badge/AppVersion-0.4.0--beta.1-informational?style=flat-square)

PNeX on Kubernetes — API, job worker, Rauthy (OIDC), OpenObserve, Valkey, Iggy, RustFS and a CloudNativePG database.

## Installation

```bash
helm repo add pnex https://pnex.github.io/pnex-deploy
helm repo update
helm install pnex pnex/pnex -f my-values.yaml
```

## Upgrading

**Rauthy 0.38 (chart 0.8.0)** changes its storage and cannot be rolled back,
and it only upgrades from 0.37. From chart 0.7.0 or older (Rauthy 0.36), back
up the Rauthy volume, then upgrade in two steps:

```bash
helm upgrade pnex pnex/pnex --version 0.8.0 --reuse-values \
  --set rauthy.image=ghcr.io/sebadob/rauthy:0.37.2   # wait until Rauthy is ready
helm upgrade pnex pnex/pnex --version 0.8.0 --reuse-values \
  --set rauthy.image=ghcr.io/sebadob/rauthy:0.38.0
```

SMTP: Rauthy 0.37 no longer guesses the TLS mode. The chart sets
`SMTP_TLS_MODE` from `smtp.port` (465 = `tls`, otherwise `starttls`), or from
`smtp.tlsMode`. Rauthy 0.38 also refuses to start with SMTP on and no
`smtp.username` or password.

## External object storage and backups

By default every byte lives in the cluster: RustFS for firmware and media,
the OpenObserve PVC for telemetry, and Postgres without backups. `s3.endpoint`
moves them to an S3-compatible store you run, and the three can share one
bucket under their own prefixes:

```yaml
s3:
  endpoint: https://s3.fr-par.scw.cloud
  bucket: my-pnex                # created by you: the chart creates nothing
  region: fr-par
secrets:
  rustfsAccessKey: <access key>  # the S3 key, required (sops, or secrets.existingSecret)
  rustfsSecretKey: <secret key>
openobserve:
  s3:
    enabled: true                # my-pnex/openobserve/
postgres:
  backup:
    enabled: true                # my-pnex/postgres/, WAL + daily base backups
    retentionPolicy: 3d
```

| Prefix | Written by | Deletes |
|--------|------------|---------|
| `org_*/`, `stitch_jobs/` | PNeX API and workers | yes |
| `openobserve/` | OpenObserve | yes (compaction, retention) |
| `postgres/` | CloudNativePG (barman) | yes (`retentionPolicy`) |

`postgres.backup` needs the [Barman Cloud plugin](https://cloudnative-pg.io/plugin-barman-cloud/)
installed next to the CloudNativePG operator (chart `cnpg/plugin-barman-cloud`,
which needs cert-manager): the operator's native `barmanObjectStore` is removed in
CloudNativePG 1.30.

The key therefore needs read, write and delete on the bucket. To keep a
stolen application key away from the backups, give `postgres.backup` its own
bucket (`destinationPath`) and key (`existingSecret`, keys `ACCESS_KEY_ID`
and `ACCESS_SECRET_KEY`). With `pipelineWorker.enabled`, set
`secrets.rustfsPipelineAccessKey` / `rustfsPipelineSecretKey` too, and
`s3.egress` if the store is not reached over 443.

The OpenObserve PVC stays: it holds the metadata, which the bucket alone
cannot rebuild. A restore of Postgres is a new CloudNativePG cluster
bootstrapped from `postgres/`; back up `secrets.secretsKeys` with it.

## OpenBao (secrets vault KEK)

`openbao.enabled` adds one OpenBao node whose Transit key `pnex` wraps the
per-org data keys of the secrets vault, instead of the local keyring. It needs
a pnex-server with the OpenBao provider. On its first start OpenBao configures
itself: Transit, the key, a policy limited to encrypt/decrypt/rewrap on `pnex`
and a Kubernetes auth role bound to the `<release>-backend` ServiceAccount of
the API and worker pods. Then it revokes its root token: none is stored.

`openbao.seal` is required:

- `static`: an all-in-one install. The unseal key is generated into the
  chart Secret (`openbao-unseal-key`), next to the data, so anyone who can
  read the namespace's Secrets can unseal. Back it up with the OpenBao volume.
- A seal stanza outside the cluster (`seal "awskms" {...}`, `seal "pkcs11"
  {...}`, ...): required for a `critical` deployment, where the KEK must not
  live in the cluster. Manual Shamir unseal is not supported: self-init needs
  an auto-unseal.

Moving an existing install from the local keyring to OpenBao:

1. Upgrade with `openbao.enabled=true` and the seal. `openbao.localKeyring`
   stays `true`: the server still unwraps the old data keys with
   `secrets.secretsKeys` and wraps new ones through Transit only.
2. Run the rekey (button in /admin/status, or the `secrets_rekey` task): it
   rewraps every data key through Transit.
3. Once /admin/status shows 0 vaults under an older key, upgrade with
   `openbao.localKeyring=false`. Keep a backup of `secrets.secretsKeys`
   until your database backups no longer hold the old wraps.

A fresh install can set `openbao.localKeyring=false` from the start.

Changing the seal of an existing volume is an OpenBao seal migration, not a
values change. Self-init keeps no root token and no recovery key, so a root
token can never be regenerated. The only admin access is the `pnex-admin`
role, limited to rotating the Transit key. Whoever can create tokens for
`<release>-openbao-admin` in the namespace holds it:

```sh
jwt=$(kubectl -n <ns> create token <release>-openbao-admin --duration 10m)
bao() { kubectl -n <ns> exec <release>-openbao-0 -- env BAO_ADDR=http://127.0.0.1:8200 BAO_TOKEN="$token" bao "$@"; }
token=$(bao write -field=token auth/kubernetes/login role=pnex-admin jwt="$jwt")
bao write -f transit/keys/pnex/rotate
```

Then run the rekey from /admin/status: it rewraps the data keys under the new
key version. The role can also raise `min_decryption_version`, and nothing
else in the key config: export and plaintext backup stay off, as both cannot
be undone.

Any other change (policy, auth role) needs a new volume.

## Sign-in providers (SSO)

`rauthy.providers` adds "Sign in with …" buttons to the login page. A
post-install/upgrade job creates or updates each provider in Rauthy by its
`name`. A provider removed from the list stays in Rauthy: set
`enabled: false` to switch it off.

```yaml
rauthy:
  registration: false            # no self-registration with a password
  providers:
    - name: Microsoft
      preset: microsoft
      tenant: <tenant-id>        # or common, organizations, consumers
      clientId: <application-id>
      existingSecret: { name: pnex-sso, key: microsoft }
      autoOnboarding: true       # create the account on first sign-in
    - name: Google
      preset: google
      clientId: <client-id>
      existingSecret: { name: pnex-sso, key: google }
    - name: GitHub
      preset: github
      clientId: <client-id>
      existingSecret: { name: pnex-sso, key: github }
    - name: Company SSO           # any OIDC provider
      issuer: https://sso.example.com/realms/main
      authorizationEndpoint: https://sso.example.com/realms/main/protocol/openid-connect/auth
      tokenEndpoint: https://sso.example.com/realms/main/protocol/openid-connect/token
      userinfoEndpoint: https://sso.example.com/realms/main/protocol/openid-connect/userinfo
      jwksEndpoint: https://sso.example.com/realms/main/protocol/openid-connect/certs
      clientId: <client-id>
      existingSecret: { name: pnex-sso, key: company }
```

| Key | Default | Meaning |
|-----|---------|---------|
| `name` | required | Button label and identity of the provider in Rauthy. Letters, digits, `-` and spaces. |
| `preset` | empty | `microsoft`, `google`, `github`, or empty for any OIDC provider (then the four endpoints are required, `jwksEndpoint` is optional). |
| `tenant` | `common` | Microsoft only. |
| `clientId` | required | Client id given by the provider. |
| `existingSecret` | none | `{name, key}` of the Secret that holds the client secret. Without it, `usePkce` must stay true. |
| `scope` | preset value | `openid profile email` (GitHub: `user:email`). |
| `usePkce` | true (GitHub: false) | |
| `enabled` | true | |
| `hideLogin` | false | No button on the login page: sign in through `?idp_hint=<provider id>` only. |
| `autoOnboarding` | false | Create the Rauthy account on the first sign-in. When false, only existing accounts can sign in. |
| `autoLink` | false | Attach the sign-in to an existing account with the same e-mail. Keep it false with a multi-tenant provider: another tenant can set any e-mail on its accounts. |

Register this callback URL at each provider:
`https://<publicHost>/auth/v1/providers/callback`.

**Restrict sign-in to your company.** Rauthy checks no e-mail domain on a
provider sign-in. Restrict access at the provider:

- Microsoft: set `tenant` to your tenant id, and turn on "Assignment
  required" on the Enterprise application (otherwise guest accounts of the
  tenant can sign in too).
- Google: create the OAuth app with the user type "Internal".
- GitHub: no restriction is possible.

**Installs created before chart 0.5.0.** Rauthy reads its bootstrap API key
on the first start only. Before you add providers, open the Rauthy admin UI
(API Keys) and give the key `pnex-install` the group `AuthProviders` (read,
create, update). Otherwise the job stops with this instruction.

**Homepage:** <https://pnex.io>

## Source Code

* <https://github.com/Pnex/pnex-deploy>

## Requirements

Kubernetes: `>=1.27.0-0`

## Values

| Key | Type | Default | Description |
|-----|------|---------|-------------|
| admin | object | `{"email":"","extraPlatformAdmins":""}` | Admin account: Rauthy bootstrap administrator + PNeX platform admin. Rauthy reads it on its very first start only (empty database). |
| admin.extraPlatformAdmins | string | `""` | Extra PNeX platform admins (comma separated), on top of admin.email. |
| api.dbMaxConnections | int | `10` |  |
| api.defaultOrgTier | string | `""` | Subscription tier (by name) given to new organizations; empty = the server default ("Free"). Only enforced in `saas` mode; a platform admin changes an org's tier later in /admin/status. |
| api.defaultRetentionDays | int | `30` |  |
| api.deploymentMode | string | `"self_hosted"` | Deployment mode: `self_hosted` (no subscription tiers) or `saas`. |
| api.egressAllowHosts | list | `[]` | In-cluster hosts users may still reach despite the name rule above, e.g. a geo stack: ["photon.alpine-box.svc", "graphhopper.alpine-box.svc"]. Only lifts the name rule: an address inside egressDenyCidrs stays refused. |
| api.egressDenyCidrs | string | `""` | Requests chosen by users (flow HTTP node, notification webhooks, LLM providers) must not reach the cluster network: Postgres, Valkey, OpenObserve, RustFS and Rauthy pods and services (SEC-23). Names (`*.svc`, `*.cluster.local`, single labels) are always refused; set the pod and service CIDRs here to also refuse their addresses (comma-separated). Depends on the distribution: microk8s "10.1.0.0/16,10.152.183.0/24", k3s "10.42.0.0/16,10.43.0.0/16", kind "10.244.0.0/16,10.96.0.0/12". Keep the LAN range of your devices out. |
| api.extraEnv | list | `[]` | Hosted agents (runner chart pnex-runner): the server hands these images to runners; without them builds and sandbox runs cannot start. Pin by digest:   - name: PNEX_SANDBOX_INIT_IMAGE     value: docker.io/shanisma/pnex-sandbox-init@sha256:...   - name: PNEX_IMAGE_BUILDER     value: docker.io/shanisma/pnex-image-builder@sha256:... PNEX_AGENT_GATEWAY_URL only when sandboxes cannot reach the public host. |
| api.lockServerHost | bool | `true` | Firmware always targets publicHost and users cannot register another PNeX server (PNEX_PROD_HOST): a Kubernetes install is one public server. |
| api.rateLimit.enabled | bool | `true` |  |
| api.rateLimit.trustedProxies | string | `""` | CIDRs whose X-Forwarded-For is trusted to find the client IP. Empty = the server default (private ranges + 100.64.0.0/10: covers the ingress controller). Behind a CDN, append its ranges so the limit applies per real client, not per CDN edge (Cloudflare: https://www.cloudflare.com/ips/). |
| api.replicas | int | `1` |  |
| api.resources | object | `{"limits":{"memory":"3Gi"},"requests":{"cpu":"100m","memory":"256Mi"}}` | Several replicas share the flows (each org runs on exactly one pod) and the HTTP/websocket traffic; size Postgres so that replicas x (dbMaxConnections + 2) stays below postgres max_connections. |
| api.resources.limits | object | `{"memory":"3Gi"}` | A 400k-row import OOM-killed a 1Gi pod; the peak is ~340 MiB since the import fixes, 3Gi keeps the headroom. |
| api.terminationGracePeriodSeconds | int | `300` | Lets an object import in progress finish (longest measured 203 s, the app cuts it at 270 s); a pod with no run stops at once. |
| browsers | object | `{"chrome":{"args":["--no-sandbox","--disable-dev-shm-usage","--remote-debugging-address=0.0.0.0","--remote-debugging-port=9222"],"enabled":false,"image":"chromedp/headless-shell:155.0.8059.40","replicas":1,"resources":{"limits":{"memory":"2Gi"},"requests":{"cpu":"200m","memory":"512Mi"}},"runAsUser":1000},"obscura":{"args":["serve","--port","9222","--host","0.0.0.0","--max-connections","16"],"enabled":true,"image":"h4ckf0r0day/obscura:0.2.4","replicas":1,"resources":{"limits":{"memory":"2Gi"},"requests":{"cpu":"100m","memory":"256Mi"}},"runAsUser":65532,"tokenEnv":"OBSCURA_CDP_TOKEN"}}` | CDP endpoints the API and workers drive with chromiumoxide. Each enabled engine is a Deployment + Service `<release>-browser-<name>:9222`, to declare in PNeX (browser endpoints settings) as ws://<service>.<namespace>.svc:9222. The CDP port has no auth: only PNeX pods may connect (NetworkPolicy), and the browser reaches the public internet only (a visited page must never reach Postgres or the API). |
| browsers.chrome.enabled | bool | `false` | Reference rendering (proof screenshots). Untested: no CDP token (the NetworkPolicy is the only guard), and Chrome refuses CDP requests whose Host header is a DNS name: check both before enabling. |
| browsers.obscura.args | list | `["serve","--port","9222","--host","0.0.0.0","--max-connections","16"]` | Listening off loopback requires a token (`Authorization: Bearer`). It blocks private and link-local targets on its own (SSRF), on top of the NetworkPolicy. Robots.txt is enforced by PNeX, not here. |
| browsers.obscura.image | string | `"h4ckf0r0day/obscura:0.2.4"` | Apache-2.0, Rust + V8, CDP on 9222, distroless nonroot (uid 65532). Independent engine: rendering may differ from Chrome on rare CSS. |
| customFirmware | object | `{"enabled":false,"sandbox":"bwrap"}` | Off by default. The builder image ships no bubblewrap: `sandbox: none` runs user code in the worker container, which holds the database credentials. Enable only when every user of the platform is trusted. |
| deviceCa | object | `{"pem":"-----BEGIN CERTIFICATE-----\nMIIFazCCA1OgAwIBAgIRAIIQz7DSQONZRGPgu2OCiwAwDQYJKoZIhvcNAQELBQAw\nTzELMAkGA1UEBhMCVVMxKTAnBgNVBAoTIEludGVybmV0IFNlY3VyaXR5IFJlc2Vh\ncmNoIEdyb3VwMRUwEwYDVQQDEwxJU1JHIFJvb3QgWDEwHhcNMTUwNjA0MTEwNDM4\nWhcNMzUwNjA0MTEwNDM4WjBPMQswCQYDVQQGEwJVUzEpMCcGA1UEChMgSW50ZXJu\nZXQgU2VjdXJpdHkgUmVzZWFyY2ggR3JvdXAxFTATBgNVBAMTDElTUkcgUm9vdCBY\nMTCCAiIwDQYJKoZIhvcNAQEBBQADggIPADCCAgoCggIBAK3oJHP0FDfzm54rVygc\nh77ct984kIxuPOZXoHj3dcKi/vVqbvYATyjb3miGbESTtrFj/RQSa78f0uoxmyF+\n0TM8ukj13Xnfs7j/EvEhmkvBioZxaUpmZmyPfjxwv60pIgbz5MDmgK7iS4+3mX6U\nA5/TR5d8mUgjU+g4rk8Kb4Mu0UlXjIB0ttov0DiNewNwIRt18jA8+o+u3dpjq+sW\nT8KOEUt+zwvo/7V3LvSye0rgTBIlDHCNAymg4VMk7BPZ7hm/ELNKjD+Jo2FR3qyH\nB5T0Y3HsLuJvW5iB4YlcNHlsdu87kGJ55tukmi8mxdAQ4Q7e2RCOFvu396j3x+UC\nB5iPNgiV5+I3lg02dZ77DnKxHZu8A/lJBdiB3QW0KtZB6awBdpUKD9jf1b0SHzUv\nKBds0pjBqAlkd25HN7rOrFleaJ1/ctaJxQZBKT5ZPt0m9STJEadao0xAH0ahmbWn\nOlFuhjuefXKnEgV4We0+UXgVCwOPjdAvBbI+e0ocS3MFEvzG6uBQE3xDk3SzynTn\njh8BCNAw1FtxNrQHusEwMFxIt4I7mKZ9YIqioymCzLq9gwQbooMDQaHWBfEbwrbw\nqHyGO0aoSCqI3Haadr8faqU9GY/rOPNk3sgrDQoo//fb4hVC1CLQJ13hef4Y53CI\nrU7m2Ys6xt0nUW7/vGT1M0NPAgMBAAGjQjBAMA4GA1UdDwEB/wQEAwIBBjAPBgNV\nHRMBAf8EBTADAQH/MB0GA1UdDgQWBBR5tFnme7bl5AFzgAiIyBpY9umbbjANBgkq\nhkiG9w0BAQsFAAOCAgEAVR9YqbyyqFDQDLHYGmkgJykIrGF1XIpu+ILlaS/V9lZL\nubhzEFnTIZd+50xx+7LSYK05qAvqFyFWhfFQDlnrzuBZ6brJFe+GnY+EgPbk6ZGQ\n3BebYhtF8GaV0nxvwuo77x/Py9auJ/GpsMiu/X1+mvoiBOv/2X/qkSsisRcOj/KK\nNFtY2PwByVS5uCbMiogziUwthDyC3+6WVwW6LLv3xLfHTjuCvjHIInNzktHCgKQ5\nORAzI4JMPJ+GslWYHb4phowim57iaztXOoJwTdwJx4nLCgdNbOhdjsnvzqvHu7Ur\nTkXWStAmzOVyyghqpZXjFaH3pO3JLF+l+/+sKAIuvtd7u+Nxe5AW0wdeRlN8NwdC\njNPElpzVmbUq4JUagEiuTDkHzsxHpFKVK7q4+63SM1N95R1NbdWhscdCb+ZAJzVc\noyi3B43njTOQ5yOf+1CceWxG1bQVs5ZufpsMljq4Ui0/1lvh+wjChP4kqKOJ2qxq\n4RgqsahDYVvTH9w7jXbyLeiNdd8XM2w9U/t7y0Ff/9yi0GE44Za4rF2LN9d11TPA\nmRGunUHBcnWEvgJBQl9nJEiU0Zsnvgc/ubhPgXRR4Xq37Z0j4r7g1SgEEzwxA57d\nemyPxgcYxn/eR44/KJ4EBs+lVDR3veyJm+kXQ99b21/+jh5Xos1AnX5iItreGCc=\n-----END CERTIFICATE-----\n"}` | PEM of the root CA that signs the device endpoint's certificate when it is a public one (deviceEdge.tls.existingSecret): every firmware pins it. Unused with the generated device edge certificate (its own CA is pinned). Default: ISRG Root X1 (Let's Encrypt, e.g. cert-manager). Behind Cloudflare, pin the root of its edge certificate instead (GTS Root R4 today):   --set-file deviceCa.pem=gts-root-r4.pem Size limit: 2047 bytes of PEM on ESP8266 (one root), 4095 on ESP32 (two roots); a bigger CA fails the build (build_ca_too_large). Empty = every wss build is refused (build_no_ca). Changing it needs a rebuild + flash or OTA of the devices. |
| deviceEdge | object | `{"enabled":true,"host":"","image":"cgr.dev/chainguard/nginx:latest@sha256:d239032a6d1b60f24b60dc3366fcd4130e27b1a8f6c0c112c234b88db09755b9","renderImage":"cgr.dev/chainguard/busybox:latest@sha256:d913e1aa85f68b3cefe65e44e4f3319ef078aed887f4301f49bf3c3ee999ecad","replicas":1,"resources":{"limits":{"memory":"128Mi"},"requests":{"cpu":"20m","memory":"32Mi"}},"service":{"annotations":{},"loadBalancerIP":"","port":443,"type":"LoadBalancer"},"tls":{"existingSecret":""}}` | Devices (firmware, edge agents) connect to their own TLS endpoint, which asks for the device client certificate (mTLS) and forwards it to the API. It cannot go through the Ingress: the controller would terminate TLS without the client certificate. A dedicated nginx behind a LoadBalancer Service serves `host` (DNS to point at the Service's external IP). Disabled = devices cannot connect (the API refuses device links that did not come through the edge). |
| deviceEdge.host | string | `""` | Host compiled into firmware builds. Default: devices.<publicHost>. |
| deviceEdge.image | string | `"cgr.dev/chainguard/nginx:latest@sha256:d239032a6d1b60f24b60dc3366fcd4130e27b1a8f6c0c112c234b88db09755b9"` | Chainguard free tier only publishes `latest`: pinned by digest (nginx 1.31.9). |
| deviceEdge.renderImage | string | `"cgr.dev/chainguard/busybox:latest@sha256:d913e1aa85f68b3cefe65e44e4f3319ef078aed887f4301f49bf3c3ee999ecad"` | Writes the edge secret into the nginx configuration (the nginx image has no shell). |
| deviceEdge.service.loadBalancerIP | string | `""` | Pin the external IP when the provider allows it (MetalLB, cloud LB). |
| deviceEdge.service.port | int | `443` | On a single-node cluster whose LoadBalancer is the node itself (k3s ServiceLB), 443 is already taken by the ingress controller: use 4443. A port other than 443 is appended to the host compiled into firmware. |
| deviceEdge.tls | object | `{"existingSecret":""}` | Server certificate of the device endpoint. Empty = a private CA and a certificate for `host` are generated once and kept across upgrades (Secret `<release>-device-edge-tls`, keys tls.crt/tls.key/ca.crt): firmware then pins that CA instead of deviceCa.pem. Set it to a kubernetes.io/tls Secret you manage (cert-manager...) to use a public certificate; deviceCa.pem must then hold its root. |
| flowWorker | object | `{"replicas":0,"resources":{"limits":{"memory":"4Gi"},"requests":{"cpu":"100m","memory":"256Mi"}},"terminationGracePeriodSeconds":300}` | 0 = the API pods also run the flows (fine for one node). > 0 = the API pods only serve HTTP/websockets and these pods (same image, no Service, no ingress, api.extraEnv applies) run every flow: a flow spike or a runaway user flow never starves the API. Device commands then always go through the message bus (Iggy). |
| flowWorker.resources.limits | object | `{"memory":"4Gi"}` | Each flow runs in its own process, about 4.3 MB for a small one: 4Gi holds about 800 small flows. |
| flowWorker.terminationGracePeriodSeconds | int | `300` | Holds the imports singleton (scheduled runs start here): lets a run in progress finish (longest 203 s, the app cuts at 270 s); idle pods stop at once. |
| gitlab | object | `{"enabled":false,"host":"","image":"gitlab/gitlab-ce:19.6.1-ce.0","persistence":{"size":"20Gi","storageClass":""},"resources":{"limits":{"memory":"6Gi"},"requests":{"cpu":"1","memory":"4Gi"}},"runner":{"concurrent":2,"defaultImage":"alpine:3.22","enabled":false,"image":"gitlab/gitlab-runner:alpine-v19.6.1","jobNamespace":"","resources":{"limits":{"memory":"256Mi"},"requests":{"cpu":"50m","memory":"64Mi"}},"token":""}}` | A small GitLab CE and a registry to test coder agents (clone, push) and image builds. One pod each, no backup. Each has its own Ingress host (gitlab.<publicHost>, registry.<publicHost> by default): point the DNS at the ingress controller. Merge requests stay GitHub only (D752). Credentials: `root` / secret key gitlab-root-password, `pnex` / secret key registry-password. |
| gitlab.runner | object | `{"concurrent":2,"defaultImage":"alpine:3.22","enabled":false,"image":"gitlab/gitlab-runner:alpine-v19.6.1","jobNamespace":"","resources":{"limits":{"memory":"256Mi"},"requests":{"cpu":"50m","memory":"64Mi"}},"token":""}` | CI of the chart's GitLab. Create an instance runner in GitLab (Admin > CI/CD > Runners), then set its glrt- token here. CI jobs run code pushed by agents: give them their own namespace (created beforehand). |
| gitlab.runner.defaultImage | string | `"alpine:3.22"` | Image of a job that names none. |
| gitlab.runner.jobNamespace | string | `""` | Default: the release namespace. |
| iggy | object | `{"image":"apache/iggy:0.10.0@sha256:176125a0580f526b0fee8b98ccf4ed5f77e243066183243d87282abce4851bf3","persistence":{"size":"5Gi","storageClass":""},"resources":{"limits":{"memory":"512Mi"},"requests":{"cpu":"50m","memory":"128Mi"}}}` | Needs io_uring: the only container without the default seccomp profile. A namespace under the "baseline" or "restricted" Pod Security level refuses it. |
| image.pullPolicy | string | `"Always"` |  |
| image.registry | string | `"docker.io/shanisma"` |  |
| image.tag | string | `""` | Defaults to .Chart.AppVersion (the PNeX release of this chart). `latest` follows the last green main, `main-<sha>` one of its commits. |
| imagePullSecrets | list | `[]` |  |
| ingress.annotations | object | `{}` |  |
| ingress.className | string | `"nginx"` |  |
| ingress.enabled | bool | `true` |  |
| ingress.tls | list | `[]` | TLS terminated by the ingress. Leave empty when TLS is terminated upstream (Cloudflare proxy, external load balancer). |
| ingress.wsAccessLog | bool | `false` | Access log of the browser websockets (/ws/*, on their own Ingress): off by default (ingress-nginx, Traefik ≥ 3.1). Devices never use the Ingress (see deviceEdge). |
| logLevel | string | `"error"` | Log verbosity of every PNeX / Rauthy / RustFS container. |
| networkPolicy | object | `{"enabled":true}` | Valkey, Iggy, OpenObserve and RustFS only accept PNeX pods (needs a CNI that enforces policies: Calico, Cilium...). |
| ollama | object | `{"enabled":false,"image":"ollama/ollama:0.40.13","keepAlive":"-1","models":["lfm3"],"persistence":{"size":"10Gi","storageClass":""},"resources":{"limits":{"memory":"4Gi"},"requests":{"cpu":"1","memory":"2Gi"}}}` | Service `<release>-ollama:11434`, internal only: declare it in PNeX (AI providers) as kind ollama, address http://<release>-ollama:11434, no key. The models are pulled at start (needs internet egress) onto the volume. Its host is added to PNEX_EGRESS_ALLOW_HOSTS of the API and flow workers; `api.egressDenyCidrs` must not cover the service CIDR. |
| openbao.enabled | bool | `false` | Wraps the per-org data keys with the OpenBao Transit key `pnex` instead of the local keyring (secrets.secretsKeys). Needs a pnex-server with the OpenBao provider. |
| openbao.image | string | `"ghcr.io/openbao/openbao:2.7.3@sha256:ba4b133eb9586630024e71a617e66f37f29cc3534cdd46a6233e098ceded8dc9"` | Official image (the Chainguard one is not public). |
| openbao.localKeyring | bool | `true` | Keep passing the local keyring (secrets.secretsKeys), read-only: it unwraps the data keys not yet rewrapped through Transit. Set false once /admin/status shows no vault under a local key, or on a fresh install. |
| openbao.persistence.size | string | `"1Gi"` |  |
| openbao.persistence.storageClass | string | `""` |  |
| openbao.resources.limits.memory | string | `"256Mi"` |  |
| openbao.resources.requests.cpu | string | `"20m"` |  |
| openbao.resources.requests.memory | string | `"64Mi"` |  |
| openbao.seal | string | `""` | Required when enabled. `static`: auto-unseal with a random key kept in the chart Secret (all-in-one only, the key sits next to the data). Else a seal stanza outside the cluster, required for a `critical` deployment, e.g. `seal "awskms" { ... }` or `seal "pkcs11" { ... }`. Self-init needs an auto-unseal: manual Shamir unseal is not supported by the chart. Changing it on an existing volume needs a seal migration. |
| openobserve.diskCacheMaxSize | int | `2048` |  |
| openobserve.extraEnv | list | `[]` |  |
| openobserve.image | string | `"openobserve/openobserve:v1.2.0"` |  |
| openobserve.maxFileSizeInMemory | int | `128` |  |
| openobserve.memTableMaxSize | int | `256` |  |
| openobserve.memoryCacheDatafusionMaxSize | int | `512` |  |
| openobserve.memoryCacheMaxSize | int | `512` | Cache sizes in MB. |
| openobserve.persistence.size | string | `"10Gi"` |  |
| openobserve.persistence.storageClass | string | `""` |  |
| openobserve.resources.limits.memory | string | `"2Gi"` |  |
| openobserve.resources.requests.cpu | string | `"100m"` |  |
| openobserve.resources.requests.memory | string | `"512Mi"` |  |
| openobserve.rootEmail | string | `"root@pnex.local"` |  |
| openobserve.s3 | object | `{"bucket":"","enabled":false,"prefix":"openobserve/"}` | Streams in the external S3 (`s3.endpoint` required, same key) rather than on the PVC, which still holds the metadata, the WAL and the cache. |
| openobserve.s3.bucket | string | `""` | Default: s3.bucket |
| pipelineWorker | object | `{"enabled":false,"extraEnv":[],"memoryMb":3072,"replicas":1,"resources":{"limits":{"memory":"4Gi"},"requests":{"cpu":"500m","memory":"4Gi"}},"spillGb":50,"streams":{"enabled":false,"memoryMb":1024,"resources":{"limits":{"memory":"3584Mi"},"requests":{"cpu":"250m","memory":"1Gi"}},"slots":3}}` | Runs the SQL transforms of data pipelines. Off by default: without it, a pipeline stays queued and its build ends in `build-timeout`. |
| pipelineWorker.memoryMb | int | `3072` | Query engine pool: keep it at 75 % of the memory limit. |
| pipelineWorker.spillGb | int | `50` | Disk for sorts and joins over the pool (node ephemeral storage). |
| pipelineWorker.streams | object | `{"enabled":false,"memoryMb":1024,"resources":{"limits":{"memory":"3584Mi"},"requests":{"cpu":"250m","memory":"1Gi"}},"slots":3}` | Continuous pipelines (streaming SQL), in a pod of their own: each takes up to `memoryMb` of it, and `slots` run at once. Off: none ever starts. |
| postgres.backup | object | `{"checksumWorkaround":true,"destinationPath":"","enabled":false,"endpointURL":"","existingSecret":"","retentionPolicy":"7d","schedule":"0 0 3 * * *"}` | WAL archiving and daily base backups to S3, through the Barman Cloud plugin (https://cloudnative-pg.io/plugin-barman-cloud/), which must be installed next to the operator. Restoring is a new cluster bootstrapped from this store, by hand. |
| postgres.backup.checksumWorkaround | bool | `true` | Recent boto3 checksums break on some non-AWS S3 (Scaleway): keep true there. |
| postgres.backup.destinationPath | string | `""` | Default: s3://<s3.bucket>/postgres |
| postgres.backup.endpointURL | string | `""` | Default: s3.endpoint |
| postgres.backup.existingSecret | string | `""` | Secret with keys ACCESS_KEY_ID and ACCESS_SECRET_KEY, e.g. a key that can only reach the backups. Default: the object store key (secrets.rustfsAccessKey / rustfsSecretKey). |
| postgres.backup.retentionPolicy | string | `"7d"` | Base backups older than this are deleted, with the WAL they need. |
| postgres.backup.schedule | string | `"0 0 3 * * *"` | Base backup schedule (6 fields, seconds first): 03:00 every day. |
| postgres.extensions | list | `["postgis","vector","pg_trgm"]` | Created by the operator's superuser (the app user `pnex` is not one), before the server's migrations look for them. |
| postgres.imageName | string | `"ghcr.io/cloudnative-pg/postgis:18.7-3.7.0-202611131026-system-trixie"` | CNPG PostGIS image, pinned by its build date: PostGIS (geo layers), pgvector and pg_trgm. Same major as before; Debian trixie, the pnex database collates in C so the libc change rebuilds no index. |
| postgres.instances | int | `1` |  |
| postgres.parameters.checkpoint_timeout | string | `"15min"` |  |
| postgres.parameters.effective_cache_size | string | `"1GB"` |  |
| postgres.parameters.maintenance_work_mem | string | `"64MB"` |  |
| postgres.parameters.max_connections | string | `"200"` | Sum over every pod (api, worker, flowWorker, deviceEdge) of dbMaxConnections + 2 must stay below this: 12 pods x 12 = 144 hit 100. |
| postgres.parameters.shared_buffers | string | `"256MB"` |  |
| postgres.parameters.wal_compression | string | `"on"` |  |
| postgres.parameters.work_mem | string | `"4MB"` |  |
| postgres.resources.limits.memory | string | `"4Gi"` |  |
| postgres.resources.requests | object | `{"cpu":"100m","memory":"1Gi"}` | 1Gi was OOMKilled at ~80 backends once max_connections went to 200. |
| postgres.size | string | `"5Gi"` |  |
| postgres.storageClass | string | `""` |  |
| publicHost | string | `"pnex.example.com"` | Public host name (no scheme). Browsers, apps and devices all use https://<publicHost>/ — TLS is terminated in front of the cluster (Cloudflare, a load balancer...) or by the ingress (`ingress.tls`). |
| rauthy.branding | object | `{"enabled":true,"image":"curlimages/curl:8.23.0"}` | Post-install/upgrade job: PNeX theme + logos on the login pages. |
| rauthy.image | string | `"ghcr.io/sebadob/rauthy:0.38.0"` | From Rauthy 0.36 (chart <= 0.7), upgrade through 0.37.2 first: see "Upgrading" in the README. |
| rauthy.peerIpHeader | string | `""` | Header carrying the real client IP when a CDN sits in front of the ingress (e.g. "CF-Connecting-IP" behind Cloudflare). Without it, sessions are bound to the CDN edge IP, which changes between requests and breaks login. Only set it if the origin is reachable exclusively through the CDN. |
| rauthy.persistence.size | string | `"1Gi"` |  |
| rauthy.persistence.storageClass | string | `""` |  |
| rauthy.providers | list | `[]` | Sign-in providers (Microsoft, Google, GitHub, any OIDC): one button each on the login page. Keys, example and how to restrict sign-in to your company: see "Sign-in providers (SSO)" above. |
| rauthy.registration | string | `""` | Self-registration needs working mail (activation link). Defaults to smtp.enabled when left empty. |
| rauthy.resources.limits.memory | string | `"512Mi"` |  |
| rauthy.resources.requests.cpu | string | `"50m"` |  |
| rauthy.resources.requests.memory | string | `"128Mi"` |  |
| rauthy.trustedProxies | string | `"10.0.0.0/8\n172.16.0.0/12\n192.168.0.0/16\n100.64.0.0/10"` | Ranges Rauthy trusts X-Forwarded-For from (newline separated): the pod CIDR of the ingress controller and of the chart's own jobs. Default: the private ranges and the shared address space 100.64.0.0/10, which cover the usual CNIs (k3s 10.42/16, microk8s 10.1/16, kind 10.244/16, Scaleway Kapsule 100.64/15...). Narrow it to the pod CIDR on a shared cluster. Untrusted peers get "Invalid IP Address" (login broken). |
| registry.enabled | bool | `false` |  |
| registry.host | string | `""` |  |
| registry.image | string | `"registry:3.1.2"` |  |
| registry.persistence.size | string | `"20Gi"` |  |
| registry.persistence.storageClass | string | `""` |  |
| registry.resources.limits.memory | string | `"512Mi"` |  |
| registry.resources.requests.cpu | string | `"50m"` |  |
| registry.resources.requests.memory | string | `"64Mi"` |  |
| rustfs.bucket | string | `"pnex"` |  |
| rustfs.image | string | `"rustfs/rustfs:1.0.7"` |  |
| rustfs.initImage | string | `"amazon/aws-cli:2.42.7"` | One-shot bucket creation (AWS CLI — no MinIO product in the stack). |
| rustfs.persistence.size | string | `"10Gi"` |  |
| rustfs.persistence.storageClass | string | `""` |  |
| rustfs.region | string | `"us-east-1"` |  |
| rustfs.resources.limits.memory | string | `"1Gi"` |  |
| rustfs.resources.requests.cpu | string | `"50m"` |  |
| rustfs.resources.requests.memory | string | `"128Mi"` |  |
| s3 | object | `{"bucket":"","egress":{"cidrs":["0.0.0.0/0"],"port":443},"endpoint":"","pathStyle":true,"region":"us-east-1"}` | An S3-compatible store you run (AWS, Scaleway, MinIO...) in place of the in-cluster RustFS: set `endpoint` and `bucket`, and the key in `secrets.rustfsAccessKey` / `rustfsSecretKey`. Create the bucket first: nothing is created. PNeX writes under `org_*/` and `stitch_jobs/`, so the same bucket can hold `openobserve.s3` and `postgres.backup` under their own prefixes. Empty endpoint = RustFS. |
| s3.egress | object | `{"cidrs":["0.0.0.0/0"],"port":443}` | Where the pipeline worker may connect (networkPolicy). |
| searxng | object | `{"enabled":false,"image":"searxng/searxng:2026.10.19-81371861f","replicas":1,"resources":{"limits":{"memory":"512Mi"},"requests":{"cpu":"50m","memory":"256Mi"}},"settings":{}}` | Service `<release>-searxng:8080`, internal only: declare it in PNeX (web search settings) as kind searxng, address http://<release>-searxng:8080, no key. Its host is added to PNEX_EGRESS_ALLOW_HOSTS of the API and flow workers; `api.egressDenyCidrs` must not cover the service CIDR. |
| searxng.settings | object | `{}` | Merged over the chart's settings.yml (use_default_settings, JSON format on, limiter off), e.g. { search: { safe_search: 1 } }. |
| secrets | object | `{"adminPassword":"","browserCdpToken":"","edgeSecret":"","existingSecret":"","flowClusterToken":"","flowRuntimeToken":"","gitlabRootPassword":"","iggyPassword":"","iggyStreamsPassword":"","notifyInternalToken":"","o2RootPassword":"","openbaoUnsealKey":"","rauthyApiKeySecret":"","rauthyEncKey":"","rauthyEncKeyId":"","rauthySecretApi":"","rauthySecretRaft":"","registryPassword":"","rustfsAccessKey":"","rustfsPipelineAccessKey":"","rustfsPipelineSecretKey":"","rustfsSecretKey":"","rustfsStreamsAccessKey":"","rustfsStreamsSecretKey":"","searxngSecretKey":"","secretsKeys":"","valkeyPassword":""}` | Keep real values in an encrypted values file (sops), never in plain text in git. Any value left empty is generated once in-cluster and then kept (the Secret is annotated `helm.sh/resource-policy: keep`): upgrades never rotate it. Rauthy's encryption key and raft secret must stay stable for the lifetime of its database. |
| secrets.adminPassword | string | `""` | Rauthy bootstrap admin password: first start only, change it later from the Rauthy account page. |
| secrets.browserCdpToken | string | `""` | Bearer token of the headless browsers' CDP port (`browsers.*.tokenEnv`), to paste in the PNeX browser endpoint (>= 32 chars). Generated when empty. |
| secrets.edgeSecret | string | `""` | Shared secret the device edge adds to every request (`X-Pnex-Edge`): the API trusts the edge's TLS and client-certificate headers only with it (>= 16 chars). Generated when empty. |
| secrets.existingSecret | string | `""` | Use a Secret you manage yourself instead (same keys as the generated `<release>-secrets`, see templates/secrets.yaml); all values below are then ignored. |
| secrets.flowClusterToken | string | `""` | Shared by every API pod (internal flow-cluster routes, fail-closed). |
| secrets.gitlabRootPassword | string | `""` | GitLab `root` password (`gitlab.enabled`), read on its first boot only. Generated when empty. |
| secrets.iggyPassword | string | `""` | Letters and digits only. Fixed by the first start of Iggy: a new value needs an empty Iggy volume. |
| secrets.iggyStreamsPassword | string | `""` | Password of the Iggy account of the continuous pipelines, which the API creates. Letters and digits only. |
| secrets.openbaoUnsealKey | string | `""` | OpenBao static unseal key (`openbao.seal: static`), base64 of 32 bytes (`openssl rand -base64 32`). Generated when empty; losing it loses the OpenBao data, so every org secret. |
| secrets.rauthyApiKeySecret | string | `""` | Bootstrap API key secret (>= 64 alphanumeric chars), used by the branding job: `Authorization: API-Key pnex-install$<secret>`. |
| secrets.rauthyEncKeyId | string | `""` | Encryption key: id = alphanumeric, key = base64 of 32 random bytes (`openssl rand -base64 32`). |
| secrets.registryPassword | string | `""` | Registry password of the user `pnex` (`registry.enabled`). Generated when empty. |
| secrets.rustfsAccessKey | string | `""` | Object store credentials: RustFS's root key, or the key of the external S3 when `s3.endpoint` is set (then required, never generated). |
| secrets.rustfsPipelineAccessKey | string | `""` | Pipeline worker key (`pipelineWorker.enabled`): created in RustFS, limited to datasets and pipeline steps. With `s3.endpoint`, required: a key of the external S3, limited the same way or not. |
| secrets.rustfsStreamsAccessKey | string | `""` | Key of the continuous pipelines (`pipelineWorker.streams.enabled`): created in RustFS, limited to their saved positions. With `s3.endpoint`, required. |
| secrets.searxngSecretKey | string | `""` | SearXNG `server.secret_key` (`searxng.enabled`). Generated when empty. |
| secrets.secretsKeys | string | `""` | Org secrets vault keyring, `k1:<base64 of 32 bytes>`. The server refuses to start without it, and an org secret encrypted under a key that is lost can never be read again: back it up (sops) with the database backups. Rotation: `k2:<new>,k1:<old>`, upgrade, run the re-encryption from the platform status page, then drop `k1`. |
| smtp.enabled | bool | `false` |  |
| smtp.from | string | `""` |  |
| smtp.host | string | `""` |  |
| smtp.password | string | `""` | Stored in the chart Secret (key smtp-password). Ignored when secrets.existingSecret is set: put `smtp-password` in that Secret. |
| smtp.port | int | `465` | 465 = implicit TLS, 587 = STARTTLS. Rauthy never sends in clear text. |
| smtp.subjectPrefix | string | `"PNeX"` | Prefix of every mail subject. |
| smtp.tlsMode | string | `""` | `tls` or `starttls`. Default: `tls` on port 465, `starttls` otherwise. |
| smtp.username | string | `""` |  |
| valkey.image | string | `"valkey/valkey:9.2.1-alpine"` |  |
| valkey.maxmemory | string | `"128mb"` |  |
| valkey.resources.limits.memory | string | `"256Mi"` |  |
| valkey.resources.requests.cpu | string | `"20m"` |  |
| valkey.resources.requests.memory | string | `"64Mi"` |  |
| worker.extraEnv | list | `[]` |  |
| worker.replicas | int | `1` |  |
| worker.resources.limits.memory | string | `"4Gi"` |  |
| worker.resources.requests.cpu | string | `"250m"` |  |
| worker.resources.requests.memory | string | `"512Mi"` |  |
| worker.stitchMaxConcurrent | int | `2` |  |
| worker.stitchOutWidth | int | `4096` |  |

<!-- Generated by helm-docs from values.yaml and README.md.gotmpl: edit those, then run `helm-docs --chart-search-root helm`. -->
