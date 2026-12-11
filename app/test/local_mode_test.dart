import 'dart:convert';
import 'dart:io';

import 'dart:async';

import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;
import 'package:shelf/shelf.dart';
import 'package:shelf/shelf_io.dart' as io;
import 'package:sixora/src/data/app_controller.dart';
import 'package:sixora/src/data/local_server.dart';
import 'package:sixora/src/data/local_store.dart';
import 'package:sixora/src/data/secret_store.dart';
import 'package:sixora/src/l10n.dart';
import 'package:sixora/src/platform/credential_provider.dart';
import 'package:sixora_core/sixora_core.dart';
import 'package:sixora_server/sixora_server.dart';

/// Sixora without a server, and the move to a server later.
void main() {
  const password = 'local-master-password';
  late Directory dir;
  late AppController c;
  late SixoraServerApp remoteApp;
  late HttpServer remote;
  late Uri remoteUrl;

  /// The remote server is new: its first account needs the setup code.
  late String setupCode;

  final github = OtpEntry(
    issuer: 'GitHub',
    account: 'alice@example.org',
    secret: 'JBSWY3DPEHPK3PXP',
  );
  final gitlab = OtpEntry(
    issuer: 'GitLab',
    account: 'alice@example.org',
    secret: 'GEZDGNBVGY3TQOJQ',
  );

  setUp(() async {
    dir = Directory.systemTemp.createTempSync('sixora-local');
    c = AppController.forTest(dir);
    remoteApp = SixoraServerApp(
      db: openSixoraDatabase(':memory:'),
      registration: Registration.open,
    );
    setupCode = remoteApp.newSetupCode()!;
    remote = await io.serve(remoteApp.handler, InternetAddress.loopbackIPv4, 0);
    remoteUrl = Uri.parse('http://127.0.0.1:${remote.port}/');
  });

  tearDown(() async {
    c.lock();
    LocalServer.delete();
    await remote.close(force: true);
    remoteApp.db.close();
    await _delete(dir);
  });

  /// The first sync after [AppController.enter] runs in the background.
  Future<void> vaultsLoaded(AppController c) async {
    for (var i = 0; c.vaults.isEmpty && i < 200; i++) {
      await Future<void>.delayed(const Duration(milliseconds: 20));
    }
  }

  /// After a sign-in the accounts arrive with the first sync.
  Future<void> itemsLoaded(AppController c, int count) async {
    for (var i = 0; c.items.length < count && i < 200; i++) {
      await Future<void>.delayed(const Duration(milliseconds: 20));
    }
  }

  /// A local account with GitHub in the personal vault and GitLab in
  /// "Arbeit".
  Future<void> startLocal() async {
    final (url, info) = await AppController.openLocal();
    expect(info.hasUsers, isFalse);
    expect(info.setupCode, isFalse);
    await c.register(
      server: url,
      serverName: info.name,
      username: LocalServer.username,
      password: password,
    );
    await c.enter();
    await vaultsLoaded(c);
    await c.saveEntry(github, vaultId: c.vaults.single.id);
    final work = await c.createVault('Arbeit');
    await c.saveEntry(gitlab, vaultId: work);
  }

  List<String> issuers() => [for (final i in c.items) i.entry.issuer]..sort();

  test('codes stay on the device, as ciphertext only', () async {
    await startLocal();
    expect(c.isLocal, isTrue);
    expect(issuers(), ['GitHub', 'GitLab']);

    // The database holds no secret and no name in plaintext.
    for (final suffix in ['', '-wal']) {
      final f = File(p.join(dir.path, 'local', 'sixora.db$suffix'));
      if (!f.existsSync()) continue;
      final text = String.fromCharCodes(f.readAsBytesSync());
      for (final secret in [
        'JBSWY3DPEHPK3PXP',
        'GEZDGNBVGY3TQOJQ',
        'GitHub',
        'Arbeit',
      ]) {
        expect(text.contains(secret), isFalse, reason: '$secret in $suffix');
      }
    }

    c.lock();
    await c.unlockWithPassword(password);
    expect(issuers(), ['GitHub', 'GitLab']);

    // Signed out, the data stays; the password opens it again.
    await c.logout();
    final (url, info) = await AppController.openLocal();
    expect(info.hasUsers, isTrue);
    await c.login(
      server: url,
      serverName: info.name,
      username: LocalServer.username,
      password: password,
    );
    await itemsLoaded(c, 2);
    expect(issuers(), ['GitHub', 'GitLab']);
  });

  test('browser extensions are connected and disconnected', () async {
    await startLocal();
    final key = (await VaultCrypto.newKeyPair()).publicKey;
    // Declined: nothing remembered, nothing handed out.
    expect(
      await c.pairBrowser(
        publicKey: key,
        browser: 'Opera',
        confirm: () async => false,
      ),
      isNull,
    );
    expect(c.isLinkedBrowser(key), isFalse);
    final userKey = await c.pairBrowser(
      publicKey: key,
      browser: 'Opera',
      confirm: () async => true,
    );
    expect(userKey, hasLength(32));
    expect(c.isLinkedBrowser(key), isTrue);
    expect(c.settings.linkedBrowsers.single.browser, 'Opera');
    await c.unlinkBrowser(key);
    expect(c.isLinkedBrowser(key), isFalse);
    // Locked: no connecting.
    c.lock();
    expect(
      await c.pairBrowser(
        publicKey: key,
        browser: 'Opera',
        confirm: () async => true,
      ),
      isNull,
    );
  });

  test('moving to a new account on a server', () async {
    await startLocal();
    final r = await c.moveToServer(
      server: remoteUrl,
      serverName: 'Test',
      username: 'anna',
      password: 'server-master-password',
      create: true,
      inviteCode: setupCode,
    );
    expect(r.moved, 2);
    expect(r.recoveryKey, isNotNull);
    expect(c.isLocal, isFalse);
    expect(c.account!.username, 'anna');
    expect(issuers(), ['GitHub', 'GitLab']);
    final gitlabVault = c.items.firstWhere((i) => i.entry.issuer == 'GitLab');
    expect(
      c.vaults.firstWhere((v) => v.id == gitlabVault.vaultId).name,
      'Arbeit',
    );
    expect(LocalServer.exists, isFalse);

    // The server has them: a fresh sign-in reads them back.
    c.lock();
    await c.logout();
    await c.login(
      server: remoteUrl,
      serverName: 'Test',
      username: 'anna',
      password: 'server-master-password',
    );
    await itemsLoaded(c, 2);
    expect(issuers(), ['GitHub', 'GitLab']);
  });

  test('the recycle bin moves along into the one on the server', () async {
    await startLocal();
    final gitlabItem = c.items.firstWhere((i) => i.entry.issuer == 'GitLab');
    await c.deleteEntry(gitlabItem);
    expect(issuers(), ['GitHub']);
    final r = await c.moveToServer(
      server: remoteUrl,
      serverName: 'Test',
      username: 'anna',
      password: 'server-master-password',
      create: true,
      inviteCode: setupCode,
    );
    expect(r.moved, 2);
    expect(issuers(), ['GitHub']);
    final bin = await c.trash();
    expect(bin.single.entry!.issuer, 'GitLab');
    expect(
      c.vaults.firstWhere((v) => v.id == bin.single.vaultId).name,
      'Arbeit',
    );
    // It can be restored there.
    await c.restore(bin.single);
    expect(issuers(), ['GitHub', 'GitLab']);
    expect(LocalServer.exists, isFalse);
  });

  test('locking during the move goes on after unlocking', () async {
    await startLocal();
    final r = await c.moveToServer(
      server: remoteUrl,
      serverName: 'Test',
      username: 'anna',
      password: 'server-master-password',
      create: true,
      inviteCode: setupCode,
      // Locks after the first one, as the auto-lock would.
      progress: (done, total) {
        if (done == 1) c.lock();
      },
    );
    expect(r.moved, 1);
    expect(c.phase, Phase.locked);
    expect(c.moving, isTrue);
    // The local data stays until everything arrived.
    expect(LocalServer.exists, isTrue);

    await c.unlockWithPassword('server-master-password');
    for (var i = 0; c.moving && i < 200; i++) {
      await Future<void>.delayed(const Duration(milliseconds: 20));
    }
    expect(c.moving, isFalse);
    expect(issuers(), ['GitHub', 'GitLab']);
    expect(LocalServer.exists, isFalse);
  });

  test('a move that cannot go on stays for the banner', () async {
    await startLocal();
    final r = await c.moveToServer(
      server: remoteUrl,
      serverName: 'Test',
      username: 'anna',
      password: 'server-master-password',
      create: true,
      inviteCode: setupCode,
      progress: (done, total) {
        if (done == 1) c.lock();
      },
    );
    expect(r.moved, 1);
    // The server is gone when unlocking: the rest waits.
    await remote.close(force: true);
    await c.unlockWithPassword('server-master-password');
    expect(c.phase, Phase.unlocked);
    for (var i = 0; c.moveRunning && i < 200; i++) {
      await Future<void>.delayed(const Duration(milliseconds: 20));
    }
    expect(c.moving, isTrue);
    expect(c.moveRemaining, 1);
    expect(LocalServer.exists, isTrue);
  });

  test('what cannot be read keeps the local data after the move', () async {
    await startLocal();
    final vault = c.vaults.firstWhere((v) => v.personal);
    // An entry written with a key this device does not have.
    final db = openSixoraDatabase(p.join(dir.path, 'local', 'sixora.db'));
    final seq =
        int.parse(
          db.select("SELECT value FROM meta WHERE key = 'seq'").first['value']
              as String,
        ) +
        1;
    const id = '0f9c2b1e-6a4d-4c5e-9b7a-1d2e3f4a5b6c';
    db.execute(
      'INSERT INTO entries (id, vault_id, data, revision, deleted, seq, '
      'updated_at, updated_by) VALUES (?, ?, ?, 1, 0, ?, ?, ?)',
      [
        id,
        vault.id,
        await VaultCrypto.encryptString(
          VaultCrypto.randomBytes(32),
          '{}',
          aad: 'sixora-entry|${vault.id}|$id',
        ),
        seq,
        '2026-12-11T08:30:00Z',
        '',
      ],
    );
    db.execute("UPDATE meta SET value = ? WHERE key = 'seq'", ['$seq']);
    db.close();
    await c.sync();
    expect(c.undecryptable, 1);

    final r = await c.moveToServer(
      server: remoteUrl,
      serverName: 'Test',
      username: 'anna',
      password: 'server-master-password',
      create: true,
      inviteCode: setupCode,
    );
    expect(r.moved, 2);
    expect(r.left, 1);
    expect(c.moving, isFalse);
    expect(issuers(), ['GitHub', 'GitLab']);
    // The entry nobody can read here is not lost with the database.
    expect(LocalServer.exists, isTrue);
  });

  /// GitLab in the local recycle bin, and a move that stops right after
  /// its copy was stored there, as if the connection broke.
  Future<void> moveStoppedInTheBin() async {
    var failDelete = true;
    await remote.close(force: true);
    remote = await io.serve(
      (Request request) {
        if (failDelete &&
            request.method == 'DELETE' &&
            request.url.path.contains('entries/')) {
          failDelete = false;
          return Response(503);
        }
        return remoteApp.handler(request);
      },
      InternetAddress.loopbackIPv4,
      0,
    );
    remoteUrl = Uri.parse('http://127.0.0.1:${remote.port}/');
    await startLocal();
    await c.deleteEntry(c.items.firstWhere((i) => i.entry.issuer == 'GitLab'));
    await expectLater(
      c.moveToServer(
        server: remoteUrl,
        serverName: 'Test',
        username: 'anna',
        password: 'server-master-password',
        create: true,
        inviteCode: setupCode,
      ),
      throwsA(isA<MoveIncomplete>()),
    );
    expect(c.moving, isTrue);
  }

  test('a copy from the recycle bin left in use goes into the bin', () async {
    await moveStoppedInTheBin();
    expect(await c.finishMove(), 1);
    expect(c.moving, isFalse);
    await c.sync();
    // In the bin once, and not in use.
    expect(issuers(), ['GitHub']);
    final bin = await c.trash();
    expect([for (final i in bin) i.entry!.issuer], ['GitLab']);
    expect(LocalServer.exists, isFalse);
  });

  test('moving again from the local data finds that copy too', () async {
    await moveStoppedInTheBin();
    // The rest is lost here; the local data is still there.
    await c.logout();
    final (url, info) = await AppController.openLocal();
    await c.login(
      server: url,
      serverName: info.name,
      username: LocalServer.username,
      password: password,
    );
    await itemsLoaded(c, 1);
    expect(issuers(), ['GitHub']);
    final r = await c.moveToServer(
      server: remoteUrl,
      serverName: 'Test',
      username: 'anna',
      password: 'server-master-password',
      create: false,
    );
    // GitHub was there already.
    expect(r.moved, 1);
    await c.sync();
    expect(issuers(), ['GitHub']);
    final bin = await c.trash();
    expect([for (final i in bin) i.entry!.issuer], ['GitLab']);
    expect(LocalServer.exists, isFalse);
  });

  test('a move goes on after a restart of the app', () async {
    await startLocal();
    String? atStart;
    await c.moveToServer(
      server: remoteUrl,
      serverName: 'Test',
      username: 'anna',
      password: 'server-master-password',
      create: true,
      inviteCode: setupCode,
      progress: (done, total) {
        if (done != 1) return;
        atStart = c.cached!.pendingMove;
        c.lock();
      },
    );
    expect(atStart, isNotNull);
    expect(c.moving, isTrue);
    // Locking replaces the copy kept at the start, in the background.
    String? onDisk() => LocalStore(dir).loadAccount()?.pendingMove;
    for (var i = 0; onDisk() == atStart && i < 200; i++) {
      await Future<void>.delayed(const Duration(milliseconds: 20));
    }
    final saved = LocalStore(dir).loadAccount()!;
    expect(saved.pendingMove, isNotNull);
    expect(saved.pendingMove, isNot(atStart));
    expect(saved.pendingMove!.contains('GitLab'), isFalse);

    // A new start of the app, with what it finds on disk.
    final restarted = AppController.forTest(
      dir,
      cached: saved,
      api: SixoraApi(remoteUrl, token: SecretStore.inFolder(dir)['token']),
    );
    addTearDown(restarted.lock);
    expect(restarted.moving, isTrue);
    await restarted.unlockWithPassword('server-master-password');
    for (
      var i = 0;
      (restarted.moving || restarted.moveRunning) && i < 200;
      i++
    ) {
      await Future<void>.delayed(const Duration(milliseconds: 20));
    }
    expect(restarted.moving, isFalse);
    expect([for (final i in restarted.items) i.entry.issuer]..sort(), [
      'GitHub',
      'GitLab',
    ]);
    expect(LocalStore(dir).loadAccount()!.pendingMove, isNull);
    expect(LocalServer.exists, isFalse);
  });

  test('signing out switches the browser link off', () async {
    await startLocal();
    c.settings.browserUnlock = true;
    await c.saveSettings();
    await c.logout();
    expect(c.settings.browserUnlock, isFalse);
    expect(c.settings.linkedBrowsers, isEmpty);
  });

  group('iOS AutoFill', () {
    final calls = <String>[];
    var inbox = <Map<String, Object?>>[];
    Completer<bool>? publishGate;
    var clearFails = false;

    Map<String, Object?> made(String id, String rpId, {String? account}) => {
      ...WebAuthn.create(
        rpId: rpId,
        rpName: rpId,
        userHandle: 'dXNlcg',
        userName: 'alice',
        displayName: 'Alice',
      ).toJson(),
      'id': id,
      'account': ?account,
    };

    setUp(() {
      CredentialProvider.debugSupported = true;
      calls.clear();
      inbox = [];
      publishGate = null;
      clearFails = false;
      CredentialProvider.debugCalls = (method, arguments) async {
        calls.add(method);
        switch (method) {
          case 'inbox':
            return jsonEncode(inbox);
          case 'inboxDone':
            final ids = (arguments! as List).cast<String>();
            inbox = [
              for (final m in inbox)
                if (!ids.contains(m['id'])) m,
            ];
            return null;
          case 'publish':
            return await (publishGate?.future ?? Future.value(true));
          case 'clear':
            if (clearFails) {
              throw PlatformException(code: 'clear', message: 'copy');
            }
        }
        return null;
      };
    });

    tearDown(() {
      CredentialProvider.debugSupported = null;
      CredentialProvider.debugCalls = null;
    });

    test('signing out says so when AutoFill keeps something', () async {
      await startLocal();
      await c.refreshAutoFill();
      clearFails = true;
      await c.logout();
      expect(calls, contains('clear'));
      expect(c.notice, contains(t.autoFillClearFailed));
      expect(c.settings.autoFillClearPending, isTrue);
      expect(LocalStore(dir).loadSettings().autoFillClearPending, isTrue);

      // The next copy replaces what stayed.
      clearFails = false;
      final (url, info) = await AppController.openLocal();
      await c.login(
        server: url,
        serverName: info.name,
        username: LocalServer.username,
        password: password,
      );
      await c.refreshAutoFill();
      expect(c.settings.autoFillClearPending, isFalse);
    });

    test('takes only the passkeys of the account signed in', () async {
      await startLocal();
      final mine = '${c.cached!.server}#${c.cached!.account.id}';
      inbox = [
        made('mine', 'mine.example', account: mine),
        made('other', 'other.example', account: 'https://elsewhere/#bob'),
        made('first-version', 'old.example'),
      ];
      await c.refreshAutoFill();
      await c.refreshAutoFill();

      expect([for (final p in c.passkeys) p.passkey.rpId]..sort(), [
        'mine.example',
        'old.example',
      ]);
      expect([for (final m in inbox) m['id']], ['other']);
      expect(calls, contains('publish'));
    });

    test('signing out does not wait for a publish under way', () async {
      await startLocal();
      await c.refreshAutoFill();
      calls.clear();
      publishGate = Completer<bool>();
      await c.saveEntry(
        OtpEntry(issuer: 'Neu', account: 'a', secret: 'JBSWY3DPEHPK3PXP'),
        vaultId: c.vaults.first.id,
      );
      for (var i = 0; !calls.contains('publish') && i < 200; i++) {
        await Future<void>.delayed(const Duration(milliseconds: 10));
      }
      expect(calls, contains('publish'));

      // The publish was sent first; "clear" follows it, and the native side
      // lets the later "clear" win.
      await c.logout().timeout(const Duration(seconds: 5));
      expect(calls.indexOf('clear'), greaterThan(calls.indexOf('publish')));
      expect(c.phase, Phase.setup);
      publishGate!.complete(true);
    });

    test('a rejected session during the upload signs out, not hangs', () async {
      await c.register(
        server: remoteUrl,
        serverName: 'Test',
        username: 'anna',
        password: 'server-master-password',
        inviteCode: setupCode,
      );
      await c.enter();
      await vaultsLoaded(c);
      c.pauseSync();
      final mine = '${c.cached!.server}#${c.cached!.account.id}';
      inbox = [made('new', 'new.example', account: mine)];
      // Signed out elsewhere: the next request gets 401.
      remoteApp.db.execute('DELETE FROM sessions');

      await c.refreshAutoFill().timeout(const Duration(seconds: 10));
      for (var i = 0; c.phase != Phase.setup && i < 200; i++) {
        await Future<void>.delayed(const Duration(milliseconds: 10));
      }
      expect(c.phase, Phase.setup);
      expect(calls, contains('clear'));
    });

    test('a passkey that could not be uploaded stays in AutoFill', () async {
      await c.register(
        server: remoteUrl,
        serverName: 'Test',
        username: 'anna',
        password: 'server-master-password',
        inviteCode: setupCode,
      );
      await c.enter();
      await vaultsLoaded(c);
      c.pauseSync();
      final mine = '${c.cached!.server}#${c.cached!.account.id}';
      final passkey = made('offline', 'offline.example', account: mine);
      inbox = [passkey];
      final published = <String>[];
      final fake = CredentialProvider.debugCalls!;
      CredentialProvider.debugCalls = (method, arguments) {
        if (method == 'publish') published.add(arguments! as String);
        return fake(method, arguments);
      };
      // The server is gone: the upload fails.
      await remote.close(force: true);

      await c.refreshAutoFill();
      expect(inbox, hasLength(1), reason: 'it waits for the next time');
      final copy = jsonDecode(published.last) as Map<String, Object?>;
      expect([
        for (final p in copy['passkeys']! as List) (p as Map)['credentialId'],
      ], contains(passkey['credentialId']));
    });
  });

  test('unreadable entries say where they are and why', () async {
    await c.register(
      server: remoteUrl,
      serverName: 'Test',
      username: 'anna',
      password: 'server-master-password',
      inviteCode: setupCode,
    );
    await c.enter();
    await vaultsLoaded(c);
    c.pauseSync();
    final vault = c.vaults.single;
    var seq = int.parse(
      remoteApp.db
              .select("SELECT value FROM meta WHERE key = 'seq'")
              .first['value']
          as String,
    );
    Future<void> put(String id, String data) async {
      seq++;
      remoteApp.db.execute(
        'INSERT INTO entries (id, vault_id, data, revision, deleted, seq, '
        'updated_at, updated_by) VALUES (?, ?, ?, 1, 0, ?, ?, ?)',
        [id, vault.id, data, seq, '2026-11-12T08:30:00Z', ''],
      );
      remoteApp.db.execute("UPDATE meta SET value = ? WHERE key = 'seq'", [
        '$seq',
      ]);
    }

    String aad(String id) => 'sixora-entry|${vault.id}|$id';
    await put(
      'wrongkey-1',
      await VaultCrypto.encryptString(
        VaultCrypto.randomBytes(32),
        '{}',
        aad: aad('wrongkey-1'),
      ),
    );
    await put(
      'newer-1',
      await VaultCrypto.encryptString(
        vault.key,
        '["sixora-note", 1, {}]',
        aad: aad('newer-1'),
      ),
    );
    await put('envelope-1', base64.encode([9, ...List.filled(48, 0)]));
    await c.sync();

    final why = {for (final e in c.unreadable) e.id: e.reason};
    expect(why, {
      'wrongkey-1': UnreadableReason.wrongKey,
      'newer-1': UnreadableReason.unknownFormat,
      'envelope-1': UnreadableReason.unknownFormat,
    });
    expect(c.undecryptable, 3);
    expect(
      c.unreadable.first.updatedAt?.toUtc(),
      DateTime.utc(2026, 11, 12, 8, 30),
    );
    expect(c.unreadable.every((e) => e.vaultId == vault.id), isTrue);

    // Locked, nothing about them stays in memory.
    c.lock();
    expect(c.unreadable, isEmpty);
  });

  test('an iPhone keeps passkeys without listing them', () async {
    await startLocal();
    final passkey = WebAuthn.create(
      rpId: 'github.com',
      rpName: 'GitHub',
      userHandle: 'dXNlcg',
      userName: 'alice',
      displayName: 'Alice',
    );
    final vaultId = c.items.first.vaultId;
    await c.addPasskey(passkey, vaultId: vaultId);
    await c.addPasskey(
      WebAuthn.create(
        rpId: 'gitlab.com',
        rpName: 'GitLab',
        userHandle: 'dXNlcg',
        userName: 'alice',
        displayName: 'Alice',
      ),
      vaultId: vaultId,
    );
    await c.deletePasskey(
      c.passkeys.firstWhere((p) => p.passkey.rpId == 'gitlab.com'),
    );
    expect(c.showsPasskeys, isTrue);
    expect(await c.trash(), hasLength(1));

    debugDefaultTargetPlatformOverride = TargetPlatform.iOS;
    addTearDown(() => debugDefaultTargetPlatformOverride = null);
    expect(c.showsPasskeys, isFalse);
    expect(await c.trash(), isEmpty);
    // Still there for backups and moves, and no "cannot be decrypted".
    expect(c.passkeys.single.passkey.privateKey, passkey.privateKey);
    expect(c.undecryptable, 0);
  });

  test('passkeys live beside the codes and move along', () async {
    await startLocal();
    final passkey = WebAuthn.create(
      rpId: 'github.com',
      rpName: 'GitHub',
      userHandle: 'dXNlcg',
      userName: 'alice',
      displayName: 'Alice',
    );
    await c.addPasskey(passkey, vaultId: c.items.first.vaultId);
    expect(c.passkeys.single.passkey.credentialId, passkey.credentialId);
    expect(c.undecryptable, 0);
    expect(issuers(), ['GitHub', 'GitLab']);
    expect(c.hasPasskey(passkey), isTrue);

    // Recycle bin, as for accounts.
    await c.deletePasskey(c.passkeys.single);
    expect(c.passkeys, isEmpty);
    final trashed = (await c.trash()).single;
    expect(trashed.entry, isNull);
    expect(trashed.name, 'GitHub');
    await c.restore(trashed);
    expect(c.passkeys.single.passkey.privateKey, passkey.privateKey);

    // Locked: the private keys are out of memory.
    c.lock();
    expect(c.passkeys, isEmpty);
    await c.unlockWithPassword(password);
    expect(c.passkeys, hasLength(1));

    // Leaving local mode must not lose it.
    final r = await c.moveToServer(
      server: remoteUrl,
      serverName: 'Test',
      username: 'anna',
      password: 'server-master-password',
      create: true,
      inviteCode: setupCode,
    );
    expect(r.moved, 3);
    expect(LocalServer.exists, isFalse);
    c.lock();
    await c.logout();
    await c.login(
      server: remoteUrl,
      serverName: 'Test',
      username: 'anna',
      password: 'server-master-password',
    );
    await itemsLoaded(c, 2);
    expect(c.passkeys.single.passkey.privateKey, passkey.privateKey);
    expect(c.undecryptable, 0);
  });

  group('the Android passkey window', () {
    PasskeyRequest request() => PasskeyRequest.fromWebAuthn(
      'https://example.com',
      jsonEncode({
        'rp': {'id': 'example.com', 'name': 'Example'},
        'user': {'id': 'dXNlcg', 'name': 'alice', 'displayName': 'Alice'},
        'challenge': 'Y2hhbGxlbmdl',
        'pubKeyCredParams': [
          {'type': 'public-key', 'alg': -7},
        ],
      }),
      create: true,
      clientDataHash: List.filled(32, 1),
    );

    test('writes to the server and leaves the files to the app', () async {
      const pw = 'server-master-password';
      await c.register(
        server: remoteUrl,
        serverName: 'Test',
        username: 'anna',
        password: pw,
        inviteCode: setupCode,
      );
      await c.enter();
      await vaultsLoaded(c);
      c.lock();
      AppController window() => AppController.forTest(
        dir,
        cached: LocalStore(dir).loadAccount(),
        passive: true,
      );
      int storedEntries() => LocalStore(dir).loadAccount()!.entries.length;
      final before = storedEntries();

      final w = window();
      await w.unlockWithPassword(pw);
      final answer = await w.createPasskeyFromWindow(
        request(),
        userVerified: true,
      );
      expect(w.passkeys.single.passkey.rpId, 'example.com');
      expect(storedEntries(), before);

      // The next window has only the old files, and asks the server.
      final next = window();
      await next.unlockWithPassword(pw);
      expect(next.passkeys, isEmpty);
      await next.refreshWindow();
      expect(next.passkeys.single.passkey.credentialId, answer['id']);
      expect(storedEntries(), before);

      // The app gets it with its next sync.
      await c.unlockWithPassword(pw);
      for (var i = 0; c.passkeys.isEmpty && i < 200; i++) {
        await Future<void>.delayed(const Duration(milliseconds: 20));
      }
      expect(c.passkeys.single.passkey.credentialId, answer['id']);
      expect(c.undecryptable, 0);
    });

    test('cannot make passkeys without a server', () async {
      await startLocal();
      await expectLater(
        c.createPasskeyFromWindow(request(), userVerified: true),
        throwsA(isA<UserError>()),
      );
    });
  });

  test('moving into an existing account skips codes it has', () async {
    // Bob already keeps GitHub on the server.
    final otherDir = Directory.systemTemp.createTempSync('sixora-other');
    addTearDown(() => _delete(otherDir));
    final other = AppController.forTest(otherDir);
    await other.register(
      server: remoteUrl,
      serverName: 'Test',
      username: 'bob',
      password: 'bob-master-password',
      inviteCode: setupCode,
    );
    await other.enter();
    await vaultsLoaded(other);
    await other.saveEntry(github, vaultId: other.vaults.single.id);
    other.lock();
    LocalServer.folder = Directory(p.join(dir.path, 'local'));

    await startLocal();
    // A wrong password changes nothing.
    await expectLater(
      c.moveToServer(
        server: remoteUrl,
        serverName: 'Test',
        username: 'bob',
        password: 'wrong-password',
        create: false,
      ),
      throwsA(anything),
    );
    expect(c.isLocal, isTrue);
    expect(issuers(), ['GitHub', 'GitLab']);
    expect(LocalServer.exists, isTrue);

    final r = await c.moveToServer(
      server: remoteUrl,
      serverName: 'Test',
      username: 'bob',
      password: 'bob-master-password',
      create: false,
    );
    expect(r.moved, 1);
    expect(r.recoveryKey, isNull);
    expect(issuers(), ['GitHub', 'GitLab']);
    expect(LocalServer.exists, isFalse);
  });
}

/// Windows keeps fresh files busy for a moment (virus scanner).
Future<void> _delete(Directory dir) async {
  for (var attempt = 0; ; attempt++) {
    try {
      dir.deleteSync(recursive: true);
      return;
    } on FileSystemException {
      if (attempt >= 20) rethrow;
      await Future<void>.delayed(const Duration(milliseconds: 100));
    }
  }
}
