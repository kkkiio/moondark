///|
/// `@moondark_auth.CredentialStore` backed by a SQLite table, written in
/// SQLite's native SQL (`?` placeholders).
struct SqliteCredentialStore {
  db : @moondark_database.DB
  table : String
}

///|
/// `table` is the name of the credentials table, see `schema.sql` for
/// its schema. It is interpolated into SQL statements verbatim, so it
/// must be a trusted identifier.
pub fn SqliteCredentialStore::SqliteCredentialStore(
  db : @moondark_database.DB,
  table~ : String = "credentials",
) -> SqliteCredentialStore {
  SqliteCredentialStore::{ db, table, }
}

///|
/// Decode one row of `CREDENTIAL_COLUMNS` into a `CredentialModel`.
fn row_to_credential(
  row : @moondark_database.Row,
) -> @moondark_auth.CredentialModel raise {
  let user_id : String = row.get_name("user_id")
  let kind : String = row.get_name("kind")
  guard @moondark_auth.CredentialKind::of_name(kind) is Some(kind) else {
    fail("credentialstore: unknown kind \{kind}")
  }
  let provider : String = row.get_name("provider")
  let identifier : String = row.get_name("identifier")
  let secret : String = row.get_name("secret")
  let verified : Bool = row.get_name("verified")
  let created_at : Int64 = row.get_name("created_at")
  let last_used_at : Int64 = row.get_name("last_used_at")
  @moondark_auth.CredentialModel::{
    user_id,
    kind,
    provider,
    identifier,
    secret,
    verified,
    created_at,
    last_used_at,
  }
}

///|
/// The columns every `SELECT` in this package reads, in one place so
/// `row_to_credential` never goes stale.
const CREDENTIAL_COLUMNS =
  #|user_id, kind, provider, identifier, secret, verified, created_at, last_used_at

///|
pub impl @moondark_auth.CredentialStore for SqliteCredentialStore with fn add_credential(
  self,
  cred,
) {
  let result = self.db.execute(
    "INSERT OR IGNORE INTO \{self.table} (\{CREDENTIAL_COLUMNS}) VALUES (?, ?, ?, ?, ?, ?, ?, ?)",
    params=[
      cred.user_id,
      cred.kind.name(),
      cred.provider,
      cred.identifier,
      cred.secret,
      if cred.verified {
        1
      } else {
        0
      },
      cred.created_at,
      cred.last_used_at,
    ],
  )
  match result.rows_affected {
    Some(n) => n > 0
    None =>
      self.find_credential(cred.kind, cred.provider, cred.identifier) is Some(_)
  }
}

///|
pub impl @moondark_auth.CredentialStore for SqliteCredentialStore with fn find_credential(
  self,
  kind,
  provider,
  identifier,
) {
  let rows = self.db.query_opt(
    "SELECT \{CREDENTIAL_COLUMNS} FROM \{self.table} WHERE kind = ? AND provider = ? AND identifier = ?",
    params=[kind.name(), provider, identifier],
  )

  guard rows is Some(row) else { return None }
  Some(row_to_credential(row))
}

///|
pub impl @moondark_auth.CredentialStore for SqliteCredentialStore with fn credentials_of(
  self,
  user_id,
) {
  // creation order: created_at first, natural key as a deterministic
  // tie-break for credentials minted in the same millisecond.
  let rows = self.db.query_all(
    "SELECT \{CREDENTIAL_COLUMNS} FROM \{self.table} WHERE user_id = ? ORDER BY created_at, kind, provider, identifier",
    params=[user_id],
  )

  let creds = []
  for row in rows {
    creds.push(row_to_credential(row))
  }
  creds
}

///|
pub impl @moondark_auth.CredentialStore for SqliteCredentialStore with fn update_credential(
  self,
  kind,
  provider,
  identifier,
  secret?,
  verified?,
  last_used_at?,
  expected?,
) {
  guard secret is Some(_) || verified is Some(_) || last_used_at is Some(_) else {
    raise @moondark_auth.NothingToUpdate
  }
  if expected is Some(snapshot) &&
    (
      snapshot.kind != kind ||
      snapshot.provider != provider ||
      snapshot.identifier != identifier
    ) {
    return false
  }
  let owner = expected.map(snapshot => snapshot.user_id)
  self.db.query_opt(
    "UPDATE \{self.table} SET secret = COALESCE(?, secret), verified = COALESCE(?, verified), last_used_at = COALESCE(?, last_used_at) WHERE kind = ? AND provider = ? AND identifier = ? AND (? IS NULL OR (user_id = ? AND created_at = ? AND verified = ? AND secret COLLATE BINARY = ? AND last_used_at = ?)) RETURNING user_id",
    params=[
      secret,
      verified,
      last_used_at,
      kind.name(),
      provider,
      identifier,
      owner,
      owner,
      expected.map(snapshot => snapshot.created_at),
      expected.map(snapshot => snapshot.verified),
      expected.map(snapshot => snapshot.secret),
      expected.map(snapshot => snapshot.last_used_at),
    ],
  )
  is Some(_)
}

///|
/// `DELETE ... RETURNING` reports whether a row was actually deleted in
/// one statement — no pre-check roundtrip, no count ambiguity.
pub impl @moondark_auth.CredentialStore for SqliteCredentialStore with fn remove_credential(
  self,
  kind,
  provider,
  identifier,
) {
  let rows = self.db.query_opt(
    "DELETE FROM \{self.table} WHERE kind = ? AND provider = ? AND identifier = ? RETURNING user_id",
    params=[kind.name(), provider, identifier],
  )

  rows is Some(_)
}

///|
pub impl @moondark_auth.CredentialStore for SqliteCredentialStore with fn delete_credentials_of(
  self,
  user_id,
) {
  ignore(
    self.db.execute("DELETE FROM \{self.table} WHERE user_id = ?", params=[
      user_id,
    ]),
  )
}

///|
pub extend SqliteCredentialStore with @moondark_auth.CredentialStore::{
  add_credential,
  find_credential,
  credentials_of,
  update_credential,
  remove_credential,
  delete_credentials_of,
}
