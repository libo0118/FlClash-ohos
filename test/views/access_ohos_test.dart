import 'package:fl_clash/common/app_localizations.dart';
import 'package:fl_clash/enum/enum.dart';
import 'package:fl_clash/models/models.dart';
import 'package:fl_clash/views/access_ohos.dart';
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

    testWidgets('OhosAccessControlBar toggles mode, enable, and actions', (
      tester,
    ) async {
      bool? toggledEnable;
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
            onToggleEnable: (value) => toggledEnable = value,
            onModeChanged: (mode) => pickedMode = mode,
            onPickFromSystem: () => pickedSystem = true,
            onManualEdit: () => editedManually = true,
          ),
        ),
      );
      await tester.pumpAndSettle();

      final l10n = currentAppLocalizations;
      await tester.tap(find.text(l10n.whitelistMode));
      await tester.tap(find.text(l10n.turnOn));
      await tester.tap(find.text(l10n.pickAppsFromSystem));
      await tester.tap(find.text(l10n.manualEditPackages));
      await tester.pump();

      expect(pickedMode, AccessControlMode.acceptSelected);
      expect(toggledEnable, isTrue);
      expect(pickedSystem, isTrue);
      expect(editedManually, isTrue);
    });
  });
}
