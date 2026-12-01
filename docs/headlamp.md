# Headlamp (cluster UI)

[Headlamp](https://headlamp.dev/) runs in `kube-system`. It is deployed by [apps/headlamp.yml](../apps/headlamp.yml): the upstream `headlamp` Helm chart with the values in [manifests/headlamp/values.yaml](../manifests/headlamp/values.yaml), plus the login token Secret in [manifests/headlamp/admin-token.yaml](../manifests/headlamp/admin-token.yaml).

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
