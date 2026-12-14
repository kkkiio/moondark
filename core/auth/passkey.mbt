///|
/// Invalid relying party settings or challenge lifetime.
#derive(Debug)
pub(all) suberror PasskeyError {
  InvalidPasskeyConfig
}

///|
/// WebAuthn registration for existing users and discoverable passkey login.
pub struct PasskeyFlow[U] {
  credentials : &CredentialStore
  session_auth : SessionAuth[U]
  challenges : &PasskeyChallengeStore
  origin : String
  rp_id : String
  rp_name : String
  user_handle_key : Bytes
  user_name : (U) -> String
  expires_in : Int32
  csrf : @moonback.Middleware
}

///|
/// Configure a WebAuthn relying party. Use the exact HTTPS origin of the app
/// (HTTP localhost is also supported). rp_id is the host or a parent domain.
/// The stable 32-byte or longer user_handle_key makes opaque WebAuthn user
/// handles. user_name supplies the label users see in their authenticator.
/// Challenges expire after expires_in milliseconds, defaulting to five minutes.
pub fn[U] PasskeyFlow::PasskeyFlow(
  credentials~ : &CredentialStore,
  session_auth~ : SessionAuth[U],
  challenges~ : &PasskeyChallengeStore,
  origin~ : String,
  rp_id~ : String,
  rp_name~ : String,
  user_handle_key~ : Bytes,
  user_name~ : (U) -> String,
  expires_in~ : Int32 = 300_000,
) -> PasskeyFlow[U] raise {
  guard passkey_rp_matches_origin(origin, rp_id) &&
    !rp_name.trim().is_empty() &&
    user_handle_key.length() >= 32 &&
    expires_in > 0 else {
    raise InvalidPasskeyConfig
  }
  {
    credentials,
    session_auth,
    challenges,
    origin,
    rp_id,
    rp_name,
    user_handle_key,
    user_name,
    expires_in,
    csrf: @csrf.middleware(),
  }
}

///|
/// Mount POST register/options, register/verify, login/options and login/verify.
/// Install the session and SessionAuth middleware before mounting this module.
pub fn[U : AuthUser] PasskeyFlow::routes(
  self : PasskeyFlow[U],
  url_prefix~ : String = "/auth/passkey/",
) -> @moonback.Module {
  let prefix = if url_prefix.has_suffix("/") {
    url_prefix
  } else {
    "\{url_prefix}/"
  }
  @moonback.Module(ctx => {
    ctx.post(
      "\{prefix}register/options",
      self.csrf.apply((req, res) => self.registration_options(req, res)),
    )
    ctx.post(
      "\{prefix}register/verify",
      self.csrf.apply((req, res) => self.register(req, res)),
    )
    ctx.post(
      "\{prefix}login/options",
      self.csrf.apply((req, res) => self.login_options(req, res)),
    )
    ctx.post(
      "\{prefix}login/verify",
      self.csrf.apply((req, res) => self.authenticate(req, res)),
    )
  })
}

///|
let passkey_browser_nonce = "_auth_passkey_browser"

///|
fn[U] PasskeyFlow::challenge_context(
  self : PasskeyFlow[U],
  nonce : String,
  user_id : String?,
) -> PasskeyChallengeContext {
  { browser_nonce: nonce, rp_id: self.rp_id, origin: self.origin, user_id, }
}

///|
async fn[U] PasskeyFlow::issue_challenge(
  self : PasskeyFlow[U],
  req : @moonback.Request,
  user_id : String?,
) -> String {
  guard @sessions.get_session(req) is Some(session) else { raise NoSession }
  let nonce = match session[passkey_browser_nonce] {
    Some(String(value)) => value
    _ => {
      let value = @oauth2.generate_token()
      session[passkey_browser_nonce] = Json(value)
      value
    }
  }
  let value = @oauth2.generate_token()
  self.challenges.save({
    value,
    context: self.challenge_context(nonce, user_id),
    expires_at: now_ms() + self.expires_in.to_int64(),
  })
  value
}

