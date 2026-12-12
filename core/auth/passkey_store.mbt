///|
/// Supports advancing a passkey's signature counter without losing concurrent
/// updates. Existing credential stores can implement this trait to serve PasskeyFlow.
pub(open) trait PasskeyCredentialStore: CredentialStore {
  /// Update secret and last_used_at if the row still matches the snapshot.
  /// Compare its key, owner, creation time, verified flag, secret and last-used
  /// time atomically. Return false if the row changed or was removed.
  async fn advance_passkey(Self, CredentialModel, String, Int64) -> Bool
}

///|
pub impl PasskeyCredentialStore for MemoryCredentialStore with fn advance_passkey(
  self,
  snapshot,
  secret,
  last_used_at,
) {
  let key = cred_key(snapshot.kind, snapshot.provider, snapshot.identifier)
  guard self.creds.get(key) is Some(current) &&
    current.user_id == snapshot.user_id &&
    current.created_at == snapshot.created_at &&
    current.verified == snapshot.verified &&
    current.secret == snapshot.secret &&
    current.last_used_at == snapshot.last_used_at else {
    return false
  }
  self.creds[key] = { ..current, secret, last_used_at, }
  true
}

///|
pub extend MemoryCredentialStore with PasskeyCredentialStore::{advance_passkey}

///|
/// Binds a challenge to one browser and relying party. A registration includes
/// the authenticated user ID. A login has no user ID until verification.
#derive(Eq)
pub(all) struct PasskeyChallengeContext {
  browser_nonce : String
  rp_id : String
  origin : String
  user_id : String?
}

///|
/// One pending WebAuthn ceremony. expires_at is Unix milliseconds.
pub(all) struct PasskeyChallenge {
  value : String
  context : PasskeyChallengeContext
  expires_at : Int64
}

///|
/// Stores one-use WebAuthn challenges.
pub(open) trait PasskeyChallengeStore {
  /// Insert without overwriting an existing challenge.
  async fn save(Self, PasskeyChallenge) -> Unit
  /// Atomically delete a challenge only when its context matches and it is
  /// still valid at now_ms. Return true only when this call consumed the row.
  async fn consume(Self, String, PasskeyChallengeContext, Int64) -> Bool
}

///|
/// In-memory challenge store for single-process applications. Share one
/// instance per application. Use a shared store across multiple processes.
pub struct MemoryPasskeyChallengeStore {
  challenges : Map[String, PasskeyChallenge]
  mut prune_at : Int64
}

///|
pub fn MemoryPasskeyChallengeStore::MemoryPasskeyChallengeStore() -> MemoryPasskeyChallengeStore {
  { challenges: Map([]), prune_at: 0, }
}

///|
pub impl PasskeyChallengeStore for MemoryPasskeyChallengeStore with fn save(
  self,
  challenge,
) {
  let now = now_ms()
  if self.prune_at <= now {
    self.prune_at = now + 60_000
    let expired = []
    for value, pending in self.challenges {
      if pending.expires_at <= now {
        expired.push(value)
      }
    }
    for value in expired {
      self.challenges.remove(value)
    }
  }
  guard !self.challenges.contains(challenge.value) else {
    fail("duplicate passkey challenge")
  }
  self.challenges[challenge.value] = challenge
}

///|
pub impl PasskeyChallengeStore for MemoryPasskeyChallengeStore with fn consume(
  self,
  value,
  context,
  now,
) {
  guard self.challenges.get(value) is Some(pending) &&
    pending.context == context &&
    pending.expires_at > now else {
    return false
  }
  self.challenges.remove(value)
  true
}

///|
pub extend MemoryPasskeyChallengeStore with PasskeyChallengeStore::{
  save,
  consume,
}
