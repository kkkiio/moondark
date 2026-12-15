# auth

User authentication with password credentials, OAuth2/OIDC login, and session-backed route guards.

## Quick Start

```mbt check
///|
priv struct User {
  id : String
  name : String
}

///|
impl @auth.AuthUser for User with fn id(self) {
  self.id
}

///|
impl @auth.AuthUser for User with fn is_active(_self) {
  true
}

///|
extenum @moonback.TypedBox += {
  UserBox(User?)
}

///|
let user_key : @moonback.TypedKey[User?] = @moonback.TypedKey(
  box=u => UserBox(u),
  unbox=b => {
    match b {
      UserBox(u) => Some(u)
      _ => None
    }
  },
)

///|
async test {
  let users : Map[String, User] = { "u-1": { id: "u-1", name: "Alice", } }
  let auth = @auth.Auth(@auth.MemoryCredentialStore(), bcrypt_cost=4)
  auth.set_password("u-1", identifier="alice@example.com", password="secret")

  let session_auth = @auth.SessionAuth(key=user_key, load_user=id => {
    users.get(id)
  })
  let app = @moonback.App(ctx => {
    ctx.add_middleware(@sessions.middleware(@sessions.MemorySessionStore()))
    ctx.add_middleware(session_auth.middleware())
    ctx.post("/login", (req, res) => {
      match
        auth.authenticate_password(
          identifier="alice@example.com",
          password="secret",
        ) {
        Some(id) if session_auth.login_by_id(req, id) => res.send_text("ok")
        _ => res.send_void(status=401)
      }
    })
    ctx.get(
      "/me",
      session_auth.login_required((_req, res, user) => res.send_text(user.name)),
    )
  })
  defer app.close()

  @async.with_task_group(group => {
    let server = @moonback.listen(port=0)
    defer server.close()
    let serve_task = group.spawn(() => app.serve(server))
    let base = "http://127.0.0.1:\{server.addr.port()}"

    let (login_resp, _) = @http.post("\{base}/login", "")
    guard login_resp.cookies is [cookie] else {
      fail("expected session cookie")
    }

    let (me_resp, body) = @http.get("\{base}/me", headers={
      "cookie": "sessionid=\{cookie.value}",
    })
    assert_eq(me_resp.code, 200)
    assert_eq(body.text(), "Alice")

    serve_task.cancel()
    serve_task.wait() catch {
      @async.WaitedTaskAlreadyCancelled => ()
      err => raise err
    }
  })
}
```

## OAuth2 / OIDC

Mount `SocialFlow` handlers to add third-party login with PKCE and state verification:

```mbt nocheck
let github = @auth.SocialFlow(
  provider=@oauth2.Provider(
    name="github",
    client_id="...",
    client_secret="...",
    authorize_url="https://github.com/login/oauth/authorize",
    token_url="https://github.com/login/oauth/access_token",
    userinfo_url="https://api.github.com/user",
    redirect_uri="https://example.com/auth/github/callback",
  ),
  auth~,
  session_auth~,
  create_user=identity => Some(find_or_create_user(identity)),
)

ctx.get("/auth/github/login", github.login_handler())
ctx.get("/auth/github/callback", github.callback_handler())
```

## Ready-made routes

`SessionAuth::routes` mounts the `accounts/`-style endpoint set as one
`Module` — enough for an SPA frontend to sign users in and out:

```mbt nocheck
ctx.use_(session_auth.routes(auth~, flows=[github]))
```

| Method | Path | Purpose |
| --- | --- | --- |
| `POST` | `/auth/login` | `{"identifier", "password"}` (JSON or form) → `{"id"}` or 302 to `?next=` |
| `GET` | `/auth/{provider}/login` | 302 to the provider's authorization URL |
| `GET` | `/auth/{provider}/callback` | provider redirect target; 302 to remembered `next` |
| `POST` | `/auth/logout` | flush the session → 204 |

Drop `auth` for OAuth-only apps (`/auth/login` is not mounted), drop
`flows` for password-only ones, and pass `url_prefix` to move the whole
set. Mount the underlying handlers manually when a different URL layout
is needed.

## Email magic links

