import CryptoKit
import Foundation
import LocalAuthentication

/// The copy of passkeys and codes for AutoFill, shared by the app and its
/// AutoFill extension through the app group. The unlocked app writes it; the
/// extension reads it when a website or app asks for a passkey or a code.
///
/// It is encrypted to a key in the Secure Enclave that only Face ID, Touch ID
/// or the device passcode releases. The key cannot leave this device, so the
/// file is useless anywhere else. Writing needs no prompt: it only uses the
/// public half.
///
/// Passkeys made in the extension go to an inbox until the app uploads them
/// to the vault. The inbox has its own Secure Enclave key without a prompt,
/// so the app can empty it at once; the user has confirmed each passkey with
/// Face ID or the passcode when it was made.
enum CredentialVault {
  /// The release build and the dev build ("Sixora Dev") have separate
  /// groups, so a dev build never sees the real app's copy.
  static let appGroup =
    Bundle.main.object(forInfoDictionaryKey: "SixoraAppGroup") as? String
    ?? "group.de.status403.sixora"

  private static let copyFile = "autofill.bin"
  private static let copyKeyFile = "autofill.key"
  private static let inboxFolder = "inbox"
  /// The first version kept the whole inbox in one file.
  private static let legacyInboxFile = "inbox.bin"
  private static let inboxKeyFile = "inbox.key"
  private static let magic: [UInt8] = [0x53, 0x58, 0x41, 0x01]
  private static let info = Data("sixora-autofill-v1".utf8)

  enum Failure: Error {
    case unavailable
    case noCopy
    case damaged
  }

  static var container: URL? {
    FileManager.default.containerURL(forSecurityApplicationGroupIdentifier: appGroup)
  }

  /// Needs the Secure Enclave and the app group.
  static var isAvailable: Bool { SecureEnclave.isAvailable && container != nil }

  // MARK: The copy for AutoFill

  /// Replaces the copy with [payload] (JSON from the app).
  static func writeCopy(_ payload: Data) throws {
    try write(payload, file: copyFile, keyFile: copyKeyFile, userPresence: true)
  }

  /// Decrypts the copy; [context] must already have confirmed the user, or
  /// the system asks now.
  static func readCopy(context: LAContext) throws -> Data {
    try read(file: copyFile, keyFile: copyKeyFile, context: context)
  }

  static var hasCopy: Bool {
    guard let url = container?.appendingPathComponent(copyFile) else { return false }
    return FileManager.default.fileExists(atPath: url.path)
  }

  /// Logged out or switched off, or the key no longer opens it (for
  /// example after the passcode was removed): the copy and its key go, and
  /// the next copy gets a new key. The inbox stays until the app has
  /// uploaded what it holds. False if a file could not be removed; then
  /// it is at least emptied, as the copy is of no use without its key.
  @discardableResult
  static func removeCopy() -> Bool {
    guard let dir = container else { return false }
    var gone = true
    for name in [copyKeyFile, copyFile] {
      let url = dir.appendingPathComponent(name)
      guard FileManager.default.fileExists(atPath: url.path) else { continue }
      do {
        try FileManager.default.removeItem(at: url)
      } catch {
        try? Data().write(to: url, options: .atomic)
        gone = false
      }
    }
    return gone
  }

  // MARK: Inbox for passkeys made in the extension

  /// Adds one passkey (JSON object, with an "id") to the inbox. Each one is
  /// a file of its own: adding never rewrites what is already waiting, so a
  /// damaged entry cannot take the others with it.
  static func addToInbox(_ passkey: [String: Any]) throws {
    guard let id = passkey["id"] as? String, let name = fileName(id) else {
      throw Failure.damaged
    }
    try write(
      JSONSerialization.data(withJSONObject: passkey), file: "\(inboxFolder)/\(name)",
      keyFile: inboxKeyFile, userPresence: false)
  }

  /// The passkeys waiting for upload. One that cannot be read stays where
  /// it is and does not hold up the others.
  static func takeInbox() throws -> [[String: Any]] {
    guard let dir = container else { throw Failure.unavailable }
    migrateLegacyInbox()
    let folder = dir.appendingPathComponent(inboxFolder, isDirectory: true)
    let names = (try? FileManager.default.contentsOfDirectory(atPath: folder.path)) ?? []
    var list: [[String: Any]] = []
    for name in names.sorted() where name.hasSuffix(".bin") {
      guard
        let data = try? read(
          file: "\(inboxFolder)/\(name)", keyFile: inboxKeyFile, context: LAContext()),
        let passkey = try? JSONSerialization.jsonObject(with: data) as? [String: Any]
      else { continue }
      list.append(passkey)
    }
    return list
  }

  /// Drops the passkeys with [ids] from the inbox once they are in the vault.
  static func removeFromInbox(_ ids: Set<String>) {
    guard let dir = container else { return }
    for id in ids {
      if let name = fileName(id) {
        try? FileManager.default.removeItem(
          at: dir.appendingPathComponent("\(inboxFolder)/\(name)"))
      }
    }
  }

