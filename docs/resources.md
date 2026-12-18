# CPU and memory requests and limits

The scheduler places pods by their **requests**, not by what they really use. A pod that requests nothing looks free to the scheduler, and one that requests too much blocks space nobody uses. This page records how the requests and limits in this repo were chosen, so the next adjustment can follow the same rules.

## Rules

- **Memory request** ≈ the 95th percentile of the container's working set, rounded up. This is what the scheduler counts, so the sum of requests on a node roughly matches its real memory use.
- **Memory limit** ≈ two times the highest value seen or more, so a normal spike never ends in an OOM kill. Apps whose peaks depend on the work they get (Immich thumbnails, Nextcloud previews) get more room.
- **CPU request** ≈ the 95th percentile of CPU use, at least `10m`.
- **No new CPU limits.** A CPU limit throttles a container even when the node is idle. Existing ones (`smart-home`, `trivy-operator`, `mcp-k8s`, Immich's Postgres) were kept.
- **Argo CD gets requests only, no limits.** An OOM-killed application controller would stop every sync, including the one that fixes its limit.

## Measuring

Prometheus (`monitoring`) keeps 10 days. The queries used, per container, without the short-lived Trivy scan Jobs:

```promql
# memory, p95 and peak (MiB)
max by (namespace, container) (quantile_over_time(0.95, container_memory_working_set_bytes{container!="", container!="POD", pod!~"scan-.*"}[7d])) / 2^20
max by (namespace, container) (max_over_time(container_memory_working_set_bytes{container!="", container!="POD", pod!~"scan-.*"}[7d])) / 2^20

# CPU, p95 and peak of 5-minute averages (millicores)
max by (namespace, container) (quantile_over_time(0.95, rate(container_cpu_usage_seconds_total{container!="", container!="POD", pod!~"scan-.*"}[5m])[7d:5m])) * 1000
max by (namespace, container) (max_over_time(rate(container_cpu_usage_seconds_total{container!="", container!="POD", pod!~"scan-.*"}[5m])[7d:5m])) * 1000
```

Compare the result with `kubectl describe node <node>` (requests per pod and the node total). Re-check after a big app upgrade or when a node's requests and its real memory use drift far apart.

## Values (December 2026)

| Container | Used: p95 / peak memory | Used: p95 / peak CPU | Request | Memory limit |
|---|---|---|---|---|
| immich `postgres` | 175 / 232 MiB | 3m / 4m | 256Mi, 50m | 1Gi (CPU limit 800m kept) |
| immich-server | 1046 MiB / 1.9 GiB | 74m / 2250m | 1Gi, 100m | 3Gi |
| immich-valkey | 33 MiB peak | ~0 | 32Mi, 10m | 160Mi (includes its 64Mi tmpfs) |
| nextcloud | 273 / 435 MiB | 13m / 68m | 320Mi, 25m | 1536Mi |
| prometheus | 860 / 1061 MiB | 86m / 100m | 1Gi, 100m | 2Gi |
| grafana | 538 / 555 MiB | 129m / 147m | 576Mi, 150m | 1Gi |
| grafana sidecars (each) | 86 / 113 MiB | 64m / 85m | 96Mi, 50m | 256Mi |
| alertmanager | 36 / 37 MiB | 1m | 48Mi, 10m | 128Mi |
| prometheus-operator | 51 / 58 MiB | 10m / 42m | 64Mi, 10m | 256Mi |
| kube-state-metrics | 37 MiB | 6m | 48Mi, 10m | 128Mi |
| node-exporter | 22 / 25 MiB | 4m | 32Mi, 10m | 64Mi |
| argocd-application-controller | 449 MiB / 1.5 GiB | 449m / 1357m | 512Mi, 250m | none |
| argocd-repo-server | 140 / 338 MiB | 68m / 115m | 160Mi, 50m | none |
| argocd-server, dex | 63–67 / ~100 MiB | ≤5m | 64Mi, 10m | none |
| argocd applicationset, notifications | 31–33 MiB | ≤3m | 32Mi, 10m | none |
| argocd-redis | 14 MiB | 6m | 16Mi, 10m | none |
| homeassistant | 519 / 538 MiB | 1m / 71m | 576Mi, 50m | 2Gi (CPU limit 500m kept) |
| mosquitto, mqttx-web | 20–21 MiB | ~0 | 32Mi, 10m | 512Mi (kept) |
| light-dashboard | 86 / 101 MiB | ~0 | 128Mi, 10m | 256Mi (kept) |
| zigbee2mqtt (Pi 4) | 115 / 122 MiB | 18m / 25m | 160Mi, 25m | 384Mi |
| cloudflared | 34 / 44 MiB | 2m / 11m | 48Mi, 10m | 256Mi |
| trivy-operator | 255 / 294 MiB | 13m / 18m | 288Mi, 50m | 512Mi (kept) |
| trivy-server | 63 / 108 MiB | ~0 / 32m | 96Mi, 10m | 1Gi (kept) |
| mcp-prometheus | 79 / 80 MiB | 3m / 20m | 96Mi, 10m | 256Mi |

Not changed: `mcp-k8s` and `headlamp` already match their use. Not managed here and left alone: the k3s built-ins (Traefik, CoreDNS, metrics-server), `local-path-provisioner` and `system-upgrade-controller` (both tiny), and `kubernetes-agent`.
