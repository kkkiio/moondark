///|
priv struct TestMagicLinkStore {
  challenges : Map[String, @auth.MagicLinkChallenge]
}

///|
impl @auth.MagicLinkStore for TestMagicLinkStore with fn save(self, challenge) {
  guard !self.challenges.contains(challenge.token_hash) else {
    fail("duplicate challenge")
  }
  self.challenges[challenge.token_hash] = challenge
}

///|
impl @auth.MagicLinkStore for TestMagicLinkStore with fn consume(
  self,
  token_hash,
  browser_nonce,
  now_ms,
) {
  guard self.challenges.get(token_hash) is Some(challenge) &&
    challenge.browser_nonce == browser_nonce &&
    challenge.expires_at > now_ms else {
    return None
  }
  self.challenges.remove(token_hash)
  Some(challenge)
}

///|
priv struct MagicLinkUser {
  id : String
  active : Bool
}

///|
impl @auth.AuthUser for MagicLinkUser with fn id(self) {
  self.id
}

///|
impl @auth.AuthUser for MagicLinkUser with fn is_active(self) {
  self.active
}

///|
extenum @moonback.TypedBox += {
  MagicLinkUserBox(MagicLinkUser?)
}

///|
let magic_link_user_key : @moonback.TypedKey[MagicLinkUser?] = @moonback.TypedKey(
  box=u => MagicLinkUserBox(u),
  unbox=b => if b is MagicLinkUserBox(u) { Some(u) } else { None },
)

///|
async test "magic link signup, browser binding, replay, and revoked credentials" {
  let tokens : TestMagicLinkStore = { challenges: Map([]), }
  let credentials = @auth.MemoryCredentialStore()
  let auth = @auth.Auth(credentials)
  let users : Map[String, MagicLinkUser] = Map([])
  let mail : Array[String] = []
  let session_auth = @auth.SessionAuth(key=magic_link_user_key, load_user=id => {
    users.get(id)
  })
  let flow = @auth.MagicLinkFlow(
    auth~,
    session_auth~,
    token_store=tokens,
    public_origin="https://example.test",
    send_link=(address, url) => {
      assert_eq(address, "Alice@example.test")
      mail.push(url)
    },
    allow_request=(_, _) => true,
    create_user=address => {
      assert_true(users.is_empty())
      let user : MagicLinkUser = { id: address, active: true, }
      users[user.id] = user
      Some(user)
    },
  )
  let app = @moonback.App(ctx => {
    ctx.add_middleware(@sessions.middleware(@sessions.MemorySessionStore()))
    ctx.add_middleware(session_auth.middleware())
    ctx.use_(flow.routes())
    ctx.get(
      "/me",
      session_auth.login_required(
        (_req, res, user) => res.send_text(user.id),
        login_url=None,
      ),
    )
  })
  defer app.close()
  @async.with_task_group(group => {
    let server = @moonback.listen(port=0)
    defer server.close()
    let serving = group.spawn(() => app.serve(server))
    let base = "http://127.0.0.1:\{server.addr.port()}"
    let start = "\{base}/auth/email/login"
    let confirm = "\{base}/auth/email/confirm"
    let (issued, _) = @http.post(
      start,
      "email=Alice%40EXAMPLE.test&next=%2Fme",
      headers={ "content-type": "application/x-www-form-urlencoded" },
    )
    assert_eq(issued.code, 202)
    assert_true(users.is_empty())
    guard issued.cookies is [anonymous_cookie] else {
      fail("expected browser binding")
    }
    guard mail[0].split("?token=").collect() is [page, token] else {
      fail("expected token")
    }
    assert_eq(page, "https://example.test/login/confirm")
    let token = token.to_owned()
    assert_false(tokens.challenges.contains(token))
    let body = "token=\{token}"
    let (scan, _) = @http.get("\{confirm}?token=\{token}")
    assert_true(scan.code == 404 || scan.code == 405)
    let (wrong_browser, _) = @http.post(confirm, body)
    assert_eq(wrong_browser.code, 401)
    let browser = "sessionid=\{anonymous_cookie.value}"
    let (cross_site, _) = @http.post(confirm, body, headers={
      "cookie": browser,
      "sec-fetch-site": "cross-site",
    })
    assert_eq(cross_site.code, 403)
    let first = group.spawn(() => {
      @http.post(confirm, body, headers={ "cookie": browser })
    })
    let second = group.spawn(() => {
      @http.post(confirm, body, headers={ "cookie": browser })
    })
    let (first, _) = first.wait()
    let (second, _) = second.wait()
    let (login, rejected) = if first.code == 303 {
      (first, second)
    } else {
      (second, first)
    }
    assert_eq(login.code, 303)
    assert_eq(rejected.code, 401)
    assert_eq(login.headers.get("location"), Some("/me"))
    guard login.cookies is [signed_in] else { fail("expected login cookie") }
    assert_true(signed_in.value != anonymous_cookie.value)
    let browser = "sessionid=\{signed_in.value}"
    let (_, me) = @http.get("\{base}/me", headers={ "cookie": browser })
    assert_eq(me.text(), "Alice@example.test")
    guard credentials.find_credential(Email, "", "Alice@example.test")
      is Some(binding) else {
      fail("expected email credential")
    }
    assert_true(binding.last_used_at > 0)
    let (replay, _) = @http.post(confirm, body, headers={ "cookie": browser })
    assert_eq(replay.code, 401)
    let (resend, _) = @http.post(start, "email=Alice%40example.test", headers={
      "cookie": browser,
    })
    assert_eq(resend.code, 202)
    assert_true(credentials.remove_credential(Email, "", "Alice@example.test"))
    let revoked = mail[1].split("?token=").collect()[1]
    let (denied, _) = @http.post(confirm, "token=\{revoked}", headers={
      "cookie": browser,
    })
    assert_eq(denied.code, 403)
    let (expired_request, _) = @http.post(start, "email=Alice%40example.test", headers={
      "cookie": browser,
    })
    assert_eq(expired_request.code, 202)
    guard tokens.challenges.values().collect() is [expiring] else {
      fail("expected one pending challenge")
    }
    tokens.challenges[expiring.token_hash] = { ..expiring, expires_at: 0, }
    let expired = mail[2].split("?token=").collect()[1]
    let (expired_response, _) = @http.post(confirm, "token=\{expired}", headers={
      "cookie": browser,
    })
    assert_eq(expired_response.code, 401)
    serving.cancel()
  })
}

