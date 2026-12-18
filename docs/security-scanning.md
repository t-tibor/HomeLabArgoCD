# Security scanning (Trivy Operator)

[Trivy Operator](https://aquasecurity.github.io/trivy-operator/) scans the cluster continuously and stores the results as Kubernetes objects in the namespace of the scanned workload. It is deployed by [apps/trivy-operator.yml](../apps/trivy-operator.yml) with the values in [manifests/trivy-operator/](../manifests/trivy-operator/), in the `trivy-system` namespace.

## What is scanned

| Report | What it checks | How |
|---|---|---|
| `VulnerabilityReport` | Known CVEs in the OS packages and libraries of every container image | scan Job per image |
| `ExposedSecretReport` | Secrets baked into image layers (keys, tokens, passwords) | same scan Job |
| `ConfigAuditReport` | Workload and object configuration: `securityContext`, `hostPath`, resource limits, Services, NetworkPolicies, ... | inside the operator, no Job |
| `RbacAssessmentReport` / `ClusterRbacAssessmentReport` | Roles and ClusterRoles that grant too much (secrets access, wildcards, `cluster-admin`, ...) | inside the operator, no Job |

Config and RBAC checks come from Aqua's [trivy-checks](https://github.com/aquasecurity/trivy-checks) bundle (Rego rules with `KSV` IDs, e.g. `KSV-0017` for privileged containers); each finding in a report carries its ID, a description and a remediation.

**Not enabled:** the node-collector, `InfraAssessmentReport` and the CIS/NSA/PSS `ClusterComplianceReport`s. They expect a kubeadm layout (`/etc/kubernetes`, `/var/lib/etcd`, ...) and give wrong or noisy results on k3s. For node-level CIS checks, kube-bench with its k3s profile is the better tool. SBOM reports are off too.

## How it runs (tuned for the Pis)

- **Trivy server** (`trivy-server` StatefulSet): downloads the vulnerability database once, keeps it on a 2 Gi `local-path` volume, and answers the scan Jobs (ClientServer mode). Without it every Job would download the database itself.
- **Scan Jobs** run one at a time (`scanJobsConcurrentLimit: 1`), limited to 1 CPU and 1 GiB. A Job pulls the image layers straight from the registry (not from the node), so it doesn't matter where the scanned pod runs.
- **The Trivy server runs on `pi5`, the operator on either node.** The chart has only one `nodeSelector`, shared by the operator and the server, so it is left empty. The server is held on `pi5` by its volumes instead: the `trivy-server-tmp` PVC carries `volume.kubernetes.io/selected-node: pi5`, so local-path creates it on pi5's SSD, and local-path volumes are pinned to the node they were created on. The server pod therefore only fits on `pi5`, and its database volume (`data-trivy-server-0`) is created there too. The operator is stateless (about 200 Mi) and goes wherever the scheduler finds room. The server's temp files (database downloads, several hundred MB each time) go to their own volume on the SSD, the `trivy-server-tmp` PVC (`TMPDIR` set by the `trivy-server-env` ConfigMap), instead of the chart's `/tmp` `emptyDir`: `emptyDir`s live under `/var/lib/kubelet`, which is on pi5's SD card. The chart hardcodes that `emptyDir`, so it stays mounted but unused. **Scan Jobs prefer `pi5`** (soft node affinity) but can run on the Pi 4 when pi5 can't fit their requests; they are stateless. The image layers they download go to their `/tmp` `emptyDir`, on the node's SD card: trivy-operator offers no way to move them (scan Jobs can't get `TMPDIR`, [aquasecurity/trivy-operator#2795](https://github.com/aquasecurity/trivy-operator/issues/2795)).
- **Images are scanned as `linux/arm64`** (`trivy.configFile` → `image.platform`), the variant that runs on both nodes. Without it Trivy takes the `linux/amd64` entry of a multi-arch image, and the reports list amd64 packages (`arch=x86_64`) that never run here. Single-arch images aren't affected. If a node with another architecture joins, this setting has to change.
- **Reports are refreshed daily** (`scannerReportTTL: 24h`); a changed image is scanned right away. Vulnerabilities without a fix are reported too (`ignoreUnfixed: false`); their `fixedVersion` is empty.
- **Locked down:** operator, server and scan Jobs run non-root, read-only root filesystem, all capabilities dropped, `RuntimeDefault` seccomp. The operator can read workloads and RBAC objects cluster-wide but has no access to Secrets outside `trivy-system` (`accessGlobalSecretsAndServiceAccount: false`; that would only be needed for images in private registries). A NetworkPolicy allows ingress only from Prometheus (operator metrics) and lets only pods in `trivy-system` (the scan Jobs, and the operator, which health-checks it) reach the Trivy server. Egress stays open: images and the database come from registries on the internet.
- **Supply chain:** Trivy's release process was compromised in March 2026 and trivy **v0.69.4** was malicious. All images are pinned by `tag@sha256:digest`, Renovate is configured to never propose v0.69.4, and any GitHub Action from Aqua must be pinned by full commit SHA, never by tag.

## Reading the reports

```bash
# Image vulnerabilities, with counts per severity
kubectl get vulnerabilityreports -A -o wide

# Workload configuration findings
kubectl get configauditreports -A -o wide

# RBAC findings
kubectl get rbacassessmentreports -A -o wide
kubectl get clusterrbacassessmentreports -o wide

# Secrets found in images
kubectl get exposedsecretreports -A -o wide

# Details of one report (the findings are under .report)
kubectl get vulnerabilityreport -n immich <name> -o yaml
kubectl describe configauditreport -n smart-home <name>
```

Report names are `<kind>-<workload>[-<container>]`, e.g. `replicaset-immich-server-6fc99486cb-immich-server`. Headlamp shows the reports too: its Trivy plugin adds a **Trivy → Vulnerabilities** page with a cluster-wide CVE table, see [headlamp.md](headlamp.md#trivy-plugin-vulnerability-dashboard).

To force a rescan of a workload, delete its report; the operator creates a new one.

### Metrics

The operator exposes Prometheus metrics, scraped through a `ServiceMonitor` labelled `release: prometheus-stack` (what kube-prometheus-stack selects on, see [monitoring.md](monitoring.md)). Useful ones:

- `trivy_image_vulnerabilities{severity="Critical"}`: vulnerabilities per image and severity
- `trivy_image_exposedsecrets`
- `trivy_resource_configaudits{severity="High"}`
- `trivy_role_rbacassessments`, `trivy_clusterrole_clusterrbacassessments`

For example, images with critical vulnerabilities: `sum by (namespace, image_repository, image_tag) (trivy_image_vulnerabilities{severity="Critical"}) > 0`. A ready-made Trivy Operator dashboard can be imported into Grafana by hand from grafana.com.

## Expected findings

These are known and are not surprises (yet). Ignore rules for them are a planned follow-up, so that new findings stand out.

- **Missing `securityContext`** on most apps: they fail `runAsNonRoot`, `allowPrivilegeEscalation`, drop ALL capabilities, seccomp and read-only root filesystem checks. Hardening them app by app, based on the reports, is a follow-up.
- **`hostPath` volumes**: Home Assistant (`/etc/localtime`) and zigbee2mqtt (the USB Zigbee adapter). Needed.
- **system-upgrade-controller**: its `Plan` Jobs are privileged with the host root mounted, and the controller has broad RBAC. Needed to upgrade k3s (see [k3s-upgrade.md](k3s-upgrade.md)).
- **Headlamp**: its service account is bound to `cluster-admin`, which the RBAC report flags.
- **k3s and kube-system built-ins** (Traefik, CoreDNS, metrics-server, `svclb-*`): not managed here, findings are informational.
- **Vulnerabilities in upstream images**: expected for many images; act on `Critical`/`High` ones with a `fixedVersion` by updating the image (usually a Renovate PR). Unfixed ones are reported too, but can only be waited out or mitigated.

## Ignored vulnerabilities

A few CVEs are hidden from all reports with `trivy.ignoreFile` in [values.yaml](../manifests/trivy-operator/values.yaml), because they can't affect this cluster. It uses Trivy's YAML ignore format (`ignoreFileName: .trivyignore.yaml`), where each entry carries a `statement` with the reason; the chart would turn a plain list into `- CVE-…` lines that the plain `.trivyignore` format doesn't parse. Only add one with a concrete reason, and remove it once the reason no longer holds.

| CVE | What | Why it's ignored |
|---|---|---|
| CVE-2026-31789 | OpenSSL heap buffer overflow with large X.509 certificates | 32-bit systems only; both nodes are arm64 |
| CVE-2026-8376 | Perl heap buffer overflow compiling regular expressions | 32-bit builds only; both nodes are arm64 |

The ignore list applies to every image. If a 32-bit node (e.g. an armv7 Pi) ever joins the cluster, remove these entries.

## Checking it after an install or upgrade

```bash
kubectl get pods -n trivy-system -o wide      # trivy-server Running on pi5, operator on either node
kubectl top pods -n trivy-system              # memory use
kubectl get jobs -n trivy-system -w           # scan Jobs, one at a time, finishing
kubectl get events -n trivy-system --sort-by=.lastTimestamp | tail
```

Watch for `OOMKilled` scan Jobs on large images (Immich, Nextcloud, Home Assistant); if that happens, raise `trivy.resources.limits.memory` in the values file. In Prometheus, the `serviceMonitor/trivy-system/trivy-operator` target should be up.

## Upgrading

Renovate opens one PR (`trivy-operator` group) for the chart version in `apps/trivy-operator.yml` and the two images pinned in `manifests/trivy-operator/values.yaml` (the operator and trivy).

**Patch updates are merged automatically**, like for every dependency (README → *Dependency updates*). Renovate waits 3 days after the release (`minimumReleaseAge`, a buffer against another compromised release like v0.69.4), opens the PR and squash-merges it itself on its next run; there are no CI checks to wait for. The steps below are skipped for these, so after one lands, check that the `trivy-operator` app is Synced and Healthy in Argo CD. If the PR also contains a minor or major update, or it is a digest-only update, it is not automerged.

Before merging a minor or major update:

1. Read the [trivy-operator release notes](https://github.com/aquasecurity/trivy-operator/releases) and, for the trivy image, the [Trivy release notes](https://github.com/aquasecurity/trivy/releases).
2. Compare with the new chart's `values.yaml` defaults: if the chart moved to a different `image.tag`, `trivy.image.tag` or `policiesBundle.tag`, update the values file to match.
3. `policiesBundle.tag` (the trivy-checks rules) is pinned to the digest of the chart's default major tag (`1`) and is **not** tracked by Renovate. Refresh it when upgrading the chart: `crane digest mirror.gcr.io/aquasec/trivy-checks:1`.

## Removing it

1. Delete `apps/trivy-operator.yml` (PR). Argo CD deletes the `trivy-operator` Application, but the child apps have no cascade-delete finalizer, so the resources stay.
2. Delete the namespace (operator, Trivy server, database volume, NetworkPolicies) and the cluster-scoped leftovers:

   ```bash
   kubectl delete namespace trivy-system
   kubectl delete clusterrole trivy-operator aggregate-config-audit-reports-view aggregate-exposed-secret-reports-view aggregate-vulnerability-reports-view
   kubectl delete clusterrolebinding trivy-operator
   ```

3. Delete the CRDs. This also deletes every report in every namespace:

   ```bash
   kubectl get crd -o name | grep aquasecurity.github.io | xargs kubectl delete
   ```