  /// One file per passkey; the id comes from the extension (a UUID).
  private static func fileName(_ id: String) -> String? {
    let allowed = Set("abcdefghijklmnopqrstuvwxyz0123456789-")
    let clean = String(id.lowercased().filter { allowed.contains($0) })
    return clean.isEmpty ? nil : "\(clean).bin"
  }

  /// Moves the passkeys of the first version's single inbox file into files
  /// of their own. Unreadable, the old file stays untouched.
  private static func migrateLegacyInbox() {
    guard let dir = container else { return }
    let url = dir.appendingPathComponent(legacyInboxFile)
    guard FileManager.default.fileExists(atPath: url.path),
      let data = try? read(file: legacyInboxFile, keyFile: inboxKeyFile, context: LAContext()),
      let list = try? JSONSerialization.jsonObject(with: data) as? [[String: Any]]
    else { return }
    for passkey in list {
      do { try addToInbox(passkey) } catch { return }
    }
    try? FileManager.default.removeItem(at: url)
  }

  // MARK: Encryption

  /// ECIES to a Secure Enclave key: ephemeral P-256, HKDF-SHA256, AES-GCM.
  /// File: magic (4) | ephemeral public key, X9.63 (65) | AES-GCM box.
  private static func write(
    _ payload: Data, file: String, keyFile: String, userPresence: Bool
  ) throws {
    guard isAvailable, let dir = container else { throw Failure.unavailable }
    let recipient = try key(keyFile, userPresence: userPresence).publicKey
    let ephemeral = P256.KeyAgreement.PrivateKey()
    let secret = try ephemeral.sharedSecretFromKeyAgreement(with: recipient)
    let box = try AES.GCM.seal(
      payload, using: derive(secret, ephemeral.publicKey, recipient))
    guard let sealed = box.combined else { throw Failure.damaged }
    var out = Data(magic)
    out.append(ephemeral.publicKey.x963Representation)
    out.append(sealed)
    let url = dir.appendingPathComponent(file)
    try FileManager.default.createDirectory(
      at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
    try out.write(to: url, options: [.atomic, .completeFileProtection])
    excludeFromBackup(url)
  }

  /// The key only works on this device: a backup restored elsewhere would
  /// bring files nobody can open.
  private static func excludeFromBackup(_ url: URL) {
    var target = url
    var values = URLResourceValues()
    values.isExcludedFromBackup = true
    try? target.setResourceValues(values)
  }

  private static func read(file: String, keyFile: String, context: LAContext) throws -> Data {
    guard isAvailable, let dir = container else { throw Failure.unavailable }
    guard let data = try? Data(contentsOf: dir.appendingPathComponent(file)) else {
      throw Failure.noCopy
    }
    let bytes = [UInt8](data)
    guard bytes.count > 4 + 65 + 28, Array(bytes[0..<4]) == magic else { throw Failure.damaged }
    guard let blob = try? Data(contentsOf: dir.appendingPathComponent(keyFile)) else {
      throw Failure.noCopy
    }
    let key = try SecureEnclave.P256.KeyAgreement.PrivateKey(
      dataRepresentation: blob, authenticationContext: context)
    let ephemeral = try P256.KeyAgreement.PublicKey(x963Representation: Data(bytes[4..<69]))
    let secret = try key.sharedSecretFromKeyAgreement(with: ephemeral)
    let box = try AES.GCM.SealedBox(combined: Data(bytes[69...]))
    return try AES.GCM.open(box, using: derive(secret, ephemeral, key.publicKey))
  }

  private static func derive(
    _ secret: SharedSecret, _ ephemeral: P256.KeyAgreement.PublicKey,
    _ recipient: P256.KeyAgreement.PublicKey
  ) -> SymmetricKey {
    secret.hkdfDerivedSymmetricKey(
      using: SHA256.self,
      salt: ephemeral.x963Representation + recipient.x963Representation,
      sharedInfo: info, outputByteCount: 32)
  }

  /// The Secure Enclave key in [file], made on first use. Its stored form
  /// only works in this device's Secure Enclave.
  private static func key(
    _ file: String, userPresence: Bool
  ) throws -> SecureEnclave.P256.KeyAgreement.PrivateKey {
    guard let dir = container else { throw Failure.unavailable }
    let url = dir.appendingPathComponent(file)
    if let blob = try? Data(contentsOf: url),
      let key = try? SecureEnclave.P256.KeyAgreement.PrivateKey(dataRepresentation: blob)
    {
      return key
    }
    var error: Unmanaged<CFError>?
    let flags: SecAccessControlCreateFlags =
      userPresence ? [.privateKeyUsage, .userPresence] : [.privateKeyUsage]
    guard
      let access = SecAccessControlCreateWithFlags(
        nil,
        userPresence
          ? kSecAttrAccessibleWhenPasscodeSetThisDeviceOnly
          : kSecAttrAccessibleWhenUnlockedThisDeviceOnly,
        flags, &error)
    else { throw Failure.unavailable }
    let key = try SecureEnclave.P256.KeyAgreement.PrivateKey(accessControl: access)
    try key.dataRepresentation.write(to: url, options: [.atomic, .completeFileProtection])
    excludeFromBackup(url)
    return key
  }
}
