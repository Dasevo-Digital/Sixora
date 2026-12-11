import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:device_info_plus/device_info_plus.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'package:path/path.dart' as p;
import 'package:path_provider/path_provider.dart';
import 'package:sixora_core/sixora_core.dart';

import '../environment.dart';
import '../l10n.dart';
import '../passkey/passkey_platform.dart';
import '../platform/backup_folder.dart';
import '../platform/credential_provider.dart';
import 'biometric_vault.dart';
import 'error_texts.dart';
import 'file_permissions.dart';
import 'local_server.dart';
import 'local_store.dart';
import 'secret_store.dart';

part 'app_controller_backup.dart';
part 'app_controller_move.dart';
part 'app_controller_sessions.dart';

enum Phase { loading, setup, locked, unlocked }

/// A vault with its decrypted name and key.
class VaultView {
  VaultView(this.dto, this.name, this.key);
  final VaultDto dto;
  final String name;
  final Uint8List key;

  String get id => dto.id;
  bool get canWrite => dto.role.canWrite;
  bool get personal => dto.personal;
  bool get shared =>
      dto.memberCount > 1 || !dto.personal && dto.role != VaultRole.owner;
}

/// A decrypted entry.
class Item {
  Item(this.id, this.vaultId, this.revision, this.entry);
  final String id;
  final String vaultId;
  final int revision;
  final OtpEntry entry;
}

/// Why this device cannot show an entry.
enum UnreadableReason {
  /// The vault's key is not on this device.
  noVault,

  /// Encrypted with another key than the one this device has for the vault.
  wrongKey,

  /// A format this app version does not know, e.g. from a newer version.
  unknownFormat,
}

/// An entry this device cannot read: where it is, since when and why.
class UnreadableEntry {
  const UnreadableEntry(this.id, this.vaultId, this.updatedAt, this.reason);
  final String id;
  final String vaultId;
  final DateTime? updatedAt;
  final UnreadableReason reason;
}

/// A decrypted passkey.
class PasskeyItem {
  PasskeyItem(this.id, this.vaultId, this.revision, this.passkey);
  final String id;
  final String vaultId;
  final int revision;
  final PasskeyEntry passkey;
}

/// What reading the newest backup back found.
class BackupVerification {
  const BackupVerification({
    required this.file,
    required this.files,
    required this.accounts,
    required this.missing,
  });
  final String file;

  /// Backup files in the folder.
  final int files;
  final int accounts;

  /// Accounts here that the backup does not contain (added since).
  final List<String> missing;
}

/// A deleted entry in the recycle bin: an account or a passkey.
class TrashItem {
  TrashItem({
    required this.id,
    required this.vaultId,
    required this.name,
    required this.account,
    required this.deletedAt,
    this.entry,
    this.passkey,
  });
  final String id;
  final String vaultId;
  final String name;
  final String account;
  final DateTime? deletedAt;

  /// Null for a passkey.
  final OtpEntry? entry;

  /// Null for an account.
  final PasskeyEntry? passkey;
}

/// Error for the user, in German.
class UserError implements Exception {
  const UserError(this.message);
  final String message;
  @override
  String toString() => message;
}

/// A check that protects the vaults failed; shown prominently.
class SecurityError extends UserError {
  const SecurityError(super.message);
}

/// An entry of the local mode on its way to a server; [id] is its id there
/// as well, so a move that stops half way does not store it twice.
typedef _MovingEntry = ({
  String id,
  OtpEntry entry,
  String vault,
  bool personal,
  bool trashed,
});

typedef _MovingPasskey = ({
  String id,
  PasskeyEntry passkey,
  String vault,
  bool personal,
  bool trashed,
});

/// The move to a server stopped half way; [AppController.finishMove] goes
/// on. Carries the recovery key of the account just created there, which
/// the user has to see anyway.
class MoveIncomplete extends UserError {
  const MoveIncomplete(super.message, this.recoveryKey);
  final String? recoveryKey;
}

String errorText(Object e) => switch (e) {
  UserError(:final message) => message,
  ApiException() => apiErrorText(e),
  CryptoException(:final message) => coreErrorText(message),
  FormatException(:final message) => coreErrorText(message),
  _ => t.unexpectedError(e),
};

/// State of the whole app: account, lock, vaults, entries and sync.
class AppController extends ChangeNotifier {
  AppController._(
    this.store,
    this.secrets,
    this.settings,
    this.cached, {
    this.passive = false,
  });

  final LocalStore store;
  final SecretStore secrets;
  final AppSettings settings;
  CachedAccount? cached;

  /// Only reads: no sync, no backup, no server. For the autofill window,
  /// which runs beside the app and must not write the same files.
  final bool passive;

  Phase phase = Phase.loading;
  SixoraApi? _api;
  UnlockedKeys? _keys;
  final Map<String, VaultView> _vaults = {};
  List<Item> items = const [];
  List<PasskeyItem> passkeys = const [];

  /// Entries this device cannot read; they stay on the server unchanged.
  List<UnreadableEntry> unreadable = const [];
  int get undecryptable => unreadable.length;

  bool syncing = false;
  String? syncError;

  /// Something that needs the user's attention for security reasons, e.g.
  /// a member's key that suddenly differs.
  String? securityWarning;

  /// Shown once on the welcome screen, e.g. after a remote logout.
  String? notice;
  late final BiometricVault biometrics;

  /// Set after an unlock with the password when Face ID & co. could be
  /// offered; the home screen asks once.
  bool offerBiometrics = false;

  /// Generation of the long-poll loop; a new one stops the old.
  int _watch = 0;
  bool _rotating = false;
  Timer? _backupTimer;

  /// Vaults whose rotation failed since the last unlock: not retried with
  /// every sync.
  final _rotationFailed = <String>{};
  Future<void> _applying = Future.value();

  /// For tests: data in [dir], no keystore and an optional played server.
  @visibleForTesting
  factory AppController.forTest(
    Directory dir, {
    CachedAccount? cached,
    SixoraApi? api,
    bool passive = false,
    BiometricVault? biometrics,
  }) {
    final store = LocalStore(dir);
    final secrets = SecretStore.inFolder(dir);
    LocalServer.folder = Directory(p.join(dir.path, 'local'));
    return AppController._(
        store,
        secrets,
        store.loadSettings(),
        cached,
        passive: passive,
      )
      ..phase = cached == null ? Phase.setup : Phase.locked
      .._api = api
      ..biometrics = biometrics ?? BiometricVault.none(secrets);
  }

  static Future<AppController> create({bool passive = false}) async {
    final base = await getApplicationSupportDirectory();
    final dir = Directory(p.join(base.path, AppEnv.dataFolder));
    await ensurePrivateDirectory(dir);
    final store = LocalStore(dir);
    final secrets = await SecretStore.open(dir);
    LocalServer.folder = Directory(p.join(dir.path, 'local'));
    final c = AppController._(
      store,
      secrets,
      store.loadSettings(),
      store.loadAccount(),
      passive: passive,
    );
    c.phase = c.cached == null ? Phase.setup : Phase.locked;
    if (c.cached != null && !passive) c._api = c._newApi(c.cached!.server);
    c.biometrics = await BiometricVault.open(secrets);
    // Up to 0.1.3 the key sat in the normal keystore entry also on iOS and
    // Android; there it now has to be bound to biometrics, so set it up anew.
    if (BiometricVault.hardwareBound && secrets['quickKey'] != null) {
      await secrets.set('quickKey', null);
      c.settings.quickUnlock = false;
      c.settings.biometricsOffered = false;
      await store.saveSettings(c.settings);
    }
    if (!c.biometrics.available && c.settings.quickUnlock) {
      c.settings.quickUnlock = false;
    }
    if (!passive) unawaited(c._retryClearAutoFill());
    return c;
  }

