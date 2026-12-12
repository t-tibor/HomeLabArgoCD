# mcp-disk-usage (design)

> Status: **design, not implemented yet.** This page describes what we agreed to build; it will be updated to match the implementation.

An MCP server that lets an AI agent see how disk space is used on the nodes (folder sizes, largest files, filesystem usage) **without being able to change anything on the node**. It replaces running `du` by hand on `pi5` and `raspberrypi4b`.

Whole-disk usage is already available from node-exporter through `mcp-prometheus`; this server adds the per-folder detail.

## Background: what an MCP server is

An MCP (Model Context Protocol) server offers **tools** to an AI client: functions with a name, a description and a JSON schema for their parameters. The model reads the descriptions, decides when to call a tool, and gets back a structured result. The name, the description and the schema are the only thing the model sees, so they are the user interface and are worth designing carefully.

This server uses the **Streamable HTTP** transport (the client POSTs JSON-RPC messages to `/mcp`), like `mcp-k8s` and `mcp-prometheus`.

## Architecture

```
 kubernetes-agent (k3s-agent ns) ─┐
                                  ├─► gateway (Deployment, 1 replica)      speaks MCP on :8080/mcp
 laptop: kubectl port-forward ────┘        │  no host mount, non-root
                                           │  plain HTTP/JSON, fan-out by node
                          ┌────────────────┴────────────────┐
                          ▼                                 ▼
                 collector on pi5                 collector on raspberrypi4b
                 (DaemonSet pod)                  (DaemonSet pod)
                 host / mounted read-only at /host
```

One Rust binary, two modes (`mcp-disk-usage gateway` / `mcp-disk-usage collector`):

- **Collector** (DaemonSet, one pod per node). The only part that sees the disk. Mounts the host's `/` read-only at `/host` and answers a small internal HTTP/JSON API. Knows its node name from the Downward API (`spec.nodeName`). Doesn't speak MCP.
- **Gateway** (Deployment). The only part AI clients talk to. Exposes the MCP tools, validates input, and forwards each call to the collector on the requested node. Finds the collectors through a headless Service (DNS gives one A record per collector pod) and asks each one for its node name. It needs no Kubernetes API access, so it has no ServiceAccount token and no RBAC.

Why split it: the part exposed to AI clients can't see the disk, the part that sees the disk only accepts traffic from the gateway, and the client gets a single endpoint that can compare nodes.

## Tools

| Tool | Parameters | Returns |
|---|---|---|
| `list_nodes` | none | each node, whether its collector is reachable, its allowed roots |
| `filesystem_usage` | `node` (optional; all nodes if omitted) | per allowed root: filesystem size, used, free, % used (like `df`) |
| `largest_children` | `node`, `path`, `top_n` (default 15, max 50) | total size of `path` and its direct children sorted by size (like `du -d1 \| sort -h`) |
| `largest_files` | `node`, `path`, `top_n` (default 15, max 50), `min_size_mb` (optional) | the biggest individual files under `path` |

Every walk result also contains `truncated` (bool), `unreadable_entries` (count), `entries_scanned` and `duration_ms`. Sizes are given in bytes and human-readable form, and use allocated blocks like `du`, not file length.

Errors are returned as MCP tool errors with a message the model can act on, e.g. `path "/etc/../root" is not allowed: paths must be absolute, without "..", under one of: /, /data, /boot/firmware`.

## Safety and limits

Layered, so that a bug in one layer doesn't make the node writable:

1. **Read-only host mount** (`hostPath: /`, `readOnly: true`, `recursiveReadOnly: Enabled`), so sub-mounts like `/data` and `/boot/firmware` are read-only too. This is the actual guarantee.
2. **Locked-down containers**: read-only root filesystem, no privilege escalation, seccomp `RuntimeDefault`, distroless/`scratch` image with no shell, no `exec`-style tool.
3. **Code only does metadata calls**: `statfs`, `lstat`, `readdir`. It never opens file contents, and no tool can.
4. **Path checks**: absolute, no `..` components, under an allowed root from the ConfigMap. Symlinks are never followed (`symlink_metadata`). The walk stays on one filesystem (compares `st_dev`, like `du -x`), so it never enters `/proc`, `/sys` or `/dev`.
5. **Resource limits**: 20 s per walk and at most 2,000,000 entries; on hitting a limit it returns the partial result with `truncated: true`. One walk at a time per node (protects the SD card). Results cached for 5 minutes. Kubernetes CPU/memory limits on both pods.
6. **Network**: ClusterIP only, no Ingress or tunnel. NetworkPolicies: the gateway accepts traffic from the `k3s-agent` namespace (laptop access goes through `kubectl port-forward`, authenticated by the kubeconfig); collectors accept traffic only from the gateway pod.

### Collector runs as root (deliberate exception)

The collector runs as **uid 0 with all capabilities dropped except `DAC_READ_SEARCH`**, `allowPrivilegeEscalation: false`, read-only root filesystem and read-only host mount.

Why: the biggest consumers of an SD card (container images under `/var/lib/rancher`) are only readable by root. A non-root process can't use an added capability while `allowPrivilegeEscalation: false` is set (no_new_privs blocks file capabilities, and Kubernetes doesn't set ambient capabilities), so the choice was root with one read-only capability, or non-root with blind spots. `DAC_READ_SEARCH` lets it list and stat everything; since every filesystem it can reach is read-only and it only returns sizes and names, it still can't change the node.

The gateway runs fully restricted (non-root, no capabilities).

The `mcp-disk-usage` namespace needs Pod Security level `privileged` because of the `hostPath` volume.

## Configuration

A ConfigMap read by the collectors:

```yaml
allowed_roots: ["/", "/data", "/boot/firmware"]
walk_timeout_seconds: 20
max_entries: 2000000
cache_ttl_seconds: 300
```

## Implementation

- Rust, official MCP SDK [`rmcp`](https://github.com/modelcontextprotocol/rust-sdk) (Streamable HTTP server on axum, `#[tool]` macros, parameter schemas from `schemars`).
- Static arm64 binary in a minimal image on GHCR, built by GitHub Actions, pinned here by version tag and digest.

## Using it

- In the cluster: `http://mcp-disk-usage.mcp-disk-usage.svc.cluster.local:8080/mcp`
- From the laptop:

  ```bash
  kubectl port-forward -n mcp-disk-usage svc/mcp-disk-usage 8080:8080
  ```

  and point the MCP client at `http://localhost:8080/mcp`.

## Open questions

- Where the Rust source and its CI live (separate repo, or a folder in this one).
