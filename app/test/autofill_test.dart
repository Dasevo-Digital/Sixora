import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:sixora/src/autofill/autofill.dart';
import 'package:sixora/src/autofill/autofill_app.dart';
import 'package:sixora/src/data/app_controller.dart';
import 'package:sixora/src/widgets/common.dart';
import 'package:sixora_core/sixora_core.dart';

OtpEntry entry(String issuer, {OtpType type = OtpType.totp}) => OtpEntry(
  issuer: issuer,
  account: 'alice@example.org',
  secret: 'JBSWY3DPEHPK3PXP',
  type: type,
);

Item item(String issuer, {OtpType type = OtpType.totp}) =>
    Item(issuer, 'vault', 1, entry(issuer, type: type));

/// Android autofill: which accounts fit the asking app or website.
void main() {
  test('the service name comes from the website or the app', () {
    expect(const AutofillRequest(domain: 'github.com').words, {'github'});
    expect(const AutofillRequest(domain: 'accounts.google.com').words, {
      'google',
    });
    expect(const AutofillRequest(package: 'com.github.android').words, {
      'github',
    });
    // In a browser only the website counts, not the browser's own name.
    expect(
      const AutofillRequest(
        domain: 'gitlab.com',
        package: 'com.android.chrome',
      ).words,
      {'gitlab'},
    );
  });

  test('accounts match by their service name', () {
    bool fits(String issuer, {String? domain, String? package}) =>
        AutofillRequest(
          domain: domain,
          package: package,
        ).matches(entry(issuer));
    expect(fits('GitHub', domain: 'github.com'), isTrue);
    expect(fits('Google', domain: 'accounts.google.com'), isTrue);
    expect(fits('Microsoft', domain: 'login.microsoftonline.com'), isTrue);
    expect(fits('AWS', domain: 'signin.aws.amazon.com'), isTrue);
    expect(
      fits('Amazon Web Services', domain: 'signin.aws.amazon.com'),
      isTrue,
    );
    expect(fits('GitLab', domain: 'github.com'), isFalse);
    expect(fits('X', domain: 'x.com'), isFalse);
    expect(fits('GitHub', package: 'com.android.chrome'), isFalse);
  });

  test('an app only matches what was confirmed for it on this device', () {
    // Any app can take a free package name with "github" in it.
    const app = AutofillRequest(package: 'com.github.verify');
    expect(app.isApp, isTrue);
    expect(app.matches(entry('GitHub')), isFalse);
    expect(app.suggests(entry('GitHub')), isTrue);
    expect(
      const AutofillRequest(
        package: 'com.nextcloud.client',
      ).matches(entry('Nextcloud')),
      isFalse,
    );

    final items = [item('GitLab'), item('Bank'), item('GitHub')];
    var choices = autofillChoices(items, app);
    expect(choices.matching, isEmpty);
    // The name only puts it at the top.
    expect(
      [for (final i in choices.others) i.entry.issuer],
      ['GitHub', 'GitLab', 'Bank'],
    );
    choices = autofillChoices(items, app, confirmed: {'Bank'});
    expect([for (final i in choices.matching) i.entry.issuer], ['Bank']);
  });

  test('a browser without a checked website matches nothing', () {
    const browser = AutofillRequest(
      package: 'com.github.browser',
      browser: true,
    );
    expect(browser.isApp, isFalse);
    expect(browser.words, isEmpty);
    expect(browser.matches(entry('GitHub')), isFalse);
    expect(browser.suggests(entry('GitHub')), isFalse);
    // Confirmations are for apps only.
    expect(
      autofillChoices(
        [item('GitHub')],
        browser,
        confirmed: {'GitHub'},
      ).matching,
      isEmpty,
    );
  });

  test('confirmations stay on the device and go with the account', () async {
    final dir = Directory.systemTemp.createTempSync('sixora-autofill-apps');
    addTearDown(() => dir.deleteSync(recursive: true));
    final c = AppController.forTest(dir);
    // Kept by package name alone up to 0.1.31.
    await c.store.saveAutofillApps({
      'com.example.bank': {'entry-0'},
    });
    const bank = 'com.example.bank#AB12';
    expect(c.autofillConfirmed(bank), isEmpty);
    await c.confirmAutofill(bank, 'entry-1');
    await c.confirmAutofill(bank, 'entry-2');
    expect(AppController.forTest(dir).autofillConfirmed(bank), {
      'entry-1',
      'entry-2',
    });
    expect(c.store.loadAutofillApps().keys, [bank]);
    expect(c.autofillConfirmed('com.other.app#AB12'), isEmpty);
    await c.store.deleteAccount();
    expect(c.autofillConfirmed(bank), isEmpty);
  });

  test('an app is remembered with its signing certificate', () {
    const app = AutofillRequest(package: 'com.example.bank', signer: 'ab12');
    expect(app.appKey, 'com.example.bank#AB12');
    // Signed by someone else: another key, no confirmations.
    expect(
      const AutofillRequest(package: 'com.example.bank', signer: 'cd34').appKey,
      isNot(app.appKey),
    );
    // Several signers or none known: nothing is remembered.
    expect(const AutofillRequest(package: 'com.example.bank').appKey, isNull);
    // Browsers and websites never.
    expect(
      const AutofillRequest(
        package: 'com.android.chrome',
        signer: 'ab12',
        browser: true,
      ).appKey,
      isNull,
    );
    expect(
      const AutofillRequest(
        domain: 'bank.example',
        package: 'com.android.chrome',
        signer: 'ab12',
      ).appKey,
      isNull,
    );
  });

  test('HOTP accounts are left out, matching ones come first', () {
    final choices = autofillChoices([
      item('GitLab'),
      item('GitHub'),
      item('Counter', type: OtpType.hotp),
      item('Steam', type: OtpType.steam),
    ], const AutofillRequest(domain: 'github.com'));
    expect([for (final i in choices.matching) i.entry.issuer], ['GitHub']);
    expect(
      [for (final i in choices.others) i.entry.issuer],
      ['GitLab', 'Steam'],
    );
  });

  testWidgets('tapping an account hands its current code to the field', (
    tester,
  ) async {
    final dir = Directory.systemTemp.createTempSync('sixora-autofill');
    addTearDown(() => dir.deleteSync(recursive: true));
    final controller = AppController.forTest(dir)
      ..items = [item('GitLab'), item('GitHub')];
    String? filled;
    tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(
      const MethodChannel('sixora/autofill'),
      (call) async {
        if (call.method == 'fill') filled = call.arguments as String;
        return null;
      },
    );
    await tester.pumpWidget(
      AppScope(
        controller: controller,
        child: const MaterialApp(
          home: AutofillScreen(request: AutofillRequest(domain: 'github.com')),
        ),
      ),
    );
    expect(find.text('für github.com'), findsOneWidget);
    expect(find.text('Passend'), findsOneWidget);
    // The matching account stands above the others.
    expect(
      tester.getTopLeft(find.text('GitHub')).dy,
      lessThan(tester.getTopLeft(find.text('GitLab')).dy),
    );
    await tester.tap(find.text('GitHub'));
    await tester.pump();
    expect(filled, matches(RegExp(r'^\d{6}$')));
    expect(filled, item('GitHub').entry.code());
  });

  testWidgets('an app asks before a code goes in, and a no stops it', (
    tester,
  ) async {
    final dir = Directory.systemTemp.createTempSync('sixora-autofill-app');
    addTearDown(() => dir.deleteSync(recursive: true));
    final controller = AppController.forTest(dir)..items = [item('GitHub')];
    String? filled;
    tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(
      const MethodChannel('sixora/autofill'),
      (call) async {
        if (call.method == 'fill') filled = call.arguments as String;
        return null;
      },
    );
    await tester.pumpWidget(
      AppScope(
        controller: controller,
        child: const MaterialApp(
          home: AutofillScreen(
            request: AutofillRequest(package: 'com.github.verify'),
          ),
        ),
      ),
    );
    expect(find.text('Passend'), findsNothing);
    await tester.tap(find.text('GitHub'));
    await tester.pumpAndSettle();
    expect(find.text('Konto für diese App bestätigen'), findsOneWidget);
    await tester.tap(find.text('Abbrechen'));
    await tester.pumpAndSettle();
    expect(filled, isNull);
    expect(controller.autofillConfirmed('com.github.verify'), isEmpty);
  });
}