  SixoraApi _newApi(Uri server) => apiFor(server, token: secrets['token']);

  /// A client for [server]; the local mode answers in the app itself.
  static SixoraApi apiFor(Uri server, {String? token}) =>
      LocalServer.isLocal(server)
      ? LocalServer.api(token: token)
      : SixoraApi(server, token: token);

  AccountBundle? get account => cached?.account;
  List<VaultView> get vaults => _vaults.values.toList();
  VaultView? vault(String id) => _vaults[id];
  List<VaultView> get writableVaults =>
      _vaults.values.where((v) => v.canWrite).toList();
  bool get isAdmin => account?.isAdmin ?? false;
  bool get biometricsAvailable => biometrics.available;

  /// "Face ID", "Touch ID", "Fingerabdruck", "Windows Hello" …
  String get biometricLabel => biometrics.kind ?? t.biometrics;
  bool get quickUnlockReady => settings.quickUnlock && biometrics.available;

  void _offerBiometrics() {
    offerBiometrics =
        biometrics.available &&
        !settings.quickUnlock &&
        !settings.biometricsOffered;
  }

  List<String> get groups {
    final set = <String>{
      for (final i in items)
        if (i.entry.group.isNotEmpty) i.entry.group,
    };
    return set.toList()
      ..sort((a, b) => a.toLowerCase().compareTo(b.toLowerCase()));
  }

  void _notify() => notifyListeners();

  Future<void> saveSettings() async {
    await store.saveSettings(settings);
    notifyListeners();
  }

  static Future<DeviceInfo> deviceInfo() async {
    var name = '';
    try {
      final info = DeviceInfoPlugin();
      if (Platform.isAndroid) {
        final a = await info.androidInfo;
        name = '${a.manufacturer} ${a.model}';
      } else if (Platform.isIOS) {
        final i = await info.iosInfo;
        name = i.name.isNotEmpty ? i.name : i.model;
      } else {
        name = Platform.localHostname;
      }
    } on Object {
      name = Platform.localHostname;
    }
    return DeviceInfo(name: name.trim(), platform: Platform.operatingSystem);
  }

  // --- Setup -----------------------------------------------------------------

  /// Checks a server address and returns its info. Plain HTTP is only
  /// accepted for local addresses.
  static Future<(Uri, ServerInfo)> probe(String address) async {
    var text = address.trim();
    if (text.isEmpty) {
      throw UserError(t.enterServerAddress);
    }
    if (!text.contains('://')) text = 'https://$text';
    final uri = Uri.tryParse(text);
    if (uri == null ||
        uri.host.isEmpty ||
        !{'http', 'https'}.contains(uri.scheme)) {
      throw UserError(t.invalidAddress);
    }
    if (uri.scheme == 'http' && !SixoraApi.isLocalHost(uri.host)) {
      throw UserError(t.httpOnlyLocal);
    }
    final api = SixoraApi(uri);
    try {
      return (api.baseUrl, await api.info());
    } finally {
      api.close();
    }
  }

  /// Creates an account and unlocks it. Returns the recovery key, which the
  /// user has to write down now.
  Future<String> register({
    required Uri server,
    required String serverName,
    required String username,
    required String password,
    String? inviteCode,
  }) async {
    final created = await NewAccount.create(
      username: username,
      password: password,
    );
    final api = apiFor(server);
    final result = await api.register({
      ...created.body,
      'device': (await deviceInfo()).toJson(),
      if (inviteCode != null && inviteCode.trim().isNotEmpty)
        'inviteCode': inviteCode.trim(),
    });
    await _adopt(api, result, serverName);
    _keys = await UnlockedKeys.unlock(result.account, created.kek);
    // [enter] follows once the user has stored the recovery key.
    return created.recoveryKey;
  }

  Future<void> login({
    required Uri server,
    required String serverName,
    required String username,
    required String password,
  }) async {
    final api = apiFor(server);
    final pre = await api.prelogin(username.trim());
    final keys = await derivePasswordKeysAsync(
      password,
      pre.salt,
      KdfParams.fromJson(pre.kdf),
    );
    final result = await api.login(
      username: username.trim(),
      authKey: keys.authKeyB64,
      device: await deviceInfo(),
    );
    await _adopt(api, result, serverName);
    _keys = await UnlockedKeys.unlock(result.account, keys.kek);
    _offerBiometrics();
    await _afterUnlock();
  }

  /// Sets a new password with the recovery key. Returns the new recovery
  /// key (the old one is used up).
  Future<String> recover({
    required Uri server,
    required String serverName,
    required String username,
    required String recoveryKey,
    required String newPassword,
  }) async {
    final api = apiFor(server);
    final recovery = VaultCrypto.recoveryKeys(recoveryKey);
    final start = await api.recoverStart(
      username: username.trim(),
      recoveryAuth: recovery.auth,
    );
    final Uint8List userKey;
    try {
      userKey = await VaultCrypto.decrypt(
        recovery.kek,
        start.recoveryWrappedUserKey,
        aad: 'sixora-user-key|${start.userId}',
      );
    } on CryptoException {
      throw UserError(t.recoveryKeyMismatch);
    }
    final fresh = await newRecoveryFor(userId: start.userId, userKey: userKey);
    final result = await api.recoverFinish({
      'username': username.trim(),
      'recoveryAuth': recovery.auth,
      ...await rewrapForNewPassword(
        userId: start.userId,
        userKey: userKey,
        newPassword: newPassword,
      ),
      'newRecoveryWrappedUserKey': fresh.wrapped,
      'newRecoveryAuth': fresh.auth,
      'device': (await deviceInfo()).toJson(),
    });
    await _adopt(api, result, serverName);
    await _forgetBiometrics();
    _keys = await UnlockedKeys.fromUserKey(result.account, userKey);
    // [enter] follows once the user has stored the new recovery key.
    return fresh.recoveryKey;
  }

  Future<void> _adopt(
    SixoraApi api,
    LoginResult result,
    String serverName,
  ) async {
    final previous = cached;
    final sameAccount =
        previous != null &&
        previous.account.id == result.account.id &&
        previous.server == api.baseUrl;
    cached = sameAccount
        ? (previous
            ..account = result.account
            ..serverName = serverName)
        : CachedAccount(
            server: api.baseUrl,
            serverName: serverName,
            account: result.account,
          );
    if (!sameAccount) await _forgetBiometrics();
    await secrets.set('token', result.token);
    _api?.close();
    _api = api;
    await store.saveAccount(cached!);
  }

  // --- Lock ------------------------------------------------------------------

