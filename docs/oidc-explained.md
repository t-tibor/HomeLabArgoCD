# OIDC explained, using the Immich login as the example

This is a learning document. It explains OpenID Connect (OIDC) from the ground up and then walks through the real login of this cluster's Immich, request by request. For *how to configure* it, see [immich-auth.md](immich-auth.md).

Contents:

1. [The problem OIDC solves](#1-the-problem-oidc-solves)
2. [OAuth 2.0 and OIDC: what is what](#2-oauth-20-and-oidc-what-is-what)
3. [Vocabulary](#3-vocabulary)
4. [JWTs: the signed tokens](#4-jwts-the-signed-tokens)
5. [The Authorization Code flow, and why every step exists](#5-the-authorization-code-flow-and-why-every-step-exists)
6. [Our setup: who plays which role](#6-our-setup-who-plays-which-role)
7. [Our login, request by request](#7-our-login-request-by-request)
8. [Why the second login is silent (SSO)](#8-why-the-second-login-is-silent-sso)
9. [The mobile app and the service token](#9-the-mobile-app-and-the-service-token)
10. [Sessions, lifetimes and logout](#10-sessions-lifetimes-and-logout)
11. [Security notes for this setup](#11-security-notes-for-this-setup)
12. [Seeing it yourself](#12-seeing-it-yourself)

## 1. The problem OIDC solves

Every app that has users needs to answer one question: **who is this?** The naive answer is for every app to keep its own user list with passwords. That has well-known problems:

- Each app stores passwords and has to protect them; one leaky app exposes them all (people reuse passwords).
- Each app has to build login, password reset, 2FA, lockout and so on.
- Users have one more password to remember, and the admin has one more place to add and remove people.

That is exactly the situation that caused the double login here: Cloudflare already knew who you were (from Google), but Immich had its own separate user/password list.

The idea of OIDC is **delegation**: the app does not check passwords at all. It sends the user to a specialised service, the **identity provider**, which checks who the user is and then gives the app a **signed statement**: "this is anna@gmail.com, I checked, signed: the identity provider". The app only has to verify the signature. It is like a hotel that doesn't know you, but trusts your passport because it trusts the authority that issued it and can check the passport is genuine.

What delegation buys:

- The app never sees the password. Only the identity provider does.
- Login, 2FA, password reset live in one place (here: Google).
- One login can serve many apps (single sign-on, SSO).
- Adding or removing a person happens in one place (here: the Cloudflare Access policy).

## 2. OAuth 2.0 and OIDC: what is what

These two names always come together, and they are easy to mix up.

**OAuth 2.0** (2012) is about **authorization**: letting an app *do something* on your behalf without giving it your password. Classic example: a photo-printing website wants to read your Google Photos. You don't give it your Google password; Google asks you "allow PrintShop to read your photos?" and then hands PrintShop an **access token**, a key that opens only that door, for a limited time. The access token says *what may be done*, not *who you are*. OAuth on its own deliberately doesn't define how the app learns your identity.

Apps used OAuth for login anyway ("if I can read your Google profile, you must be you"), each in its own incompatible, and often insecure, way. **OpenID Connect** (2014) is a thin, standard layer on top of OAuth 2.0 that fixes this. It adds:

- the **ID token**: a signed JWT that states who logged in, when, at which provider, for which app;
- the `openid` scope, which turns an OAuth request into an OIDC login;
- standard claims (`sub`, `email`, `name`, ...) and a standard **userinfo** endpoint;
- **discovery**: a well-known URL where the provider publishes its endpoints and keys.

Rule of thumb: **OAuth = access token = "may do X"; OIDC = ID token = "is person Y"**. A login like Immich's is OIDC; it uses the OAuth machinery to get there.

(Immich's settings page is called "OAuth" for historical reasons; what it implements is OIDC.)

## 3. Vocabulary

| Term | Meaning | In our setup |
|---|---|---|
| **End user** | The person logging in | A family member |
| **User agent** | The browser (or app) the person uses | Browser |
| **OpenID Provider (OP)**, identity provider (IdP), authorization server | Checks who the user is and issues tokens | Cloudflare Access (SaaS app) towards Immich; Google towards Cloudflare |
| **Relying Party (RP)**, client | The app that relies on the OP's statement | Immich; Cloudflare towards Google |
| **Client ID** | Public name of the client at the OP | The SaaS app's Client ID |
| **Client secret** | Password of the *client* (not the user), proves to the OP that the request comes from the real Immich server | The SaaS app's Client secret, stored in Immich |
| **Redirect URI** (callback) | Where the OP may send the browser back to after login; must be registered in advance | `https://immich.tusorihomelab.org/auth/login`, ... |
| **Scope** | What the client asks for | `openid email profile` |
| **Claim** | One piece of information in a token | `email`, `sub`, `name`, ... |
| **Authorization code** | Short-lived, single-use voucher the OP hands out through the browser | `?code=...` in the redirect |
| **ID token** | Signed JWT: who logged in | Read by Immich once, at login |
| **Access token** | Key for calling APIs at the OP (here only `userinfo`) | Used by Immich, if at all, for `userinfo` |
| **Refresh token** | Long-lived key to get new access tokens without the user | Not used here |
| **Issuer** (`iss`) | The OP's identity, a URL | `https://<team>.cloudflareaccess.com/cdn-cgi/access/sso/oidc/<client-id>` |
| **Audience** (`aud`) | Who a token is meant for | Immich's Client ID |
| **Subject** (`sub`) | Stable, unique user ID at the OP | Immich stores it as the account's OAuth ID |
| **JWKS** | The OP's public keys, to verify signatures | `.../jwks` |
| **Front channel** | Messages that travel through the browser (redirects, URLs) | Steps 1–3 below |
| **Back channel** | Direct server-to-server calls | Steps 0, 4, 5 below |

The front channel / back channel distinction is the single most useful idea for understanding why the flow looks the way it does: **the front channel is visible to and changeable by the browser, the back channel is not.**

## 4. JWTs: the signed tokens

A JWT (JSON Web Token, "jot") is three base64url-encoded parts joined by dots:

```
eyJhbGciOiJSUzI1NiIsImtpZCI6ImFiYzEyMyJ9 . eyJpc3MiOiJodHRwczovL...  . Qm9ndXNTaWduYXR1cmU...
          header                                  payload                    signature
```

Decoded:

```json
// header: how it is signed and with which key
{ "alg": "RS256", "kid": "abc123" }

// payload: the claims
{
  "iss": "https://<team>.cloudflareaccess.com/cdn-cgi/access/sso/oidc/<client-id>",
  "aud": "<client-id>",
  "sub": "7335d417-61da-459d-899c-0a01c76a2f94",
  "email": "anna@gmail.com",
  "name": "Anna Example",
  "iat": 1765058400,
  "exp": 1765062000
}
```

Important properties:

- **Signed, not encrypted.** Anyone holding a JWT can read it (it's just base64). Never put secrets in one. What the signature gives is **integrity and origin**: nobody can change a single character, or create a new token, without the signing key.
- **Asymmetric keys (RS256).** The OP signs with a **private key** that never leaves it, and publishes the matching **public keys** at its JWKS URL. Anyone can verify, nobody else can sign. That is why Immich can check the token on its own, without asking Cloudflare "is this real?" each time.
- **`kid`** (key ID) says which of the published keys was used. This allows the OP to **rotate keys**: publish a new key, start signing with it, retire the old one, without any client being reconfigured.
- **`exp` / `iat`**: expiry and issue time, Unix seconds. A token is only valid for a short window.

Cloudflare uses JWTs in two places in our setup: the OIDC **ID token** for Immich, and the `CF_Authorization` cookie / `Cf-Access-Jwt-Assertion` header that the Access gate uses for itself.

## 5. The Authorization Code flow, and why every step exists

OIDC defines a few flows. The one for apps with a server (like Immich) is the **Authorization Code flow**. Here it is in general form, followed by the reasoning for each step.

```mermaid
sequenceDiagram
    participant U as Browser
    participant C as Client (app server)
    participant P as OpenID Provider
    C->>P: 0. GET /.well-known/openid-configuration (once)
    U->>C: 1. "I want to log in"
    C->>U: 2. Redirect to P/authorize?client_id&redirect_uri&scope=openid&state(&nonce)(&code_challenge)
    U->>P: 3. GET /authorize ...
    P->>U: 4. Login page (or nothing, if already logged in)
    U->>P: 5. Credentials
    P->>U: 6. Redirect to redirect_uri?code=...&state=...
    U->>C: 7. GET redirect_uri?code&state
    C->>P: 8. POST /token code + client_id + client_secret (+ code_verifier)
    P->>C: 9. id_token (+ access_token)
    C->>C: 10. Verify id_token (signature, iss, aud, exp, nonce)
    C->>U: 11. App's own session cookie
```

### Why discovery (step 0)

The client needs to know the OP's URLs and keys. Instead of configuring five URLs by hand, it fetches one well-known document from the issuer URL. It also means the OP can change endpoints or rotate keys without breaking clients.

### Why send the user to the provider at all (steps 2–5)

The whole point is that **the app never sees the password**. So the user must talk to the OP directly, in the OP's own page, on the OP's own domain. A redirect through the browser is the only way to get the user there and back without the app being in the middle. As a bonus, the OP's page runs on the OP's domain, so the OP can use **its own cookie** to remember the user: that is what makes SSO possible (section 8).

### Why `redirect_uri`, and why it must be registered

After login the OP has to send the result somewhere. If the client could name any URL, an attacker could craft a login link with `redirect_uri=https://evil.example` and the code would be delivered to the attacker. So the OP only sends codes to URLs that were **registered in advance** for that client, compared exactly. That is why a single uppercase letter or trailing slash gives "invalid redirect_uri".

### Why `state`

Without it, an attacker could log in to *their own* account, capture their callback URL (`...?code=attackers-code`), and trick your browser into opening it. You'd end up silently logged into the attacker's account and might upload private photos into it (*login CSRF*). The fix: before redirecting, the client generates a random `state`, remembers it (cookie or server session), and on the callback accepts only a `state` it issued itself, for this browser. The attacker's link doesn't carry your browser's `state`, so it is rejected.

### Why `nonce`

Similar idea, but bound into the ID token: the client sends a random `nonce`, the OP copies it into the ID token, and the client checks it. This stops an old, captured ID token from being *replayed* into a new login. It matters most in flows where the ID token travels through the browser; in the code flow it is extra protection.

### Why a code, instead of handing out the token directly

Everything in the front channel is exposed: URLs end up in browser history, proxy and server logs, `Referer` headers, browser extensions. An older flow (*implicit flow*) returned tokens directly in the URL, and it is now deprecated for exactly that reason. The code flow returns only a **code**, which is:

- **short-lived** (seconds to minutes),
- **single-use**,
- **useless on its own**: it can only be exchanged together with the client's secret, over the back channel.

So even if the code leaks, it is of no use to an attacker.

### Why the back-channel token request with the client secret (steps 8–9)

The exchange happens server to server, over TLS, outside the browser. The client authenticates with its **client secret**, so the OP knows the code is being redeemed by the real Immich server and not by someone who sniffed the code. The tokens come back in that response and **never touch the browser**.

### Why PKCE exists (and why we can live without it here)

Mobile apps and single-page web apps can't keep a secret: anything inside them can be extracted. For them PKCE ("pixy", *Proof Key for Code Exchange*) replaces the secret: the client generates a random `code_verifier`, sends only its hash (`code_challenge`) in step 2, and must present the original `code_verifier` in step 8. Whoever intercepts the code doesn't have the verifier. For a server-side client with a secret, like Immich, PKCE is an additional safety net rather than a requirement. We left it off in Cloudflare because the community setups needed it off; turning it on is possible if both sides support it.

### Why the client must verify the ID token (step 10)

The client checks:

- **signature** against the OP's public keys: the token really comes from the OP and wasn't changed;
- **`iss`**: it's from the OP we configured, not some other provider;
- **`aud`**: it was issued *for this client*. Without this check, a token issued to some other app using the same OP could be replayed here;
- **`exp`**: it isn't expired;
- **`nonce`**, if one was sent.

In the code flow the token came directly from the OP over TLS, so these checks are partly belt-and-braces, but they are required by the standard and cheap.

### Why the app then creates its *own* session (step 11)

The ID token is a **one-time proof of login**, not a session. The app now creates a normal session (a cookie) so that the next thousand requests don't go through the OP again. The app's session and the OP's session are independent from here on, which has consequences for logout (section 10).

### Which user is it: `sub` vs `email`

`sub` is the OP's permanent ID for the user; it never changes and is never reused. `email` can in principle change. So a client should link accounts by `sub` and treat `email` with care. Immich looks up by `sub` first and falls back to `email` only to link an existing account the first time; that's how our existing password accounts were connected to OIDC.

## 6. Our setup: who plays which role

Our setup has **two layers**, and Cloudflare is in the middle of both.

```
            OIDC                          OIDC
Google  ◄────────────  Cloudflare Access  ◄────────────  Immich
 (OP)       RP              (OP)            RP
                    + also a gate (reverse proxy) in front of immich.tusorihomelab.org
```

- **Cloudflare ↔ Google**: Cloudflare is a *relying party* of Google. When you "log in with Google" at Cloudflare, Cloudflare runs exactly the flow from section 5 against Google. Google checks the password and 2FA.
- **Immich ↔ Cloudflare**: Cloudflare is the *OpenID Provider* for Immich (the SaaS app). Immich never talks to Google. It only trusts Cloudflare, and Cloudflare vouches for the user after its own Google login and policy check (email allow list). This chaining is called **identity federation**.
- **The Access gate** (the self-hosted app) is *not* OIDC from Immich's point of view. It is a reverse proxy at Cloudflare's edge that lets only allowed people reach the hostname at all. It uses its own JWT cookie, `CF_Authorization`. Before this setup, this gate was the only layer that knew the user, and Immich didn't get told, hence the double login.

Why keep both the gate and OIDC? They protect different things. The gate keeps the whole Immich (its login page, its API, any unknown vulnerability) away from the internet for anyone not on the list. OIDC tells Immich *who* the person is so it can open the right account.

## 7. Our login, request by request

The first visit of a family member, from a fresh browser. Simplified, but these are the real endpoints and parameters.

```mermaid
sequenceDiagram
    participant B as Browser
    participant E as Cloudflare edge (gate)
    participant CF as Cloudflare Access (team domain)
    participant G as Google
    participant I as Immich server
    B->>E: 1. GET immich.tusorihomelab.org/
    E->>B: 302 to team domain login
    B->>CF: login
    CF->>B: 302 to Google (Cloudflare is the RP here)
    B->>G: Google login, password, 2FA
    G->>B: 302 back to Cloudflare with code
    CF->>G: code exchange (back channel)
    CF->>B: CF_Authorization cookies, 302 to immich.tusorihomelab.org
    B->>E: 2. GET immich.tusorihomelab.org/ (with cookie)
    E->>I: forwarded through the tunnel + Cf-Access-Jwt-Assertion
    I->>B: Immich web app (not logged in)
    B->>I: 3. POST /api/oauth/authorize
    I->>B: {url: authorization URL}
    B->>CF: 4. GET .../authorization?client_id&redirect_uri&scope&state
    CF->>B: 302 immich.tusorihomelab.org/auth/login?code&state (no page shown)
    B->>I: 5. POST /api/oauth/callback {url with code and state}
    I->>CF: 6. POST .../token (code + client secret)
    CF->>I: id_token + access_token
    I->>I: 7. verify id_token, find or create user
    I->>B: 8. immich_access_token session cookie
```

**Step 0, discovery** (Immich → Cloudflare, back channel, done when OAuth is used):

```
GET https://<team>.cloudflareaccess.com/cdn-cgi/access/sso/oidc/<client-id>/.well-known/openid-configuration
```
Response: JSON with `issuer`, `authorization_endpoint`, `token_endpoint`, `userinfo_endpoint`, `jwks_uri`, supported scopes and signing algorithms.

**Step 1, the gate.** `GET https://immich.tusorihomelab.org/` without a `CF_Authorization` cookie. The Cloudflare edge doesn't forward it to the tunnel; it answers `302` to the Access login on `<team>.cloudflareaccess.com`. Cloudflare then sends the browser to Google (Cloudflare acting as an OIDC client of Google), the user logs in at Google, Google redirects back to Cloudflare with a code, Cloudflare exchanges it and learns the email. Cloudflare checks the email against the policy. If allowed, it sets:

- `CF_Authorization` on `<team>.cloudflareaccess.com`: Cloudflare's own login session (key to SSO, section 8);
- `CF_Authorization` on `immich.tusorihomelab.org`: a JWT for this app;

and redirects back to `https://immich.tusorihomelab.org/`.

**Step 2, through the tunnel.** Now the edge accepts the request, and cloudflared forwards it to the Immich service with the header `Cf-Access-Jwt-Assertion: <jwt>`. Immich ignores this header. It serves the web app, which finds it isn't logged in.

**Step 3, Immich builds the login request.** Because of *Auto Launch*, the web app immediately calls:

```http
POST /api/oauth/authorize
{"redirectUri": "https://immich.tusorihomelab.org/auth/login"}
```
Response:
```json
{"url": "https://<team>.cloudflareaccess.com/cdn-cgi/access/sso/oidc/<client-id>/authorization?client_id=<client-id>&redirect_uri=https%3A%2F%2Fimmich.tusorihomelab.org%2Fauth%2Flogin&response_type=code&scope=openid+email+profile&state=<random>"}
```
Immich keeps `state` in a cookie to check it later. The server builds the URL (not the browser) because it knows the client ID, the endpoint from discovery, and generates `state`.

**Step 4, authorization at Cloudflare.** The browser opens that URL. Cloudflare checks: is the `client_id` known, is the `redirect_uri` registered for it, does the user have a Cloudflare session (yes, from step 1), does the user pass the SaaS app's policy. Everything is fine, so it shows no page at all and answers:

```
302 Location: https://immich.tusorihomelab.org/auth/login?code=<one-time code>&state=<same random>
```

**Step 5, back to Immich.** The Immich web page at `/auth/login` sees the `code` and posts the full URL to its server:

```http
POST /api/oauth/callback
{"url": "https://immich.tusorihomelab.org/auth/login?code=...&state=..."}
```
The server compares `state` with its cookie. Mismatch → rejected (login CSRF protection).

**Step 6, code exchange (back channel).** The Immich *pod* calls Cloudflare directly over the internet (outbound HTTPS, not through the tunnel, not through any browser):

```http
POST https://<team>.cloudflareaccess.com/cdn-cgi/access/sso/oidc/<client-id>/token
Content-Type: application/x-www-form-urlencoded

grant_type=authorization_code&code=<code>&redirect_uri=https://immich.tusorihomelab.org/auth/login
&client_id=<client-id>&client_secret=<secret>
```
Response:
```json
{"access_token": "...", "id_token": "eyJhbGciOi...", "token_type": "Bearer", "expires_in": 3600}
```
(`redirect_uri` is sent again so the OP can check the code is redeemed for the same callback it was issued for.)

**Step 7, verify and map the user.** Immich fetches Cloudflare's public keys from `jwks_uri`, verifies the ID token's signature, `iss`, `aud`, `exp`. It may call `userinfo` with the access token for profile fields. Then:

1. find an Immich user whose OAuth ID equals `sub` → log in as them;
2. otherwise, find a user with the same `email` → link it (store `sub`) and log in;
3. otherwise, with *Auto Register*, create a new user.

**Step 8, Immich's own session.** Immich creates a session and sets cookies: `immich_access_token` (a random session token, unrelated to the OIDC tokens), `immich_auth_type=oauth`, `immich_is_authenticated=true`. The OIDC tokens have done their job and are not used again.

From now on, each request to `immich.tusorihomelab.org` carries two cookies: `CF_Authorization` (checked by the gate) and `immich_access_token` (checked by Immich).

## 8. Why the second login is silent (SSO)

In step 4 the user saw nothing. That's because the authorization request went to `<team>.cloudflareaccess.com`, and the browser already had Cloudflare's session cookie for that domain from step 1. An OP that already knows the user, and whose policy allows them, has no reason to ask again, so it answers with a redirect straight away. That is all "single sign-on" is: **the OP's own session cookie, reused by several clients**. The same thing happens between Cloudflare and Google: if you're already logged in to Google in that browser, even step 1 only shows an account picker or nothing.

Before this setup, Immich had no way to use that existing session, so it asked for its own password.

## 9. The mobile app and the service token

The mobile app talks to Immich's API directly. It can't click through Cloudflare's login page on every request, so the gate would block it. Instead, the owner's phone sends two headers on every request:

```http
CF-Access-Client-Id: <id>.access
CF-Access-Client-Secret: <secret>
```
The gate matches them against the **Service Auth** policy and lets the request through. No user, no OIDC, no redirect: it is a plain shared secret identifying a *device*, not a person, which is why Cloudflare keeps it in a separate policy type and won't mix it into the email Allow policy. The app then logs in to Immich with the password (or with OAuth, where the callback goes to `/api/oauth/mobile-redirect`, which hands the code to the app via `app.immich:///oauth-callback`).

At home, with the local URL, Cloudflare isn't involved at all.

## 10. Sessions, lifetimes and logout

There are three independent sessions:

| Session | Where | Lifetime set in |
|---|---|---|
| Google | `accounts.google.com` cookie | Google |
| Cloudflare Access | `CF_Authorization` cookies | Access application *session duration* |
| Immich | `immich_access_token` cookie | Immich |

Consequences:

- **Logging out of Immich** ends only the Immich session. With Auto Launch, the login page immediately starts OIDC again, Cloudflare still knows you, and you are logged straight back in. That's expected, not a bug.
- **Removing someone from the Access policy** stops them at the gate on their next Cloudflare re-check (when their `CF_Authorization` expires), even if their Immich session is still valid. The gate is therefore the real "off switch". To cut access immediately, also revoke their session in Zero Trust and/or disable the Immich user.
- **The ID token's short lifetime** doesn't limit the Immich session; it only matters during the login itself.

## 11. Security notes for this setup

- **Client secret**: stored in Immich's database, never in Git. Anyone who has it can redeem stolen codes as Immich, but they would still need a code, which only a logged-in, allowed user's browser receives. Rotate it in the SaaS app if in doubt.
- **Redirect URIs**: keep the list minimal and exact. It is what stops codes from being sent elsewhere.
- **Trust**: Immich now trusts whatever Cloudflare says. Whoever controls the Cloudflare account (or the Access policy) controls who can log in to Immich. Protect that account with 2FA.
- **Linking by email**: safe here because the emails come from Google accounts verified by Google, and only addresses on our allow list get through. It would be riskier with a provider where users can set an arbitrary email.
- **Service token**: a static credential on one phone. If the phone is lost, revoke the token in Zero Trust. Tokens expire, set the duration when creating one.
- **The local paths bypass Cloudflare**: the NodePort `32283` and the Traefik ingress reach Immich directly on the home network; there, only Immich's own login protects it.

## 12. Seeing it yourself

- **Browser dev tools**: open a private window, open DevTools → Network, tick *Preserve log*, go to the Immich URL. You'll see the `302`s to `cloudflareaccess.com` and Google, then `oauth/authorize`, the `authorization?...` redirect with `code` and `state`, and `oauth/callback`. You won't see steps 0 and 6 (back channel, server to server).
- **Discovery document**: `curl https://<team>.cloudflareaccess.com/cdn-cgi/access/sso/oidc/<client-id>/.well-known/openid-configuration | jq` and then the `jwks_uri` it lists.
- **Decoding a JWT**: copy the `CF_Authorization` cookie value and decode the middle part locally, e.g. `cut -d. -f2 | tr '_-' '/+' | base64 -d 2>/dev/null | jq`. Don't paste real tokens into online decoders: a valid token is a credential until it expires.

## Further reading

- [OpenID Connect Core 1.0](https://openid.net/specs/openid-connect-core-1_0.html) (the spec, section 3.1 is the code flow)
- [OAuth 2.0 Security Best Current Practice (RFC 9700)](https://www.rfc-editor.org/rfc/rfc9700): why implicit flow is out and PKCE is in
- [Cloudflare: generic OIDC SaaS application](https://developers.cloudflare.com/cloudflare-one/access-controls/applications/http-apps/saas-apps/generic-oidc-saas)
- [Cloudflare: validate Access JWTs](https://developers.cloudflare.com/cloudflare-one/access-controls/applications/http-apps/authorization-cookie/validating-json/)
- [Immich OAuth documentation](https://docs.immich.app/administration/oauth)
