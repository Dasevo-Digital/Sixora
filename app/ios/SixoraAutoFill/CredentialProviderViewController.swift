import AuthenticationServices
import LocalAuthentication
import SwiftUI

/// Sixora as an AutoFill provider: passkeys for websites and apps, and
/// one-time codes for code fields. Every use needs Face ID, Touch ID or the
/// device passcode, which also opens the encrypted copy the app keeps for it.
final class CredentialProviderViewController: ASCredentialProviderViewController {
  private let model = PickerModel()

  /// Each request is answered exactly once, even after a double tap.
  private var answered = false

  override func viewDidLoad() {
    super.viewDidLoad()
    model.onCancel = { [weak self] in self?.cancel(.userCanceled) }
    let host = UIHostingController(rootView: PickerView(model: model))
    addChild(host)
    host.view.frame = view.bounds
    host.view.autoresizingMask = [.flexibleWidth, .flexibleHeight]
    view.addSubview(host.view)
    host.didMove(toParent: self)
  }

  // MARK: Lists the user opened from the AutoFill sheet

  override func prepareCredentialList(
    for serviceIdentifiers: [ASCredentialServiceIdentifier],
    requestParameters: ASPasskeyCredentialRequestParameters
  ) {
    let rpId = requestParameters.relyingPartyIdentifier
    let allowed = Set(requestParameters.allowedCredentials)
    model.title = T.choosePasskey
    unlock(reason: T.reasonUse) { [weak self] copy, _ in
      let found = copy.passkeys.filter {
        $0.rpId == rpId && (allowed.isEmpty || allowed.contains($0.credentialId))
      }
      guard !found.isEmpty else {
        self?.model.state = .message(T.noPasskey(rpId))
        return
      }
      self?.model.onPickPasskey = { passkey in
        self?.assert(passkey, clientDataHash: requestParameters.clientDataHash)
      }
      self?.model.state = .passkeys(found)
    }
  }

  override func prepareCredentialList(for serviceIdentifiers: [ASCredentialServiceIdentifier]) {
    model.title = "Sixora"
    model.state = .message(T.noPasswords)
  }

  override func prepareOneTimeCodeCredentialList(
    for serviceIdentifiers: [ASCredentialServiceIdentifier]
  ) {
    let site = serviceIdentifiers.first.map { SiteMatch.host(of: $0) } ?? ""
    model.title = T.chooseCode
    model.site = site
    unlock(reason: T.reasonUse) { [weak self] copy, _ in
      let codes = copy.codes
      guard !codes.isEmpty else {
        self?.model.state = .message(T.noCodes)
        return
      }
      let match = SiteMatch(serviceIdentifiers)
      self?.model.onPickCode = { code in self?.insert(code) }
      self?.model.state = .codes(
        matching: codes.filter(match.matches), others: codes.filter { !match.matches($0) })
    }
  }

  // MARK: Entries the user picked in the QuickType bar

  override func provideCredentialWithoutUserInteraction(for credentialRequest: ASCredentialRequest)
  {
    // Every use asks for Face ID, Touch ID or the passcode.
    cancel(.userInteractionRequired)
  }

  override func prepareInterfaceToProvideCredential(for credentialRequest: ASCredentialRequest) {
    if let request = credentialRequest as? ASPasskeyCredentialRequest,
      let identity = request.credentialIdentity as? ASPasskeyCredentialIdentity
    {
      unlock(reason: T.reasonUse) { [weak self] copy, _ in
        guard
          let passkey = copy.passkeys.first(where: {
            $0.credentialId == identity.credentialID && $0.rpId == identity.relyingPartyIdentifier
          })
        else {
          self?.cancel(.credentialIdentityNotFound)
          return
        }
        self?.assert(passkey, clientDataHash: request.clientDataHash)
      }
      return
    }
    if #available(iOS 18.0, *),
      let identity = credentialRequest.credentialIdentity as? ASOneTimeCodeCredentialIdentity
    {
      unlock(reason: T.reasonUse) { [weak self] copy, _ in
        guard let code = copy.codes.first(where: { $0.id == identity.recordIdentifier }) else {
          self?.cancel(.credentialIdentityNotFound)
          return
        }
        self?.insert(code)
      }
      return
    }
    cancel(.failed)
  }

  // MARK: A website or app makes a new passkey