  Future<void> unlockWithPassword(String password) async {
    final c = cached!;
    final kdf = KdfParams.fromJson(c.account.kdf);
    final keys = await derivePasswordKeysAsync(password, c.account.salt, kdf);
    try {
      _keys = await UnlockedKeys.unlock(c.account, keys.kek);
    } on CryptoException {
      if (passive) throw UserError(t.masterPasswordWrong);
      // Either a typo, or the password was changed on another device: then
      // the server has a new salt, this device was logged out there, and
      // logging in fetches the new keys. Typos never reach the login.
      String? salt;
      try {
        salt = (await _api!.prelogin(c.account.username)).salt;
      } on ApiException {
        salt = null;
      }
      if (salt == null || salt == c.account.salt) {
        throw UserError(t.masterPasswordWrong);
      }
      await login(
        server: c.server,
        serverName: c.serverName,
        username: c.account.username,
        password: password,
      );
      return;
    }
    if (secrets['token'] == null && !passive) {
      // No session (e.g. Linux without keystore after a logout): log in
      // with the auth key derived just now.
      try {
        final result = await _api!.login(
          username: c.account.username,
          authKey: keys.authKeyB64,
          device: await deviceInfo(),
        );
        await secrets.set('token', result.token);
      } on ApiException catch (e) {
        if (e.offline) {
          // A real connection failure is harmless: codes work offline and
          // the next sync can create a session later.
        } else {
          _wipeKeys();
          if (e.unauthorized || e.code == 'disabled') {
            await logout(
              notice: e.code == 'disabled'
                  ? t.accountDisabledNotice
                  : t.deviceSignedOutNotice,
            );
            throw UserError(t.signedOut);
          }
          rethrow;
        }
      }
    }
    _offerBiometrics();
    await _afterUnlock();
  }

  /// Most extensions kept as connected; the oldest goes first.
  static const maxLinkedBrowsers = 10;

  /// A browser extension asks to be connected (see `BrowserLink`): only
  /// while Sixora is unlocked, and only if the user agrees in [confirm]
  /// (a dialog showing the extension's code). Remembers its [publicKey]
  /// and returns a copy of the user key, or null.
  Future<Uint8List?> pairBrowser({
    required String publicKey,
    required String browser,
    required Future<bool> Function() confirm,
  }) async {
    if (phase != Phase.unlocked || !await confirm()) return null;
    final keys = _keys;
    if (keys == null || phase != Phase.unlocked) return null;
    final linked = [
      for (final b in settings.linkedBrowsers)
        if (b.publicKey != publicKey) b,
      LinkedBrowser(
        publicKey: publicKey,
        browser: browser,
        added: DateTime.now(),
      ),
    ];
    settings.linkedBrowsers = linked.length > maxLinkedBrowsers
        ? linked.sublist(linked.length - maxLinkedBrowsers)
        : linked;
    await saveSettings();
    return Uint8List.fromList(keys.userKey);
  }

  bool isLinkedBrowser(String publicKey) =>
      settings.linkedBrowsers.any((b) => b.publicKey == publicKey);

  Future<void> unlinkBrowser(String publicKey) async {
    settings.linkedBrowsers = [
      for (final b in settings.linkedBrowsers)
        if (b.publicKey != publicKey) b,
    ];
    await saveSettings();
  }

  /// For a connected browser extension: a copy of the user key while the
  /// app is unlocked.
  Uint8List? get browserSessionKey {
    final keys = _keys;
    if (phase != Phase.unlocked || keys == null) return null;
    return Uint8List.fromList(keys.userKey);
  }

  static const _browserLinkKey = 'browserLinkKey';

  /// The app's key pair for extensions that take it along when they are
  /// unlocked. Kept like the session token, so a locked app can use it.
  Future<({String publicKey, Uint8List privateKey})> _browserLinkKeys() async {
    final text = secrets[_browserLinkKey];
    if (text != null) {
      try {
        final j = (jsonDecode(text) as Map).cast<String, Object?>();
        return (
          publicKey: j['publicKey']! as String,
          privateKey: base64.decode(j['privateKey']! as String),
        );
      } on Object {
        // Damaged: a new one, which extensions learn at the next unlock.
      }
    }
    final keys = await VaultCrypto.newKeyPair();
    await secrets.set(
      _browserLinkKey,
      jsonEncode({
        'publicKey': keys.publicKey,
        'privateKey': base64.encode(keys.privateKey),
      }),
    );
    return keys;
  }

  Future<String> get browserLinkPublicKey async =>
      (await _browserLinkKeys()).publicKey;

  /// A connected extension was unlocked with the master password and takes
  /// the app along. Only a key that opens the account does anything: whoever
  /// has one can read the vault anyway. Whether the app is open now.
  Future<bool> unlockWithSealedUserKey(String sealedUserKey) async {
    if (phase == Phase.unlocked) return true;
    final account = cached?.account;
    if (phase != Phase.locked || account == null) return false;
    final UnlockedKeys opened;
    try {
      final own = await _browserLinkKeys();
      final userKey = await VaultCrypto.unseal(
        sealedUserKey,
        own.privateKey,
        own.publicKey,
      );
      opened = await UnlockedKeys.fromUserKey(account, userKey);
    } on CryptoException {
      return false;
    }
    return _openWith(opened);
  }

  /// Takes over [opened] unless something else opened or changed the app
  /// meanwhile. Whether the app is open now.
  Future<bool> _openWith(UnlockedKeys opened) async {
    if (phase != Phase.locked) {
      opened.userKey.fillRange(0, opened.userKey.length, 0);
      opened.privateKey.fillRange(0, opened.privateKey.length, 0);
      return phase == Phase.unlocked;
    }
    _keys = opened;
    await _afterUnlock();
    return true;
  }

  /// A connected browser extension asks to be unlocked. While Sixora is
  /// unlocked the user confirms with biometrics, or with [confirm] (a
  /// dialog) where there are none; while it is locked, quick unlock opens
  /// the app along with the extension. Returns a copy of the user key, or
  /// null.
  Future<Uint8List?> approveBrowserUnlock({
    required String reason,
    required Future<bool> Function() confirm,
  }) async {
    if (phase == Phase.unlocked) {
      final ok = biometrics.available
          ? switch (await biometrics.confirm(reason)) {
              BiometricResult.unlocked => true,
              BiometricResult.password => await confirm(),
              _ => false,
            }
          : await confirm();
      final keys = _keys;
      if (!ok || keys == null || phase != Phase.unlocked) return null;
      return Uint8List.fromList(keys.userKey);
    }
    if (phase == Phase.locked && quickUnlockReady) {
      final (result, userKey) = await biometrics.unlock(reason: reason);
      if (result != BiometricResult.unlocked || userKey == null) return null;
      final UnlockedKeys opened;
      try {
        // Only a key that opens the account goes out.
        opened = await UnlockedKeys.fromUserKey(cached!.account, userKey);
      } on CryptoException {
        return null;
      }
      final copy = Uint8List.fromList(userKey);
      await _openWith(opened);
      return copy;
    }
    return null;
  }

