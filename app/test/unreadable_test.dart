import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:sixora/src/data/app_controller.dart';
import 'package:sixora/src/l10n.dart';
import 'package:sixora/src/screens/home_screen.dart';

void main() {
  setUp(() => useLocale(const Locale('de')));

  testWidgets('the list names the reason, date and id of each entry', (
    tester,
  ) async {
    final dir = Directory.systemTemp.createTempSync('sixora-unreadable');
    addTearDown(() => dir.deleteSync(recursive: true));
    final c = AppController.forTest(dir)
      ..unreadable = [
        UnreadableEntry(
          '0123456789abcdef',
          'vault-gone',
          DateTime(2026, 11, 12, 9, 30),
          UnreadableReason.noVault,
        ),
        const UnreadableEntry(
          'fedcba98',
          'vault-gone',
          null,
          UnreadableReason.unknownFormat,
        ),
      ];
    await tester.pumpWidget(
      MaterialApp(
        home: Builder(
          builder: (context) => TextButton(
            onPressed: () => showUnreadable(context, c),
            child: const Text('open'),
          ),
        ),
      ),
    );
    await tester.tap(find.text('open'));
    await tester.pumpAndSettle();

    expect(find.text(t.unreadableTitle), findsOneWidget);
    expect(find.text(t.unreadableNoVault), findsOneWidget);
    expect(find.text(t.unreadableUnknownFormat), findsOneWidget);
    expect(
      find.text(
        t.unreadableWhere(t.unknownVault, '12.11.2026 09:30', '01234567'),
      ),
      findsOneWidget,
    );
    expect(
      find.text(t.unreadableWhere(t.unknownVault, '–', 'fedcba98')),
      findsOneWidget,
    );
    await tester.tap(find.text(t.close));
    await tester.pumpAndSettle();
    expect(find.text(t.unreadableTitle), findsNothing);
  });
}
