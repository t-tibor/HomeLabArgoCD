# Headlamp (cluster UI)

[Headlamp](https://headlamp.dev/) runs in `kube-system`. It is deployed by [apps/headlamp.yml](../apps/headlamp.yml): the upstream `headlamp` Helm chart with the values in [manifests/headlamp/values.yaml](../manifests/headlamp/values.yaml), plus the login token Secret in [manifests/headlamp/admin-token.yaml](../manifests/headlamp/admin-token.yaml). It logs at `warn` (`-log-level=warn` in `config.extraArgs`) instead of logging every request; set it to `info` or `debug` when debugging.

It has no Ingress; reach it with a port-forward:

```bash
kubectl -n kube-system port-forward svc/headlamp 8080:80
```

## Logging in

Headlamp asks for a token. Use the one in the `headlamp-admin-secret` Secret:

```bash
kubectl -n kube-system get secret headlamp-admin-secret -o jsonpath='{.data.token}' | base64 -d
```

The token belongs to the chart's `headlamp` ServiceAccount, which the chart binds to `cluster-admin` (ClusterRoleBinding `headlamp-admin`). Trivy's RBAC report flags this, see [security-scanning.md](security-scanning.md).

The Secret in Git holds no token: Kubernetes' token controller fills it in because of its `kubernetes.io/service-account-token` type. The token is tied to the ServiceAccount object (by UID). If the `headlamp` ServiceAccount is ever deleted and recreated (for example after deleting the Argo CD Application with cascade, or a chart change that renames it), the old token stops working and the controller empties the Secret. Argo CD then recreates it on the next sync and the controller issues a new token; read it again with the command above.

## Trivy plugin (vulnerability dashboard)

Headlamp loads the [Trivy Headlamp plugin](https://github.com/kubebeam/trivy-headlamp-plugin), which adds a **Trivy** entry to the sidebar with pages for the Trivy Operator's reports (see [security-scanning.md](security-scanning.md)):

- **Trivy → Vulnerabilities**: a sortable, searchable table of every CVE in the cluster (severity, CVE ID, CVSS score, affected package and version, whether a fix exists, title), with tabs per resource and per image. Opening a workload's report shows each finding with its installed version and the version that fixes it.
- Pages for the config audit, RBAC and exposed secret reports.

How it is wired (in [values.yaml](../manifests/headlamp/values.yaml)):

- An init container copies the plugin (one JavaScript file) from its image `ghcr.io/kubebeam/trivy-headlamp-plugin` into an `emptyDir` mounted at `/headlamp/plugins`, the chart's default plugins directory. It runs as non-root with a read-only root filesystem and no capabilities.
- The plugin runs in the browser and reads the reports through Headlamp's API proxy with the login token, so it adds **no memory on the server** and needs no RBAC of its own.
- The image is pinned by `tag@sha256:digest`; Renovate's helm-values manager proposes updates. Read the plugin's [release notes](https://github.com/kubebeam/trivy-headlamp-plugin/releases) and check that it still loads after a Headlamp upgrade (the sidebar shows **Trivy**). The plugin's release only says which Headlamp version it was tested with, so a Headlamp upgrade can break it without a plugin update.

To remove it, delete the `initContainers`, `volumeMounts` and `volumes` keys from the values file.

## Upgrading

Chart updates are Renovate PRs on `targetRevision` in `apps/headlamp.yml`. The image follows the chart's `appVersion`. Read the [Headlamp release notes](https://github.com/kubernetes-sigs/headlamp/releases) before merging.

## Moving from the hand-made Helm install (done once)

Headlamp was first installed by hand with Helm (release `headlamp`, default values). The Application keeps `releaseName: headlamp` and the chart version, so Argo CD renders the same objects with the same names and adopts them: nothing is recreated, the pod doesn't restart, and the ServiceAccount (and with it the login token) stays.

1. Merge the PR. Within about three minutes Argo CD creates the `headlamp` Application and syncs it. Check that it is Synced and Healthy:

   ```bash
   kubectl -n argocd get application headlamp
   ```

2. Delete the old Helm release records, so a later `helm upgrade` by hand can't fight with Argo CD. Don't run `helm uninstall`: it would delete the running Headlamp, including the ServiceAccount, and invalidate the token.

   ```bash
   kubectl -n kube-system delete secret -l owner=helm,name=headlamp
   ```

3. Delete the unused `headlamp-admin` ServiceAccount. It was created by hand early on, has no role binding, and nothing uses it:

   ```bash
   kubectl -n kube-system delete serviceaccount headlamp-admin
   ```