  /// Null when unlocked; otherwise why not ([BiometricResult.cancelled] or
  /// [BiometricResult.password]), so the lock screen can turn to the master
  /// password.
  Future<BiometricResult?> unlockWithBiometrics() async {
    final (result, userKey) = await biometrics.unlock();
    switch (result) {
      case BiometricResult.cancelled || BiometricResult.password:
        return result;
      case BiometricResult.invalidated:
        await _forgetBiometrics();
        throw UserError(t.biometricsInvalidatedEnrolled(biometricLabel));
      case BiometricResult.unlocked:
        break;
    }
    try {
      _keys = await UnlockedKeys.fromUserKey(cached!.account, userKey!);
    } on CryptoException {
      await _forgetBiometrics();
      throw UserError(t.biometricsInvalidated(biometricLabel));
    }
    await _afterUnlock();
    return null;
  }

  /// Turns unlocking with biometrics on or off; false if the user did not
  /// confirm.
  Future<bool> setQuickUnlock(bool enabled) async {
    settings.biometricsOffered = true;
    if (enabled) {
      final bool ok;
      try {
        ok = await biometrics.enable(_keys!.userKey);
      } on PlatformException catch (e) {
        await biometrics.disable();
        await saveSettings();
        throw UserError(
          t.biometricsSetupFailed(biometricLabel, e.message ?? e.code),
        );
      }
      if (!ok) {
        await biometrics.disable();
        await saveSettings();
        return false;
      }
    } else {
      await biometrics.disable();
    }
    settings.quickUnlock = enabled;
    await saveSettings();
    return true;
  }

  Future<void> _forgetBiometrics() async {
    await biometrics.disable();
    settings.quickUnlock = false;
    await store.saveSettings(settings);
  }

  /// Opens the vault after registration or recovery.
  Future<void> enter() {
    _offerBiometrics();
    return _afterUnlock();
  }

  Future<void> _afterUnlock() async {
    await _decryptAll();
    final resume = await _unsealMove();
    phase = Phase.unlocked;
    notifyListeners();
    if (passive) return;
    unawaited(sync());
    _startWatching();
    _scheduleBackup();
    if (resume) unawaited(_resumeMove());
  }

  /// Keeps one request waiting at the server: changes from other devices
  /// arrive within a moment instead of with the next poll.
  void _startWatching() {
    final generation = ++_watch;
    // Without a server no other device changes anything.
    if (isLocal) return;
    unawaited(_watchLoop(generation));
  }

  void _stopWatching() => _watch++;

  /// App in the background: no open connection; back in front: catch up.
  void pauseSync() => _stopWatching();

  void resumeSync() {
    if (phase != Phase.unlocked) return;
    // AutoFill may have been switched off in the iOS settings meanwhile:
    // the next refresh asks iOS again and drops the copy then.
    _autoFillDigest = null;
    unawaited(refreshAutoFill());
    unawaited(sync());
    _startWatching();
  }

  Future<void> _watchLoop(int generation) async {
    var backoff = const Duration(seconds: 5);
    bool current() => generation == _watch && phase == Phase.unlocked;
    while (current()) {
      final since = cached?.cursor ?? 0;
      final started = DateTime.now();
      try {
        final result = await _online(
          (api) => api.sync(since, wait: const Duration(seconds: 25)),
        );
        if (!current()) return;
        await _apply(result);
        if (!current()) return;
        syncError = null;
        notifyListeners();
        backoff = const Duration(seconds: 5);
        // A server without long poll answers at once: then poll gently.
        if (result.cursor == since &&
            DateTime.now().difference(started) < const Duration(seconds: 2)) {
          await Future<void>.delayed(const Duration(seconds: 30));
        }
      } on Object catch (e) {
        if (!current()) return;
        syncError = errorText(e);
        notifyListeners();
        await Future<void>.delayed(backoff);
        backoff = backoff * 2 > const Duration(minutes: 1)
            ? const Duration(minutes: 1)
            : backoff * 2;
      }
    }
  }

  /// Applies sync results one after another.
  Future<void> _apply(SyncResult result) =>
      _applying = _applying.then((_) => _applySync(result));

  void lock() {
    if (phase != Phase.unlocked) return;
    _stopWatching();
    _sealMove();
    _moving = null;
    _movingPasskeys = null;
    _moveLeft = 0;
    _rotationFailed.clear();
    _backupTimer?.cancel();
    _wipeKeys();
    items = const [];
    passkeys = const [];
    unreadable = const [];
    _autoFillDigest = null;
    _autoFillGeneration++;
    phase = Phase.locked;
    notifyListeners();
  }

  void _wipeKeys() {
    final keys = _keys;
    if (keys != null) {
      keys.userKey.fillRange(0, keys.userKey.length, 0);
      keys.privateKey.fillRange(0, keys.privateKey.length, 0);
    }
    for (final v in _vaults.values) {
      v.key.fillRange(0, v.key.length, 0);
    }
    _vaults.clear();
    _keys = null;
  }

  /// Logs out this device and removes all local data.
  Future<void> logout({String? notice}) async {
    _stopWatching();
    final api = _api;
    if (api != null && notice == null) {
      try {
        await api.logout();
      } on ApiException {
        // The session expires on the server anyway.
      }
    }
    api?.close();
    _api = null;
    _wipeKeys();
    items = const [];
    passkeys = const [];
    unreadable = const [];
    _moving = null;
    _movingPasskeys = null;
    _movingSealed = null;
    _moveLeft = 0;
    _backupTimer?.cancel();
    cached = null;
    unawaited(PasskeyPlatform.setIndex(null));
    this.notice = notice;
    phase = Phase.setup;
    // Closes the open pages at once: a sync still under way must not
    // redraw them without an account.
    notifyListeners();
    if (!await _clearAutoFill()) {
      this.notice = [?notice, t.autoFillClearFailed].join(' ');
      notifyListeners();
    }
    await store.deleteAccount();
    await biometrics.disable();
    await secrets.clear();
    settings.quickUnlock = false;
    settings.biometricsOffered = false;
    // The key belongs to this account; the folder may stay.
    settings.backupKey = null;
    // Connected extensions were connected to this account; the link
    // starts again only when switched on for the next account.
    settings.linkedBrowsers = [];
    settings.browserUnlock = false;
    await store.saveSettings(settings);
    notifyListeners();
  }

  // --- Sync ------------------------------------------------------------------

  /// Runs [action] against the server and turns a revoked session into a
  /// local logout.
  Future<T> _online<T>(Future<T> Function(SixoraApi api) action) async {
    final api = _api;
    if (api == null || api.token == null) {
      throw UserError(t.noSession);
    }
    try {
      return await action(api);
    } on ApiException catch (e) {
      if (e.unauthorized || e.code == 'disabled') {
        await logout(
          notice: e.code == 'disabled'
              ? t.accountDisabledNotice
              : t.deviceSignedOutNotice,
        );
        throw UserError(t.signedOut);
      }
      if (e.offline) {
        throw UserError(t.noServerConnection(apiErrorText(e)));
      }
      rethrow;
    }
  }

  Future<void> sync() async {
    if (phase != Phase.unlocked || syncing || _api?.token == null) return;
    syncing = true;
    notifyListeners();
    try {
      final result = await _online((api) => api.sync(cached!.cursor));
      await _apply(result);
      syncError = null;
    } on UserError catch (e) {
      syncError = e.message;
    } on Object catch (e) {
      syncError = errorText(e);
    } finally {
      syncing = false;
      if (phase == Phase.unlocked) notifyListeners();
    }
  }

