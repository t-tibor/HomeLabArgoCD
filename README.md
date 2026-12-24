# HomeLab ArgoCD

GitOps configuration for a two-node Raspberry Pi [k3s](https://k3s.io/) cluster at home, deployed by [Argo CD](https://argo-cd.readthedocs.io/).

This repo is the source of truth for what runs on the cluster. You change the cluster by changing YAML here and merging it to `main`; Argo CD notices the change and applies it. There is no application code, build or test tooling, only Kubernetes manifests, Helm values and Argo CD `Application` definitions, plus the OS and k3s setup of both nodes in [infra/](infra/) (an Ansible playbook, see [docs/node-provisioning.md](docs/node-provisioning.md)).

New here? Read [How it works](#how-it-works) first, then [Making changes](#making-changes).

## The cluster

| Node | Role | Hardware | Storage | Labels |
|---|---|---|---|---|
| `pi5` | control plane (k3s server) | Raspberry Pi 5, 8 GB | SSD mounted at `/data` | `storage=ssd` |
| `pi4` | worker (k3s agent) | Raspberry Pi 4, 4 GB, Zigbee adapter, BME280 temperature sensor | SD card only (`/data` is on the SD card) | `hw=zigbee-bridge` |

Node labels are used for scheduling: anything with large or important data is pinned to `pi5` (`storage=ssd`); Zigbee2MQTT must run on the Pi 4 because the Zigbee adapter is plugged in there (`hw=zigbee-bridge`). The BME280 sensor has no label of its own: a node can only have one value for the `hw` key, and it is used for the Zigbee adapter.

Node labels are code: each comes with the Ansible role for that capability (`storage=ssd` from `ssd_storage_node`, `hw=zigbee-bridge` from `zigbee_bridge`) and is applied by the playbook (see [docs/node-provisioning.md → Roles](docs/node-provisioning.md#roles)).

## How it works

```
app-of-apps  (bootstrap/app-of-apps.yaml, applied by hand, syncs the apps/ folder)
   │
   ├── apps/argocd.yml        ──► Argo CD itself: upstream install.yaml from manifests/argocd/
   ├── apps/immich.yml        ──► Helm chart + values from manifests/immich/
   ├── apps/cloudflared.yml   ──► raw manifests from manifests/cloudflared/
   └── ...
```

- **`app-of-apps`** is the root Argo CD `Application`. It points at the `apps/` folder of this repo and creates one child `Application` per file. It is defined in [bootstrap/app-of-apps.yaml](bootstrap/app-of-apps.yaml), outside `apps/` so it doesn't manage itself, and applied by hand with `kubectl apply -f` (see [Bootstrapping](#bootstrapping-a-new-cluster)); after changing that file, apply it again. Like the child apps it syncs automatically with `prune` and `selfHeal`: adding or removing a file in `apps/` creates or deletes the child `Application` within about three minutes. An empty `apps/` folder is never auto-synced (Argo CD's `allowEmpty` is off), so a broken commit can't delete every Application at once.
- **`apps/`** holds one Argo CD `Application` per deployed app, all in the `argocd` namespace. Each one points at either:
  - **a Helm chart** from an upstream chart repo, with values taken from this repo through a second `sources` entry (`ref: values`, `$values/manifests/<app>/...`). Examples: [apps/nextcloud.yml](apps/nextcloud.yml), [apps/immich.yml](apps/immich.yml), [apps/Zigbee2Mqtt.yml](apps/Zigbee2Mqtt.yml).
  - **raw manifests** in `manifests/<app>/` through a single `source`. Examples: [apps/cloudflared.yml](apps/cloudflared.yml), [apps/smart-home.yml](apps/smart-home.yml), [apps/mcp-k8s.yml](apps/mcp-k8s.yml).
- **`manifests/`** holds Helm values files and raw manifests, one subdirectory per app, referenced by the matching file in `apps/`.
- **`bootstrap/`** holds `app-of-apps`, which Argo CD doesn't sync; it is applied by hand.
- **`infra/`** is not read by Argo CD. It sets up the nodes themselves with an Ansible playbook that you run from a laptop, with one role per capability (`base_node`, `ram_logging_node`, `zigbee_bridge`, `ssd_storage_node`, `k3s_node`, ...), listed per node in `site.yml`. See [docs/node-provisioning.md](docs/node-provisioning.md).

Every child `Application` follows the same pattern; keep new apps consistent with it (the one exception is `argocd`, see [Argo CD manages itself](#argo-cd-manages-itself)):

- `destination.server: https://kubernetes.default.svc` (single in-cluster target),
- `syncPolicy.automated` with `prune: true` and `selfHeal: true`, so Git always wins over manual changes in the cluster,
- `syncOptions: [CreateNamespace=true]`,
- `repoURL: https://github.com/t-tibor/HomeLabArgoCD(.git)`, `targetRevision: main`.

### Sync order

The `argocd.argoproj.io/sync-wave` annotation controls the order in which `app-of-apps` creates apps (lower first, default `0`):

| Wave | Apps | Why |
|---|---|---|
| `-2` | `argocd` | Argo CD itself, before anything it deploys |
| `-1` | `local-path-provisioner` | storage must exist before anything that needs a volume |
| `0` (unannotated) | `cloudflared`, `smart-home`, `mcp-k8s`, `mcp-prometheus`, `system-upgrade-controller`, `trivy-operator`, `headlamp` | |
| `1` | `zigbee2mqtt`, `immich`, `nextcloud`, `kube-prometheus-stack` | need storage |

Give a new app a wave if it depends on storage or on another app being ready.

## Apps

| App | Namespace | Source | What it is |
|---|---|---|---|
| `argocd` | `argocd` | Kustomize over the upstream `install.yaml` (pinned tag) | Argo CD itself (non-HA), see [Argo CD manages itself](#argo-cd-manages-itself) |
| `local-path-provisioner` | `local-path-storage` | Kustomize over the upstream manifest (pinned tag) | Dynamic volumes for the default `local-path` StorageClass |
| `cloudflared` | `cloudflared` | raw manifests | Cloudflare Tunnel for reaching services from outside |
| `smart-home` | `smart-home` | raw manifests | Home Assistant, Mosquitto (MQTT), MQTTX web client, light dashboard |
| `zigbee2mqtt` | `smart-home` | Helm chart `zigbee2mqtt` | Zigbee ↔ MQTT bridge, pinned to the Pi 4 |
| `immich` | `immich` | Helm chart `immich` + raw manifests | Photo library (machine learning disabled) with its own Postgres. Login through Cloudflare Access + OIDC, see [docs/immich-auth.md](docs/immich-auth.md) |
| `nextcloud` | `nextcloud` | Helm chart `nextcloud` + raw manifests | File sync and sharing |
| `mcp-k8s` | `mcp-k8s` | raw manifests | Read-only [Kubernetes MCP server](https://github.com/containers/kubernetes-mcp-server) for AI agents |
| `mcp-prometheus` | `mcp-prometheus` | Helm chart `prometheus-mcp-server` + raw manifests | MCP server for querying Prometheus |
| `system-upgrade-controller` | `system-upgrade` | Kustomize over the upstream release manifests (pinned tag) | Upgrades k3s on the nodes through `Plan`s, see [docs/k3s-upgrade.md](docs/k3s-upgrade.md). Privileged on purpose (see [Things to know](#things-to-know)) |
| `trivy-operator` | `trivy-system` | Helm chart `trivy-operator` + raw manifests | Continuous security scanning (image vulnerabilities, exposed secrets, workload config, RBAC); results as Kubernetes objects and Prometheus metrics, see [docs/security-scanning.md](docs/security-scanning.md) |
| `headlamp` | `kube-system` | Helm chart `headlamp` + raw manifests | Web UI for the cluster, logged in with a `cluster-admin` token; its Trivy plugin is the vulnerability dashboard. See [docs/headlamp.md](docs/headlamp.md) |
| `kube-prometheus-stack` | `monitoring` | Helm chart `kube-prometheus-stack` | Prometheus, Alertmanager, Grafana, node-exporter, kube-state-metrics; Prometheus data on the SSD, see [docs/monitoring.md](docs/monitoring.md) |

Chart versions are pinned in each `apps/*.yml` (`targetRevision`).

### Running on the cluster but not managed here

These were installed by hand and are not reconciled by Argo CD:

- **k3s built-ins**: Traefik (ingress), CoreDNS, metrics-server.
- **The repo credential secret** in `argocd`. `app-of-apps` is in [bootstrap/](bootstrap/) but applied by hand, not synced (see [Bootstrapping](#bootstrapping-a-new-cluster)). Argo CD's own installation is managed here.
- **kubernetes-agent** in `k3s-agent`, an AI agent that uses `mcp-k8s`.
- **Static PersistentVolumes** (see [Storage](#storage)).

## Storage

There are two kinds of volumes:

1. **Dynamic volumes (`local-path`, the default StorageClass).** Created on demand by `local-path-provisioner` under `/data/local-path-storage-provisioner/` on whichever node the pod lands on. On `pi5` that is the SSD; on the Pi 4 it is the SD card. Good for small app data, and for data that can be rebuilt (Prometheus, Trivy database).
   A second class, `local-path-ssd`, uses the same provisioner and folder but only creates volumes on nodes labelled `storage=ssd` (pi5). A local-path volume is tied to the node it was created on, so a pod using it is held on pi5 too, without a nodeSelector or a node name. Use it for dynamic volumes that must not end up on the Pi 4's SD card. If no node has the label, its PVCs and their pods stay `Pending` instead of falling back to an SD card.
2. **Static `hostPath` volumes for important data.** Pre-created PersistentVolumes under `/data/volumes/<app>/` on `pi5`, pinned with node affinity `storage=ssd`, reclaim policy `Retain`. The PVCs in this repo bind to them with `storageClassName: ""` and `volumeName`. Used by Home Assistant, Immich (library and Postgres) and Nextcloud. The PV objects themselves are **not** in this repo; create them by hand before deploying those apps on a new cluster.

k3s ships its own copy of local-path-provisioner. It is **disabled** on this cluster (`disable: [local-storage]` in `/etc/rancher/k3s/config.yaml` on `pi5`, written by Ansible from [infra/ansible/group_vars/k3s_servers.yml](infra/ansible/group_vars/k3s_servers.yml)), because it fought with the Argo CD-managed one over the shared StorageClass and RBAC objects. Keep it disabled.

## Secrets

Real secret values never go into Git. They live in the gitignored `.local/` folder and are created in the cluster with `kubectl`. Where an app needs a secret, a template with placeholder values sits next to its manifests (e.g. `manifests/openclaw/secret_template.yaml`). For example, `cloudflared` expects a `cloudflared-tunnel-token` secret in its namespace, and `kube-prometheus-stack` a `grafana-admin` secret in `monitoring` (see [docs/monitoring.md](docs/monitoring.md#grafana-admin-secret)).

## Making changes

1. Create a branch, change the YAML, open a pull request. Branch naming, PR title format and merge rules are in [CLAUDE.md](CLAUDE.md) and apply to humans too. In short: PRs are squash-merged and the PR title, in [Conventional Commits](https://www.conventionalcommits.org/) style, becomes the commit on `main`.
2. After merging, Argo CD applies changes to existing apps within seconds: a GitHub webhook tells it about every push (see [docs/argocd-webhook.md](docs/argocd-webhook.md)). If the webhook doesn't get through, polling picks the change up within about three minutes. Some changes need a manual step:
   - **Added or removed a file in `apps/`**: nothing to do; `app-of-apps` syncs on its own.
   - **Removed an app**: the child Applications have no cascade-delete finalizer, so deleting one leaves its namespace and resources behind. Delete the namespace by hand. Data on `Retain` volumes stays on disk.
   - **New secrets or static volumes**: create them before the app syncs.
3. Check the result in the Argo CD UI or with `kubectl get applications -n argocd`.

## Dependency updates

[Renovate](https://docs.renovatebot.com/) (GitHub app, configured in [.github/renovate.json5](.github/renovate.json5)) opens a PR whenever a newer version is available. **Patch updates are merged automatically** (see below); minor, major and digest-only updates are reviewed and merged by hand like any other PR. PR titles follow the CLAUDE.md rules, e.g. `chore(smart-home): update homeassistant/home-assistant docker tag to v<version>`. An issue called *Dependency Dashboard* lists every pending and open update.

| What | Where | How Renovate finds it |
|---|---|---|
| Helm chart versions | `targetRevision` in `apps/*.yml` | built-in `argocd` manager |
| Container images | `image:` in `manifests/**` | built-in `kubernetes` manager |
| Container images in Helm values | `image:` blocks (`registry`/`repository`/`tag`) in `manifests/*/values.y(a)ml` | built-in `helm-values` manager; a `tag@sha256:digest` keeps both up to date (used for Trivy Operator) |
| Trivy Operator chart and images | `apps/trivy-operator.yml` and `manifests/trivy-operator/values.yaml` | grouped in one PR. trivy v0.69.4 (malicious release) is blocked. The `policiesBundle` digest is not tracked; see [docs/security-scanning.md](docs/security-scanning.md#upgrading) |
| zigbee2mqtt init container (yq) | `secretesMigratorContainer.tag` in `manifests/zigbee2mqtt/values.yaml` | `# renovate:` comment above the tag (the `helm-values` manager only detects keys ending in `image`); overrides the chart's older default |
| Immich server image | `manifests/immich/values.yml` | `# renovate:` comment above the tag; grouped with the Immich chart in one PR |
| local-path-provisioner | release tag in `manifests/local-path-provisioner/kustomization.yaml` | custom regex manager (GitHub releases) |
| k3s | `version:` in both Plans in `manifests/system-upgrade-controller/plans.yaml` | custom regex manager (GitHub releases, `+k3sN` versioning); both Plans in one PR, one PR per minor version. Merging upgrades both nodes, see [docs/k3s-upgrade.md](docs/k3s-upgrade.md) |
| system-upgrade-controller | release tag in both URLs in `manifests/system-upgrade-controller/kustomization.yaml` | custom regex manager (GitHub releases), one PR for both |
| Argo CD | release tag in `manifests/argocd/kustomization.yaml` | custom regex manager (GitHub releases); merging the PR makes Argo CD upgrade itself, see [docs/argocd-upgrade.md](docs/argocd-upgrade.md) |
| Ansible (`ansible-core`) | `infra/ansible/requirements.txt` | built-in `pip_requirements` manager |
| Own images without version tags | `image: <name>:<tag>@sha256:<digest>` | the tag stays, Renovate updates the digest when the tag points to a new build (used for `homedashboard-web:arm64`) |

To have Renovate track a version it can't detect on its own, put a comment on the line above it:
```yaml
# renovate: datasource=docker depName=<registry>/<image>
tag: v1.2.3
```

Never use floating tags like `latest`; Renovate can't track them, and Git no longer says what's running. Pin to a version, or to tag plus digest.

Not tracked:
- **`rancher/k3s-upgrade`** in the Plans has no tag on purpose: system-upgrade-controller adds the Plan's `version` as the tag.
- **New tags of the Immich Postgres image** are disabled on purpose. Immich needs specific Postgres and vector-extension versions, so change the tag only when the Immich release notes say so. A new Postgres major goes through the upgrade steps in [docs/immich-postgres.md](docs/immich-postgres.md). Digest updates are still proposed: when Immich rebuilds the same tag, Renovate opens a PR. A rebuild doesn't necessarily include newer OS packages (the December 2026 rebuild didn't), so check the Trivy report after merging rather than assuming it fixes CVEs.

Automerged:
- **Patch updates of every dependency.** Renovate waits 3 days after a patch release before opening the PR (a buffer against broken or compromised releases), then squash-merges it itself on its next run. The repo has no CI checks, so nothing gates the merge: the Argo CD UI shows if an app broke afterwards, and a `revert:` PR undoes it.
- **Not automerged**, even for patches: **k3s** and **Argo CD**, because both have steps before merging ([docs/k3s-upgrade.md](docs/k3s-upgrade.md), [docs/argocd-upgrade.md](docs/argocd-upgrade.md)). A grouped PR (Immich, Trivy Operator) is only automerged if every update in it is a patch. Digest-only updates are never automerged.

Apps with strict upgrade paths:
- **Nextcloud** upgrades only one major version at a time. Its image is pinned in `manifests/nextcloud/values.yaml` instead of following the chart, and Renovate proposes each major separately. Merge them in order, and wait until each one has finished its upgrade before the next.
- **k3s** upgrades one minor version at a time, server before agent. Renovate proposes each minor separately; merge them in order, each one after both nodes finished the previous upgrade. See [docs/k3s-upgrade.md](docs/k3s-upgrade.md).

Reviewing a Renovate PR (minor, major and digest updates, and k3s and Argo CD patches):
1. Read the release notes linked in the PR, especially for minor and major versions. A chart update can also bring a new app version: check the chart's `appVersion` unless the image is pinned.
2. Merge it.
3. Check that the app syncs and stays Healthy in Argo CD.

## Bootstrapping a new cluster

1. Install Raspberry Pi OS on both nodes and mount the SSD at `/data` on `pi5`. Run the Ansible playbook from [infra/ansible/](infra/ansible/): it installs k3s on `pi5` (with `disable: [local-storage]`), joins the Pi 4 as an agent and labels both. See [docs/node-provisioning.md](docs/node-provisioning.md).
2. Install Argo CD from this repo as described in [Argo CD setup → Bootstrap](#bootstrap-new-cluster-only).
3. Create the secrets and static PersistentVolumes the apps need (see [Secrets](#secrets) and [Storage](#storage)).
4. Create the root Application from this repo. It syncs on its own and creates all the apps:

   ```bash
   kubectl apply -f bootstrap/app-of-apps.yaml
   ```

## Things to know

- **A folder in `manifests/` doesn't mean the app is deployed.** Only files in `apps/` are deployed. `manifests/openclaw/` is a leftover from an app that was removed.
- **Namespaces** are usually created by `CreateNamespace=true`, but some apps also ship an explicit `Namespace` manifest (e.g. `manifests/smart-home/ns.yaml`). Both work.
- **Every container gets CPU and memory requests sized from its real usage.** The scheduler places pods by requests, not by actual use, so a pod without requests looks free. New apps get requests too; see [docs/resources.md](docs/resources.md) for the rules and queries.
- **Cluster-facing tooling is kept locked down.** `mcp-k8s` runs with `read_only` and `disable_destructive` set in its config file (`manifests/mcp-k8s/03-config.yaml`), a restricted `securityContext`, is bound only to the built-in `view` ClusterRole and has a NetworkPolicy. Keep that posture for similar tools. `trivy-operator` follows it as far as a scanner can: it needs cluster-wide read access to workloads and RBAC objects and creates scan Jobs in its own namespace, but it has no access to Secrets outside `trivy-system`, everything runs non-root with all capabilities dropped, and a NetworkPolicy limits ingress. The one deliberate exception is `system-upgrade-controller`: to replace the k3s binary it needs cluster-wide rights on nodes and Jobs, and its upgrade Jobs run privileged with the host root mounted. The controller Deployment itself runs non-root with all capabilities dropped, and a NetworkPolicy blocks all ingress to it.

## Using the MCP servers

`mcp-k8s` and `mcp-prometheus` give AI agents read-only access to the cluster and its metrics over MCP's streamable HTTP transport.

| Server | In-cluster endpoint | Talks to |
|---|---|---|
| `mcp-k8s` | `http://kubernetes-mcp-server.mcp-k8s.svc.cluster.local:8080/mcp` | Kubernetes API, as the built-in `view` ClusterRole |
| `mcp-prometheus` | `http://mcp-prometheus-prometheus-mcp-server.mcp-prometheus.svc.cluster.local:8080/mcp` | `prometheus-stack-kube-prom-prometheus.monitoring:9090` |

- The Prometheus MCP server relies on the chart's safe defaults: the destructive TSDB admin tools (`snapshot`, `delete_series`, `clean_tombstones`) stay disabled, and it doesn't mount a Kubernetes service account token. Its NetworkPolicy only lets it reach Prometheus and DNS.
- From outside the cluster, port-forward and point the MCP client at `http://localhost:8080/mcp`:

  ```bash
  kubectl port-forward -n mcp-prometheus svc/mcp-prometheus-prometheus-mcp-server 8080:8080
  ```

## Argo CD setup

### Argo CD manages itself

[apps/argocd.yml](apps/argocd.yml) syncs [manifests/argocd/](manifests/argocd/): the upstream non-HA `install.yaml`, pinned to a release tag, plus a patch to `argocd-cmd-params-cm` that sets `server.insecure: "true"` (plain HTTP; TLS is terminated in front of it) and the log level of every component to `warn`. At the default `info` they log every reconcile and gRPC call, several MB an hour written to the node's SD card. A patch to `argocd-cm` limits the size of webhook payloads for the GitHub webhook (see [docs/argocd-webhook.md](docs/argocd-webhook.md)). The components read these settings at startup: after changing one, run `kubectl -n argocd rollout restart` on the affected Deployment or StatefulSet. Upgrades are Renovate PRs that bump the tag; see [docs/argocd-upgrade.md](docs/argocd-upgrade.md).

This Application deviates from the usual pattern on purpose:

- **`prune: false`**, so a mistake in `manifests/argocd/` can't delete Argo CD's own objects. When an upgrade drops a resource upstream, Argo CD marks it as *requires pruning*; delete it by hand.
- **`ServerSideApply=true`**, because the ApplicationSet CRD is too large for client-side apply.
- **No `resources-finalizer`.** Never add one: deleting the Application would then delete Argo CD.

Argo CD settings (`argocd-cm`, `argocd-cmd-params-cm`, `argocd-rbac-cm`) are changed by adding a patch in `manifests/argocd/`, not with `kubectl edit`; self-heal reverts manual edits to anything Git defines. Not in Git, and left alone by the sync: the data in `argocd-secret` (admin password, server key, generated by Argo CD; the GitHub webhook secret, created by hand), `argocd-initial-admin-secret`, `argocd-redis` and the repo credential secret.

### Bootstrap (new cluster only)

Install from a clone of this repo, so the first install is exactly what the `argocd` Application will sync later. Server-side apply is required because Argo CD's CRDs are too large for plain `kubectl apply`:

```bash
kubectl create namespace argocd
kubectl kustomize manifests/argocd | kubectl apply -n argocd --server-side --force-conflicts -f -
kubectl -n argocd rollout status deploy/argocd-server
```

Then create the repo credential secret and apply `bootstrap/app-of-apps.yaml` (see [Bootstrapping](#bootstrapping-a-new-cluster)). Once `app-of-apps` is synced, the `argocd` Application takes over the installation.

**Optional: self-signed certificate for Traefik**

```bash
openssl req -x509 -nodes -days 365 -newkey rsa:2048 \
  -keyout homelab.key -out homelab.crt \
  -subj "/CN=homelab.local"

kubectl create secret tls argocd-tls \
  --cert=homelab.crt \
  --key=homelab.key \
  -n argocd
```

## Further docs

Longer how-tos and background notes that don't fit in this README go into the [docs/](docs/) folder, one Markdown file per topic, linked from here:

- [docs/node-provisioning.md](docs/node-provisioning.md): setting up the Pi 4 from code (Raspberry Pi Imager + Ansible): OS settings, k3s agent, node labels, and moving it to a new SD card without losing zigbee2mqtt's data.
- [docs/k3s-upgrade.md](docs/k3s-upgrade.md): upgrading k3s on both nodes through system-upgrade-controller Plans (a Renovate PR), one minor version at a time, with the manual procedure and rollback as fallback.
- [docs/argocd-upgrade.md](docs/argocd-upgrade.md): how Argo CD upgrades itself through a Renovate PR, and the manual recovery path.
- [docs/argocd-webhook.md](docs/argocd-webhook.md): the GitHub webhook that makes Argo CD sync right after a push: the shared secret, the Cloudflare Tunnel route for `/api/webhook` only, and the GitHub settings.
- [docs/security-scanning.md](docs/security-scanning.md): Trivy Operator: what is scanned, how to read the reports, which findings are expected, and how to remove it.
- [docs/headlamp.md](docs/headlamp.md): Headlamp, the cluster UI: how to reach it and log in, how its login token is tied to its ServiceAccount, and the Trivy plugin (vulnerability dashboard).
- [docs/resources.md](docs/resources.md): how CPU and memory requests and limits are chosen (from real usage in Prometheus), the queries to re-check them, and the values measured in December 2026.
- [docs/monitoring.md](docs/monitoring.md): kube-prometheus-stack: what is configured (scrape settings, Prometheus volume on the SSD, Grafana admin secret), why it needs server-side apply in Argo CD, and how it was moved from the hand-made Helm install.
- [docs/immich-postgres.md](docs/immich-postgres.md): Immich's Postgres: major version upgrades with the `-upgrade` image in an init container, backup, cleanup and rollback.
- [docs/immich-auth.md](docs/immich-auth.md): Immich login: Cloudflare Access as OIDC provider (one Google login for the family on the web), the service token that lets the owner's mobile app through Access, and linking existing users.
- [docs/oidc-explained.md](docs/oidc-explained.md): OIDC from the basics (OAuth vs OIDC, JWTs, the authorization code flow and why each step exists), walked through on the Immich login request by request.
