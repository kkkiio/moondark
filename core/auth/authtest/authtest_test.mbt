///|
async test "memory credential store passes the conformance suite" {
  let store = @auth.MemoryCredentialStore()
  @authtest.check_credential_store(store)
  @authtest.check_conditional_credential_updates(store)
}