  override func prepareInterface(forPasskeyRegistration registrationRequest: ASCredentialRequest) {
    guard let request = registrationRequest as? ASPasskeyCredentialRequest,
      let identity = request.credentialIdentity as? ASPasskeyCredentialIdentity,
      request.supportedAlgorithms.isEmpty || request.supportedAlgorithms.contains(.ES256)
    else {
      cancel(.failed)
      return
    }
    let rpId = identity.relyingPartyIdentifier
    model.title = T.savePasskey
    unlock(reason: T.reasonSave(rpId)) { [weak self] copy, _ in
      guard let self else { return }
      if #available(iOS 18.0, *), let excluded = request.excludedCredentials {
        let mine = Set(copy.passkeys.filter { $0.rpId == rpId }.map(\.credentialId))
        if excluded.contains(where: { mine.contains($0.credentialID) }) {
          self.cancel(.matchedExcludedCredential)
          return
        }
      }
      // The inbox first, marked with the account of the copy: the app only
      // takes passkeys of the account that is signed in. Without it nothing
      // is kept, and the website hears that it failed.
      let made: (record: [String: Any], credentialId: Data, attestationObject: Data)
      do {
        made = try WebAuthnSigner.create(
          rpId: rpId, rpName: rpId, userName: identity.userName, displayName: identity.userName,
          userHandle: identity.userHandle, verified: true)
        var waiting = made.record
        waiting["account"] = copy.account ?? ""
        try CredentialVault.addToInbox(waiting)
      } catch {
        self.cancel(.failed)
        return
      }
      // From here the passkey exists, so the website must get it. The copy
      // is a convenience: if it cannot be written now, the app adds the
      // passkey from the inbox the next time.
      var updated = copy
      updated.add(passkey: made.record)
      if let json = try? updated.json() { try? CredentialVault.writeCopy(json) }
      if let stored = StoredPasskey(made.record) {
        Task { await CredentialIdentities.add(stored) }
      }
      guard self.answer() else { return }
      self.extensionContext.completeRegistrationRequest(
        using: ASPasskeyRegistrationCredential(
          relyingParty: rpId, clientDataHash: request.clientDataHash,
          credentialID: made.credentialId, attestationObject: made.attestationObject))
    }
  }

  // MARK: Helpers

  /// Asks for Face ID, Touch ID or the passcode, then opens the copy with
  /// the same confirmation (no second prompt).
  private func unlock(reason: String, then: @escaping (AutoFillCopy, LAContext) -> Void) {
    model.state = .working
    let context = LAContext()
    context.localizedCancelTitle = T.cancel
    context.evaluatePolicy(.deviceOwnerAuthentication, localizedReason: reason) {
      [weak self] ok, _ in
      DispatchQueue.main.async {
        guard let self else { return }
        guard ok else {
          self.cancel(.userCanceled)
          return
        }
        do {
          then(try AutoFillCopy(json: CredentialVault.readCopy(context: context)), context)
        } catch CredentialVault.Failure.noCopy {
          self.model.state = .message(T.openApp)
        } catch {
          // Confirmed, yet not readable: the key no longer fits, for example
          // after the passcode was removed. The copy goes; the app writes a
          // new one with a new key the next time it is unlocked.
          CredentialVault.removeCopy()
          self.model.state = .message(T.openApp)
        }
      }
    }
  }

  /// True the first time only: the request is still open.
  private func answer() -> Bool {
    if answered { return false }
    answered = true
    return true
  }

  private func assert(_ passkey: StoredPasskey, clientDataHash: Data) {
    do {
      let signed = try WebAuthnSigner.assertion(
        passkey, clientDataHash: clientDataHash, verified: true)
      guard answer() else { return }
      extensionContext.completeAssertionRequest(
        using: ASPasskeyAssertionCredential(
          userHandle: passkey.userHandle, relyingParty: passkey.rpId,
          signature: signed.signature, clientDataHash: clientDataHash,
          authenticatorData: signed.authenticatorData, credentialID: passkey.credentialId))
    } catch {
      model.state = .message(T.failed)
    }
  }

  private func insert(_ code: StoredCode) {
    if #available(iOS 18.0, *) {
      guard answer() else { return }
      extensionContext.completeOneTimeCodeRequest(using: ASOneTimeCodeCredential(code: code.code()))
    } else {
      cancel(.failed)
    }
  }

  private func cancel(_ code: ASExtensionError.Code) {
    guard answer() else { return }
    extensionContext.cancelRequest(
      withError: NSError(domain: ASExtensionError.errorDomain, code: code.rawValue))
  }
}

