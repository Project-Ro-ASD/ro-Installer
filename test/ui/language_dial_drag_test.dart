import 'dart:math' as math;

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:provider/provider.dart';
import 'package:ro_installer/l10n/installer_translation_catalog.dart';
import 'package:ro_installer/state/installer_state.dart';
import 'package:ro_installer/theme/app_theme.dart';
import 'package:ro_installer/ui/motion_policy.dart';
import 'package:ro_installer/ui/ring/ring.dart';
import 'package:ro_installer/ui/shell/stage_progress.dart';
import 'package:ro_installer/ui/steps/language_step.dart';

void main() {
  late InstallerTranslationCatalog catalog;
  setUpAll(() async {
    TestWidgetsFlutterBinding.ensureInitialized();
    catalog = await InstallerTranslationCatalog.loadBundled();
  });

  testWidgets('I3: dragging across Arabic previews and commits on release', (
    tester,
  ) async {
    tester.view.physicalSize = const Size(1600, 1000);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);
    final state = InstallerState(translations: catalog)
      ..selectedLanguage = 'tr';
    final directions = <TextDirection>[];
    await tester.pumpWidget(
      MotionScope(
        policy: MotionPolicy(),
        child: StageWithinScope(
          within: StageWithin(),
          child: ChangeNotifierProvider<InstallerState>.value(
            value: state,
            child: MaterialApp(
              theme: AppTheme.darkTheme,
              // Like main.dart: the language decides the direction.
              home: Consumer<InstallerState>(
                builder: (context, s, _) {
                  final dir = s.selectedLocale.isRightToLeft
                      ? TextDirection.rtl
                      : TextDirection.ltr;
                  directions.add(dir);
                  return Directionality(
                    textDirection: dir,
                    child: const Scaffold(body: LanguageStep()),
                  );
                },
              ),
            ),
          ),
        ),
      ),
    );
    await tester.pumpAndSettle();
    final locales = state.availableLocales;
    final n = locales.length;
    final ar = locales.indexWhere((l) => l.code == 'ar');
    final tr = locales.indexWhere((l) => l.code == 'tr');
    expect(ar, greaterThan(tr));
    final target = math.min(ar + 1, n - 1);

    final box = tester.getRect(find.byType(RoRing));
    final scale = box.width / 420;
    Offset at(double fraction) {
      final angle = fraction * 2 * math.pi;
      return box.center +
          Offset(math.sin(angle), -math.cos(angle)) * (165 * scale);
    }

    directions.clear();
    final gesture = await tester.startGesture(at((tr + .5) / n));
    await tester.pump();
    var sawArabic = false;
    for (var i = tr; i <= target; i++) {
      await gesture.moveTo(at((i + .5) / n));
      await tester.pump();
      expect(state.selectedLanguage, 'tr', reason: 'still dragging at $i');
      final name = locales[i].nativeName;
      expect(
        find.descendant(of: find.byType(RoRing), matching: find.text(name)),
        findsOneWidget,
        reason: 'the ring previews $name',
      );
      if (i == ar) sawArabic = true;
    }
    expect(sawArabic, isTrue);
    expect(directions, everyElement(TextDirection.ltr));
    await gesture.up();
    await tester.pumpAndSettle();
    expect(state.selectedLanguage, locales[target].code);
  });
}
