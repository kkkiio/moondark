///|
/// Invalid public origin, confirmation path, or link lifetime.
#derive(Debug)
pub(all) suberror MagicLinkError {
  InvalidMagicLinkConfig
}

///|
/// Pending email sign-in. Times are Unix milliseconds.
pub(all) struct MagicLinkChallenge {
  token_hash : String
  email : String
  browser_nonce : String
  expires_at : Int64
  next : String?
  bound_user_id : String?
}

///|
/// Stores pending sign-ins. Implementations may remove expired records.
pub(open) trait MagicLinkStore {
  /// Insert a challenge. A duplicate hash must raise instead of replacing it.
  async fn save(Self, MagicLinkChallenge) -> Unit
  /// Atomically remove and return the challenge matching the hash and browser
  /// nonce, provided expires_at is strictly greater than now_ms. Return None
  /// when those conditions fail and leave links for other browsers untouched.
  async fn consume(
    Self,
    token_hash : String,
    browser_nonce : String,
    now_ms : Int64,
  ) -> MagicLinkChallenge?
}

///|
/// Email signup and login handlers backed by browser-bound one-time links.
pub struct MagicLinkFlow[U] {
  auth : Auth
  session_auth : SessionAuth[U]
  token_store : &MagicLinkStore
  confirmation_url : String
  send_link : async (String, String) -> Unit
  allow_request : async (@moonback.Request, String) -> Bool
  create_user : (async (String) -> U?)?
  expires_in : Int64
  csrf : @moonback.Middleware
}

///|
/// Configure email sign-in. confirmation_path is a same-origin UI route.
/// send_link receives the normalized address and full URL. allow_request
/// applies the application's rate limits using the request and address.
/// Omit create_user to require an existing binding. Supply an idempotent
/// create_user that returns None when signup is denied. expires_in defaults
/// to 600,000 ms. public_origin must be an HTTPS origin with no trailing slash.
pub fn[U] MagicLinkFlow::MagicLinkFlow(
  auth~ : Auth,
  session_auth~ : SessionAuth[U],
  token_store~ : &MagicLinkStore,
  public_origin~ : String,
  confirmation_path~ : String = "/login/confirm",
  send_link~ : async (String, String) -> Unit,
  allow_request~ : async (@moonback.Request, String) -> Bool,
  create_user? : async (String) -> U?,
  expires_in~ : Int64 = 600_000,
) -> MagicLinkFlow[U] raise {
  guard valid_magic_link_origin(public_origin) &&
    is_safe_next(confirmation_path) &&
    !confirmation_path.contains("?") &&
    !confirmation_path.contains("#") &&
    expires_in > 0 else {
    raise InvalidMagicLinkConfig
  }
  MagicLinkFlow::{
    auth,
    session_auth,
    token_store,
    confirmation_url: "\{public_origin}\{confirmation_path}",
    send_link,
    allow_request,
    create_user,
    expires_in,
    csrf: @csrf.middleware(),
  }
}

///|
/// Mount POST login and confirm under url_prefix. Install the session
/// middleware before the module. The application serves the confirmation UI.
pub fn[U : AuthUser] MagicLinkFlow::routes(
  self : MagicLinkFlow[U],
  url_prefix~ : String = "/auth/email/",
) -> @moonback.Module {
  let prefix = if url_prefix.has_suffix("/") {
    url_prefix
  } else {
    "\{url_prefix}/"
  }
  @moonback.Module(ctx => {
    ctx.post(
      "\{prefix}login",
      self.csrf.apply((req, res) => self.request_link(req, res)),
    )
    ctx.post(
      "\{prefix}confirm",
      self.csrf.apply((req, res) => self.confirm_link(req, res)),
    )
  })
}

///|
let magic_link_browser_key = "_auth_magic_link_browser"

///|
async fn[U] MagicLinkFlow::request_link(
  self : MagicLinkFlow[U],
  req : @moonback.Request,
  res : @moonback.Responder,
) -> Unit {
  guard @sessions.get_session(req) is Some(session) else { raise NoSession }
  let fields = read_form_fields(req)
  guard fields.get("email").bind(normalize_magic_link_email) is Some(email) else {
    return res.send_json({ "error": "valid email required." }, status=400)
  }
  guard (self.allow_request)(req, email) else {
    return res.send_json({ "error": "too many requests." }, status=429)
  }
  let browser_nonce = match session[magic_link_browser_key] {
    Some(String(nonce)) => nonce
    _ => {
      let nonce = @oauth2.generate_token()
      session[magic_link_browser_key] = Json(nonce)
      nonce
    }
  }
  let bound_user_id = self.auth.find_email(email).map(cred => cred.user_id)
  guard bound_user_id is Some(_) || self.create_user is Some(_) else {
    return res.send_void(status=202)
  }
  let token = @oauth2.generate_token()
  let next = (match fields.get("next") {
    Some(value) => Some(value)
    None => req.query().get("next")
  }).filter(value => is_safe_next(value))
  self.token_store.save({
    token_hash: magic_link_hash(token),
    email,
    browser_nonce,
    expires_at: now_ms() + self.expires_in,
    next,
    bound_user_id,
  })
  (self.send_link)(email, "\{self.confirmation_url}?token=\{token}")
  res.send_void(status=202)
}

