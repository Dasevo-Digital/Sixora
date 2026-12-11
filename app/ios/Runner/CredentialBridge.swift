import AuthenticationServices
import Flutter
import Foundation

/// The app's side of AutoFill (`sixora/credentials`): status, the system
/// switch, the encrypted copy for the extension and the inbox of passkeys
/// the extension made.
final class CredentialBridge {
  /// Counts the "clear" calls: a "publish" that was still waiting for the
  /// system when the account signed out must not bring the copy back.
  private var epoch = 0

  func register(_ messenger: FlutterBinaryMessenger) {
    let channel = FlutterMethodChannel(name: "sixora/credentials", binaryMessenger: messenger)
    channel.setMethodCallHandler { [weak self] call, result in
      self?.handle(call, result)
    }
  }

  private var supported: Bool {
    if #available(iOS 17.0, *) { return CredentialVault.isAvailable }
    return false
  }

  private func handle(_ call: FlutterMethodCall, _ result: @escaping FlutterResult) {
    guard #available(iOS 17.0, *), supported else {
      result(call.method == "status" ? ["supported": false, "enabled": false] : nil)
      return
    }
    switch call.method {
    case "status":
      ASCredentialIdentityStore.shared.getState { state in
        DispatchQueue.main.async {
          result(["supported": true, "enabled": state.isEnabled])
        }
      }
    case "enable":
      if #available(iOS 18.0, *) {
        ASSettingsHelper.requestToTurnOnCredentialProviderExtension { enabled in
          DispatchQueue.main.async { result(enabled) }
        }
      } else {
        ASSettingsHelper.openCredentialProviderAppSettings { _ in
          DispatchQueue.main.async { result(false) }
        }
      }
    case "publish":
      guard let text = call.arguments as? String, let payload = text.data(using: .utf8) else {
        result(FlutterError(code: "bad_args", message: nil, details: nil))
        return
      }
      publish(payload, result)
    case "clear":
      epoch += 1
      let copyGone = CredentialVault.removeCopy()
      Task {
        let identitiesGone = await CredentialIdentities.removeAll()
        DispatchQueue.main.async {
          if copyGone && identitiesGone {
            result(nil)
          } else {
            // The app says so and tries again at the next start.
            result(
              FlutterError(
                code: "clear", message: copyGone ? "identities" : "copy", details: nil))
          }
        }
      }
    case "inbox":
      do {
        let list = try CredentialVault.takeInbox()
        let data = try JSONSerialization.data(withJSONObject: list)
        result(String(data: data, encoding: .utf8))
      } catch {
        result(FlutterError(code: "inbox", message: "\(error)", details: nil))
      }
    case "inboxDone":
      let ids = Set(call.arguments as? [String] ?? [])
      CredentialVault.removeFromInbox(ids)
      result(nil)
    default:
      result(FlutterMethodNotImplemented)
    }
  }

  /// Writes the copy only while Sixora is switched on for AutoFill; switched
  /// off, nothing of it stays on the device.
  @available(iOS 17.0, *)
  private func publish(_ payload: Data, _ result: @escaping FlutterResult) {
    let started = epoch
    ASCredentialIdentityStore.shared.getState { state in
      DispatchQueue.main.async { self.finishPublish(payload, enabled: state.isEnabled, started, result) }
    }
  }

  @available(iOS 17.0, *)
  private func finishPublish(
    _ payload: Data, enabled: Bool, _ started: Int, _ result: @escaping FlutterResult
  ) {
    guard started == epoch else {
      result(false)
      return
    }
    guard enabled else {
      CredentialVault.removeCopy()
      Task {
        await CredentialIdentities.removeAll()
        DispatchQueue.main.async { result(false) }
      }
      return
    }
    do {
      try CredentialVault.writeCopy(payload)
      let passkeys = try AutoFillCopy(json: payload).passkeys
      Task {
        await CredentialIdentities.replace(with: passkeys)
        DispatchQueue.main.async {
          // Signed out meanwhile: the QuickType entries go again.
          if started != self.epoch { Task { await CredentialIdentities.removeAll() } }
          result(started == self.epoch)
        }
      }
    } catch {
      result(FlutterError(code: "publish", message: "\(error)", details: nil))
    }
  }
}