///|
async fn[U : AuthUser] PasskeyFlow::registration_options(
  self : PasskeyFlow[U],
  req : @moonback.Request,
  res : @moonback.Responder,
) -> Unit {
  guard self.session_auth.get_user(req) is Some(user) else {
    return res.send_json({ "error": "authentication required." }, status=401)
  }
  let user_id = user.id()
  let excluded : Array[Json] = []
  for credential in self.credentials.credentials_of(user_id) {
    if credential.kind is Passkey &&
      decode_stored_passkey(credential) is Some(stored) &&
      stored.rp_id == self.rp_id {
      excluded.push({ "type": "public-key", "id": stored.credential_id })
    }
  }
  let challenge = self.issue_challenge(req, Some(user_id))
  let name = (self.user_name)(user)
  res.send_json(
    {
      "challenge": challenge,
      "rp": { "id": self.rp_id, "name": self.rp_name },
      "user": {
        "id": self.user_handle(user_id),
        "name": name,
        "displayName": name,
      },
      "pubKeyCredParams": [{ "type": "public-key", "alg": -7 }],
      "authenticatorSelection": {
        "residentKey": "required",
        "requireResidentKey": true,
        "userVerification": "required",
      },
      "attestation": "none",
      "timeout": self.expires_in,
      "excludeCredentials": Json::array(excluded),
    },
    headers={ "cache-control": "no-store" },
  )
}

///|
async fn[U : AuthUser] PasskeyFlow::register(
  self : PasskeyFlow[U],
  req : @moonback.Request,
  res : @moonback.Responder,
) -> Unit {
  guard self.session_auth.get_user(req) is Some(user) else {
    return res.send_json({ "error": "authentication required." }, status=401)
  }
  let body = passkey_request_body(req)
  let response = parse_passkey_response(body, self.origin, "webauthn.create") catch {
    _ =>
      return res.send_json(
        { "error": "invalid passkey registration." },
        status=400,
      )
  }
  let user_id = user.id()
  guard self.consume_challenge(req, response.challenge, Some(user_id)) else {
    return res.send_json(
      { "error": "invalid or expired passkey challenge." },
      status=400,
    )
  }
  let stored = verify_passkey_registration(
    response,
    self.rp_id,
    self.user_handle(user_id),
  ) catch {
    _ =>
      return res.send_json(
        { "error": "invalid passkey registration." },
        status=400,
      )
  }
  guard self.credentials.add_credential({
    user_id,
    kind: Passkey,
    provider: "",
    identifier: passkey_identifier(self.rp_id, response.id),
    secret: ToJson::to_json(stored).stringify(),
    verified: true,
    created_at: now_ms(),
    last_used_at: 0,
  }) else {
    return res.send_json({ "error": "passkey already registered." }, status=409)
  }
  res.send_json({ "id": response.id }, status=201, headers={
    "cache-control": "no-store",
  })
}

///|
async fn[U] PasskeyFlow::login_options(
  self : PasskeyFlow[U],
  req : @moonback.Request,
  res : @moonback.Responder,
) -> Unit {
  res.send_json(
    {
      "challenge": self.issue_challenge(req, None),
      "rpId": self.rp_id,
      "userVerification": "required",
      "timeout": self.expires_in,
    },
    headers={ "cache-control": "no-store" },
  )
}

///|
async fn[U : AuthUser] PasskeyFlow::authenticate(
  self : PasskeyFlow[U],
  req : @moonback.Request,
  res : @moonback.Responder,
) -> Unit {
  let body = passkey_request_body(req)
  let response = parse_passkey_response(body, self.origin, "webauthn.get") catch {
    _ => return reject_passkey_login(res)
  }
  guard self.consume_challenge(req, response.challenge, None) &&
    self.credentials.find_credential(
      Passkey,
      "",
      passkey_identifier(self.rp_id, response.id),
    )
    is Some(credential) &&
    credential.verified &&
    decode_stored_passkey(credential) is Some(stored) &&
    stored.rp_id == self.rp_id &&
    stored.credential_id == response.id else {
    return reject_passkey_login(res)
  }
  let sign_count = verify_passkey_assertion(response, stored) catch {
    _ => return reject_passkey_login(res)
  }
  let updated : StoredPasskey = { ..stored, sign_count, }
  guard (self.session_auth.load_user)(credential.user_id) is Some(user) &&
    user.is_active() &&
    self.credentials.update_credential(
      credential.kind,
      credential.provider,
      credential.identifier,
      secret=ToJson::to_json(updated).stringify(),
      last_used_at=now_ms(),
      expected=credential,
    ) else {
    return reject_passkey_login(res)
  }
  self.session_auth.login(req, user)
  res.send_json({ "id": credential.user_id }, headers={
    "cache-control": "no-store",
  })
}

