# OpenCTI on minikube

A working OpenCTI deployment for a single-node docker-driver minikube, with
five external-import connectors and an Ingress for the UI. Built by `helm
template`-ing the upstream `opencti/opencti` chart and applying the rendered
manifests, with a small set of patches for things the chart's defaults get
wrong on minikube.

## Files

| File | Purpose |
|---|---|
| [values-minikube.yaml](values-minikube.yaml) | Source of truth — all override values (env, resources, persistence, probes, connectors). Contains **no plaintext secrets**; secret env vars are referenced via `envFromSecrets`. |
| [opencti-manifests.yaml](opencti-manifests.yaml) | Rendered chart (base, no connectors) |
| [connector-wiz.yaml](connector-wiz.yaml) | Wiz Threat Intelligence connector |
| [connector-alienvault.yaml](connector-alienvault.yaml) | AlienVault OTX connector |
| [connector-mitre.yaml](connector-mitre.yaml) | MITRE ATT&CK connector |
| [connector-threatfox.yaml](connector-threatfox.yaml) | abuse.ch ThreatFox connector |
| [connector-misp-feed.yaml](connector-misp-feed.yaml) | MISP Feed (CIRCL OSINT) connector |
| [redis-minikube.yaml](redis-minikube.yaml) | Plain Redis (replaces the bundled Dragonfly, which hits an illegal CPU instruction on this host) |
| [ingress-minikube.yaml](ingress-minikube.yaml) | Ingress for the OpenCTI UI (host `opencti.192.168.49.2.nip.io`) |
| [ingress-nginx.yaml](ingress-nginx.yaml) | nginx ingress controller (baremetal manifest, patched with `hostPort 80/443`) |
| [external-secrets.yaml](external-secrets.yaml) | ESO `ClusterSecretStore` (Vault) + two `ExternalSecret` resources that materialize K8s Secrets in `default` |
| [populate-vault.sh](populate-vault.sh) | Re-seed Vault KV from `.env` (run after any Vault dev-mode pod restart) |
| `.env` (gitignored) | Local source for secrets — read by `populate-vault.sh` |
| [opencti/](opencti/) | The upstream Helm chart (`helm pull opencti/opencti --untar`, v2.3.38, app 7.260522.0) |

## Access

- **UI:** http://opencti.192.168.49.2.nip.io/
- **Login:** values of `APP__ADMIN__EMAIL` and `APP__ADMIN__PASSWORD` in `.env` (the Vault-synced source of truth). Recover the live password if you've forgotten it with:
  ```bash
  kubectl get secret opencti-platform-secrets -o jsonpath='{.data.APP__ADMIN__PASSWORD}' | base64 -d
  ```

## Rendering

`values-minikube.yaml` is the source of truth. After editing it, re-render:

```bash
# 1. Base manifests (everything EXCEPT connectors)
helm template opencti ./opencti -f values-minikube.yaml --set 'connectors=null' \
  > opencti-manifests.yaml

# 2. Connectors -> one file per connector
helm template opencti ./opencti -f values-minikube.yaml \
  --show-only templates/connector/deployment.yaml \
| python3 -c '
import re, sys
text = sys.stdin.read()
for d in [d for d in text.split("---\n") if d.strip()]:
    m = re.search(r"name:\s+opencti-connector-(.+?)-connector\b", d)
    if m:
        open(f"connector-{m.group(1)}.yaml","w").write("---\n"+d.rstrip()+"\n")
'
```

`redis-minikube.yaml`, `ingress-minikube.yaml`, and `ingress-nginx.yaml` are
maintained by hand and not regenerated.

## Applying

```bash
# Ingress controller (one-time)
kubectl apply -f ingress-nginx.yaml

# Core stack
kubectl apply -f opencti-manifests.yaml
kubectl apply -f redis-minikube.yaml
kubectl apply -f ingress-minikube.yaml

# Connectors (any subset, any order)
kubectl apply -f connector-wiz.yaml
kubectl apply -f connector-alienvault.yaml
kubectl apply -f connector-mitre.yaml
kubectl apply -f connector-threatfox.yaml
kubectl apply -f connector-misp-feed.yaml
```

## Chart-default gotchas patched in `values-minikube.yaml`

Things the upstream chart gets wrong out-of-the-box that this overlay fixes:

1. **`release-name-*` placeholder hostnames.** The chart's env defaults point
   `MINIO__ENDPOINT`, `ELASTICSEARCH__URL`, `RABBITMQ__HOSTNAME`,
   `REDIS__HOSTNAME` at literal `release-name-*` strings and at the *disabled*
   `elasticsearch` service. Repointed to the real in-cluster services.