  void _mergeEntries(CachedAccount c, SyncResult r) {
    final ids = {for (final v in r.vaults) v.id};
    c.vaults
      ..clear()
      ..addAll({for (final v in r.vaults) v.id: v});
    c.entries.removeWhere(
      (_, e) => !ids.contains(e.vaultId) || r.resetVaults.contains(e.vaultId),
    );
    for (final e in r.entries) {
      if (e.deleted) {
        c.entries.remove(e.id);
      } else {
        c.entries[e.id] = e;
      }
    }
    c.cursor = r.cursor;
  }

  /// The passkey window, beside the app: the current state from the server,
  /// in memory only, as the files belong to the app. Offline or slow, it
  /// goes on with what is stored.
  Future<void> refreshWindow() async {
    final c = cached;
    if (c == null || isLocal || phase != Phase.unlocked) return;
    final api = _newApi(c.server);
    try {
      final r = await api.sync(c.cursor).timeout(const Duration(seconds: 6));
      if (r.cursor < c.cursor) return;
      _mergeEntries(c, r);
      await _decryptAll();
      await _publishPasskeyIndex();
      notifyListeners();
    } on Object {
      // What is stored will do.
    } finally {
      api.close();
    }
  }

  Future<void> _applySync(SyncResult r) async {
    final c = cached;
    // An answer older than what is stored (a long poll that overlapped a
    // manual sync) would bring back outdated entries.
    if (c == null || r.cursor < c.cursor) return;
    _mergeEntries(c, r);
    c.lastSync = DateTime.now();
    final sessions = r.sessions;
    if (sessions != null) {
      c.sessions = sessions;
      final ids = {for (final s in sessions) s.id};
      // The first time, everything already there counts as known.
      c.knownSessions = c.knownSessions == null
          ? ids
          : c.knownSessions!.intersection(ids);
    }
    await store.saveAccount(c);
    if (phase == Phase.unlocked) {
      await _decryptAll();
      _scheduleBackup();
      if (r.vaults.any((v) => v.rotationPending && v.role == VaultRole.owner)) {
        unawaited(Future(_rotatePending));
      }
    }
  }

  // --- Key rotation ----------------------------------------------------------

  /// A member left one of my vaults: replace its key, so the old one opens
  /// nothing written from now on.
  Future<void> _rotatePending() async {
    if (_rotating) return;
    _rotating = true;
    try {
      final pending = [
        for (final v in cached?.vaults.values ?? const <VaultDto>[])
          if (v.rotationPending &&
              v.role == VaultRole.owner &&
              !_rotationFailed.contains(v.id))
            v.id,
      ];
      for (final id in pending) {
        try {
          await rotateVault(id);
        } on SecurityError catch (e) {
          _rotationFailed.add(id);
          securityWarning = e.message;
          notifyListeners();
        } on Object catch (e) {
          _rotationFailed.add(id);
          debugPrint('Schlüsselwechsel für $id fehlgeschlagen: $e');
        }
      }
    } finally {
      _rotating = false;
    }
  }

  /// Re-encrypts the vault, its recycle bin and every member's copy of the
  /// key with a fresh key. Retries when something changed meanwhile.
  Future<void> rotateVault(String vaultId) async {
    for (var attempt = 0; ; attempt++) {
      final vault = _vaults[vaultId];
      if (vault == null || phase != Phase.unlocked) return;
      final members = await this.members(vaultId);
      final trash = await _online((api) => api.trash());
      final rotation = await rotateVaultKey(
        oldKey: vault.key,
        vaultId: vaultId,
        keyVersion: vault.dto.keyVersion,
        name: vault.name,
        members: members,
        entries: [
          for (final e in cached!.entries.values)
            if (e.vaultId == vaultId && !e.deleted) e,
        ],
        trash: [
          for (final e in trash)
            if (e.vaultId == vaultId) e,
        ],
      );
      try {
        await _online((api) => api.rotateVault(vaultId, rotation.body));
        break;
      } on ApiException catch (e) {
        if (!e.conflict || attempt >= 2) rethrow;
        await _syncNow();
      }
    }
    await _syncNow();
  }

  /// A sync that waits for one already running.
  Future<void> _syncNow() async {
    final result = await _online((api) => api.sync(cached!.cursor));
    await _apply(result);
    notifyListeners();
  }

  Future<void> _decryptAll() async {
    final c = cached!;
    final keys = _keys!;
    for (final id in _vaults.keys.toList()) {
      if (c.vaults[id]?.sealedKey != _vaults[id]!.dto.sealedKey) {
        _vaults.remove(id);
      }
    }
    for (final dto in c.vaults.values) {
      try {
        final key = _vaults[dto.id]?.key ?? await keys.openVaultKey(dto);
        final name = await UnlockedKeys.decryptVaultName(
          key,
          dto.id,
          dto.encryptedName,
        );
        _vaults[dto.id] = VaultView(dto, name, key);
      } on CryptoException {
        _vaults.remove(dto.id);
      }
    }
    final list = <Item>[];
    final found = <PasskeyItem>[];
    final broken = <UnreadableEntry>[];
    void unreadableAs(EntryDto e, UnreadableReason why) =>
        broken.add(UnreadableEntry(e.id, e.vaultId, e.updatedAt, why));
    for (final e in c.entries.values) {
      final vault = _vaults[e.vaultId];
      if (vault == null) {
        unreadableAs(e, UnreadableReason.noVault);
        continue;
      }
      try {
        switch (await UnlockedKeys.decryptRecord(
          vault.key,
          e.vaultId,
          e.id,
          e.data,
        )) {
          case OtpRecord(:final entry):
            list.add(Item(e.id, e.vaultId, e.revision, entry));
          case PasskeyRecord(:final passkey):
            found.add(PasskeyItem(e.id, e.vaultId, e.revision, passkey));
        }
      } on CryptoException catch (err) {
        // An envelope of another version is a format question, not a key.
        unreadableAs(
          e,
          err.message == 'Unbekanntes Format'
              ? UnreadableReason.unknownFormat
              : UnreadableReason.wrongKey,
        );
      } on Object {
        unreadableAs(e, UnreadableReason.unknownFormat);
      }
    }
    list.sort(_compare);
    found.sort(
      (a, b) => a.passkey.label.toLowerCase().compareTo(
        b.passkey.label.toLowerCase(),
      ),
    );
    items = list;
    passkeys = found;
    unreadable = broken;
    if (!passive) {
      unawaited(_publishPasskeyIndex());
      unawaited(refreshAutoFill());
    }
  }

  static int _compare(Item a, Item b) {
    if (a.entry.favorite != b.entry.favorite) return a.entry.favorite ? -1 : 1;
    final byName = a.entry.displayName.toLowerCase().compareTo(
      b.entry.displayName.toLowerCase(),
    );
    return byName != 0 ? byName : a.entry.account.compareTo(b.entry.account);
  }

  // --- Entries ---------------------------------------------------------------

  Future<void> _storeEntry(EntryDto dto) async {
    final c = cached!;
    if (dto.deleted) {
      c.entries.remove(dto.id);
    } else {
      c.entries[dto.id] = dto;
    }
    await store.saveAccount(c);
    await _decryptAll();
    notifyListeners();
    _scheduleBackup();
  }