/// Which accounts belong to the site asking: the issuer must name the
/// registrable part of its domain (`github` for `github.com` and
/// `login.github.com`, but not for `github.evil.com` or `github-login.com`).
/// The user still picks; one from the others needs a confirmation.
struct SiteMatch {
  private let names: Set<String>

  init(_ services: [ASCredentialServiceIdentifier]) {
    names = Set(services.compactMap { Self.registrable(Self.host(of: $0)) })
  }

  static func host(of service: ASCredentialServiceIdentifier) -> String {
    if service.type == .URL, let host = URL(string: service.identifier)?.host { return host }
    return service.identifier
  }

  /// The label below the public suffix, for the common cases.
  static func registrable(_ host: String) -> String? {
    let labels = host.lowercased().split(separator: ".").map(String.init)
    guard labels.count >= 2 else { return nil }
    let secondLevel = ["co", "com", "net", "org", "gov", "edu", "ac", "or", "ne", "gv"]
    if labels.count >= 3, secondLevel.contains(labels[labels.count - 2]),
      labels[labels.count - 1].count == 2
    {
      return labels[labels.count - 3]
    }
    return labels[labels.count - 2]
  }

  func matches(_ code: StoredCode) -> Bool {
    let issuer = code.issuer.lowercased()
    let name = issuer.contains(".") ? Self.registrable(issuer) ?? issuer : issuer
    let letters = name.filter { $0.isLetter || $0.isNumber }
    return !letters.isEmpty && names.contains(letters)
  }
}

final class PickerModel: ObservableObject {
  enum State {
    case working
    case message(String)
    case passkeys([StoredPasskey])
    case codes(matching: [StoredCode], others: [StoredCode])
  }

  @Published var state: State = .working
  @Published var query = ""
  var title = "Sixora"
  var site = ""
  var onPickPasskey: ((StoredPasskey) -> Void)?
  var onPickCode: ((StoredCode) -> Void)?
  var onCancel: (() -> Void)?
}

struct PickerView: View {
  @ObservedObject var model: PickerModel

  /// An account that does not match the asking site, waiting for "insert
  /// anyway": a phishing page would otherwise get its code with one tap.
  @State private var unmatched: StoredCode?

  var body: some View {
    NavigationStack {
      content
        .navigationTitle(model.title)
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
          ToolbarItem(placement: .cancellationAction) {
            Button(T.cancel) { model.onCancel?() }
          }
        }
    }
  }

  @ViewBuilder private var content: some View {
    switch model.state {
    case .working:
      ProgressView()
    case .message(let text):
      VStack(spacing: 16) {
        Image(systemName: "lock.shield").font(.system(size: 44)).foregroundStyle(.tint)
        Text(text).multilineTextAlignment(.center)
      }
      .padding(24)
    case .passkeys(let list):
      List(list, id: \.id) { passkey in
        Button {
          model.onPickPasskey?(passkey)
        } label: {
          row(passkey.account.isEmpty ? passkey.label : passkey.account, passkey.rpId, "person.badge.key")
        }
      }
    case .codes(let matching, let others):
      List {
        let wanted = filtered(matching)
        if !wanted.isEmpty {
          Section(model.site.isEmpty ? T.matching : T.matchingSite(model.site)) {
            ForEach(wanted, id: \.id) { codeRow($0, matching: true) }
          }
        }
        let rest = filtered(others)
        if !rest.isEmpty {
          Section(T.allAccounts) {
            ForEach(rest, id: \.id) { codeRow($0, matching: false) }
          }
        }
      }
      .searchable(text: $model.query, prompt: T.search)
      .alert(
        T.mismatchTitle,
        isPresented: Binding(
          get: { unmatched != nil },
          set: { if !$0 { unmatched = nil } }),
        presenting: unmatched
      ) { code in
        Button(T.insertAnyway, role: .destructive) { model.onPickCode?(code) }
        Button(T.cancel, role: .cancel) {}
      } message: { code in
        Text(T.mismatch(code.label, model.site))
      }
    }
  }

  private func filtered(_ codes: [StoredCode]) -> [StoredCode] {
    let q = model.query.trimmingCharacters(in: .whitespaces).lowercased()
    guard !q.isEmpty else { return codes }
    return codes.filter { $0.issuer.lowercased().contains(q) || $0.account.lowercased().contains(q) }
  }

  private func codeRow(_ code: StoredCode, matching: Bool) -> some View {
    Button {
      if matching {
        model.onPickCode?(code)
      } else {
        unmatched = code
      }
    } label: {
      row(code.label, code.account, "number")
    }
  }

  private func row(_ title: String, _ subtitle: String, _ icon: String) -> some View {
    HStack(spacing: 12) {
      Image(systemName: icon).foregroundStyle(.tint).frame(width: 28)
      VStack(alignment: .leading, spacing: 2) {
        Text(title).foregroundStyle(.primary)
        if !subtitle.isEmpty {
          Text(subtitle).font(.footnote).foregroundStyle(.secondary)
        }
      }
    }
  }
}

