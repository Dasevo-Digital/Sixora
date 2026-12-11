import 'dart:convert';
import 'dart:io';

import 'package:path/path.dart' as p;
import 'package:sixora_core/sixora_core.dart';

import 'file_permissions.dart';

import '../l10n.dart';

/// What this device keeps between starts: the account's wrapped key
/// material and the vaults and entries exactly as the server sends them,
/// i.e. encrypted. Unlocking always needs the master password (or the
/// quick unlock key from the keystore), also offline.
class CachedAccount {
  CachedAccount({
    required this.server,
    required this.serverName,
    required this.account,
    this.cursor = 0,
    Map<String, VaultDto>? vaults,
    Map<String, EntryDto>? entries,
    this.lastSync,
    this.knownSessions,
    Map<String, String>? trustedKeys,
    this.pendingMove,
  }) : vaults = vaults ?? {},
       entries = entries ?? {},
       trustedKeys = trustedKeys ?? {};

  final Uri server;
  String serverName;
  AccountBundle account;
  int cursor;
  final Map<String, VaultDto> vaults;
  final Map<String, EntryDto> entries;
  DateTime? lastSync;

  /// Sign-ins this device has seen or the user confirmed; null until the
  /// first sync with a server that reports them.
  Set<String>? knownSessions;

  /// Public keys of other users by id, as first seen on any of the
  /// account's devices. Only ever grows; see `TrustedKeys`.
  final Map<String, String> trustedKeys;

  /// What a move from the local mode still has to store here, encrypted
  /// with the account's user key: the move goes on after a restart.
  String? pendingMove;

  /// The account's devices as of the last sync (not stored).
  List<SessionDto> sessions = const [];

  Map<String, Object?> toJson() => {
    'version': 1,
    'server': server.toString(),
    'serverName': serverName,
    'account': account.toJson(),
    'cursor': cursor,
    'vaults': [for (final v in vaults.values) v.toJson()],
    'entries': [for (final e in entries.values) e.toJson()],
    'lastSync': lastSync?.toUtc().toIso8601String(),
    if (knownSessions != null) 'knownSessions': knownSessions!.toList(),
    'trustedKeys': trustedKeys,
    'pendingMove': ?pendingMove,
  };

  factory CachedAccount.fromJson(Map<String, Object?> j) => CachedAccount(
    server: Uri.parse(j['server'] as String),
    serverName: j['serverName'] as String? ?? 'Sixora',
    account: AccountBundle.fromJson((j['account'] as Map).cast()),
    cursor: (j['cursor'] as num?)?.toInt() ?? 0,
    vaults: {
      for (final v in j['vaults'] as List? ?? const [])
        (v as Map)['id'] as String: VaultDto.fromJson(v.cast()),
    },
    entries: {
      for (final e in j['entries'] as List? ?? const [])
        (e as Map)['id'] as String: EntryDto.fromJson(e.cast()),
    },
    lastSync: DateTime.tryParse(j['lastSync'] as String? ?? '')?.toLocal(),
    knownSessions: j['knownSessions'] is List
        ? {...(j['knownSessions'] as List).cast<String>()}
        : null,
    trustedKeys: (j['trustedKeys'] as Map?)?.cast<String, String>(),
    pendingMove: j['pendingMove'] as String?,
  );
}

enum AutoLock {
  immediately(0),
  oneMinute(1),
  fiveMinutes(5),
  fifteenMinutes(15),
  oneHour(60),
  never(-1);

  const AutoLock(this.minutes);
  final int minutes;

  String get label => switch (this) {
    immediately => t.autoLockImmediately,
    oneMinute => t.autoLockMinutes(1),
    fiveMinutes => t.autoLockMinutes(5),
    fifteenMinutes => t.autoLockMinutes(15),
    oneHour => t.autoLockOneHour,
    never => t.autoLockNever,
  };

  static AutoLock parse(Object? v) =>
      values.firstWhere((a) => a.name == v, orElse: () => fiveMinutes);
}

/// A browser extension connected to this app (see `BrowserLink`).
class LinkedBrowser {
  const LinkedBrowser({
    required this.publicKey,
    required this.browser,
    required this.added,
  });

  final String publicKey;

  /// "Opera", "Firefox" …, as the extension says.
  final String browser;
  final DateTime added;

  Map<String, Object?> toJson() => {
    'publicKey': publicKey,
    'browser': browser,
    'added': added.toUtc().toIso8601String(),
  };

  factory LinkedBrowser.fromJson(Map<String, Object?> j) => LinkedBrowser(
    publicKey: j['publicKey'] as String? ?? '',
    browser: j['browser'] as String? ?? '',
    added:
        DateTime.tryParse(j['added'] as String? ?? '')?.toLocal() ??
        DateTime.now(),
  );
}

class AppSettings {
  AutoLock autoLock = AutoLock.fiveMinutes;
  bool hideCodes = false;
  bool quickUnlock = false;

  /// The offer to unlock with biometrics was shown (or answered).
  bool biometricsOffered = false;

  /// iOS: signing out could not remove everything AutoFill held; the app
  /// tries again at its next start.
  bool autoFillClearPending = false;

  /// Desktop: closing the window keeps Sixora in the menu bar / tray.
  bool keepInTray = true;

  /// Desktop: ⌥⌘O / Strg+Alt+O brings Sixora to the front.
  bool globalHotkey = true;
  bool clearClipboard = true;
  bool showNextCode = true;
  bool allowScreenshots = false;

  /// Desktop: the browser extension may ask this app to unlock it.
  bool browserUnlock = false;

  /// Browser extensions the user connected (their public keys): only these
  /// get the user key.
  List<LinkedBrowser> linkedBrowsers = [];
  String themeMode = 'system';

