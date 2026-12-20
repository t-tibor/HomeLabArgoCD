# Cloudflare Tunnel (`cloudflared`)

Services are reached from the internet through a Cloudflare Tunnel: the `cloudflared` pod opens outbound connections to Cloudflare, and Cloudflare sends requests for our public hostnames down those connections. No port is open on the home router.

The tunnel is **locally managed**: its routes (which hostname goes to which service in the cluster) are the ingress rules in [manifests/cloudflared/config.yaml](../manifests/cloudflared/config.yaml), so a route change is a pull request like any other change. Until December 2026 it was a remotely managed (token-based) tunnel whose routes lived in the Zero Trust dashboard; [Moving from the token-based tunnel](#moving-from-the-token-based-tunnel) is the record of the switch.

## How it fits together

```
Browser ──► Cloudflare edge ──► (Cloudflare Access, where an Access app guards the hostname)
              │  DNS: *.tusorihomelab.org CNAME <tunnel-id>.cfargotunnel.com (proxied)
              ▼
            tunnel "homelab" ◄── outbound connections ── cloudflared pod (namespace cloudflared)
                                                            │ first matching ingress rule
                                                            ▼
                                                  http://<service>.<namespace>.svc.cluster.local:<port>
```

| Piece | Where it lives |
|---|---|
| Ingress rules (hostname → service) | `manifests/cloudflared/config.yaml`, in Git |
| Tunnel ID | `tunnel:` in the same file. Not a secret: it is in the DNS records |
| Tunnel credentials (`credentials.json`) | Secret `cloudflared-credentials` in namespace `cloudflared`, created by hand from `.local/` (template: `manifests/cloudflared/credentials-secret-template.yaml`) |
| DNS | One proxied wildcard CNAME `*.tusorihomelab.org` → `<tunnel-id>.cfargotunnel.com`, set once in the Cloudflare DNS dashboard |
| Who may log in | Cloudflare Access applications, in the Zero Trust dashboard (not in Git), e.g. [immich-auth.md](immich-auth.md) |

Because of the wildcard record every subdomain reaches the tunnel, and a hostname without an ingress rule gets the catch-all `404`. The `config.yaml` is mounted from a ConfigMap that kustomize names with a hash of its content, so any change to it restarts the pod and cloudflared reads the new rules (it reads the file only at startup). The restart drops open connections for a few seconds.

## Current routes

| Hostname | Service | Cloudflare Access app |
|---|---|---|
| `immich.tusorihomelab.org` | `immich-server.immich:2283` | `immich`, see [immich-auth.md](immich-auth.md) |
| `nextcloud.tusorihomelab.org` | `nextcloud.nextcloud:8080` | check the dashboard |
| `monitoring.tusorihomelab.org` | `prometheus-stack-grafana.monitoring:80` (Grafana) | `home-lab` |
| `argocd.tusorihomelab.org` | `argocd-server.argocd:80` | check the dashboard |
| `homeassistant.tusorihomelab.org` | `homeassistant.smart-home:8123` | check the dashboard |
| `zigbee2mqtt.tusorihomelab.org` | `zigbee2mqtt.smart-home:8080` | `Zigbee2Mqtt` |
| `headlamp.tusorihomelab.org` | `headlamp.kube-system:80` | `Headlamp` |
| `argocd-webhook.tusorihomelab.org`, path `^/api/webhook$` only | `argocd-server.argocd:80` | none: GitHub can't log in; Argo CD checks the webhook secret. Every other path is `404` |

The `home-lab` Access app covers `monitoring` and two more hostnames; the dashboard shows which. Access apps are tied to hostnames, not to the tunnel, so they keep working through the switch.

## Adding, changing or removing a hostname

1. **If the service needs a login, create its Cloudflare Access application first** (Zero Trust → Access → Applications). The rule is public on the internet as soon as it is synced, and the wildcard DNS record means nothing else stands in the way.
2. Add a rule to `manifests/cloudflared/config.yaml` above the catch-all `http_status:404` rule. Use the service's in-cluster DNS name, not a NodePort. Rules are matched top to bottom; `path` is a regular expression.
3. Check it offline (download the `cloudflared` release binary from GitHub; replace `<tunnel-id>` with any UUID if the file still has the placeholder):

   ```bash
   cloudflared tunnel --config manifests/cloudflared/config.yaml ingress validate
   cloudflared tunnel --config manifests/cloudflared/config.yaml ingress rule https://<hostname>/<path>
   ```

4. Open a PR. After merging, Argo CD rolls the pod; no DNS change is needed for a `*.tusorihomelab.org` name. A deeper name such as `a.b.tusorihomelab.org` is not covered by the wildcard record or by Cloudflare's free certificate; avoid it.

Settings the dashboard offered per hostname (e.g. *No TLS Verify*, *HTTP Host Header*) are `originRequest:` keys on the rule; see [Cloudflare's configuration file reference](https://developers.cloudflare.com/cloudflare-one/networks/connectors/cloudflare-tunnel/do-more-with-tunnels/local-management/configuration-file/).

## Moving from the token-based tunnel

One-time steps, done when this setup was introduced. They cause a short outage (a few minutes) for every public hostname between the merge and the DNS switch. Run them from a laptop with `cloudflared` installed and `kubectl` access to the cluster.

1. **Create the tunnel.** `cloudflared tunnel login` (opens the browser, writes `~/.cloudflared/cert.pem`), then `cloudflared tunnel create homelab`. It prints the tunnel ID and writes `~/.cloudflared/<tunnel-id>.json`. Move both files to `.local/cloudflared/`; `cert.pem` can manage every tunnel and DNS record in the account, so never commit it.
2. **Fill in the config.** Put the tunnel ID in `tunnel:` in `manifests/cloudflared/config.yaml`. Compare the rules with the old tunnel's routes in the dashboard (Zero Trust → Networks → Tunnels → old tunnel → *Published application routes*), including any per-route settings, and make them match.
3. **Create the secret** before Argo CD syncs the new Deployment:

   ```bash
   kubectl -n cloudflared create secret generic cloudflared-credentials \
     --from-file=credentials.json=.local/cloudflared/<tunnel-id>.json
   ```

4. **Add the wildcard DNS record**: Cloudflare dashboard → `tusorihomelab.org` → DNS → add `CNAME`, name `*`, target `<tunnel-id>.cfargotunnel.com`, *Proxied*. Existing records for specific names (e.g. `immich`) win over the wildcard, so nothing changes yet.
5. **Merge the PR.** Argo CD deletes the old `cloudflared-deployment` and starts `cloudflared`. From here the old hostnames are down until step 6. Wait for the new pod to log `Registered tunnel connection`:

   ```bash
   kubectl -n cloudflared logs deploy/cloudflared | grep Registered
   ```

6. **Point the existing hostnames at the new tunnel**, one command per hostname that had a route on the old tunnel:

   ```bash
   for h in immich nextcloud monitoring argocd homeassistant zigbee2mqtt headlamp; do
     cloudflared tunnel route dns --overwrite-dns homelab $h.tusorihomelab.org
   done
   ```

   Deleting those CNAME records in the DNS dashboard works too: the wildcard then covers them.
7. **Check** from outside the home network:

   ```bash
   # Immich through Access with the mobile service token: expect 200 and {"res":"pong"}
   curl -si -H "CF-Access-Client-Id: <id>" -H "CF-Access-Client-Secret: <secret>" \
     https://immich.tusorihomelab.org/api/server/ping
   # Argo CD webhook: expect a 4xx from Argo CD (no valid GitHub payload), not 404 or 502
   curl -si -X POST https://argocd-webhook.tusorihomelab.org/api/webhook
   # Anything else on that host: expect 404 from cloudflared
   curl -si https://argocd-webhook.tusorihomelab.org/
   ```

8. **Clean up**: delete the old tunnel in the dashboard (Networks → Tunnels → old tunnel → Delete) and the old token secret: `kubectl -n cloudflared delete secret cloudflared-tunnel-token`. The old tunnel also had routes for `n8n` and `openclaw`, both removed apps; they get no rule in the new tunnel, so delete their DNS records and the `openclaw` Access app (the wildcard then answers them with `404`).

To roll back before step 8, revert the PR (the old Deployment comes back and uses the old token secret) and point the hostnames back at the old tunnel in the DNS dashboard.

## References

- [Cloudflare: locally managed tunnels](https://developers.cloudflare.com/cloudflare-one/networks/connectors/cloudflare-tunnel/do-more-with-tunnels/local-management/)
- [Cloudflare: configuration file and ingress rules](https://developers.cloudflare.com/cloudflare-one/networks/connectors/cloudflare-tunnel/do-more-with-tunnels/local-management/configuration-file/)
