import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:provider/provider.dart';
import 'package:ro_installer/l10n/installer_translation_catalog.dart';
import 'package:ro_installer/state/installer_state.dart';
import 'package:ro_installer/theme/app_theme.dart';
import 'package:ro_installer/ui/motion_policy.dart';
import 'package:ro_installer/ui/rehber/rehber_option.dart';
import 'package:ro_installer/ui/ring/ring.dart';
import 'package:ro_installer/ui/shell/stage_progress.dart';
import 'real_fonts.dart';
import 'package:ro_installer/ui/steps/language_step.dart';

Widget host(
  InstallerState state,
  MotionPolicy policy, {
  TextDirection dir = TextDirection.ltr,
}) {
  return MotionScope(
    policy: policy,
    child: StageWithinScope(
      within: StageWithin(),
      child: ChangeNotifierProvider<InstallerState>.value(
        value: state,
        child: MaterialApp(
          theme: AppTheme.darkTheme,
          home: Directionality(
            textDirection: dir,
            child: const Scaffold(body: LanguageStep()),
          ),
        ),
      ),
    ),
  );
}

void main() {
  late InstallerTranslationCatalog catalog;
  setUpAll(() async {
    TestWidgetsFlutterBinding.ensureInitialized();
    catalog = await InstallerTranslationCatalog.loadBundled();
  });

  InstallerState newState([String lang = 'tr']) =>
      InstallerState(translations: catalog)..selectedLanguage = lang;

  Future<void> setView(WidgetTester tester, double w, double h) async {
    tester.view.physicalSize = Size(w, h);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);
  }

  test('languageIndexAt maps every step exactly', () {
    for (var i = 0; i < 12; i++) {
      expect(languageIndexAt((i + 1) / 12, 12), i);
      expect(
        languageIndexAt((i + 1) / 12 + 1 / 12, 12),
        i + 1 > 11 ? 11 : i + 1,
      );
    }
    expect(languageIndexAt(0, 12), 0);
    expect(languageIndexAt(1, 12), 11);
    expect(languageIndexAt(-0.3, 12), 0);
  });

  testWidgets('tapping a language updates state and ring', (tester) async {
    await setView(tester, 1600, 1000);
    final state = newState();
    await tester.pumpWidget(host(state, MotionPolicy()));
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(const ValueKey('lang-en')));
    await tester.pumpAndSettle();
    expect(state.selectedLanguage, 'en');
    expect(
      find.descendant(of: find.byType(RoRing), matching: find.text('English')),
      findsOneWidget,
    );
  });

  testWidgets('arrow key on the ring moves one language', (tester) async {
    await setView(tester, 1600, 1000);
    final state = newState();
    final start = state.availableLocales.indexWhere((l) => l.code == 'tr');
    await tester.pumpWidget(host(state, MotionPolicy()));
    await tester.pumpAndSettle();
    tester
        .widget<Focus>(
          find
              .descendant(
                of: find.byKey(const ValueKey('ro-ring-dial')),
                matching: find.byType(Focus),
              )
              .first,
        )
        .focusNode!
        .requestFocus();
    await tester.pump();
    for (var i = 0; i < 3; i++) {
      await tester.sendKeyEvent(LogicalKeyboardKey.arrowRight);
      await tester.pump();
    }
    final now = state.availableLocales.indexWhere(
      (l) => l.code == state.selectedLocale.code,
    );
    expect(now, start + 3);
  });

  testWidgets('screen reader gets real neighbours', (tester) async {
    await setView(tester, 1600, 1000);
    final handle = tester.ensureSemantics();
    final state = newState();
    final locales = state.availableLocales;
    state.updateLanguage(locales[3].code);
    await tester.pumpWidget(host(state, MotionPolicy()));
    await tester.pumpAndSettle();
    var data = tester.getSemantics(find.byKey(const ValueKey('ro-ring-dial')));
    expect(data.increasedValue, locales[4].nativeName);
    expect(data.decreasedValue, locales[2].nativeName);
    state.updateLanguage(locales.first.code);
    await tester.pumpAndSettle();
    data = tester.getSemantics(find.byKey(const ValueKey('ro-ring-dial')));
    expect(data.decreasedValue, locales.first.nativeName);
    expect(data.increasedValue, locales[1].nativeName);
    handle.dispose();
  });

  testWidgets('reduce motion switch sets the user flag', (tester) async {
    await setView(tester, 1600, 1000);
    final policy = MotionPolicy();
    await tester.pumpWidget(host(newState(), policy));
    await tester.pumpAndSettle();
    await tester.tap(find.byType(RehberSwitchRow));
    await tester.pumpAndSettle();
    expect(policy.userReduced, isTrue);
  });

  testWidgets('reduce motion is locked when the system forces it', (
    tester,
  ) async {
    await setView(tester, 1600, 1000);
    final state = newState();
    final policy = MotionPolicy(
      environment: {'RO_INSTALLER_REDUCED_MOTION': '1'},
    );
    await tester.pumpWidget(host(state, policy));
    await tester.pumpAndSettle();
    final row = tester.widget<RehberSwitchRow>(find.byType(RehberSwitchRow));
    expect(row.value, isTrue);
    expect(row.onChanged, isNull);
    expect(find.text(state.t('motion_reduce_forced')), findsOneWidget);
  });

  testWidgets('Başla goes to the disk step once', (tester) async {
    await setView(tester, 1600, 1000);
    final state = newState();
    await tester.pumpWidget(host(state, MotionPolicy()));
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(const ValueKey('rehber-primary')));
    await tester.pump(const Duration(milliseconds: 50));
    await tester.tap(
      find.byKey(const ValueKey('rehber-primary')),
      warnIfMissed: false,
    );
    await tester.sendKeyEvent(LogicalKeyboardKey.enter);
    await tester.pump(const Duration(milliseconds: 600));
    expect(state.currentStep, 1);
  });

  testWidgets('Başla is quick under reduced motion', (tester) async {
    await setView(tester, 1600, 1000);
    final state = newState();
    final policy = MotionPolicy(
      environment: {'RO_INSTALLER_REDUCED_MOTION': '1'},
    );
    await tester.pumpWidget(host(state, policy));
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(const ValueKey('rehber-primary')));
    await tester.pump(const Duration(milliseconds: 100));
    expect(state.currentStep, 0);
    await tester.pump(const Duration(milliseconds: 60));
    expect(state.currentStep, 1);
  });

  for (final size in [const Size(1280, 720), const Size(800, 600)]) {
    testWidgets('Arabic at ${size.width.toInt()}x${size.height.toInt()} '
        'does not overflow', (tester) async {
      await setView(tester, size.width, size.height);
      final state = newState('ar');
      await tester.pumpWidget(
        host(state, MotionPolicy(), dir: TextDirection.rtl),
      );
      await tester.pumpAndSettle();
      expect(tester.takeException(), isNull);
      if (size.width >= 1280) {
        final r = tester.getRect(find.byKey(const ValueKey('rehber-primary')));
        expect(r.bottom, lessThanOrEqualTo(size.height));
        expect(r.top, greaterThanOrEqualTo(0));
      }
    });
  }

  for (final lang in ['tr', 'ar']) {
    testWidgets('$lang at 1280x720 under the shell header shows every '
        'language and the switch without scrolling', (tester) async {
      await loadRealFonts();
      await setView(tester, 1280, 720);
      final state = newState(lang);
      await tester.pumpWidget(
        MotionScope(
          policy: MotionPolicy(),
          child: StageWithinScope(
            within: StageWithin(),
            child: ChangeNotifierProvider<InstallerState>.value(
              value: state,
              child: MaterialApp(
                theme: AppTheme.darkTheme,
                home: Directionality(
                  textDirection: lang == 'ar'
                      ? TextDirection.rtl
                      : TextDirection.ltr,
                  child: const Scaffold(
                    body: Column(
                      children: [
                        // The shell's header and progress bar.
                        SizedBox(height: 120),
                        Expanded(child: LanguageStep()),
                      ],
                    ),
                  ),
                ),
              ),
            ),
          ),
        ),
      );
      await tester.pumpAndSettle();
      expect(tester.takeException(), isNull);
      final scrollable = tester.state<ScrollableState>(
        find.descendant(
          of: find.byKey(const ValueKey('rehber-left')),
          matching: find.byType(Scrollable),
        ),
      );
      expect(scrollable.position.maxScrollExtent, 0);
      final view = Offset.zero & const Size(1280, 720);
      final primary = tester.getRect(
        find.byKey(const ValueKey('rehber-primary')),
      );
      expect(view.expandToInclude(primary), view, reason: '$primary');
      for (final finder in [
        find.byKey(const ValueKey('lang-ja')),
        find.byType(RehberSwitchRow),
      ]) {
        final r = tester.getRect(finder);
        expect(r.top, greaterThanOrEqualTo(120), reason: '$r');
        expect(r.bottom, lessThanOrEqualTo(720 - 72), reason: '$r');
      }
    }, skip: !realFontsInstalled);
  }
}