///|
async fn[U : AuthUser] MagicLinkFlow::confirm_link(
  self : MagicLinkFlow[U],
  req : @moonback.Request,
  res : @moonback.Responder,
) -> Unit {
  guard @sessions.get_session(req) is Some(session) else { raise NoSession }
  let fields = read_form_fields(req)
  guard fields.get("token") is Some(token) &&
    token.length() == 43 &&
    session[magic_link_browser_key] is Some(String(nonce)) &&
    self.token_store.consume(magic_link_hash(token), nonce, now_ms())
    is Some(challenge) else {
    return res.send_json({ "error": "invalid or expired link." }, status=401)
  }
  guard self.resolve_email(challenge) is Some(credential) &&
    (self.session_auth.login_by_id(req, credential.user_id) catch {
      UserInactive => false
      err => raise err
    }) else {
    return res.send_json({ "error": "account unavailable." }, status=403)
  }
  self.auth.mark_used(credential) catch {
    error =>
      @slog.warn(
        "email credential usage stamp failed",
        category="moondark.auth",
        attrs=({ "error": error.to_string() } : Json),
      )
  }
  match challenge.next {
    Some(next) if is_safe_next(next) =>
      res.send_void(status=303, headers={
        "location": next,
        "cache-control": "no-store",
      })
    _ =>
      res.send_json({ "id": credential.user_id }, headers={
        "cache-control": "no-store",
      })
  }
}

///|
async fn[U : AuthUser] MagicLinkFlow::resolve_email(
  self : MagicLinkFlow[U],
  challenge : MagicLinkChallenge,
) -> CredentialModel? {
  let existing = self.auth.find_email(challenge.email)
  if challenge.bound_user_id is Some(user_id) {
    return existing.filter(credential => credential.user_id == user_id)
  }
  if existing is Some(_) {
    return existing
  }
  guard self.create_user is Some(create_user) &&
    create_user(challenge.email) is Some(user) &&
    user.is_active() else {
    return None
  }
  self.auth.bind_email(user.id(), email=challenge.email) catch {
    IdentifierTaken(_, _, _) => return None
    err => raise err
  }
  self.auth
  .find_email(challenge.email)
  .filter(credential => credential.user_id == user.id())
}

///|
fn magic_link_hash(token : String) -> String {
  @crypto.bytes_to_hex_string(@crypto.sha256(@utf8.encode(token)))
}

///|
fn valid_magic_link_origin(origin : String) -> Bool {
  guard origin.has_prefix("https://") else { return false }
  let authority = origin[8:]
  !authority.is_empty() &&
  authority
  .iter()
  .all(c => {
    c is ('a'..<='z' | 'A'..<='Z' | '0'..<='9') ||
    c is ('.' | '-' | ':' | '[' | ']')
  })
}

///|
fn normalize_magic_link_email(email : String) -> String? {
  let email = email.trim()
  guard email.length() <= 254 &&
    email.split("@").collect() is [mailbox, domain] &&
    !mailbox.is_empty() &&
    mailbox.length() <= 64 &&
    !mailbox.has_prefix(".") &&
    !mailbox.has_suffix(".") &&
    !mailbox.contains("..") &&
    mailbox
    .iter()
    .all(c => {
      c is ('a'..<='z' | 'A'..<='Z' | '0'..<='9') ||
      ".!#$%&'*+-/=?^_`{|}~".contains(c.to_string())
    }) &&
    !domain.is_empty() else {
    return None
  }
  for label in domain.split(".") {
    guard !label.is_empty() &&
      label.length() <= 63 &&
      !label.has_prefix("-") &&
      !label.has_suffix("-") &&
      label
      .iter()
      .all(c => c is ('a'..<='z' | 'A'..<='Z' | '0'..<='9') || c == '-') else {
      return None
    }
  }
  Some("\{mailbox}@\{domain.to_lower()}")
}

///|
/// Bind an already verified mailbox. Rebinding it to the same user succeeds.
/// Raises InvalidEmail for unsupported addresses or IdentifierTaken when the
/// address is owned by another user. Only call after verifying mailbox control.
pub async fn Auth::bind_email(
  self : Auth,
  user_id : String,
  email~ : String,
) -> Unit {
  guard normalize_magic_link_email(email) is Some(identifier) else {
    raise InvalidEmail
  }
  if self.store.add_credential({
      user_id,
      kind: Email,
      provider: "",
      identifier,
      secret: "",
      verified: true,
      created_at: now_ms(),
      last_used_at: 0,
    }) {
    return
  }
  guard self.find_email(identifier) is Some(cred) && cred.user_id == user_id else {
    raise IdentifierTaken(Email, "", identifier)
  }
}

///|
async fn Auth::find_email(self : Auth, identifier : String) -> CredentialModel? {
  self.store
  .find_credential(Email, "", identifier)
  .filter(cred => cred.verified)
}