Mount a `MagicLinkFlow` after the session middleware. The application supplies a
`MagicLinkStore`, its mail sender, and a rate limiter keyed by email and client
IP. Use secure session cookies with HTTPS.

```mbt nocheck
let email_login = @auth.MagicLinkFlow(
  auth~,
  session_auth~,
  token_store~,
  public_origin="https://example.com",
  send_link=(email, url) => mailer.send_sign_in_link(email, url),
  allow_request=(req, email) => rate_limiter.allow(req, email),
)
ctx.use_(email_login.routes())
```

POST `email` and an optional local `next` path to `/auth/email/login`. A
successful request returns 202. The email opens the application's confirmation
page at `/login/confirm?token=…` by default. Override `confirmation_path` to mount
that page elsewhere on the same origin. The page submits `token` to
`POST /auth/email/confirm` when the user confirms. Both endpoints accept JSON and
URL-encoded forms. The token is a one-time bearer credential: the link may be
redeemed from a different browser or device than the one that requested it.
A successful redemption returns the user ID as JSON, or a 303 when a safe
`next` was supplied. Keep the confirmation page free of third-party resources,
and serve it with `Referrer-Policy: no-referrer` and `Cache-Control: no-store`.
Require an explicit user action before submitting the token.

Use `auth.bind_email(user_id, email~)` to enable login for a previously verified
mailbox. Supply `create_user=verified_email => …` to allow registration after a
link is redeemed. The application owns user creation and should make it
idempotent for the same email. Return `None` to decline registration. Addresses
use ASCII local parts and domains. Surrounding whitespace is trimmed and only
the domain is lowercased.

Implement `MagicLinkStore.consume` as an atomic conditional removal that checks
the token hash and expiration. The store can delete expired records. Only the
application mail sender receives the raw link.

## Passkeys

Use `PasskeyFlow` to register passkeys for signed-in users and log in with
discoverable credentials. SQLite, PostgreSQL and the in-memory credential store
support passkeys using the existing credentials table.

```mbt nocheck
let passkeys = @auth.PasskeyFlow(
  credentials=credential_store,
  session_auth~,
  challenges=@auth.MemoryPasskeyChallengeStore(),
  origin="https://example.com",
  rp_id="example.com",
  rp_name="Example",
  user_handle_key=app_config.passkey_user_handle_key,
  user_name=user => user.display_name,
)
ctx.use_(passkeys.routes())
```

Install session and `SessionAuth` middleware before the routes. Use HTTPS and
secure cookies in production. Keep the random user handle key of at least 32
bytes stable across instances and deployments. The in-memory challenge store
is for one process. Use a shared `PasskeyChallengeStore` when requests can hit
different processes, and rate-limit challenge requests at the app or proxy.

| POST endpoint | Purpose |
| --- | --- |
| `/auth/passkey/register/options` | Get browser creation options for the current user |
| `/auth/passkey/register/verify` | Submit the browser credential and bind it to that user |
| `/auth/passkey/login/options` | Get browser request options for a discoverable passkey |
| `/auth/passkey/login/verify` | Submit the signed browser response and establish the session |

For example, an app's **Add passkey** action can use the browser's JSON helpers:

```js
async function post(path, body) {
  const response = await fetch('/auth/passkey/' + path, {
    method: 'POST',
    headers: { 'Content-Type': 'application/json' },
    body: JSON.stringify(body ?? {}),
  })
  if (!response.ok) throw new Error('Passkey request failed')
  return response.json()
}

const options = await post('register/options')
const credential = await navigator.credentials.create({
  publicKey: PublicKeyCredential.parseCreationOptionsFromJSON(options),
})
await post('register/verify', credential.toJSON())
```

For login, call `login/options`, use
`PublicKeyCredential.parseRequestOptionsFromJSON(options)` with
`navigator.credentials.get()`, then send `credential.toJSON()` to `login/verify`.
This release uses ES256, requires user verification, and requests no device
attestation or authenticator extensions. Registration attaches a passkey to a
signed-in account. Successful login returns the user ID as JSON.

## Protecting JSON APIs

Pass `login_url=None` to return JSON 401 when a request has no authenticated
session:

```mbt nocheck
ctx.get("/api/me", session_auth.login_required((_req, res, user) => {
  res.send_json({ "id": user.id() })
}, login_url=None))
```