///|
async test "magic link login-only routes hide unknown addresses and accept JSON" {
  let auth = @auth.Auth(@auth.MemoryCredentialStore())
  auth.bind_email("alice", email="alice@EXAMPLE.test")
  let tokens : TestMagicLinkStore = { challenges: Map([]), }
  let mail : Array[String] = []
  let session_auth = @auth.SessionAuth(key=magic_link_user_key, load_user=id => {
    if id == "alice" {
      Some({ id, active: true, })
    } else {
      None
    }
  })
  let flow = @auth.MagicLinkFlow(
    auth~,
    session_auth~,
    token_store=tokens,
    public_origin="https://example.test",
    confirmation_path="/custom/confirm",
    send_link=(_, url) => mail.push(url),
    allow_request=(_, email) => email != "blocked@example.test",
  )
  let app = @moonback.App(ctx => {
    ctx.add_middleware(@sessions.middleware(@sessions.MemorySessionStore()))
    ctx.use_(flow.routes())
  })
  defer app.close()
  @async.with_task_group(group => {
    let server = @moonback.listen(port=0)
    defer server.close()
    let serving = group.spawn(() => app.serve(server))
    let base = "http://127.0.0.1:\{server.addr.port()}/auth/email"
    let headers : Map[@http.CaseInsensitiveString, String] = {
      "content-type": "application/json",
    }
    let (unknown, _) = @http.post(
      "\{base}/login",
      Json::object({ "email": "unknown@example.test" }).stringify(),
      headers~,
    )
    assert_eq(unknown.code, 202)
    guard unknown.cookies is [unknown_cookie] else {
      fail("expected the same session cookie behavior for an unknown address")
    }
    assert_eq(unknown_cookie.name, "sessionid")
    assert_true(mail.is_empty())
    let (blocked, _) = @http.post(
      "\{base}/login",
      Json::object({ "email": "blocked@example.test" }).stringify(),
      headers~,
    )
    assert_eq(blocked.code, 429)
    let (issued, _) = @http.post(
      "\{base}/login",
      Json::object({ "email": "alice@example.test", "next": "//evil.test" }).stringify(),
      headers~,
    )
    assert_eq(issued.code, 202)
    guard issued.cookies is [cookie] else { fail("expected session cookie") }
    guard mail[0].split("?token=").collect() is [page, token] else {
      fail("expected token")
    }
    assert_eq(page, "https://example.test/custom/confirm")
    let (confirmed, body) = @http.post(
      "\{base}/confirm",
      Json::object({ "token": token.to_owned() }).stringify(),
      headers={
        "content-type": "application/json",
        "cookie": "sessionid=\{cookie.value}",
      },
    )
    assert_eq(confirmed.code, 200)
    assert_eq(body.json(), Json::object({ "id": "alice" }))
    serving.cancel()
  })
}
