///|
priv suberror InvalidPasskey {
  InvalidPasskeyResponse
}

///|
#derive(ToJson, FromJson)
priv struct StoredPasskey {
  credential_id : String
  public_key : String
  user_handle : String
  rp_id : String
  sign_count : UInt32
  backup_eligible : Bool
}

///|
priv struct PasskeyResponse {
  id : String
  client_data : Bytes
  challenge : String
  response : Map[String, Json]
}

///|
fn passkey_encode(bytes : Bytes) -> String {
  @base64.encode(bytes[:], url_safe=true).trim_end(chars="=").to_owned()
}

///|
fn passkey_decode(value : String, limit : Int32) -> Bytes raise InvalidPasskey {
  guard !value.is_empty() && value.length() <= (limit * 4 + 2) / 3 else {
    raise InvalidPasskeyResponse
  }
  let bytes = @base64.decode(value, url_safe=true) catch {
    _ => raise InvalidPasskeyResponse
  }
  guard passkey_encode(bytes) == value else { raise InvalidPasskeyResponse }
  bytes
}

///|
fn passkey_string(
  fields : Map[String, Json],
  name : String,
) -> String raise InvalidPasskey {
  guard fields.get(name) is Some(String(value)) else {
    raise InvalidPasskeyResponse
  }
  value
}

///|
fn parse_passkey_response(
  body : Json,
  origin : String,
  ceremony : String,
) -> PasskeyResponse raise {
  guard body is Object(fields) &&
    fields.get("type") is Some(String("public-key")) &&
    fields.get("response") is Some(Object(response)) else {
    raise InvalidPasskeyResponse
  }
  let id = passkey_string(fields, "rawId")
  ignore(passkey_decode(id, 1023))
  guard passkey_string(fields, "id") == id else { raise InvalidPasskeyResponse }
  let client_data = passkey_decode(
    passkey_string(response, "clientDataJSON"),
    4096,
  )
  guard @json.parse(@utf8.decode(client_data)) is Object(client) &&
    passkey_string(client, "type") == ceremony &&
    passkey_string(client, "origin") == origin &&
    client.get("crossOrigin") is (None | Some(False)) else {
    raise InvalidPasskeyResponse
  }
  let challenge = passkey_string(client, "challenge")
  guard passkey_decode(challenge, 32).length() == 32 else {
    raise InvalidPasskeyResponse
  }
  { id, client_data, challenge, response, }
}

///|
fn passkey_authenticator_data(
  data : Bytes,
  rp_id : String,
  registration : Bool,
) -> (UInt32, Bool) raise InvalidPasskey {
  guard data.length() >= 37 &&
    data[0:32].equal_to_bytes(
      @crypto.sha256(@utf8.encode(rp_id)).unsafe_reinterpret_as_bytes(),
    ) else {
    raise InvalidPasskeyResponse
  }
  let flags = data[32].to_int()
  let backup_eligible = (flags & 0x08) != 0
  guard (flags & 0x05) == 0x05 &&
    ((flags & 0x10) == 0 || backup_eligible) &&
    ((flags & 0x40) != 0) == registration &&
    (flags & 0x80) == 0 else {
    raise InvalidPasskeyResponse
  }
  let mut count = 0U
  for byte in data[33:37] {
    count = (count << 8) | byte.to_uint()
  }
  (count, backup_eligible)
}

///|
fn verify_passkey_registration(
  response : PasskeyResponse,
  rp_id : String,
  user_handle : String,
) -> StoredPasskey raise {
  let encoded = passkey_string(response.response, "attestationObject")
  let attestation = passkey_decode(encoded, 8192)
  let attestation = @cbor.decode(attestation[:])
  guard attestation is Map(fields) &&
    fields.length() == 3 &&
    attestation.get(Text("fmt")) is Some(Text("none")) &&
    attestation.get(Text("attStmt")) is Some(Map([])) &&
    attestation.get(Text("authData")) is Some(Bytes(data)) else {
    raise InvalidPasskeyResponse
  }
  let (sign_count, backup_eligible) = passkey_authenticator_data(
    data, rp_id, true,
  )
  guard data.length() > 55 else { raise InvalidPasskeyResponse }
  let id_length = (data[53].to_int() << 8) | data[54].to_int()
  let key_start = 55 + id_length
  guard key_start < data.length() &&
    passkey_encode(data[55:key_start].to_owned()) == response.id else {
    raise InvalidPasskeyResponse
  }
  let key = @cbor.decode(data[key_start:])
  guard key is Map(fields) &&
    fields.length() == 5 &&
    key.get(Int(1L)) is Some(Int(2L)) &&
    key.get(Int(3L)) is Some(Int(-7L)) &&
    key.get(Int(-1L)) is Some(Int(1L)) &&
    key.get(Int(-2L)) is Some(Bytes(x)) &&
    x.length() == 32 &&
    key.get(Int(-3L)) is Some(Bytes(y)) &&
    y.length() == 32 else {
    raise InvalidPasskeyResponse
  }
  let public_key = @ecdsa.PublicKey::of_xy(x[:], y[:])
  {
    credential_id: response.id,
    public_key: passkey_encode(public_key.bytes()),
    user_handle,
    rp_id,
    sign_count,
    backup_eligible,
  }
}

///|
fn verify_passkey_assertion(
  response : PasskeyResponse,
  stored : StoredPasskey,
) -> UInt32 raise {
  guard passkey_string(response.response, "userHandle") == stored.user_handle else {
    raise InvalidPasskeyResponse
  }
  let data = passkey_decode(
    passkey_string(response.response, "authenticatorData"),
    37,
  )
  guard data.length() == 37 else { raise InvalidPasskeyResponse }
  let (count, backup_eligible) = passkey_authenticator_data(
    data,
    stored.rp_id,
    false,
  )
  guard backup_eligible == stored.backup_eligible &&
    (
      backup_eligible ||
      (count == 0U && stored.sign_count == 0U) ||
      count > stored.sign_count
    ) else {
    raise InvalidPasskeyResponse
  }
  let signature = passkey_decode(
    passkey_string(response.response, "signature"),
    72,
  )
  let der = @asn1.only(signature[:])
  guard der.tag == 0x30 && der.items() is [r, s] else {
    raise InvalidPasskeyResponse
  }
  let r = r.int()
  let s = s.int()
  guard r > (0 : BigInt) &&
    s > (0 : BigInt) &&
    r.to_octets().length() <= 32 &&
    s.to_octets().length() <= 32 else {
    raise InvalidPasskeyResponse
  }
  let raw_signature = r.to_octets(length=32) + s.to_octets(length=32)
  let key = passkey_decode(stored.public_key, 65)
  let key = @ecdsa.PublicKey::new(key[:])
  let signed = data +
    @crypto.sha256(response.client_data).unsafe_reinterpret_as_bytes()
  guard key.verify(signed[:], raw_signature[:]) else {
    raise InvalidPasskeyResponse
  }
  if count > stored.sign_count {
    count
  } else {
    stored.sign_count
  }
}
