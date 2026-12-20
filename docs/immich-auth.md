# Immich login (Cloudflare Access + OIDC)

Immich is reachable from the internet through the Cloudflare Tunnel (`cloudflared` app, see [cloudflare-tunnel.md](cloudflare-tunnel.md)). Cloudflare Access protects the hostname with a Google email allow list, and Immich uses that same Cloudflare login through OAuth/OIDC. A family member signs in with Google once and lands in Immich directly, without a second Immich username and password.

The mobile app can't complete the Cloudflare Access login page, so it gets through Access with a Cloudflare **service token** sent as request headers. Only the owner's phone has that token: family members use the web app only.

Apart from the tunnel route (an ingress rule in `manifests/cloudflared/config.yaml`), none of this is in Git. The Cloudflare Access side is configured in the Zero Trust dashboard, and the Immich OAuth settings, including the client secret, are stored in Immich's database. This page is the record of how it is set up. For how OIDC works and what each request in this login does, see [oidc-explained.md](oidc-explained.md).

## How it fits together

```
Browser ──► Cloudflare Access (self-hosted app, Google email allow list)
              │  first visit: Google login
              ▼
            Immich web ──auto-launch──► Cloudflare Access OIDC (SaaS app)
              ▲                               │ already logged in to Access,
              └────────── code callback ◄─────┘ returns without a prompt

Immich app ──► Cloudflare Access (self-hosted app, Service Auth policy)
  (headers CF-Access-Client-Id / CF-Access-Client-Secret) ──► Immich API
  at home: local URL, no Cloudflare in between
```

Two Cloudflare Access applications are involved:

| Access application | Type | Purpose | Policies |
|---|---|---|---|
| Immich hostname | Self-hosted | Guards every request to the Immich hostname, browser and mobile app | Allow: Google email allow list. Service Auth: the mobile service token |
| Immich OIDC | SaaS (OIDC) | Identity provider for Immich's OAuth login | Allow: the same Google email allow list |

The Immich hostname is `immich.tusorihomelab.org`. In the steps below, replace `<team>` with the Zero Trust team name.

## 1. Self-hosted Access app (existing)

Zero Trust → Access controls → Applications → the self-hosted app for the Immich hostname. Its Allow policy holds the family's Google addresses. Adding someone to the family means adding their address here **and** in the SaaS app (step 2); a reusable policy under Access controls → Policies, attached to both apps, keeps them in sync.

## 2. SaaS OIDC app

Zero Trust → Access controls → Applications → Create new application → **SaaS application**. Type "Immich" as the application name, choose **OIDC**, then Add application.

- **Scopes**: `openid`, `email`, `profile`
- **Redirect URLs** (lower case, no trailing slash; they must match exactly):
  - `https://immich.tusorihomelab.org/auth/login`
  - `https://immich.tusorihomelab.org/user-settings`
  - `https://immich.tusorihomelab.org/api/oauth/mobile-redirect`
- **PKCE**: off.
- **Policy**: the Google email allow list (same as step 1).
- **Authentication**: Google only, with **Apply instant authentication** on, so Access skips its identity-provider picker.

Note the **Client ID**, **Client secret** and **Issuer** (`https://<team>.cloudflareaccess.com/cdn-cgi/access/sso/oidc/<client-id>`). The secret is masked in the dashboard; use the copy button next to it, or regenerate it (then update Immich too).

## 3. Service token for the mobile app

1. Zero Trust → Access controls → Service credentials → **Service tokens** → create one, e.g. `immich-mobile-<owner>`. Copy the Client ID and Client Secret; the secret is shown only once. Keep them in `.local/`, not in Git.
2. On the **self-hosted** Immich app (not the SaaS app) → Policies → add a policy with **Action: Service Auth** and **Include: Service Token** = that token. It must be a separate policy: an Allow policy can't contain a service token selector (the dashboard refuses with *"Allow policies cannot use Service Token ... use a Service Auth policy"*).

Check it from outside the home network:

```bash
curl -si -H "CF-Access-Client-Id: <id>" -H "CF-Access-Client-Secret: <secret>" \
  https://immich.tusorihomelab.org/api/server/ping
```

`HTTP/2 200` with `{"res":"pong"}` means the token works. A `302` to `<team>.cloudflareaccess.com` with an empty body means Access rejected it (wrong app, policy not saved, or ID/secret from another token).

A token has an expiry date set when it is created. When it expires the app stops connecting from outside; create a new one and update the headers in the app.

## 4. Immich OAuth settings

Immich web → Administration → Settings → Authentication Settings → **OAuth**:

| Setting | Value |
|---|---|
| Enable | on |
| Issuer URL | the Issuer from step 2 |
| Client ID / Client Secret | from step 2 |
| Scope | `openid email profile` |
| Auto Register | on (creates an account on a family member's first login) |
| Auto Launch | on (skips the Immich login page on the web; turn it on only after testing) |
| Mobile Redirect URI Override | on, `https://immich.tusorihomelab.org/api/oauth/mobile-redirect` |

Leave **Password Authentication** on. It is one switch for the whole server, and the owner's account still uses a password (e.g. in the mobile app).

To reach the password form on the web while auto-launch is on, open `https://immich.tusorihomelab.org/auth/login?autoLaunch=0`.

## Users

- **Existing password users** are linked on their first OAuth login: Immich links the account whose email equals the email from Cloudflare. Before turning on auto-launch, check under Administration → Users that each account's email is exactly the person's Google address. A user can also link by hand: log in with the password, then Account Settings → OAuth → **Link to OAuth**.
- **New family members**: add their Google address to the Access policy (both apps). On their first visit Immich creates their account. Then share the family album(s) with them, as viewer if they shouldn't change them.
- Accounts created through OAuth have no password, so they can only log in through Google.

## Mobile app (owner only)

1. On the app's login screen, open the settings (gear) → Advanced → **Custom proxy headers** and add:
   - `CF-Access-Client-Id`: the service token's Client ID
   - `CF-Access-Client-Secret`: the service token's Client Secret
2. Log in with `https://immich.tusorihomelab.org` (no `/api`, no trailing slash) and the password, or with OAuth.
3. Optional, automatic URL switching (Settings → Networking): home Wi-Fi name, local URL (e.g. `http://<node-ip>:32283`, the Immich NodePort), and `https://immich.tusorihomelab.org` as external URL. Known app bugs: the Wi-Fi name must match exactly and only one name works reliably ([immich#21930](https://github.com/immich-app/immich/issues/21930)); if the app sticks to the wrong URL after changing networks, force-close and reopen it ([immich#15220](https://github.com/immich-app/immich/issues/15220)).

## Troubleshooting

- **"Invalid redirect_uri"**: the redirect URL in the SaaS app doesn't match character for character (case, trailing slash, hostname).
- **"Failed to finish oauth"**: regenerate the client secret in the SaaS app and paste it into Immich again.
- **Login loops back to Immich right after logging out**: expected with auto-launch while the Cloudflare session is still valid.
- **Locked out of the admin account** (OAuth broken and password login off): in the server pod run `immich-admin enable-password-login`, e.g. `kubectl -n immich exec deploy/immich-server -- immich-admin enable-password-login`.

## References

- [Immich OAuth documentation](https://docs.immich.app/administration/oauth)
- [Cloudflare: generic OIDC SaaS application](https://developers.cloudflare.com/cloudflare-one/access-controls/applications/http-apps/saas-apps/generic-oidc-saas)
- [Community guide: Cloudflare Tunnel with SSO for Immich](https://github.com/immich-app/immich/discussions/8299)
