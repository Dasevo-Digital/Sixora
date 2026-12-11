part of 'app_controller.dart';

extension AppControllerMove on AppController {
  /// The move to a server is under way or stopped half way.
  bool get moving =>
      _moving != null ||
      _movingPasskeys != null ||
      _movingSealed != null ||
      cached?.pendingMove != null;

  /// [finishMove] is running right now.
  bool get moveRunning => _moveRunning;

  /// Entries the move cannot carry: the local database stays once it is
  /// done.
  int get moveLeft => _moveLeft;

  /// What is still to move (accounts and passkeys); 0 while locked.
  int get moveRemaining =>
      (_moving?.length ?? 0) + (_movingPasskeys?.length ?? 0);

  /// Moves the local mode to a server: signs in there ([create]: with a
  /// new account) and stores every account there, encrypted for the
  /// account there. Accounts the server account already has (same secret)
  /// are skipped; the recycle bin goes into the one there. The local
  /// database is deleted only once everything arrived, and it stays if
  /// some of it cannot be read ([left]). If the move stops half way it
  /// throws [MoveIncomplete] and [finishMove] goes on. Returns the recovery
  /// key of a new account.
  Future<({int moved, int left, String? recoveryKey})> moveToServer({
    required Uri server,
    required String serverName,
    required String username,
    required String password,
    required bool create,
    String? inviteCode,
    void Function(int done, int total)? progress,
  }) async {
    if (!isLocal || _keys == null) throw StateError('not in local mode');
    ({String vault, bool personal}) from(String vaultId) =>
        (vault: _vaults[vaultId]!.name, personal: _vaults[vaultId]!.personal);
    // Not readable means not moved: the move does not start without it,
    // as the local database is deleted afterwards.
    final bin = await _readTrash();
    final left = unreadable.length + bin.unreadable;
    final List<_MovingEntry> moving = [
      for (final i in items)
        (
          id: i.id,
          entry: i.entry,
          vault: from(i.vaultId).vault,
          personal: from(i.vaultId).personal,
          trashed: false,
        ),
      for (final i in bin.items)
        if (i.entry != null)
          (
            id: i.id,
            entry: i.entry!,
            vault: from(i.vaultId).vault,
            personal: from(i.vaultId).personal,
            trashed: true,
          ),
    ];
    final List<_MovingPasskey> movingPasskeys = [
      for (final p in passkeys)
        (
          id: p.id,
          passkey: p.passkey,
          vault: from(p.vaultId).vault,
          personal: from(p.vaultId).personal,
          trashed: false,
        ),
      for (final i in bin.items)
        if (i.passkey != null)
          (
            id: i.id,
            passkey: i.passkey!,
            vault: from(i.vaultId).vault,
            personal: from(i.vaultId).personal,
            trashed: true,
          ),
    ];
    BackupKey? backup;
    try {
      backup = await _backupKey();
    } on Object {
      backup = null;
    }
    final localKeys = _keys!;
    final localVaults = _vaults.values.toList();
    _stopWatching();
    _backupTimer?.cancel();
    String? recoveryKey;
    try {
      if (create) {
        recoveryKey = await register(
          server: server,
          serverName: serverName,
          username: username,
          password: password,
          inviteCode: inviteCode,
        );
      } else {
        await login(
          server: server,
          serverName: serverName,
          username: username,
          password: password,
        );
      }
    } on Object {
      if (isLocal && phase == Phase.unlocked) _startWatching();
      rethrow;
    }
    // From here on the account on the server is the one of this app.
    localKeys.userKey.fillRange(0, localKeys.userKey.length, 0);
    localKeys.privateKey.fillRange(0, localKeys.privateKey.length, 0);
    for (final v in localVaults) {
      _vaults.remove(v.id);
      v.key.fillRange(0, v.key.length, 0);
    }
    try {
      // Not enter(): its offer of Face ID & co. would open a dialog over
      // the move and swallow its result. The move screen points to the
      // settings instead (the old quick unlock belonged to the local
      // account).
      if (create) await _afterUnlock();
      offerBiometrics = false;
      await _syncNow();
      // Set before the backup key, so no backup starts half way. One from
      // the recycle bin whose copy an earlier attempt left in use stays in
      // the list: it goes into the bin there.
      final there = cached!.entries;
      _moving = [
        for (final c in moving)
          if ((c.trashed && there.containsKey(c.id)) ||
              !items.any((i) => i.entry.sameKeyAs(c.entry)))
            c,
      ];
      _movingPasskeys = [
        for (final c in movingPasskeys)
          if (c.trashed || !hasPasskey(c.passkey)) c,
      ];
      _moveLeft = left;
      // Goes on after a restart as well.
      await _keepMove();
      // The automatic backup goes on, now with the account there.
      if (backup != null) await _storeBackupKey(backup);
      final moved = await finishMove(progress: progress);
      return (moved: moved, left: left, recoveryKey: recoveryKey);
    } on Object catch (e) {
      throw MoveIncomplete(t.moveIncomplete(errorText(e)), recoveryKey);
    }
  }

