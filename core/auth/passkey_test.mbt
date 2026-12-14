///|
priv struct TestPasskeyUser {
  id : String
}

///|
impl @auth.AuthUser for TestPasskeyUser with fn id(self) {
  self.id
}

///|
impl @auth.AuthUser for TestPasskeyUser with fn is_active(_self) {
  true
}

///|
extenum @moonback.TypedBox += {
  TestPasskeyUserBox(TestPasskeyUser?)
}

///|
let passkey_test_user_key : @moonback.TypedKey[TestPasskeyUser?] = @moonback.TypedKey(
  box=u => TestPasskeyUserBox(u),
  unbox=b => if b is TestPasskeyUserBox(u) { Some(u) } else { None },
)

///|
fn test_passkey_b64(bytes : Bytes) -> String {
  @base64.encode(bytes[:], url_safe=true).trim_end(chars="=").to_owned()
}

///|
fn test_passkey_client_data(
  challenge : String,
  mode : String,
  origin~ : String = "https://example.test",
) -> Bytes {
  @utf8.encode(
    Json::object({
      "challenge": challenge,
      "type": mode,
      "origin": origin,
      "crossOrigin": false,
    }).stringify(),
  )
}

///|
fn test_authenticator_data(
  flags : Byte,
  count : Byte,
  rp_id~ : String = "example.test",
) -> Bytes {
  @crypto.sha256(@utf8.encode(rp_id)).unsafe_reinterpret_as_bytes() +
  Bytes::from_array([flags, b'\x00', b'\x00', b'\x00', count])
}

///|
fn test_passkey_registration(
  key : @ecdsa.PrivateKey,
  challenge : String,
) -> Json {
  let id = b"test-credential"
  let (x, y) = key.public().xy()
  let cose = @cbor.encode(
    Map([
      (Int(1L), Int(2L)),
      (Int(3L), Int(-7L)),
      (Int(-1L), Int(1L)),
      (Int(-2L), Bytes(x)),
      (Int(-3L), Bytes(y)),
    ]),
  )
  let data = test_authenticator_data(b'\x45', b'\x00') +
    Bytes::make(16, b'\x00') +
    Bytes::from_array([b'\x00', id.length().to_byte()]) +
    id +
    cose
  let attestation = @cbor.encode(
    Map([
      (Text("fmt"), Text("none")),
      (Text("attStmt"), Map([])),
      (Text("authData"), Bytes(data)),
    ]),
  )
  {
    "id": test_passkey_b64(id),
    "rawId": test_passkey_b64(id),
    "type": "public-key",
    "response": {
      "clientDataJSON": test_passkey_b64(
        test_passkey_client_data(challenge, "webauthn.create"),
      ),
      "attestationObject": test_passkey_b64(attestation),
    },
  }
}

///|
fn test_passkey_assertion(
  key : @ecdsa.PrivateKey,
  challenge : String,
  handle : String,
  count~ : Byte = b'\x01',
  origin~ : String = "https://example.test",
  rp_id~ : String = "example.test",
  flags~ : Byte = b'\x05',
) -> Json {
  let id = test_passkey_b64(b"test-credential")
  let client = test_passkey_client_data(challenge, "webauthn.get", origin~)
  let data = test_authenticator_data(flags, count, rp_id~)
  let signed = data + @crypto.sha256(client).unsafe_reinterpret_as_bytes()
  let raw = key.sign(signed[:])
  let signature = @asn1.sequence([
    @asn1.integer(raw[0:32].to_owned()),
    @asn1.integer(raw[32:64].to_owned()),
  ])
  {
    "id": id,
    "rawId": id,
    "type": "public-key",
    "response": {
      "clientDataJSON": test_passkey_b64(client),
      "authenticatorData": test_passkey_b64(data),
      "signature": test_passkey_b64(signature),
      "userHandle": handle,
    },
  }
}

///|
fn test_passkey_field(body : Json, name : String) -> String raise {
  guard body is Object(fields) && fields.get(name) is Some(String(value)) else {
    fail("missing WebAuthn field: \{name}")
  }
  value
}

///|
fn test_passkey_cookie(response : @http.Response) -> String raise {
  guard response.cookies is [cookie] else { fail("expected a session cookie") }
  "sessionid=\{cookie.value}"
}

///|
async fn test_passkey_options(url : String, cookie : String) -> Json {
  let (response, body) = @http.post(url, "", headers={ "cookie": cookie })
  assert_eq(response.code, 200)
  assert_eq(response.headers.get("cache-control"), Some("no-store"))
  body.json()
}

