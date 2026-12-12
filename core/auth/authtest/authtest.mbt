///|
/// Conformance suite for `@auth.CredentialStore` backends. Every
/// backend's tests call it with a store whose schema is already in
/// place (e.g. after applying the package's `schema.sql`). It only
/// touches the `authtest-u1`/`authtest-u2` user ids and cleans them
/// up before and after, so the table may hold other rows.
pub async fn check_credential_store(store : &@auth.CredentialStore) -> Unit {
  let u1 = "authtest-u1"
  let u2 = "authtest-u2"
  let password = @auth.CredentialModel::{
    user_id: u1,
    kind: @auth.Password,
    provider: "",
    identifier: "authtest-i1@example.com",
    secret: "hash1",
    verified: false,
    created_at: 1_700_000_000_000,
    last_used_at: 0,
  }
  let oauth = @auth.CredentialModel::{
    user_id: u1,
    kind: @auth.OAuth,
    provider: "github",
    identifier: "authtest-sub-1",
    secret: "{\"access_token\":\"t1\"}",
    verified: true,
    created_at: 1_700_000_000_100,
    last_used_at: 0,
  }
  let other = @auth.CredentialModel::{
    user_id: u2,
    kind: @auth.Password,
    provider: "",
    identifier: "authtest-i2@example.com",
    secret: "hash2",
    verified: true,
    created_at: 1_700_000_000_200,
    last_used_at: 1_700_000_000_300,
  }
  async fn cleanup() -> Unit {
    store.delete_credentials_of(u1)
    store.delete_credentials_of(u2)
  }

  cleanup()
  // Reads and writes on missing keys.
  assert_true(
    store.find_credential(@auth.Password, "", "authtest-i1@example.com") is None,
  )
  assert_false(
    store.update_credential(
      @auth.Password,
      "",
      "authtest-i1@example.com",
      secret="x",
    ),
    msg="update of unknown key",
  )
  assert_false(
    store.remove_credential(@auth.Password, "", "authtest-i1@example.com"),
    msg="remove of unknown key",
  )
  // add + find.
  assert_true(store.add_credential(password), msg="add on a free key")
  assert_false(store.add_credential(password), msg="add on a taken key")
  guard store.find_credential(@auth.Password, "", "authtest-i1@example.com")
    is Some(loaded) else {
    fail("added credential not found")
  }
  assert_eq(loaded.user_id, u1)
  assert_eq(loaded.kind, @auth.Password)
  assert_eq(loaded.provider, "")
  assert_eq(loaded.identifier, "authtest-i1@example.com")
  assert_eq(loaded.secret, "hash1")
  assert_eq(loaded.verified, false)
  assert_eq(loaded.created_at, 1_700_000_000_000)
  assert_eq(loaded.last_used_at, 0L)
  // credentials_of returns a user's credentials in creation order.
  assert_true(store.add_credential(oauth))
  assert_true(store.add_credential(other))
  let creds = store.credentials_of(u1)
  guard creds is [c1, c2] else {
    fail("credentials_of should return both u1 credentials")
  }
  assert_eq(c1.identifier, "authtest-i1@example.com")
  assert_eq(c2.identifier, "authtest-sub-1")
  // update writes only the supplied fields; the rest are preserved,
  // including the immutable user_id and created_at.
  assert_true(
    store.update_credential(
      @auth.Password,
      "",
      "authtest-i1@example.com",
      secret="hash1b",
    ),
    msg="update of known key",
  )
  guard store.find_credential(@auth.Password, "", "authtest-i1@example.com")
    is Some(updated) else {
    fail("updated credential not found")
  }
  assert_eq(updated.user_id, u1)
  assert_eq(updated.secret, "hash1b")
  assert_eq(updated.verified, false)
  assert_eq(updated.created_at, 1_700_000_000_000)
  assert_eq(updated.last_used_at, 0L)
  assert_true(
    store.update_credential(
      @auth.Password,
      "",
      "authtest-i1@example.com",
      verified=true,
      last_used_at=1_700_000_000_400,
    ),
  )
  guard store.find_credential(@auth.Password, "", "authtest-i1@example.com")
    is Some(updated) else {
    fail("updated credential not found")
  }
  assert_eq(updated.secret, "hash1b")
  assert_eq(updated.verified, true)
  assert_eq(updated.last_used_at, 1_700_000_000_400)
  // An update with no fields is a caller bug, not a no-op.
  try
    store.update_credential(@auth.Password, "", "authtest-i1@example.com")
  catch {
    @auth.NothingToUpdate => ()
    e => raise e
  } noraise {
    _ => fail("expected NothingToUpdate")
  }
  // remove by natural key.
  assert_true(
    store.remove_credential(@auth.Password, "", "authtest-i1@example.com"),
  )
  assert_true(
    store.find_credential(@auth.Password, "", "authtest-i1@example.com") is None,
  )
  // delete_credentials_of removes only that user's credentials.
  store.delete_credentials_of(u1)
  assert_true(store.credentials_of(u1) is [])
  guard store.find_credential(@auth.Password, "", "authtest-i2@example.com")
    is Some(remaining) else {
    fail("other user's credential must survive delete_credentials_of")
  }
  assert_eq(remaining.user_id, u2)
  assert_eq(remaining.last_used_at, 1_700_000_000_300)
  cleanup()
}

///|
/// Check conditional updates against a snapshot containing opaque stored text.
pub async fn check_conditional_credential_updates(
  store : &@auth.CredentialStore,
) -> Unit {
  let initial =
    #|{ "sign_count": 0, "public_key": "key" }
  let equivalent =
    #|{"public_key":"key","sign_count":0}
  let updated =
    #|{"public_key":"key","sign_count":3}
  let credential : @auth.CredentialModel = {
    user_id: "conditional-test-user",
    kind: Passkey,
    provider: "",
    identifier: "conditional-test-id",
    secret: initial,
    verified: true,
    created_at: 100L,
    last_used_at: 0L,
  }
  assert_true(store.add_credential(credential))
  guard store.find_credential(Passkey, "", credential.identifier)
    is Some(snapshot) else {
    fail("expected stored credential")
  }
  assert_eq(snapshot.secret, initial)
  assert_false(
    store.update_credential(
      Passkey,
      "",
      credential.identifier,
      secret=updated,
      expected={ ..snapshot, secret: equivalent, },
    ),
  )
  assert_false(
    store.update_credential(
      Passkey,
      "",
      credential.identifier,
      secret=updated,
      expected={ ..snapshot, identifier: "other-id", },
    ),
  )
  assert_true(
    store.update_credential(
      Passkey,
      "",
      credential.identifier,
      secret=updated,
      last_used_at=200L,
      expected=snapshot,
    ),
  )
  assert_false(
    store.update_credential(
      Passkey,
      "",
      credential.identifier,
      last_used_at=300L,
      expected=snapshot,
    ),
  )
  guard store.find_credential(Passkey, "", credential.identifier) is Some(saved) else {
    fail("expected updated credential")
  }
  assert_eq(saved.secret, updated)
  assert_eq(saved.last_used_at, 200L)
  assert_true(store.remove_credential(Passkey, "", credential.identifier))
  assert_false(
    store.update_credential(
      Passkey,
      "",
      credential.identifier,
      last_used_at=300L,
      expected=saved,
    ),
  )
}