  Future<T> _write<T>(Future<T> Function(SixoraApi api) action) async {
    try {
      return await _online(action);
    } on ApiException catch (e) {
      if (e.code == 'key_changed') {
        await sync();
        throw UserError(t.vaultKeyRenewed);
      }
      if (e.conflict) {
        await sync();
        throw UserError(t.entryChangedElsewhere);
      }
      rethrow;
    }
  }

  /// Creates ([item] null) or updates an entry.
  Future<void> saveEntry(
    OtpEntry entry, {
    required String vaultId,
    Item? item,
  }) async {
    entry.validate();
    if (item != null && item.vaultId != vaultId) {
      await moveEntry(item, vaultId, entry: entry);
      return;
    }
    final vault = _vaults[vaultId];
    if (vault == null || !vault.canWrite) {
      throw UserError(t.vaultReadOnly);
    }
    final id = item?.id ?? VaultCrypto.newId();
    final data = await UnlockedKeys.encryptEntry(vault.key, vaultId, id, entry);
    final dto = await _write(
      (api) => api.putEntry(
        id: id,
        vaultId: vaultId,
        data: data,
        baseRevision: item?.revision ?? 0,
        keyVersion: vault.dto.keyVersion,
      ),
    );
    await _storeEntry(dto);
  }

  /// Moving means: create in the target, then delete in the source (the
  /// ciphertext is bound to its vault).
  Future<void> moveEntry(
    Item item,
    String targetVaultId, {
    OtpEntry? entry,
  }) async {
    await saveEntry(entry ?? item.entry, vaultId: targetVaultId);
    await deleteEntry(item);
  }

  Future<void> deleteEntry(Item item) async {
    final dto = await _write(
      (api) => api.deleteEntry(item.id, baseRevision: item.revision),
    );
    await _storeEntry(dto);
  }

  /// HOTP: the shown code is used up, so the counter moves on.
  Future<void> nextHotp(Item item) => saveEntry(
    item.entry.copyWith(counter: item.entry.counter + 1),
    vaultId: item.vaultId,
    item: item,
  );

  Future<void> toggleFavorite(Item item) => saveEntry(
    item.entry.copyWith(favorite: !item.entry.favorite),
    vaultId: item.vaultId,
    item: item,
  );

  /// Imports entries one by one; returns how many were added.
  Future<int> importEntries(
    List<OtpEntry> entries, {
    required String vaultId,
    void Function(int done)? progress,
  }) async {
    var done = 0;
    for (final e in entries) {
      await saveEntry(e, vaultId: vaultId);
      done++;
      progress?.call(done);
    }
    return done;
  }

  bool isDuplicate(OtpEntry e) => items.any((i) => i.entry.sameKeyAs(e));

  // --- Passkeys ----------------------------------------------------------

  /// For the Android service, which decides while locked whether to offer
  /// a passkey for a site.
  Future<void> _publishPasskeyIndex() => PasskeyPlatform.setIndex(
    passkeyIndex(
      passkeys.map((p) => p.passkey.rpId),
      base64.encode(VaultCrypto.randomBytes(16)),
    ),
  );

  /// Makes a passkey in the Android window, which runs beside the app: it
  /// goes to the server directly, and the app gets it with its next sync.
  /// The local mode has its database in the app, so it is not reachable
  /// from here.
  Future<Map<String, Object?>> createPasskeyFromWindow(
    PasskeyRequest request, {
    required bool userVerified,
  }) async {
    if (isLocal) throw UserError(t.passkeyNeedsServer);
    final writable = writableVaults
      ..sort((a, b) => a.personal == b.personal ? 0 : (a.personal ? -1 : 1));
    if (writable.isEmpty) throw UserError(t.vaultReadOnly);
    final same = passkeys
        .where(
          (p) =>
              p.passkey.rpId == request.rpId &&
              p.passkey.userHandle == request.userHandle,
        )
        .firstOrNull;
    final vault = same == null
        ? writable.first
        : _vaults[same.vaultId] ?? writable.first;
    final passkey = WebAuthn.create(
      rpId: request.rpId,
      rpName: request.rpName,
      userHandle: request.userHandle,
      userName: request.userName,
      displayName: request.displayName,
    );
    final id = same?.id ?? VaultCrypto.newId();
    final data = await UnlockedKeys.encryptPasskey(
      vault.key,
      vault.id,
      id,
      passkey,
    );
    final api = _newApi(cached!.server);
    try {
      await api.putEntry(
        id: id,
        vaultId: vault.id,
        data: data,
        baseRevision: same?.revision ?? 0,
        keyVersion: vault.dto.keyVersion,
      );
    } on ApiException catch (e) {
      throw e.offline
          ? UserError(t.passkeyOffline)
          : UserError(apiErrorText(e));
    } finally {
      api.close();
    }
    passkeys = [
      for (final p in passkeys)
        if (p.id != id) p,
      PasskeyItem(id, vault.id, (same?.revision ?? 0) + 1, passkey),
    ];
    await _publishPasskeyIndex();
    return request.created(passkey, userVerified: userVerified);
  }

  /// Android autofill: the accounts confirmed on this device for [app]
  /// ([AutofillRequest.appKey]: package and signing certificate).
  Set<String> autofillConfirmed(String app) =>
      store.loadAutofillApps()[app] ?? const {};

  /// Remembers that the user put [entryId]'s code into [app] on purpose.
  Future<void> confirmAutofill(String app, String entryId) async {
    final apps = store.loadAutofillApps()
      // Up to 0.1.31 by package name alone, which another app can take
      // over after an uninstall: those no longer count.
      ..removeWhere((key, _) => !key.contains('#'));
    (apps[app] ??= {}).add(entryId);
    await store.saveAutofillApps(apps);
  }

  bool hasPasskey(PasskeyEntry p) =>
      passkeys.any((k) => k.passkey.credentialId == p.credentialId);

  /// Whether this device lists passkeys. Before iOS 17 an iPhone has no way
  /// to use them, so there they stay out of sight. They are still loaded:
  /// backups and a move to another server must not lose them.
  bool get showsPasskeys =>
      defaultTargetPlatform != TargetPlatform.iOS ||
      CredentialProvider.supported;

  // --- iOS AutoFill ---------------------------------------------------------

  /// SHA-256 of what the AutoFill extension holds now: nothing is sent
  /// again unchanged, and no plaintext copy stays in memory for it.
  String? _autoFillDigest;

  /// The refresh under way, and whether another one was asked for meanwhile.
  Future<void>? _autoFillRun;
  bool _autoFillAgain = false;

  /// Goes up with every lock and sign-out: a refresh that started before
  /// must not publish or upload afterwards.
  int _autoFillGeneration = 0;

  /// The account the AutoFill copy belongs to: server and user.
  String get _autoFillAccount => '${cached!.server}#${cached!.account.id}';

  /// Hands the AutoFill extension the current passkeys and accounts, after
  /// putting the passkeys it made into the vault. Asked while one runs, it
  /// runs once more afterwards with what is current then.
  Future<void> refreshAutoFill() {
    if (!CredentialProvider.supported) return Future.value();
    final running = _autoFillRun;
    if (running != null) {
      _autoFillAgain = true;
      return running;
    }
    late final Future<void> run;
    run = _refreshAutoFill().whenComplete(() {
      if (identical(_autoFillRun, run)) _autoFillRun = null;
    });
    return _autoFillRun = run;
  }

