import AuthenticationServices
import CryptoKit
import Foundation

/// A passkey in the AutoFill copy. Byte fields are base64url, as in the vault.
struct StoredPasskey {
  let id: String
  let rpId: String
  let rpName: String
  let userName: String
  let displayName: String
  let userHandle: Data
  let credentialId: Data
  let privateKey: Data

  init?(_ j: [String: Any]) {
    guard let id = j["id"] as? String, let rpId = j["rpId"] as? String,
      let handle = Base64Url.decode(j["userHandle"] as? String ?? ""),
      let credential = Base64Url.decode(j["credentialId"] as? String ?? ""),
      let key = Base64Url.decode(j["privateKey"] as? String ?? ""), key.count == 32
    else { return nil }
    self.id = id
    self.rpId = rpId
    rpName = j["rpName"] as? String ?? ""
    userName = j["userName"] as? String ?? ""
    displayName = j["displayName"] as? String ?? ""
    userHandle = handle
    credentialId = credential
    privateKey = key
  }

  var label: String { rpName.isEmpty ? rpId : rpName }
  var account: String { userName.isEmpty ? displayName : userName }
}

/// A time-based account in the AutoFill copy. HOTP is left out: its counter
/// has to go back to the vault, which only the app can do.
struct StoredCode {
  let id: String
  let issuer: String
  let account: String
  let secret: Data
  let steam: Bool
  let algorithm: String
  let digits: Int
  let period: Int

  init?(_ j: [String: Any]) {
    guard let id = j["id"] as? String,
      let secret = Data(base64Encoded: j["secret"] as? String ?? ""), !secret.isEmpty
    else { return nil }
    self.id = id
    self.secret = secret
    issuer = j["issuer"] as? String ?? ""
    account = j["account"] as? String ?? ""
    steam = (j["type"] as? String) == "steam"
    algorithm = j["algorithm"] as? String ?? "sha1"
    digits = min(max(j["digits"] as? Int ?? 6, 4), 10)
    period = min(max(j["period"] as? Int ?? 30, 1), 3600)
  }

  var label: String { issuer.isEmpty ? account : issuer }

  /// The code for [date] (RFC 6238; Steam's own alphabet).
  func code(at date: Date = Date()) -> String {
    let counter = UInt64(max(date.timeIntervalSince1970, 0)) / UInt64(period)
    var big = counter.bigEndian
    let message = Data(bytes: &big, count: 8)
    let key = SymmetricKey(data: secret)
    let mac: [UInt8]
    switch steam ? "sha1" : algorithm {
    case "sha256": mac = Array(HMAC<SHA256>.authenticationCode(for: message, using: key))
    case "sha512": mac = Array(HMAC<SHA512>.authenticationCode(for: message, using: key))
    default: mac = Array(HMAC<Insecure.SHA1>.authenticationCode(for: message, using: key))
    }
    let offset = Int(mac[mac.count - 1] & 0x0f)
    var value =
      (UInt32(mac[offset] & 0x7f) << 24) | (UInt32(mac[offset + 1]) << 16)
      | (UInt32(mac[offset + 2]) << 8) | UInt32(mac[offset + 3])
    if steam {
      let alphabet = Array("23456789BCDFGHJKMNPQRTVWXY")
      var out = ""
      for _ in 0..<5 {
        out.append(alphabet[Int(value % UInt32(alphabet.count))])
        value /= UInt32(alphabet.count)
      }
      return out
    }
    var mod: UInt64 = 1
    for _ in 0..<digits { mod *= 10 }
    let text = String(UInt64(value) % mod)
    return String(repeating: "0", count: max(digits - text.count, 0)) + text
  }

  /// Seconds left for the current code.
  func remaining(at date: Date = Date()) -> Int {
    period - Int(UInt64(max(date.timeIntervalSince1970, 0)) % UInt64(period))
  }
}

/// The decrypted copy: what the app wrote, plus passkeys the extension made.
struct AutoFillCopy {
  private(set) var object: [String: Any]

  init(json: Data) throws {
    guard let object = try JSONSerialization.jsonObject(with: json) as? [String: Any] else {
      throw CredentialVault.Failure.damaged
    }
    self.object = object
  }

  var passkeys: [StoredPasskey] {
    (object["passkeys"] as? [[String: Any]] ?? []).compactMap(StoredPasskey.init)
  }

  var codes: [StoredCode] {
    (object["codes"] as? [[String: Any]] ?? []).compactMap(StoredCode.init)
  }

  /// The Sixora account (server and user) the copy belongs to.
  var account: String? { object["account"] as? String }

  mutating func add(passkey: [String: Any]) {
    var list = object["passkeys"] as? [[String: Any]] ?? []
    list.append(passkey)
    object["passkeys"] = list
  }

  func json() throws -> Data { try JSONSerialization.data(withJSONObject: object) }
}

/// What the system shows in the QuickType bar: one entry per passkey. Names
/// and websites are needed there in plain text; keys and secrets are not.
@available(iOS 17.0, macOS 14.0, *)
enum CredentialIdentities {
  static func identity(for p: StoredPasskey) -> ASPasskeyCredentialIdentity {
    ASPasskeyCredentialIdentity(
      relyingPartyIdentifier: p.rpId, userName: p.account, credentialID: p.credentialId,
      userHandle: p.userHandle, recordIdentifier: p.id)
  }

  static func replace(with passkeys: [StoredPasskey]) async {
    let store = ASCredentialIdentityStore.shared
    guard await store.state().isEnabled else { return }
    try? await store.replaceCredentialIdentities(passkeys.map(identity))
  }

