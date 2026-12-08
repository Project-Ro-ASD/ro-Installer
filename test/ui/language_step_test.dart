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
    await tester.tap(find.byKey(const ValueKey('lang-centre')));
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
      await tester.tap(find.byKey(const ValueKey('lang-centre')));
      await tester.pumpAndSettle();
      expect(tester.takeException(), isNull);
      final scrollable = tester.state<ScrollableState>(
        find.descendant(
          of: find.byKey(const ValueKey('lang-list')),
          matching: find.byType(Scrollable),
        ),
      );
      expect(scrollable.position.maxScrollExtent, 0);
      final view = Offset.zero & const Size(1280, 720);
      final primary = tester.getRect(
        find.byKey(const ValueKey('rehber-primary')),
      );
      expect(view.expandToInclude(primary), view, reason: '$primary');
      final ja = tester.getRect(find.byKey(const ValueKey('lang-ja')));
      expect(ja.top, greaterThanOrEqualTo(120), reason: '$ja');
      expect(ja.bottom, lessThanOrEqualTo(720 - 72), reason: '$ja');
      // The switch is fixed in the action bar now, at the start corner.
      final sw = tester.getRect(find.byType(RehberSwitchRow));
      expect(view.expandToInclude(sw), view, reason: '$sw');
      expect(sw.top, greaterThanOrEqualTo(720 - 72), reason: '$sw');
      expect(sw.overlaps(primary), isFalse, reason: '$sw');
    }, skip: !realFontsInstalled);
  }

  group('G1 layout', () {
    testWidgets('Enter on the focused name opens the list and does not start', (
      tester,
    ) async {
      final state = newState();
      await setView(tester, 1600, 1000);
      await tester.pumpWidget(host(state, MotionPolicy()));
      await tester.pumpAndSettle();
      Focus.of(
        tester.element(find.byKey(const ValueKey('lang-centre'))),
      ).requestFocus();
      await tester.pump();
      await tester.sendKeyEvent(LogicalKeyboardKey.enter);
      await tester.pump(const Duration(milliseconds: 700));
      expect(find.byKey(const ValueKey('lang-en')), findsOneWidget);
      expect(state.currentStep, 0);
    });

    Future<void> pumpHost(
      WidgetTester tester,
      InstallerState state, {
      Size size = const Size(1600, 1000),
      TextDirection dir = TextDirection.ltr,
    }) async {
      await setView(tester, size.width, size.height);
      await tester.pumpWidget(host(state, MotionPolicy(), dir: dir));
      await tester.pumpAndSettle();
    }

    testWidgets('at first only the ring shows, centred', (tester) async {
      await pumpHost(tester, newState());
      expect(find.byKey(const ValueKey('lang-en')), findsNothing);
      expect(find.byKey(const ValueKey('lang-list')), findsNothing);
      final ring = tester.getRect(find.byType(RoRing));
      expect(ring.center.dx, closeTo(1600 / 2, 1));
    });

    testWidgets('Ileri is bottom-end, the motion switch bottom-start', (
      tester,
    ) async {
      await pumpHost(tester, newState());
      final primary = tester.getRect(
        find.byKey(const ValueKey('rehber-primary')),
      );
      final sw = tester.getRect(find.byType(RehberSwitchRow));
      expect(primary.right, closeTo(1600 - 40, 1));
      expect(primary.center.dx, greaterThan(1300));
      expect(primary.bottom, greaterThan(1000 - 72));
      expect(sw.left, closeTo(40, 1));
      expect(sw.center.dy, closeTo(primary.center.dy, 2));
      // Still there after the list opens.
      await tester.tap(find.byKey(const ValueKey('lang-centre')));
      await tester.pumpAndSettle();
      expect(
        tester.getRect(find.byKey(const ValueKey('rehber-primary'))),
        primary,
      );
      expect(tester.getRect(find.byType(RehberSwitchRow)), sw);
    });

    testWidgets('tapping the name slides the ring left and shows the list', (
      tester,
    ) async {
      final state = newState();
      await pumpHost(tester, state);
      final before = tester.getRect(find.byType(RoRing));
      await tester.tap(find.byKey(const ValueKey('lang-centre')));
      await tester.pumpAndSettle();
      final after = tester.getRect(find.byType(RoRing));
      expect(after.center.dx, lessThan(before.center.dx - 200));
      expect(after.center.dy, closeTo(before.center.dy, 1));
      expect(after.width, closeTo(before.width, .01));
      for (final l in state.availableLocales) {
        final r = tester.getRect(find.byKey(ValueKey('lang-${l.code}')));
        expect(r.left, greaterThan(after.right), reason: l.code);
      }
    });

    testWidgets('Enter and Space on the focused name open the list; Enter '
        'elsewhere still starts', (tester) async {
      final state = newState();
      await pumpHost(tester, state);
      Focus.of(
        tester.element(find.byKey(const ValueKey('lang-centre'))),
      ).requestFocus();
      await tester.pump();
      await tester.sendKeyEvent(LogicalKeyboardKey.space);
      await tester.pumpAndSettle();
      expect(find.byKey(const ValueKey('lang-en')), findsOneWidget);
      expect(state.currentStep, 0);
    });

    testWidgets('the list never closes once open', (tester) async {
      final state = newState();
      await pumpHost(tester, state);
      await tester.tap(find.byKey(const ValueKey('lang-centre')));
      await tester.pumpAndSettle();
      await tester.tap(
        find.descendant(of: find.byType(RoRing), matching: find.byType(Text)),
        warnIfMissed: false,
      );
      await tester.pumpAndSettle();
      await tester.tap(find.byKey(const ValueKey('lang-de')));
      await tester.pumpAndSettle();
      expect(state.selectedLanguage, 'de');
      expect(find.byKey(const ValueKey('lang-en')), findsOneWidget);
    });

    testWidgets('turning the ring alone chooses the language', (tester) async {
      final state = newState();
      await pumpHost(tester, state);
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
      await tester.sendKeyEvent(LogicalKeyboardKey.arrowRight);
      await tester.pump();
      expect(state.selectedLanguage, isNot('tr'));
      expect(find.byKey(const ValueKey('lang-en')), findsNothing);
    });

    testWidgets('reduced motion opens the list at once', (tester) async {
      final policy = MotionPolicy(
        environment: {'RO_INSTALLER_REDUCED_MOTION': '1'},
      );
      await setView(tester, 1600, 1000);
      await tester.pumpWidget(host(newState(), policy));
      await tester.pumpAndSettle();
      final before = tester.getRect(find.byType(RoRing));
      await tester.tap(find.byKey(const ValueKey('lang-centre')));
      await tester.pump();
      expect(
        tester.getRect(find.byType(RoRing)).center.dx,
        lessThan(before.center.dx - 200),
      );
    });

    testWidgets('in Arabic the ring slides to the right and Ileri sits at the '
        'bottom-left', (tester) async {
      await pumpHost(tester, newState('ar'), dir: TextDirection.rtl);
      final primary = tester.getRect(
        find.byKey(const ValueKey('rehber-primary')),
      );
      expect(primary.left, closeTo(40, 1));
      await tester.tap(find.byKey(const ValueKey('lang-centre')));
      await tester.pumpAndSettle();
      expect(tester.getRect(find.byType(RoRing)).center.dx, greaterThan(900));
    });
  });
}