///|
async test "passkey endpoints register and verify ES256 credentials" {
  let store = @auth.MemoryCredentialStore()
  let auth = @auth.Auth(store, bcrypt_cost=4)
  auth.set_password("alice", identifier="alice", password="test-password")
  let session_auth = @auth.SessionAuth(key=passkey_test_user_key, load_user=id => {
    if id == "alice" {
      Some({ id, })
    } else {
      None
    }
  })
  let flow = @auth.PasskeyFlow(
    credentials=store,
    session_auth~,
    challenges=@auth.MemoryPasskeyChallengeStore(),
    origin="https://example.test",
    rp_id="example.test",
    rp_name="Example",
    user_handle_key=Bytes::make(32, b'\x17'),
    user_name=user => user.id,
  )
  let app = @moonback.App(ctx => {
    ctx.add_middleware(@sessions.middleware(@sessions.MemorySessionStore()))
    ctx.add_middleware(session_auth.middleware())
    ctx.use_(session_auth.routes(auth~))
    ctx.use_(flow.routes())
    ctx.get(
      "/me",
      session_auth.login_required(
        (_, res, user) => res.send_text(user.id),
        login_url=None,
      ),
    )
  })
  defer app.close()
  let key = @ecdsa.PrivateKey::new(Bytes::make(32, b'\x01')[:])
  let wrong_key = @ecdsa.PrivateKey::new(Bytes::make(32, b'\x02')[:])
  @async.with_task_group(group => {
    let server = @moonback.listen(port=0)
    defer server.close()
    let serving = group.spawn(() => app.serve(server))
    let base = "http://127.0.0.1:\{server.addr.port()}"
    let passkey = "\{base}/auth/passkey"
    let registration_url = "\{passkey}/register/options"
    let (denied, _) = @http.post(registration_url, "")
    assert_eq(denied.code, 401)
    let (password, _) = @http.post(
      "\{base}/auth/login",
      "identifier=alice&password=test-password",
    )
    assert_eq(password.code, 200)
    let enrolled_browser = test_passkey_cookie(password)
    let options = test_passkey_options(registration_url, enrolled_browser)
    guard options is Object(fields) && fields.get("user") is Some(user) else {
      fail("expected WebAuthn user")
    }
    let handle = test_passkey_field(user, "id")
    assert_true(handle != "alice")
    let challenge = test_passkey_field(options, "challenge")
    let enrollment = test_passkey_registration(key, challenge).stringify()
    let (enrolled, _) = @http.post("\{passkey}/register/verify", enrollment, headers={
      "cookie": enrolled_browser,
    })
    assert_eq(enrolled.code, 201)
    let (duplicate, _) = @http.post("\{passkey}/register/verify", enrollment, headers={
      "cookie": enrolled_browser,
    })
    assert_eq(duplicate.code, 400)
    let options = test_passkey_options(registration_url, enrolled_browser)
    guard options is Object(fields) &&
      fields.get("excludeCredentials") is Some(Array(ids)) else {
      fail("expected exclusion list")
    }
    assert_eq(ids.length(), 1)
    let (start, options) = @http.post("\{passkey}/login/options", "")
    let browser = test_passkey_cookie(start)
    let challenge = test_passkey_field(options.json(), "challenge")
    let login_url = "\{passkey}/login/verify"
    let proof = test_passkey_assertion(key, challenge, handle).stringify()
    let (wrong_browser, _) = @http.post(login_url, proof)
    assert_eq(wrong_browser.code, 401)
    let wrong_origin = test_passkey_assertion(
      key,
      challenge,
      handle,
      origin="https://elsewhere.test",
    )
    let (origin_denied, _) = @http.post(login_url, wrong_origin.stringify(), headers={
      "cookie": browser,
    })
    assert_eq(origin_denied.code, 401)
    let (signed_in, body) = @http.post(login_url, proof, headers={
      "cookie": browser,
    })
    assert_eq(signed_in.code, 200)
    assert_eq(test_passkey_field(body.json(), "id"), "alice")
    let active_cookie = test_passkey_cookie(signed_in)
    assert_true(active_cookie != browser)
    let (_, me) = @http.get("\{base}/me", headers={ "cookie": active_cookie })
    assert_eq(me.text(), "alice")
    let (replay, _) = @http.post(login_url, proof, headers={
      "cookie": active_cookie,
    })
    assert_eq(replay.code, 401)
    for variant in ["signature", "counter", "rp", "user_handle", "uv"] {
      let options = test_passkey_options(
        "\{passkey}/login/options",
        active_cookie,
      )
      let challenge = test_passkey_field(options, "challenge")
      let invalid = match variant {
        "signature" =>
          test_passkey_assertion(wrong_key, challenge, handle, count=b'\x02')
        "rp" =>
          test_passkey_assertion(
            key,
            challenge,
            handle,
            count=b'\x02',
            rp_id="elsewhere.test",
          )
        "user_handle" =>
          test_passkey_assertion(key, challenge, "wrong", count=b'\x02')
        "uv" =>
          test_passkey_assertion(
            key,
            challenge,
            handle,
            count=b'\x02',
            flags=b'\x01',
          )
        _ => test_passkey_assertion(key, challenge, handle)
      }
      let (rejected, _) = @http.post(login_url, invalid.stringify(), headers={
        "cookie": active_cookie,
      })
      assert_eq(rejected.code, 401)
    }
    guard store
      .credentials_of("alice")
      .filter(credential => credential.kind == Passkey)
      is [credential] else {
      fail("expected persisted passkey")
    }
    assert_true(credential.last_used_at > 0)
    assert_true(store.remove_credential(Passkey, "", credential.identifier))
    let options = test_passkey_options(
      "\{passkey}/login/options",
      active_cookie,
    )
    let revoked = test_passkey_assertion(
      key,
      test_passkey_field(options, "challenge"),
      handle,
      count=b'\x02',
    )
    let (rejected, _) = @http.post(login_url, revoked.stringify(), headers={
      "cookie": active_cookie,
    })
    assert_eq(rejected.code, 401)
    serving.cancel()
  })
}

///|
async test "passkey challenges expire and bind to their ceremony" {
  let store = @auth.MemoryPasskeyChallengeStore()
  let registration : @auth.PasskeyChallengeContext = {
    browser_nonce: "browser",
    rp_id: "example.test",
    origin: "https://example.test",
    user_id: Some("alice"),
  }
  let login : @auth.PasskeyChallengeContext = { ..registration, user_id: None, }
  let other_user : @auth.PasskeyChallengeContext = {
    ..registration,
    user_id: Some("bob"),
  }
  store.save({ value: "register", context: registration, expires_at: 200L, })
  store.save({ value: "login", context: login, expires_at: 100L, })
  assert_false(store.consume("register", login, 99L))
  assert_false(store.consume("register", other_user, 99L))
  assert_true(store.consume("register", registration, 99L))
  assert_false(store.consume("register", registration, 99L))
  assert_false(store.consume("login", login, 100L))
}