  /// Stores the rest of an interrupted move; returns how many arrived.
  Future<int> finishMove({void Function(int done, int total)? progress}) async {
    if (_moveRunning) throw UserError(t.moveBusy);
    final pending = _moving;
    final pendingKeys = _movingPasskeys;
    if (pending == null && pendingKeys == null) return 0;
    _moveRunning = true;
    _notify();
    try {
      final entries = pending ?? [];
      final keys = pendingKeys ?? [];
      final total = entries.length + keys.length;
      var done = 0;
      while (entries.isNotEmpty) {
        // Locked: the rest is sealed and goes on after unlocking.
        if (phase != Phase.unlocked) return done;
        final next = entries.first;
        final vaultId = await _moveTarget(next.vault, next.personal);
        if (next.trashed) {
          await _moveToTrash(next.id, vaultId, entry: next.entry);
        } else {
          await saveEntry(next.entry, vaultId: vaultId);
        }
        entries.removeAt(0);
        done++;
        progress?.call(done, total);
      }
      while (keys.isNotEmpty) {
        if (phase != Phase.unlocked) return done;
        final next = keys.first;
        final vaultId = await _moveTarget(next.vault, next.personal);
        if (next.trashed) {
          await _moveToTrash(next.id, vaultId, passkey: next.passkey);
        } else {
          await addPasskey(next.passkey, vaultId: vaultId);
        }
        keys.removeAt(0);
        done++;
        progress?.call(done, total);
      }
      // Locked meanwhile: the rest was sealed and goes on after unlocking.
      if (phase != Phase.unlocked ||
          !identical(_moving, pending) ||
          !identical(_movingPasskeys, pendingKeys)) {
        return done;
      }
      // What could not be read stays where it is; the user gets at it in
      // the local mode again.
      if (_moveLeft == 0) LocalServer.delete();
      final c = cached;
      if (c != null && c.pendingMove != null) {
        c.pendingMove = null;
        await store.saveAccount(c);
      }
      _moving = null;
      _movingPasskeys = null;
      _moveLeft = 0;
      _scheduleBackup();
      return done;
    } finally {
      _moveRunning = false;
      _notify();
    }
  }

  /// Stores an entry of the old recycle bin straight into the one here,
  /// under its old id: there is no way to store it deleted at once, and a
  /// move that stops in between must find the copy again and delete it,
  /// instead of leaving it in use.
  Future<void> _moveToTrash(
    String id,
    String vaultId, {
    OtpEntry? entry,
    PasskeyEntry? passkey,
  }) async {
    final vault = _vaults[vaultId];
    if (vault == null || !vault.canWrite) throw UserError(t.vaultReadOnly);
    var current = cached!.entries[id];
    if (current == null) {
      final data = entry != null
          ? await UnlockedKeys.encryptEntry(vault.key, vaultId, id, entry)
          : await UnlockedKeys.encryptPasskey(vault.key, vaultId, id, passkey!);
      try {
        current = await _online(
          (api) => api.putEntry(
            id: id,
            vaultId: vaultId,
            data: data,
            baseRevision: 0,
            keyVersion: vault.dto.keyVersion,
          ),
        );
      } on ApiException catch (e) {
        if (e.code != 'conflict') rethrow;
        // There already: in the recycle bin there (done), or in use and
        // not yet known here.
        await _syncNow();
        current = cached!.entries[id];
        if (current == null) return;
      }
    }
    final revision = current?.revision;
    if (revision == null) return;
    final deleted = await _write(
      (api) => api.deleteEntry(id, baseRevision: revision),
    );
    await _storeEntry(deleted);
  }

  /// The personal vault for personal accounts, else a vault of the same
  /// name (created if needed).
  Future<String> _moveTarget(String name, bool personal) async {
    final own = [
      for (final v in _vaults.values)
        if (v.canWrite) v,
    ];
    if (personal) {
      for (final v in own) {
        if (v.personal) return v.id;
      }
    }
    for (final v in own) {
      if (!v.personal && v.name == name) return v.id;
    }
    return createVault(name);
  }

  // --- Locking during a move ---------------------------------------------

  String _moveAad(String accountId) => 'sixora-move|$accountId';

