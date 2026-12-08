import 'dart:convert';

import 'package:flutter_test/flutter_test.dart';
import 'package:sixora/src/platform/credential_provider.dart';
import 'package:sixora_core/sixora_core.dart';

void main() {
  test('the AutoFill copy holds passkeys and time-based accounts', () {
    final passkey = WebAuthn.create(
      rpId: 'example.org',
      rpName: 'Example',
      userHandle: 'dXNlcg',
      userName: 'alice',
      displayName: 'Alice',
    );
    final payload =
        jsonDecode(
              autoFillPayload(
                account: 'https://sixora.example/#user',
                passkeys: [(id: 'p1', passkey: passkey)],
                accounts: [
                  (
                    id: 'totp',
                    entry: OtpEntry(
                      issuer: 'GitHub',
                      account: 'alice',
                      secret: 'JBSWY3DPEHPK3PXP',
                      algorithm: OtpAlgorithm.sha256,
                      digits: 8,
                      period: 60,
                    ),
                  ),
                  (
                    id: 'steam',
                    entry: OtpEntry(
                      issuer: 'Steam',
                      account: 'alice',
                      secret: 'JBSWY3DPEHPK3PXP',
                      type: OtpType.steam,
                      period: 60,
                    ),
                  ),
                  (
                    id: 'hotp',
                    entry: OtpEntry(
                      issuer: 'Bank',
                      account: 'alice',
                      secret: 'JBSWY3DPEHPK3PXP',
                      type: OtpType.hotp,
                    ),
                  ),
                  (
                    id: 'broken',
                    entry: OtpEntry(issuer: 'X', account: 'a', secret: 'A'),
                  ),
                ],
              ),
            )
            as Map<String, Object?>;

    expect(payload['v'], 1);
    expect(payload['account'], 'https://sixora.example/#user');
    final p = (payload['passkeys']! as List).single as Map;
    expect(p['id'], 'p1');
    expect(p['rpId'], 'example.org');
    expect(p['credentialId'], passkey.credentialId);
    expect(p['privateKey'], passkey.privateKey);
    expect(p['userHandle'], 'dXNlcg');

    final codes = {
      for (final c in (payload['codes']! as List).cast<Map>()) c['id']: c,
    };
    // HOTP needs the vault for its counter; a broken secret gives no code.
    expect(codes.keys, ['totp', 'steam']);
    expect(codes['totp']!['algorithm'], 'sha256');
    expect(codes['totp']!['digits'], 8);
    expect(codes['totp']!['period'], 60);
    expect(
      base64.decode(codes['totp']!['secret'] as String),
      Base32.decode('JBSWY3DPEHPK3PXP'),
    );
    expect(codes['steam']!['type'], 'steam');
    // Steam always runs on 30 seconds.
    expect(codes['steam']!['period'], 30);
  });
}