2. **`ChangeMe` rejected by the platform.** The chart's default admin
   password and token are `ChangeMe`, which OpenCTI matches against its
   `DEFAULT_INVALID_CONF_VALUE` sentinel and refuses to initialise. Set a real
   password + a UUIDv4 token.
3. **`APP__ENCRYPTION_KEY` is mandatory in 7.x but not set by the chart.**
   Added a 32-byte base64 key.
4. **OpenSearch security plugin requires `OPENSEARCH_INITIAL_ADMIN_PASSWORD`.**
   Disabled via `DISABLE_SECURITY_PLUGIN`/`DISABLE_INSTALL_DEMO_CONFIG`, and
   `protocol: http` so the readiness probe works.
5. **Probe path encodes the `?` and 401s.** The chart's server probes hit
   `/health?health_access_key=…`, but Kubernetes httpGet sends the `?`
   literally; OpenCTI's raw-URL key check then sees no query param → 401, so
   readiness never passes. Overridden via `*ProbeCustom` to use `/dashboard`
   (which returns 200 unauthenticated).
6. **Bundled Dragonfly crashes on this CPU** ("An attempt to execute an
   instruction failed"). Disabled the subchart and replaced with a plain
   `redis:7.4-alpine` Deployment + PVC ([redis-minikube.yaml](redis-minikube.yaml)).
7. **Redis liveness via `redis-cli ping` exec times out at 1s under load**
   (96 liveness + 228 readiness probe timeouts logged), causing kubelet to
   kill a healthy redis. Switched to TCP probes on 6379.

## Secrets (Vault + External Secrets Operator)

Plaintext secrets used to live in `values-minikube.yaml`. They now live in
HashiCorp Vault (running in-cluster, dev mode) and are pulled into K8s
Secrets by [External Secrets Operator](https://external-secrets.io/) (ESO).

```
.env  (local file, gitignored)
  │ populate-vault.sh
  ▼
Vault dev-mode pod  (namespace: vault, root token: "root")
  KV v2 path: secret/opencti
  │ ESO ClusterSecretStore "vault-local"  + ExternalSecret resources
  ▼
K8s Secret  opencti-platform-secrets         (default ns, 7 keys)
K8s Secret  opencti-connector-alienvault-secrets  (default ns, 2 keys)
  │ secretKeyRef in pod env
  ▼
OpenCTI server / worker / connectors
```

### Setup (one-time)

```bash
# Install ESO and Vault (dev mode)
helm repo add external-secrets https://charts.external-secrets.io
helm repo add hashicorp       https://helm.releases.hashicorp.com
helm upgrade --install external-secrets external-secrets/external-secrets \
  -n external-secrets --create-namespace --set installCRDs=true --wait
helm upgrade --install vault hashicorp/vault \
  -n vault --create-namespace \
  --set server.dev.enabled=true \
  --set server.dev.devRootToken=root \
  --set injector.enabled=false --wait

# Wire ESO -> Vault
kubectl apply -f external-secrets.yaml

# Seed Vault from .env
./populate-vault.sh
```

### Re-seeding

Vault dev mode stores KV in memory; **any restart of the Vault pod wipes
the secrets**. Re-run `./populate-vault.sh` after a restart (the K8s Secrets
will be re-populated by ESO within its refresh interval, or use
`kubectl annotate externalsecret … force-sync=$(date +%s) --overwrite`).

If you want persistent Vault storage, switch the helm install off dev mode
and use the file storage backend — but you'll have to manage init/unseal
yourself.

### What's *not* migrated

Two `value: "ChangeMe"` strings remain in the rendered manifests for
`APP__HEALTH_ACCESS_KEY` and `RABBITMQ__PASSWORD`. Both are chart-default
placeholders for in-cluster-only concerns (the health probe was switched to
`/dashboard` so the key is unused; the RabbitMQ password is hard-wired to the
bitnami subchart's default and would require a coordinated migration on both
sides). Neither is a user-facing credential.

## Storage

Persistence is enabled for OpenSearch (10Gi), RabbitMQ (2Gi), MinIO (5Gi),
and the standalone Redis (1Gi), all on the default `standard` StorageClass
(minikube-hostpath). Pod restarts no longer lose data. The data lives in
`/tmp/hostpath-provisioner/` *inside* the minikube docker container — a
`docker rm minikube` would still destroy it.

## Node sizing notes

The minikube docker container shares the host's real resources. The current
host is 16 CPU / 32 GiB. The container was resized once with:

```bash
docker stop minikube
docker update --cpus=14 --memory=28g --memory-swap=28g minikube
docker start minikube
```

Pod resources in `values-minikube.yaml` are sized for that node (server heap
4G, OpenSearch heap 4G, total realistic steady-state ~14–18 GiB). Going much
larger starves the control plane (etcd/apiserver share this node) and the
API server becomes unresponsive under load.