/// The extension's few texts, in the app's languages.
enum T {
  private static let lang: String = {
    let code = Locale.preferredLanguages.first?.prefix(2).lowercased() ?? "en"
    return ["de", "es"].contains(code) ? code : "en"
  }()

  private static func pick(_ de: String, _ en: String, _ es: String) -> String {
    switch lang {
    case "de": return de
    case "es": return es
    default: return en
    }
  }

  static var cancel: String { pick("Abbrechen", "Cancel", "Cancelar") }
  static var search: String { pick("Suchen", "Search", "Buscar") }
  static var choosePasskey: String {
    pick("Passkey wählen", "Choose a passkey", "Elegir llave de acceso")
  }
  static var chooseCode: String { pick("Code einsetzen", "Insert a code", "Insertar código") }
  static var savePasskey: String {
    pick("Passkey sichern", "Save passkey", "Guardar llave de acceso")
  }
  static var matching: String { pick("Passend", "Matching", "Coincidentes") }
  static func matchingSite(_ site: String) -> String {
    pick("Passend für \(site)", "Matching \(site)", "Coinciden con \(site)")
  }
  static var allAccounts: String { pick("Alle Konten", "All accounts", "Todas las cuentas") }
  static var mismatchTitle: String {
    pick("Passt nicht zu dieser Seite", "Does not match this site", "No coincide con este sitio")
  }
  static var insertAnyway: String {
    pick("Trotzdem einsetzen", "Insert anyway", "Insertar de todos modos")
  }
  static func mismatch(_ account: String, _ site: String) -> String {
    let target = site.isEmpty ? pick("dieser Seite", "this site", "este sitio") : site
    return pick(
      "„\(account)“ gehört nicht erkennbar zu \(target). Gefälschte Anmeldeseiten sehen oft aus wie das Original. Setze den Code nur ein, wenn du sicher bist, dass du richtig bist.",
      "“\(account)” does not appear to belong to \(target). Fake sign-in pages often look like the real one. Only insert the code if you are sure you are in the right place.",
      "«\(account)» no parece pertenecer a \(target). Las páginas de inicio de sesión falsas suelen parecerse a la original. Inserta el código solo si estás seguro de estar en el lugar correcto.")
  }
  static func noPasskey(_ site: String) -> String {
    pick(
      "In Sixora liegt kein Passkey für \(site).", "Sixora has no passkey for \(site).",
      "Sixora no tiene ninguna llave de acceso para \(site).")
  }
  static var noCodes: String {
    pick(
      "In Sixora sind noch keine zeitbasierten Codes.", "Sixora holds no time-based codes yet.",
      "Sixora aún no tiene códigos basados en tiempo.")
  }
  static var noPasswords: String {
    pick(
      "Sixora speichert keine Passwörter, nur Passkeys und Einmalcodes.",
      "Sixora keeps no passwords, only passkeys and one-time codes.",
      "Sixora no guarda contraseñas, solo llaves de acceso y códigos de un solo uso.")
  }
  static var openApp: String {
    pick(
      "Öffne Sixora und entsperre die App einmal. Danach kennt AutoFill deine Passkeys und Codes.",
      "Open Sixora and unlock it once. AutoFill then knows your passkeys and codes.",
      "Abre Sixora y desbloquéala una vez. Después, Autorrelleno conocerá tus llaves y códigos.")
  }
  static var failed: String {
    pick(
      "Sixora konnte die Daten für AutoFill nicht öffnen. Öffne die App einmal und versuche es erneut.",
      "Sixora could not open the data for AutoFill. Open the app once and try again.",
      "Sixora no pudo abrir los datos para Autorrelleno. Abre la app una vez y vuelve a intentarlo.")
  }
  static var reasonUse: String {
    pick(
      "Passkeys und Codes aus Sixora verwenden", "Use passkeys and codes from Sixora",
      "Usar llaves de acceso y códigos de Sixora")
  }
  static func reasonSave(_ site: String) -> String {
    pick(
      "Passkey für \(site) in Sixora sichern", "Save a passkey for \(site) in Sixora",
      "Guardar una llave de acceso para \(site) en Sixora")
  }
}
