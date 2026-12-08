import 'dart:convert';
import 'dart:io';

import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'package:sixora_core/sixora_core.dart';

/// iOS AutoFill: Sixora's credential provider extension offers passkeys to
/// websites and apps and one-time codes to code fields (`SixoraAutoFill`).
///
/// The extension cannot reach the vault. The unlocked app hands it a copy of
/// the passkeys and time-based accounts, which native code encrypts to a key
/// in the Secure Enclave that only Face ID, Touch ID or the device passcode
/// releases. Passkeys the extension makes wait in an inbox until the app puts
/// them into the vault.
abstract final class CredentialProvider {
  static const _channel = MethodChannel('sixora/credentials');

  /// Passkey and code providers exist from iOS 17 on (codes from iOS 18).
  static bool get supported =>
      debugSupported ?? (Platform.isIOS && _iosMajor >= 17);

  /// Tests switch AutoFill on without an iPhone.
  @visibleForTesting
  static bool? debugSupported;

  /// Tests answer in place of the native side.
  @visibleForTesting
  static Future<Object?> Function(String method, Object? arguments)? debugCalls;

  static Future<T?> _call<T>(String method, [Object? arguments]) async {
    final fake = debugCalls;
    if (fake != null) return await fake(method, arguments) as T?;
    return _channel.invokeMethod<T>(method, arguments);
  }

  static int get _iosMajor =>
      int.tryParse(
        RegExp(r'\d+').firstMatch(Platform.operatingSystemVersion)?[0] ?? '',
      ) ??
      0;

  /// Whether Sixora is switched on under Settings → AutoFill & Passwords.
  static Future<({bool supported, bool enabled})> status() async {
    if (!supported) return (supported: false, enabled: false);
    try {
      final s = await _channel.invokeMapMethod<String, Object?>('status');
      return (
        supported: s?['supported'] == true,
        enabled: s?['enabled'] == true,
      );
    } on MissingPluginException {
      return (supported: false, enabled: false);
    }
  }

  /// Asks iOS to switch Sixora on (iOS 18) or opens the settings (iOS 17);
  /// true if it is on afterwards.
  static Future<bool> enable() async => await _call<bool>('enable') ?? false;

  /// Replaces the extension's copy; false while Sixora is switched off for
  /// AutoFill (then no copy is kept at all).
  static Future<bool> publish(String payload) async =>
      await _call<bool>('publish', payload) ?? false;

  /// Signed out: the copy and the QuickType entries go.
  static Future<void> clear() => _call<void>('clear');

  /// Passkeys the extension made since: the inbox id of each, and the
  /// account of the copy it was made with (empty from the first version).
  static Future<List<({String id, String account, PasskeyEntry passkey})>>
  inbox() async {
    final text = await _call<String>('inbox');
    if (text == null || text.isEmpty) return const [];
    return [
      for (final m in (jsonDecode(text) as List).whereType<Map>())
        if (m['id'] is String)
          (
            id: m['id'] as String,
            account: m['account'] as String? ?? '',
            passkey: PasskeyEntry.fromJson(m.cast<String, Object?>()),
          ),
    ];
  }

  /// These are in the vault now.
  static Future<void> inboxDone(List<String> ids) =>
      _call<void>('inboxDone', ids);
}

/// The copy for the AutoFill extension: passkeys and the accounts whose code
/// depends on the time only. HOTP is left out, as its counter must go back to
/// the vault. Byte fields of passkeys stay base64url, as in the vault; code
/// secrets go as raw bytes (base64), so the extension needs no Base32.
String autoFillPayload({
  required String account,
  required Iterable<({String id, PasskeyEntry passkey})> passkeys,
  required Iterable<({String id, OtpEntry entry})> accounts,
}) => jsonEncode({
  'v': 1,
  'account': account,
  'passkeys': [
    for (final (:id, :passkey) in passkeys)
      {
        'id': id,
        'rpId': passkey.rpId,
        'rpName': passkey.rpName,
        'userName': passkey.userName,
        'displayName': passkey.displayName,
        'userHandle': passkey.userHandle,
        'credentialId': passkey.credentialId,
        'privateKey': passkey.privateKey,
      },
  ],
  'codes': [
    for (final (:id, :entry) in accounts)
      if (entry.type != OtpType.hotp)
        if (_secretOf(entry) case final secret?)
          {
            'id': id,
            'issuer': entry.issuer,
            'account': entry.account,
            'secret': base64.encode(secret),
            'type': entry.type.name,
            'algorithm': entry.algorithm.name,
            'digits': entry.digits,
            // Steam always runs on 30 seconds, whatever the entry says.
            'period': entry.effectivePeriod,
          },
  ],
});

/// Only entries that produce a code at all.
List<int>? _secretOf(OtpEntry entry) {
  try {
    entry.validate();
    return Base32.decode(entry.secret);
  } on Object {
    return null;
  }
}