  /// What is still to move, as plaintext JSON.
  Uint8List _movePlain() => utf8.encode(
    jsonEncode({
      'left': _moveLeft,
      'entries': [
        for (final e in _moving ?? const <_MovingEntry>[])
          {
            'id': e.id,
            'entry': e.entry.toJson(),
            'vault': e.vault,
            'personal': e.personal,
            'trashed': e.trashed,
          },
      ],
      'passkeys': [
        for (final p in _movingPasskeys ?? const <_MovingPasskey>[])
          {
            'id': p.id,
            'passkey': p.passkey.toJson(),
            'vault': p.vault,
            'personal': p.personal,
            'trashed': p.trashed,
          },
      ],
    }),
  );

  /// Encrypts what is still to move with a copy of the user key of the
  /// account there, so locking may wipe the key meanwhile.
  Future<String>? _sealedMove() {
    final userKey = _keys?.userKey;
    final id = account?.id;
    if ((_moving == null && _movingPasskeys == null) ||
        userKey == null ||
        id == null) {
      return null;
    }
    final key = Uint8List.fromList(userKey);
    final plain = _movePlain();
    return VaultCrypto.encrypt(key, plain, aad: _moveAad(id)).whenComplete(() {
      key.fillRange(0, key.length, 0);
      plain.fillRange(0, plain.length, 0);
    });
  }

  /// Keeps what is still to move in the account's cache: the move goes on
  /// after a restart.
  Future<void> _keepMove() async {
    final c = cached;
    final sealed = _sealedMove();
    if (c == null || sealed == null) return;
    c.pendingMove = await sealed;
    await store.saveAccount(c);
  }

  /// Before the keys are wiped: what is still to move, sealed. Stays in
  /// memory, and replaces the copy in the cache, which still lists what
  /// arrived meanwhile.
  void _sealMove() {
    final c = cached;
    final sealed = _sealedMove();
    if (sealed == null) return;
    _movingSealed = sealed;
    sealed.then((s) async {
      // Signed out meanwhile: nothing to keep.
      if (!identical(cached, c) || c == null) return;
      c.pendingMove = s;
      await store.saveAccount(c);
    }).ignore();
  }

  /// After unlocking: takes back what is still to move, from memory or
  /// from the cache after a restart. True if there is something.
  Future<bool> _unsealMove() async {
    final c = cached;
    final userKey = _keys?.userKey;
    final id = account?.id;
    final kept = c?.pendingMove;
    final candidates = [?_movingSealed, if (kept != null) Future.value(kept)];
    _movingSealed = null;
    if (candidates.isEmpty || userKey == null || id == null) return false;
    for (final sealed in candidates) {
      try {
        final plain = await VaultCrypto.decrypt(
          userKey,
          await sealed,
          aad: _moveAad(id),
        );
        final json = jsonDecode(utf8.decode(plain)) as Map<String, Object?>;
        plain.fillRange(0, plain.length, 0);
        // One that was on its way while locking may have arrived already.
        // Those from the recycle bin find their copy by id.
        _moving =
            [
              for (final e
                  in (json['entries'] as List).cast<Map<String, Object?>>())
                (
                  id: e['id'] as String,
                  entry: OtpEntry.fromJson(
                    (e['entry'] as Map).cast<String, Object?>(),
                  ),
                  vault: e['vault'] as String,
                  personal: e['personal'] as bool,
                  trashed: e['trashed'] as bool,
                ),
            ]..removeWhere(
              (e) => !e.trashed && items.any((i) => i.entry.sameKeyAs(e.entry)),
            );
        _movingPasskeys = [
          for (final p
              in (json['passkeys'] as List).cast<Map<String, Object?>>())
            (
              id: p['id'] as String,
              passkey: PasskeyEntry.fromJson(
                (p['passkey'] as Map).cast<String, Object?>(),
              ),
              vault: p['vault'] as String,
              personal: p['personal'] as bool,
              trashed: p['trashed'] as bool,
            ),
        ]..removeWhere((p) => !p.trashed && hasPasskey(p.passkey));
        _moveLeft = (json['left'] as num?)?.toInt() ?? 0;
        return true;
      } on Object catch (e) {
        debugPrint('Umzug nicht fortsetzbar: $e');
      }
    }
    // Another account, or the encryption did not finish: the local
    // database is still there and the move can start again from there.
    if (c != null && c.pendingMove != null) {
      c.pendingMove = null;
      await store.saveAccount(c);
    }
    return false;
  }

  /// Goes on with the move after unlocking; a failure leaves the rest for
  /// the banner on the home screen.
  Future<void> _resumeMove() async {
    try {
      await finishMove();
    } on Object catch (e) {
      debugPrint('Umzug unterbrochen: $e');
    }
  }
}