///|
async fn[U] PasskeyFlow::consume_challenge(
  self : PasskeyFlow[U],
  req : @moonback.Request,
  challenge : String,
  user_id : String?,
) -> Bool {
  guard @sessions.get_session(req) is Some(session) else { raise NoSession }
  guard session[passkey_browser_nonce] is Some(String(nonce)) else {
    return false
  }
  self.challenges.consume(
    challenge,
    self.challenge_context(nonce, user_id),
    now_ms(),
  )
}

///|
fn[U] PasskeyFlow::user_handle(
  self : PasskeyFlow[U],
  user_id : String,
) -> String {
  let message = @utf8.encode(
    "moondark/passkey\u0000\{self.rp_id}\u0000\{user_id}",
  )
  passkey_encode(
    @crypto.hmac(@crypto.SHA256::new(), self.user_handle_key[:], message[:]).unsafe_reinterpret_as_bytes(),
  )
}

///|
fn passkey_identifier(rp_id : String, id : String) -> String {
  let scoped_id = @utf8.encode("\{rp_id}\u0000\{id}")
  @crypto.bytes_to_hex_string(@crypto.sha256(scoped_id))
}

///|
fn decode_stored_passkey(credential : CredentialModel) -> StoredPasskey? {
  let data = @json.parse(credential.secret) catch { _ => return None }
  Some(@json.from_json(data)) catch {
    _ => None
  }
}

///|
async fn passkey_request_body(req : @moonback.Request) -> Json {
  let reader : &@io.Reader = req.body.reader()
  let buffer = Buffer()
  let mut remaining = 16_384
  while reader.read_some(max_len=remaining + 1) is Some(bytes) {
    remaining -= bytes.length()
    if remaining < 0 {
      return Json::null()
    }
    buffer.write_bytesview(bytes[:])
  }
  @json.parse(@utf8.decode(buffer.to_bytes())) catch {
    _ => Json::null()
  }
}

///|
async fn reject_passkey_login(res : @moonback.Responder) -> Unit {
  res.send_json({ "error": "invalid passkey login." }, status=401)
}

///|
fn passkey_rp_matches_origin(origin : String, rp_id : String) -> Bool {
  let authority = if origin.has_prefix("https://") {
    origin[8:]
  } else if origin.has_prefix("http://localhost") && rp_id == "localhost" {
    origin[7:]
  } else {
    return false
  }
  let parts = authority.split(":").collect()
  let host = match parts {
    [host] => host
    [host, port] => {
      guard port.length() > 0 &&
        port.length() <= 5 &&
        port.iter().all(c => c is ('0'..<='9')) else {
        return false
      }
      let value = @string.parse_int(port) catch { _ => return false }
      guard value > 0 && value <= 65535 else { return false }
      host
    }
    _ => return false
  }
  guard rp_id.length() <= 253 &&
    !rp_id.is_empty() &&
    host.length() <= 253 &&
    (host == rp_id || (rp_id != "localhost" && host.has_suffix(".\{rp_id}"))) else {
    return false
  }
  host
  .split(".")
  .all(label => {
    !label.is_empty() &&
    label.length() <= 63 &&
    !label.has_prefix("-") &&
    !label.has_suffix("-") &&
    label.iter().all(c => c is ('a'..<='z' | '0'..<='9' | '-'))
  })
}
