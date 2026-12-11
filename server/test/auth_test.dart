import 'dart:convert';
import 'dart:io';

import 'package:sixora_core/sixora_core.dart';
import 'package:sixora_server/sixora_server.dart';
import 'package:test/test.dart';

import 'support/harness.dart';

/// Registration, sign-in, limits and sessions.
void main() {
  late Harness h;
  setUp(() async {
    h = Harness();
    await h.start();
  });
  tearDown(() => h.stop());

  test('first user becomes admin, then registration needs an invite', () async {
    final info = await h.api().info();
    expect(info.hasUsers, isFalse);
    expect(info.registration, RegistrationMode.invite);

    final alice = await TestUser.register(h, 'alice');
    expect(alice.account.isAdmin, isTrue);
    expect((await h.api().info()).hasUsers, isTrue);

    await expectLater(
      TestUser.register(h, 'bob'),
      throwsA(
        isA<ApiException>().having((e) => e.code, 'code', 'invalid_invite'),
      ),
    );
    final invite = await alice.api.adminCreateInvite(note: 'Bob');
    final bob = await TestUser.register(
      h,
      'bob',
      invite: invite.code!.toLowerCase(),
    );
    expect(bob.account.isAdmin, isFalse);
    // Invites are single use.
    await expectLater(
      TestUser.register(h, 'carol', invite: invite.code),
      throwsA(isA<ApiException>()),
    );
    await expectLater(
      bob.api.adminUsers(),
      throwsA(isA<ApiException>().having((e) => e.status, 'status', 403)),
    );
  });

  test('the first account needs the setup code', () async {
    Matcher refused(String code) =>
        throwsA(isA<ApiException>().having((e) => e.code, 'code', code));
    await h.stop();
    h = Harness();
    await h.start(requireSetupCode: true);
    expect((await h.api().info()).setupCode, isTrue);
    // Without a code (the server makes one when it starts) nobody gets in.
    await expectLater(
      TestUser.register(h, 'mallory'),
      refused('invalid_setup_code'),
    );
    final old = h.app.newSetupCode()!;
    final code = h.app.newSetupCode()!;
    // A new code replaces the old one.
    await expectLater(
      TestUser.register(h, 'mallory', invite: old),
      refused('invalid_setup_code'),
    );
    final alice = await TestUser.register(
      h,
      'alice',
      invite: code.toLowerCase(),
    );
    expect(alice.account.isAdmin, isTrue);
    expect((await h.api().info()).setupCode, isFalse);
    // Used up: from now on the invite rules apply.
    expect(h.app.newSetupCode(), isNull);
    await expectLater(
      TestUser.register(h, 'bob', invite: code),
      refused('invalid_invite'),
    );
  });

  test('argon2 parameters a phone cannot afford are refused', () async {
    final created = await NewAccount.create(
      username: 'alice',
      password: 'pw-alice',
      kdf: testKdf,
    );
    await expectLater(
      h.api().register({
        ...created.body,
        'kdf': {'alg': 'argon2id', 'm': 1048576, 't': 3, 'p': 1},
      }),
      throwsA(isA<ApiException>().having((e) => e.status, 'status', 400)),
    );
  });

  test('login, wrong password and enumeration-safe prelogin', () async {
    final alice = await TestUser.register(h, 'alice');
    final api = h.api();
    final pre = await api.prelogin('ALICE');
    expect(pre.salt, alice.account.salt);
    final keys = VaultCrypto.derivePasswordKeys(
      alice.password,
      pre.salt,
      KdfParams.fromJson(pre.kdf),
    );
    final r = await api.login(
      username: 'Alice',
      authKey: keys.authKeyB64,
      device: testDevice,
    );
    expect(r.account.id, alice.account.id);
    await UnlockedKeys.unlock(r.account, keys.kek);

    final wrong = VaultCrypto.derivePasswordKeys('nope', pre.salt, testKdf);
    await expectLater(
      h.api().login(
        username: 'alice',
        authKey: wrong.authKeyB64,
        device: testDevice,
      ),
      throwsA(isA<ApiException>().having((e) => e.status, 'status', 401)),
    );

    final ghost1 = await h.api().prelogin('ghost');
    final ghost2 = await h.api().prelogin('Ghost');
    expect(ghost1.salt, ghost2.salt);
    expect(ghost1.kdf, pre.kdf);
  });

  test('brute force is throttled', () async {
    await TestUser.register(h, 'alice');
    final wrong = base64.encode(List.filled(32, 1));
    for (var i = 0; i < 10; i++) {
      await expectLater(
        h.api().login(username: 'alice', authKey: wrong, device: testDevice),
        throwsA(isA<ApiException>().having((e) => e.status, 'status', 401)),
      );
    }
    await expectLater(
      h.api().login(username: 'alice', authKey: wrong, device: testDevice),
      throwsA(isA<ApiException>().having((e) => e.status, 'status', 429)),
    );
  });

  test(
    'behind a proxy, forged X-Forwarded-For does not dodge the limits',
    () async {
      await h.stop();
      h = Harness();
      await h.start(trustProxy: true);
      await TestUser.register(h, 'alice');
      final wrong = base64.encode(List.filled(32, 1));
      final client = HttpClient();
      Future<int> attempt(int i, {bool realIp = false}) async {
        final request = await client.postUrl(
          h.url.resolve('api/v1/auth/login'),
        );
        request.headers.contentType = ContentType.json;
        // What NPM sends: the client's own header plus the real address.
        request.headers.set('X-Forwarded-For', '10.0.0.$i, 203.0.113.7');
        if (realIp) request.headers.set('X-Real-IP', '203.0.113.7');
        request.write(jsonEncode({'username': 'nobody$i', 'authKey': wrong}));
        final response = await request.close();
        await response.drain<void>();
        return response.statusCode;
      }

      // 30 failures per address in 15 minutes, then 429 – despite a new
      // forged first entry on every request.
      for (var i = 0; i < 30; i++) {
        expect(await attempt(i, realIp: i.isEven), 401);
      }
      expect(await attempt(99), 429);
      expect(await attempt(98, realIp: true), 429);
      client.close();
    },
  );

  test('guessing locks out only the guesser, not the owner', () async {
    await h.stop();
    h = Harness();
    await h.start(trustProxy: true);
    final alice = await TestUser.register(h, 'alice');
    final pre = await h.api().prelogin('alice');
    final right = (await derivePasswordKeysAsync(
      alice.password,
      pre.salt,
      KdfParams.fromJson(pre.kdf),
    )).authKeyB64;
    final wrong = base64.encode(List.filled(32, 1));
    final client = HttpClient();
    addTearDown(client.close);
    Future<int> login(String from, String authKey) async {
      final request = await client.postUrl(h.url.resolve('api/v1/auth/login'));
      request.headers.contentType = ContentType.json;
      request.headers.set('X-Forwarded-For', from);
      request.write(jsonEncode({'username': 'alice', 'authKey': authKey}));
      final response = await request.close();
      await response.drain<void>();
      return response.statusCode;
    }

    for (var i = 0; i < 10; i++) {
      expect(await login('203.0.113.7', wrong), 401);
    }
    // The guesser is blocked, even with the right password …
    expect(await login('203.0.113.7', right), 429);
    // … alice from her own address is not.
    expect(await login('198.51.100.9', right), 200);
  });

  test('closed and open registration', () async {
    await h.stop();
    h = Harness();
    await h.start(registration: Registration.open);
    await TestUser.register(h, 'alice');
    await TestUser.register(h, 'bob');
    await h.stop();

    h = Harness();
    await h.start(registration: Registration.closed);
    // The very first account is always possible, so a server can be set up.
    await TestUser.register(h, 'alice');
    await expectLater(
      TestUser.register(h, 'bob'),
      throwsA(
        isA<ApiException>().having(
          (e) => e.code,
          'code',
          'registration_closed',
        ),
      ),
    );
  });

  test('sessions per account are bounded', () async {
    final alice = await TestUser.register(h, 'alice');
    final pre = await h.api().prelogin('alice');
    final keys = VaultCrypto.derivePasswordKeys(
      alice.password,
      pre.salt,
      testKdf,
    );
    late SixoraApi newest;
    for (var i = 0; i < SixoraServerApp.maxSessionsPerUser + 3; i++) {
      newest = h.api();
      await newest.login(
        username: 'alice',
        authKey: keys.authKeyB64,
        device: DeviceInfo(name: 'Gerät $i', platform: 'test'),
      );
    }
    expect(
      await newest.sessions(),
      hasLength(SixoraServerApp.maxSessionsPerUser),
    );
    // The oldest session (the registration) gave way.
    await expectLater(
      alice.api.sessions(),
      throwsA(isA<ApiException>().having((e) => e.unauthorized, '401', true)),
    );
  });

  test('failed logins with unknown user names are logged', () async {
    final alice = await TestUser.register(h, 'alice');
    await expectLater(
      h.api().login(
        username: 'mallory',
        authKey: base64.encode(List.filled(32, 2)),
        device: testDevice,
      ),
      throwsA(isA<ApiException>()),
    );
    final events = await alice.api.adminAudit();
    expect(
      events.any(
        (e) => e.event == 'login_failed' && e.detail.contains('mallory'),
      ),
      isTrue,
    );
  });

  test('a user name cannot fake lines in the log', () async {
    await h.stop();
    final lines = <String>[];
    await h.start(log: lines.add);
    final alice = await TestUser.register(h, 'alice');
    await expectLater(
      h.api().login(
        username: 'mallory\naudit login user=alice\u202e',
        authKey: base64.encode(List.filled(32, 2)),
        device: testDevice,
      ),
      throwsA(isA<ApiException>()),
    );
    final failed = lines.where((l) => l.contains('login_failed')).toList();
    expect(failed, hasLength(1));
    expect(failed.single, isNot(contains('\n')));
    expect(failed.single, isNot(contains('\u202e')));
    expect(
      failed.single,
      contains(r'mallory\u{a}audit login user=alice\u{202e}'),
    );
    final events = await alice.api.adminAudit();
    final event = events.firstWhere((e) => e.event == 'login_failed');
    expect(event.detail, isNot(contains('\n')));
    expect(printableForLog('Gerät (ios)'), 'Gerät (ios)');
  });
}