  static func add(_ passkey: StoredPasskey) async {
    let store = ASCredentialIdentityStore.shared
    guard await store.state().isEnabled else { return }
    try? await store.saveCredentialIdentities([identity(for: passkey)])
  }

  /// False if the entries may still show up in the QuickType bar. While
  /// Sixora is switched off for AutoFill, iOS shows none of them anyway.
  @discardableResult
  static func removeAll() async -> Bool {
    let store = ASCredentialIdentityStore.shared
    do {
      try await store.removeAllCredentialIdentities()
      return true
    } catch {
      return !(await store.state().isEnabled)
    }
  }
}

/// The WebAuthn authenticator, as in sixora_core (passkey.dart): ES256,
/// attestation "none", flags UP | UV | BE | BS, counter 0, Sixora's AAGUID.
enum WebAuthnSigner {
  static let aaguid = Data([
    0x6f, 0x1d, 0x4a, 0x0e, 0x92, 0x3b, 0x4c, 0x57,
    0xa8, 0x15, 0x3e, 0x77, 0x0c, 0xd2, 0x91, 0x6b,
  ])
  static let es256 = -7

  private static let userPresent: UInt8 = 0x01
  private static let userVerified: UInt8 = 0x04
  private static let backupEligible: UInt8 = 0x08
  private static let backedUp: UInt8 = 0x10
  private static let attestedData: UInt8 = 0x40

  private static func header(_ rpId: String, verified: Bool, attested: Bool) -> Data {
    var data = Data(SHA256.hash(data: Data(rpId.utf8)))
    data.append(
      userPresent | backupEligible | backedUp | (verified ? userVerified : 0)
        | (attested ? attestedData : 0))
    data.append(contentsOf: [0, 0, 0, 0])
    return data
  }

  /// Signs in with [passkey]: authenticator data and DER signature.
  static func assertion(
    _ passkey: StoredPasskey, clientDataHash: Data, verified: Bool
  ) throws -> (authenticatorData: Data, signature: Data) {
    let data = header(passkey.rpId, verified: verified, attested: false)
    let key = try P256.Signing.PrivateKey(rawRepresentation: passkey.privateKey)
    let signature = try key.signature(for: data + clientDataHash)
    return (data, signature.derRepresentation)
  }

  enum Failure: Error { case random }

  /// A new passkey for [rpId]: its vault form and the attestation object.
  static func create(
    rpId: String, rpName: String, userName: String, displayName: String, userHandle: Data,
    verified: Bool
  ) throws -> (record: [String: Any], credentialId: Data, attestationObject: Data) {
    let key = P256.Signing.PrivateKey()
    var credentialId = Data(count: 32)
    let status = credentialId.withUnsafeMutableBytes {
      SecRandomCopyBytes(kSecRandomDefault, 32, $0.baseAddress!)
    }
    // Without fresh randomness no passkey: a fixed id would be guessable.
    guard status == errSecSuccess else { throw Failure.random }
    let point = key.publicKey.x963Representation  // 0x04 | x | y
    var cose = Data([0xa5, 0x01, 0x02, 0x03, 0x26, 0x20, 0x01, 0x21, 0x58, 0x20])
    cose.append(point[1..<33])
    cose.append(contentsOf: [0x22, 0x58, 0x20])
    cose.append(point[33..<65])
    var authData = header(rpId, verified: verified, attested: true)
    authData.append(aaguid)
    authData.append(contentsOf: [UInt8(credentialId.count >> 8), UInt8(credentialId.count & 0xff)])
    authData.append(credentialId)
    authData.append(cose)

    var object = Data([0xa3, 0x63])
    object.append(Data("fmt".utf8))
    object.append(0x64)
    object.append(Data("none".utf8))
    object.append(0x67)
    object.append(Data("attStmt".utf8))
    object.append(contentsOf: [0xa0, 0x68])
    object.append(Data("authData".utf8))
    object.append(cborBytesHeader(authData.count))
    object.append(authData)

    let iso = ISO8601DateFormatter()
    let record: [String: Any] = [
      "id": UUID().uuidString.lowercased(),
      "rpId": rpId,
      "rpName": rpName,
      "userName": userName,
      "displayName": displayName,
      "userHandle": Base64Url.encode(userHandle),
      "credentialId": Base64Url.encode(credentialId),
      "privateKey": Base64Url.encode(key.rawRepresentation),
      "createdAt": iso.string(from: Date()),
    ]
    return (record, credentialId, object)
  }

  /// Shortest CBOR head for a byte string, as CTAP2 requires.
  private static func cborBytesHeader(_ count: Int) -> Data {
    switch count {
    case 0..<24: return Data([0x40 | UInt8(count)])
    case 24..<256: return Data([0x58, UInt8(count)])
    default: return Data([0x59, UInt8(count >> 8), UInt8(count & 0xff)])
    }
  }
}

enum Base64Url {
  static func encode(_ data: Data) -> String {
    data.base64EncodedString()
      .replacingOccurrences(of: "+", with: "-")
      .replacingOccurrences(of: "/", with: "_")
      .replacingOccurrences(of: "=", with: "")
  }

  static func decode(_ text: String) -> Data? {
    var s = text.replacingOccurrences(of: "-", with: "+").replacingOccurrences(of: "_", with: "/")
    while s.count % 4 != 0 { s += "=" }
    return Data(base64Encoded: s)
  }
}