  /// `system` or a language code (see `appLanguages`).
  String language = 'system';

  /// Automatic backup: the folder (see `BackupFolder`) and its name.
  String? backupFolder;
  String backupFolderLabel = '';

  /// The backup password's key, encrypted with the account's user key: the
  /// app writes backups only while unlocked and never asks again.
  Map<String, Object?>? backupKey;
  int backupKeep = 14;
  DateTime? lastBackup;

  /// Sync cursor at the last backup: no new file without changes.
  int lastBackupCursor = -1;
  String? backupError;

  Map<String, Object?> toJson() => {
    'autoLock': autoLock.name,
    'hideCodes': hideCodes,
    'quickUnlock': quickUnlock,
    'biometricsOffered': biometricsOffered,
    'autoFillClearPending': autoFillClearPending,
    'keepInTray': keepInTray,
    'globalHotkey': globalHotkey,
    'clearClipboard': clearClipboard,
    'showNextCode': showNextCode,
    'allowScreenshots': allowScreenshots,
    'browserUnlock': browserUnlock,
    'linkedBrowsers': [for (final b in linkedBrowsers) b.toJson()],
    'themeMode': themeMode,
    'language': language,
    'backupFolder': backupFolder,
    'backupFolderLabel': backupFolderLabel,
    'backupKey': backupKey,
    'backupKeep': backupKeep,
    'lastBackup': lastBackup?.toUtc().toIso8601String(),
    'lastBackupCursor': lastBackupCursor,
    'backupError': backupError,
  };

  static AppSettings fromJson(Map<String, Object?> j) => AppSettings()
    ..autoLock = AutoLock.parse(j['autoLock'])
    ..hideCodes = j['hideCodes'] as bool? ?? false
    ..quickUnlock = j['quickUnlock'] as bool? ?? false
    ..biometricsOffered = j['biometricsOffered'] as bool? ?? false
    ..autoFillClearPending = j['autoFillClearPending'] as bool? ?? false
    ..keepInTray = j['keepInTray'] as bool? ?? true
    ..globalHotkey = j['globalHotkey'] as bool? ?? true
    ..clearClipboard = j['clearClipboard'] as bool? ?? true
    ..showNextCode = j['showNextCode'] as bool? ?? true
    ..allowScreenshots = j['allowScreenshots'] as bool? ?? false
    ..browserUnlock = j['browserUnlock'] as bool? ?? false
    ..linkedBrowsers = [
      for (final b in j['linkedBrowsers'] as List? ?? const [])
        if (b is Map) LinkedBrowser.fromJson(b.cast()),
    ]
    ..themeMode = j['themeMode'] as String? ?? 'system'
    ..language = j['language'] as String? ?? 'system'
    ..backupFolder = j['backupFolder'] as String?
    ..backupFolderLabel = j['backupFolderLabel'] as String? ?? ''
    ..backupKey = (j['backupKey'] as Map?)?.cast()
    ..backupKeep = (j['backupKeep'] as num?)?.toInt() ?? 14
    ..lastBackup = DateTime.tryParse(
      j['lastBackup'] as String? ?? '',
    )?.toLocal()
    ..lastBackupCursor = (j['lastBackupCursor'] as num?)?.toInt() ?? -1
    ..backupError = j['backupError'] as String?;
}

/// JSON files in the app's private support folder, written atomically.
class LocalStore {
  LocalStore(this.dir);
  final Directory dir;

  File get _account => File(p.join(dir.path, 'account.json'));
  File get _settings => File(p.join(dir.path, 'settings.json'));

  CachedAccount? loadAccount() {
    final json = _read(_account);
    if (json == null) return null;
    try {
      return CachedAccount.fromJson(json);
    } on Object {
      return null;
    }
  }

  Future<void> saveAccount(CachedAccount account) =>
      _write(_account, account.toJson());

  Future<void> deleteAccount() async {
    if (_account.existsSync()) await _account.delete();
    if (_autofillApps.existsSync()) await _autofillApps.delete();
  }

  /// Android autofill: which accounts the user has confirmed for which app
  /// (package → entry ids), on this device only.
  File get _autofillApps => File(p.join(dir.path, 'autofill_apps.json'));

  Map<String, Set<String>> loadAutofillApps() => {
    for (final MapEntry(:key, :value) in (_read(_autofillApps) ?? {}).entries)
      if (value is List) key: {...value.whereType<String>()},
  };

  Future<void> saveAutofillApps(Map<String, Set<String>> apps) =>
      _write(_autofillApps, {
        for (final MapEntry(:key, :value) in apps.entries) key: [...value],
      });

  AppSettings loadSettings() {
    final json = _read(_settings);
    return json == null ? AppSettings() : AppSettings.fromJson(json);
  }

  Future<void> saveSettings(AppSettings settings) =>
      _write(_settings, settings.toJson());

  Map<String, Object?>? _read(File file) {
    if (!file.existsSync()) return null;
    try {
      return (jsonDecode(file.readAsStringSync()) as Map).cast();
    } on Object {
      return null;
    }
  }

  /// Writes go one after another, each through its own temporary file:
  /// sync and edits can save at the same moment.
  Future<void> _queue = Future.value();
  int _serial = 0;

  Future<void> _write(File file, Map<String, Object?> json) {
    final text = jsonEncode(json);
    final tmp = File('${file.path}.${pid}_${_serial++}.tmp');
    final done = _queue.then((_) async {
      await tmp.writeAsString(text, flush: true);
      await ensurePrivateFile(tmp);
      await tmp.rename(file.path);
    });
    // A failed write must not block the ones after it.
    _queue = done.catchError((Object _) {});
    return done;
  }
}
