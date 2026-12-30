import 'package:fl_clash/common/app_localizations.dart';
import 'package:fl_clash/enum/enum.dart';
import 'package:fl_clash/models/models.dart';
import 'package:fl_clash/views/access_ohos.dart';
import 'package:fl_clash/widgets/widgets.dart';
import 'package:flutter/widgets.dart';
import 'package:flutter_test/flutter_test.dart';

import '../helpers/test_app.dart';

void main() {
  group('OHOS access control helpers', () {
    test('parseAccessPackageNames trims, skips comments, and deduplicates', () {
      final parsed = parseAccessPackageNames(
        '# comment\n'
        ' com.example.chat , com.example.browser;\n'
        'com.example.chat\n'
        'invalid-token\n',
      );
      expect(parsed.valid, ['com.example.chat', 'com.example.browser']);
      expect(parsed.invalidCount, 1);
    });

    testWidgets('OhosAccessControlBar switches mode and runs actions', (
      tester,
    ) async {
      AccessControlMode? pickedMode;
      var pickedSystem = false;
      var editedManually = false;

      await tester.pumpWidget(
        TestApp(
          child: OhosAccessControlBar(
            accessControl: const AccessControlProps(
              enable: false,
              mode: AccessControlMode.rejectSelected,
            ),
            topPadding: 0,
            onModeChanged: (mode) => pickedMode = mode,
            onPickFromSystem: () => pickedSystem = true,
            onManualEdit: () => editedManually = true,
          ),
        ),
      );
      await tester.pumpAndSettle();

      final l10n = currentAppLocalizations;
      expect(find.text(l10n.turnOn), findsNothing);
      expect(find.text(l10n.turnOff), findsNothing);

      await tester.tap(find.text(l10n.blacklistMode));
      expect(pickedMode, isNull);

      await tester.tap(find.text(l10n.whitelistMode));
      await tester.tap(find.text(l10n.pickAppsFromSystem));
      await tester.tap(find.text(l10n.manualEditPackages));
      await tester.pump();

      expect(pickedMode, AccessControlMode.acceptSelected);
      expect(pickedSystem, isTrue);
      expect(editedManually, isTrue);
    });

    testWidgets('OhosPackageLeading shows initial rune or fallback glyph', (
      tester,
    ) async {
      await tester.pumpWidget(
        const TestApp(
          child: Column(
            children: [
              OhosPackageLeading(label: 'telegram'),
              OhosPackageLeading(label: '微信'),
              OhosPackageLeading(label: '   '),
            ],
          ),
        ),
      );
      await tester.pumpAndSettle();

      expect(find.text('T'), findsOneWidget);
      expect(find.text('微'), findsOneWidget);
      expect(find.byType(GlyphIcon), findsOneWidget);
    });
  });
}