  /// Signed out: the copy and the QuickType entries go. A refresh still
  /// under way publishes nothing more (its generation is over), and one
  /// already sent to iOS reaches it before this "clear", which the native
  /// side then lets win. Waiting for that refresh here could wait forever:
  /// it may itself be what signs out (a rejected session during an upload).
  ///
  /// False if something stayed; then the next start tries again
  /// ([AppSettings.autoFillClearPending]).
  Future<bool> _clearAutoFill() async {
    _autoFillGeneration++;
    _autoFillDigest = null;
    if (!CredentialProvider.supported) return true;
    var cleared = true;
    try {
      await CredentialProvider.clear();
    } on Object catch (e) {
      debugPrint('AutoFill: $e');
      cleared = false;
    }
    if (settings.autoFillClearPending != !cleared) {
      settings.autoFillClearPending = !cleared;
      await store.saveSettings(settings);
    }
    return cleared;
  }

  /// At the start, without an account: what an earlier sign-out left for
  /// AutoFill goes now.
  Future<void> _retryClearAutoFill() async {
    if (!settings.autoFillClearPending || cached != null) return;
    if (!await _clearAutoFill()) {
      notice = t.autoFillClearFailed;
      notifyListeners();
    }
  }

  Future<void> _refreshAutoFill() async {
    do {
      _autoFillAgain = false;
      final generation = _autoFillGeneration;
      bool current() =>
          generation == _autoFillGeneration && phase == Phase.unlocked;
      try {
        final pending = await _takeAutoFillInbox(current);
        if (!current()) return;
        final inVault = {for (final p in passkeys) p.passkey.credentialId};
        final payload = autoFillPayload(
          account: _autoFillAccount,
          passkeys: [
            for (final p in passkeys) (id: p.id, passkey: p.passkey),
            // Not in the vault yet (offline, no writable vault): the website
            // knows them already, so AutoFill must keep offering them.
            for (final w in pending)
              if (!inVault.contains(w.passkey.credentialId))
                (id: w.id, passkey: w.passkey),
          ],
          accounts: [for (final i in items) (id: i.id, entry: i.entry)],
        );
        final digest = base64.encode(WebAuthn.hash(utf8.encode(payload)));
        if (digest == _autoFillDigest) continue;
        final published = await CredentialProvider.publish(payload);
        if (!current()) return;
        _autoFillDigest = published ? digest : null;
        // The copy and the QuickType entries of before are replaced.
        if (published && settings.autoFillClearPending) {
          settings.autoFillClearPending = false;
          await store.saveSettings(settings);
        }
      } on Object catch (e) {
        debugPrint('AutoFill: $e');
      }
    } while (_autoFillAgain);
  }

  /// Passkeys made in the AutoFill extension go into the first writable
  /// vault, the personal one if possible. Only those of the account signed
  /// in now: after a change of account the others wait for theirs. One that
  /// is already there (made again after an upload that got no answer) only
  /// leaves the inbox. Returns this account's passkeys still waiting.
  /// An unreadable inbox must not stop the copy from being updated.
  Future<List<({String id, String account, PasskeyEntry passkey})>>
  _takeAutoFillInbox(bool Function() current) async {
    final account = _autoFillAccount;
    List<({String id, String account, PasskeyEntry passkey})> inbox;
    try {
      inbox = await CredentialProvider.inbox();
    } on Object catch (e) {
      debugPrint('AutoFill inbox: $e');
      return const [];
    }
    final waiting = [
      for (final w in inbox)
        // The first version did not mark them; it only ever had one account.
        if (w.account == account || w.account.isEmpty) w,
    ];
    if (waiting.isEmpty || !current()) return waiting;
    final writable = writableVaults
      ..sort((a, b) => a.personal == b.personal ? 0 : (a.personal ? -1 : 1));
    if (writable.isEmpty) return waiting;
    final done = <String>[];
    for (final w in waiting) {
      if (!current()) break;
      if (!hasPasskey(w.passkey)) {
        try {
          await addPasskey(w.passkey, vaultId: writable.first.id);
        } on Object catch (e) {
          // Offline: it stays in the inbox for the next time.
          debugPrint('AutoFill inbox: $e');
          continue;
        }
      }
      done.add(w.id);
    }
    if (done.isNotEmpty && current()) {
      await CredentialProvider.inboxDone(done);
    }
    return [
      for (final w in waiting)
        if (!done.contains(w.id)) w,
    ];
  }

  /// Stores a passkey that came from a backup or another server.
  Future<void> addPasskey(
    PasskeyEntry passkey, {
    required String vaultId,
  }) async {
    final vault = _vaults[vaultId];
    if (vault == null || !vault.canWrite) {
      throw UserError(t.vaultReadOnly);
    }
    final id = VaultCrypto.newId();
    final data = await UnlockedKeys.encryptPasskey(
      vault.key,
      vaultId,
      id,
      passkey,
    );
    final dto = await _write(
      (api) => api.putEntry(
        id: id,
        vaultId: vaultId,
        data: data,
        baseRevision: 0,
        keyVersion: vault.dto.keyVersion,
      ),
    );
    await _storeEntry(dto);
  }

  Future<void> deletePasskey(PasskeyItem item) async {
    final dto = await _write(
      (api) => api.deleteEntry(item.id, baseRevision: item.revision),
    );
    await _storeEntry(dto);
  }

  // --- Recycle bin -------------------------------------------------------

  /// Deleted entries of the last 30 days that this device can decrypt.
  Future<List<TrashItem>> trash() async {
    final bin = await _readTrash();
    return showsPasskeys
        ? bin.items
        : [
            for (final i in bin.items)
              if (i.entry != null) i,
          ];
  }

  /// Everything in the recycle bin, passkeys included; [unreadable] counts
  /// what cannot be opened here.
  Future<({List<TrashItem> items, int unreadable})> _readTrash() async {
    final dtos = await _online((api) => api.trash());
    final out = <TrashItem>[];
    var unreadable = 0;
    for (final e in dtos) {
      final vault = _vaults[e.vaultId];
      if (vault == null) {
        unreadable++;
        continue;
      }
      try {
        final record = await UnlockedKeys.decryptRecord(
          vault.key,
          e.vaultId,
          e.id,
          e.data,
        );
        out.add(switch (record) {
          OtpRecord(:final entry) => TrashItem(
            id: e.id,
            vaultId: e.vaultId,
            name: entry.displayName,
            account: entry.account,
            deletedAt: e.deletedAt,
            entry: entry,
          ),
          PasskeyRecord(:final passkey) => TrashItem(
            id: e.id,
            vaultId: e.vaultId,
            name: passkey.label,
            account: passkey.account,
            deletedAt: e.deletedAt,
            passkey: passkey,
          ),
        });
      } on Object {
        // Not readable: leave it out.
        unreadable++;
      }
    }
    return (items: out, unreadable: unreadable);
  }

  Future<void> restore(TrashItem t) async {
    final dto = await _write((api) => api.restoreEntry(t.id));
    await _storeEntry(dto);
  }

  Future<void> purge(TrashItem t) => _online((api) => api.purgeEntry(t.id));

  // --- Vaults ----------------------------------------------------------------

