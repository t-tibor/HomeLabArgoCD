# Argo CD GitHub webhook

Without a webhook, Argo CD polls this repo every three minutes, so a merge to `main` can take up to three minutes to show up. With the webhook, GitHub tells Argo CD about every push, and the affected Applications refresh and sync within seconds.

```
GitHub (push to t-tibor/HomeLabArgoCD)
   │  POST https://argocd-webhook.<domain>/api/webhook   (signed with the shared secret)
   ▼
Cloudflare Tunnel (cloudflared app)  ── only the path /api/webhook is routed
   ▼
argocd-server.argocd.svc:80  ── checks the signature, refreshes every Application
                                with a source in this repo on main
```

Polling stays on as a fallback: if a webhook is lost (tunnel down, Argo CD restarting), the change is still picked up within three minutes.

## What is in Git and what isn't

| Piece | Where |
|---|---|
| Payload size limit (`webhook.maxPayloadSizeMB: "1"` in `argocd-cm`) | [manifests/argocd/argocd-cm.yaml](../manifests/argocd/argocd-cm.yaml) |
| Shared secret (`webhook.github.secret` in `argocd-secret`) | cluster only, created with `kubectl` (copy in `.local/`) |
| Public hostname of the tunnel | Cloudflare Zero Trust dashboard (the tunnel is token-based, its routes live there) |
| The webhook itself | GitHub repo settings |

The secret goes into `argocd-secret` next to the admin password and server key. The `argocd` Application never touches the data of that Secret (see README → *Argo CD manages itself*), so the key survives syncs and upgrades.

## Setup

### 1. Create the shared secret in the cluster

```bash
mkdir -p .local
openssl rand -hex 32 > .local/argocd-webhook-secret
kubectl -n argocd patch secret argocd-secret --type merge \
  -p "{\"stringData\":{\"webhook.github.secret\":\"$(cat .local/argocd-webhook-secret)\"}}"
kubectl -n argocd rollout restart deploy/argocd-server
```

The restart also makes argocd-server read the payload size limit from `argocd-cm`.

With a secret set, Argo CD rejects every request to `/api/webhook` that isn't signed with it. Without one, anyone who finds the URL could make Argo CD refresh at will.

### 2. Route the webhook path through the Cloudflare Tunnel

In the Cloudflare Zero Trust dashboard: **Networks → Tunnels →** the homelab tunnel **→ Configure → Public hostnames → Add a public hostname**:

| Field | Value |
|---|---|
| Subdomain / Domain | `argocd-webhook` / your domain |
| Path | `^/api/webhook$` |
| Service | `HTTP`, `argocd-server.argocd.svc.cluster.local:80` |

Only that one path is published. Any other path on the hostname falls through to the tunnel's catch-all rule (404), so the Argo CD UI and API stay unreachable from the internet.

Don't put a Cloudflare Access application in front of this hostname: GitHub can't log in, and the request would end on the Access login page. If an Access application covers the whole domain (`*.<domain>`), add a **Bypass** policy for this hostname. Authentication is the webhook signature.

Check it from outside the home network:

```bash
curl -i -X POST https://argocd-webhook.<domain>/api/webhook
# HTTP 400 "Unknown webhook event" from Argo CD means the route works.
curl -i https://argocd-webhook.<domain>/
# 404 means only the webhook path is published.
```

### 3. Add the webhook in GitHub

Repo **Settings → Webhooks → Add webhook**:

| Field | Value |
|---|---|
| Payload URL | `https://argocd-webhook.<domain>/api/webhook` |
| Content type | `application/json` (the default form encoding is not supported) |
| Secret | the contents of `.local/argocd-webhook-secret` |
| SSL verification | enabled |
| Events | *Just the push event* |

GitHub sends a `ping` right away. Argo CD only parses push events, so the ping may show a red 400 under **Recent Deliveries**; that is harmless. It still proves that the request reached Argo CD (a Cloudflare error page would mean it didn't). The delivery that counts is the first real push, which should get a 200.

### 4. Check that it works

Merge any small change, then:

```bash
kubectl -n argocd logs deploy/argocd-server --since=5m | grep -i webhook
```

The server logs at `warn`, so successful refreshes don't show up in the log. Instead, watch the Application in the Argo CD UI: it should go OutOfSync and sync within a few seconds of the merge, instead of up to three minutes. In GitHub, **Recent Deliveries** shows each push with the response code.

## Troubleshooting

- **Delivery of a push shows 401 `Unauthorized`**: the secret in GitHub and in `argocd-secret` differ. Set both again from `.local/argocd-webhook-secret`.
- **Delivery shows 403 or an HTML page from Cloudflare**: Cloudflare Access, Bot Fight Mode or a WAF rule is blocking GitHub. Bypass Access for the hostname, or skip the rule for the path `/api/webhook`.
- **Delivery shows 502/530**: the tunnel can't reach `argocd-server`. Check the service name and port in the public hostname, and that the `cloudflared` pod is Running.
- **Delivery shows 400 `payload must be valid JSON under 1 MB`**: either the content type in GitHub is not `application/json`, or the push really was that large. Fix the content type, or raise `webhook.maxPayloadSizeMB` in [manifests/argocd/argocd-cm.yaml](../manifests/argocd/argocd-cm.yaml) and restart argocd-server.
- **Delivery is 200 but nothing syncs**: check that the push went to `main` (Argo CD only refreshes Applications whose `targetRevision` matches the pushed branch) and look at the app's *Last refresh* time in the UI. Every Application that reads this repo is refreshed on every push to `main`, also for a docs-only change: none of them sets the `argocd.argoproj.io/manifest-generate-paths` annotation. A refresh that finds nothing new is cheap, so that is fine at this size.

## Rotating or removing it

- **Rotate**: generate a new secret, patch `argocd-secret` as in step 1 (no restart needed for the secret alone, but it doesn't hurt), then paste it into the GitHub webhook. Deliveries fail in between.
- **Remove**: delete the webhook in GitHub, delete the public hostname in Cloudflare, and `kubectl -n argocd patch secret argocd-secret --type json -p '[{"op":"remove","path":"/data/webhook.github.secret"}]'`. Argo CD goes back to polling.

## References

- [Argo CD: Webhook Configuration](https://argo-cd.readthedocs.io/en/stable/operator-manual/webhook/)
- [GitHub: Creating webhooks](https://docs.github.com/en/webhooks/using-webhooks/creating-webhooks)
- [Cloudflare: Published application routes for a tunnel](https://developers.cloudflare.com/cloudflare-one/connections/connect-networks/routing-to-tunnel/)
