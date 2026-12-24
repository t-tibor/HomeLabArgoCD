# Upgrading Argo CD

How to upgrade Argo CD itself. Argo CD manages its own installation through [apps/argocd.yml](../apps/argocd.yml) and [manifests/argocd/](../manifests/argocd/) (see README → *Argo CD setup*). An upgrade is a Renovate PR that bumps the release tag in `manifests/argocd/kustomization.yaml`; merging it makes Argo CD sync its own new version.

Last manual upgrade: 2026-11-28, from v3.1.9 to v3.6.2, without any app downtime. Self-managed since v3.6.3.

## How it works

- **Minor versions can be skipped**, unlike Kubernetes. You must read the official upgrade notes for **every** minor version in between, under [Upgrading](https://argo-cd.readthedocs.io/en/stable/operator-manual/upgrading/overview/) → "v3.x to v3.y". Renovate proposes the newest release in one PR.
- **The sync uses server-side apply** (`ServerSideApply=true` on the `argocd` Application). Since 3.3 the ApplicationSet CRD is too large for client-side apply.
- **The upgrade replaces Argo CD's own Deployments, StatefulSet and CRDs** with the upstream versions. Settings live in the ConfigMaps; the ones that differ from upstream are patches in `manifests/argocd/` (currently `server.insecure` and the `*.log.level` settings in `argocd-cmd-params-cm`).
- **Argo CD restarts itself mid-sync.** The application controller applies the new manifest, gets replaced, and the new controller finishes the sync. Syncing of all apps pauses for a minute or two; workloads keep running.
- **`prune` is off for the `argocd` app.** If upstream drops a resource in the new version, Argo CD marks it as *requires pruning* instead of deleting it. Check and delete it by hand.

## Before merging the Renovate PR

Argo CD PRs are never automerged, not even patch versions, because of these steps.

1. **Note the current and target version.** The PR shows both; the running version is:
   ```bash
   kubectl -n argocd get deploy argocd-server -o jsonpath='{.spec.template.spec.containers[0].image}'
   ```
   Stay on one of the three most recent minor versions: older ones get no more fixes.
2. **Check the Kubernetes version** against the target release's "Tested versions" table in the [installation docs](https://argo-cd.readthedocs.io/en/stable/operator-manual/installation/).
3. **Read every upgrade guide between the current and target version** (for a patch release: its release notes) and note anything that touches this setup: Helm and OCI charts (`immich` and `mcp-prometheus` use OCI charts from `ghcr.io`), Kustomize (`argocd`, `local-path-provisioner`), server-side apply, RBAC, SSO, notifications, tracing. If a setting must change, add it as a patch in `manifests/argocd/` in the same PR.
4. **Check that all apps are Synced and Healthy**, so you can tell afterwards whether the upgrade broke anything:
   ```bash
   kubectl get applications -n argocd
   ```
5. **Back up the Argo CD objects.** The file contains secrets (repo credentials, admin password), so keep it safe and delete it afterwards.
   ```bash
   kubectl get -n argocd applications,appprojects,configmaps,secrets -o yaml > ~/argocd-backup-$(date +%F).yaml
   ```

## Upgrade

Merge the PR. Within about three minutes the `argocd` app syncs the new version. To start it right away, sync `argocd` in the UI or run `argocd app sync argocd`.

## Check

```bash
kubectl get application argocd -n argocd                    # Synced / Healthy
kubectl -n argocd get pods                                  # all Running, no restarts
kubectl -n argocd get deploy,statefulset -o wide            # all argocd images on the new version
kubectl get applications -n argocd                          # same Synced / Healthy state as before
kubectl -n argocd logs deploy/argocd-server | grep serving  # "... serving on port 8080 (... tls: false ...)"
```

`tls: false` shows the insecure setting is still in effect. Then open the Argo CD UI the usual way, and look for resources marked *requires pruning* in the `argocd` app.

Warnings in the server log about unconfigured webhook secrets for other providers (GHCR, DockerHub, GitLab, ...) are expected. Only the GitHub webhook is set up, see [argocd-webhook.md](argocd-webhook.md).

## If something goes wrong (recovery)

If the new version doesn't come up, Argo CD can't fix itself. Re-apply a working version by hand, the way it was installed before it managed itself:

```bash
kubectl apply -n argocd --server-side --force-conflicts \
  -f https://raw.githubusercontent.com/argoproj/argo-cd/v<previous>/manifests/install.yaml
kubectl -n argocd patch configmap argocd-cmd-params-cm --type merge -p '{"data":{"server.insecure":"true"}}'
# Log levels are optional here; the next sync from Git restores them.
```

Then revert the Renovate PR on `main` (a `revert:` PR), or the `argocd` app's self-heal will upgrade it again as soon as it is running. If Applications or settings were lost, restore them from the backup with `kubectl apply -f ~/argocd-backup-<date>.yaml`.

## Afterwards

- Delete `~/argocd-backup-*.yaml`.
- Add notes below if a version needed special handling.

## Version notes

- **v3.6.6 (2026-12-13):** the repo-server runs Helm v4.3.3. Helm 4 fails on charts whose values schema `$ref`s another schema by URL ("external schema $ref resolution is not supported"). The immich chart (0.13.4, bjw-s common library) is one: the `immich` app went to `ComparisonError` and stopped syncing. Fixed with `helm.skipSchemaValidation: true` in `apps/immich.yml`. When a Helm app shows `ComparisonError` after an upgrade, check for this first.
- **v3.6.3 (2026-11-29):** Argo CD adopted its own installation (`apps/argocd.yml`). Before adopting, a server-side dry run of `manifests/argocd/` under Argo CD's field manager (`argocd-controller`) showed no changes: same generations, same ConfigMap keys, and `argocd-secret` kept its data. The sync only adds Argo CD's tracking annotation to each object, which doesn't restart any pod.
- **3.1.9 → 3.6.2 (2026-11-28), manual:**
  - The upgrade was done in one jump.
  - The only change needed beforehand was moving `--insecure`, which had been added to `argocd-server`'s args with `kubectl edit`, into `argocd-cmd-params-cm` as `server.insecure: "true"`. The upgrade did reset the args.
  - None of the breaking changes in between affected this setup:
    - 3.2: hydration paths.
    - 3.3: server-side apply now required.
    - 3.4: cluster version format.
    - 3.5: Helm 4 with plain-HTTP OCI registries, GnuPG replaced, React 19 UI.
    - 3.6: OpenTelemetry settings.
  - Dex went to v2.46.0 and Redis to 8.10.1 along the way.