  /// Returns the id of the new vault, which is known here once this returns.
  Future<String> createVault(String name) async {
    final id = VaultCrypto.newId();
    final key = VaultCrypto.randomBytes(32);
    await _online(
      (api) async => api.createVault(
        id: id,
        encryptedName: await UnlockedKeys.encryptVaultName(
          key,
          id,
          name.trim(),
        ),
        sealedKey: await VaultCrypto.seal(key, _keys!.publicKey),
      ),
    );
    await _syncNow();
    return id;
  }

  Future<void> renameVault(VaultView vault, String name) async {
    final encrypted = await UnlockedKeys.encryptVaultName(
      vault.key,
      vault.id,
      name.trim(),
    );
    await _write(
      (api) => api.renameVault(
        vault.id,
        encrypted,
        keyVersion: vault.dto.keyVersion,
      ),
    );
    await sync();
  }

  Future<void> deleteVault(VaultView vault) async {
    await _online((api) => api.deleteVault(vault.id));
    await sync();
  }

  /// The vault's members, each key checked against the trusted keys.
  Future<List<MemberDto>> members(String vaultId) async {
    final list = await _online((api) => api.members(vaultId));
    await _trust([
      for (final m in list)
        (userId: m.userId, username: m.username, publicKey: m.publicKey),
    ]);
    return list;
  }

  Future<UserDto> lookupUser(String username) =>
      _online((api) => api.lookupUser(username.trim()));

  String get myFingerprint => VaultCrypto.fingerprint(account!.publicKey);

  Future<void> share(VaultView vault, UserDto user, VaultRole role) async {
    await _trust([
      (userId: user.id, username: user.username, publicKey: user.publicKey),
    ]);
    final sealed = await VaultCrypto.seal(vault.key, user.publicKey);
    await _online(
      (api) => api.addMember(
        vault.id,
        userId: user.id,
        sealedKey: sealed,
        role: role,
      ),
    );
    await sync();
  }

  Future<void> removeMember(VaultView vault, String userId) async {
    await _online((api) => api.removeMember(vault.id, userId));
    await sync();
  }

  // --- Trusted keys ----------------------------------------------------------

  /// Checks other users' public keys before a vault key is sealed to them.
  ///
  /// A user's key pair never changes, so a key that differs from the one
  /// seen before (on any of this account's devices) can only come from the
  /// server – sealing to it would hand the vault to whoever holds it. Such a
  /// key aborts; keys seen for the first time are remembered.
  Future<void> _trust(
    List<({String userId, String username, String publicKey})> users,
  ) async {
    final c = cached!;
    final keys = _keys!;
    for (var attempt = 0; ; attempt++) {
      final known = Map<String, String>.of(c.trustedKeys);
      ({String data, int revision})? remote;
      try {
        remote = await _online((api) => api.contacts());
      } on ApiException catch (e) {
        // Servers before 0.1.5: only this device remembers.
        if (e.status != 404) rethrow;
      }
      var stored = const <String, String>{};
      if (remote != null) {
        try {
          stored = await TrustedKeys.decrypt(
            keys.userKey,
            c.account.id,
            remote.data,
          );
        } on CryptoException {
          throw SecurityError(t.trustedKeysTampered);
        }
      }
      String? clash;
      void add(String id, String key, String name) {
        final have = known[id];
        if (have == null) {
          known[id] = key;
        } else if (have != key) {
          clash ??= name;
        }
      }

      for (final e in stored.entries) {
        add(e.key, e.value, t.aContact);
      }
      for (final u in users) {
        if (u.userId != c.account.id) add(u.userId, u.publicKey, u.username);
      }
      if (clash != null) {
        throw SecurityError(t.memberKeyChanged(clash!));
      }
      c.trustedKeys
        ..clear()
        ..addAll(known);
      await store.saveAccount(c);
      if (remote == null || mapEquals(stored, known)) return;
      try {
        final data = await TrustedKeys.encrypt(
          keys.userKey,
          c.account.id,
          known,
        );
        await _online(
          (api) => api.putContacts(data, baseRevision: remote!.revision),
        );
        return;
      } on ApiException catch (e) {
        // Another device saved meanwhile: merge its keys and try again.
        if (!e.conflict || attempt >= 2) rethrow;
      }
    }
  }

  // --- Account ---------------------------------------------------------------

  SixoraApi get api => _api!;

  Future<T> online<T>(Future<T> Function(SixoraApi api) action) =>
      _online(action);

  Future<String> _currentAuthKey(String password) async {
    final a = account!;
    final keys = await derivePasswordKeysAsync(
      password,
      a.salt,
      KdfParams.fromJson(a.kdf),
    );
    try {
      await UnlockedKeys.unlock(a, keys.kek);
    } on CryptoException {
      throw UserError(t.currentMasterPasswordWrong);
    }
    return keys.authKeyB64;
  }

  Future<void> changePassword(String current, String next) async {
    final authKey = await _currentAuthKey(current);
    final body = await rewrapForNewPassword(
      userId: account!.id,
      userKey: _keys!.userKey,
      newPassword: next,
    );
    await _online((api) => api.changePassword({'authKey': authKey, ...body}));
    final fresh = await _online((api) => api.account());
    cached!.account = fresh;
    await store.saveAccount(cached!);
  }

  Future<String> renewRecoveryKey(String password) async {
    final authKey = await _currentAuthKey(password);
    final r = await newRecoveryFor(
      userId: account!.id,
      userKey: _keys!.userKey,
    );
    await _online(
      (api) => api.setRecoveryKey(
        authKey: authKey,
        recoveryWrappedUserKey: r.wrapped,
        recoveryAuth: r.auth,
      ),
    );
    return r.recoveryKey;
  }

  Future<void> deleteAccount(String password) async {
    final authKey = await _currentAuthKey(password);
    await _online((api) => api.deleteAccount(authKey));
    final local = isLocal;
    await logout(notice: t.accountDeletedNotice);
    if (local) LocalServer.delete();
  }

  // --- Local mode ------------------------------------------------------------

  /// No server: the data stays on this device ([LocalServer]).
  bool get isLocal => cached != null && LocalServer.isLocal(cached!.server);

  /// Opens the database of the local mode for the welcome screen;
  /// [ServerInfo.hasUsers] tells whether there is an account to open.
  static Future<(Uri, ServerInfo)> openLocal() async {
    final api = LocalServer.api();
    return (api.baseUrl, await api.info());
  }

  /// Starts over without the old local data (password and recovery key
  /// lost).
  static void deleteLocalData() => LocalServer.delete();

  /// Accounts of the local mode on their way to a server ([trashed]: from
  /// the recycle bin, they land in the one there). Plaintext, so only in
  /// memory; locking seals them with the key of the account there
  /// ([_movingSealed]) and unlocking goes on with the move. A copy sealed
  /// the same way stays in the account's cache until the move is done
  /// ([CachedAccount.pendingMove]), so it also goes on after a restart.
  List<_MovingEntry>? _moving;
  List<_MovingPasskey>? _movingPasskeys;
  Future<String>? _movingSealed;

  /// Entries of the local mode the move cannot carry (not readable): the
  /// local database stays when the move is done.
  int _moveLeft = 0;

  /// [finishMove] is running.
  bool _moveRunning = false;

  @override
  void dispose() {
    _stopWatching();
    _api?.close();
    super.dispose();
  }
}
