import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:provider/provider.dart';
import 'package:ro_installer/l10n/installer_translation_catalog.dart';
import 'package:ro_installer/state/installer_state.dart';
import 'package:ro_installer/theme/app_theme.dart';
import 'package:ro_installer/ui/brand/ro_logo.dart';
import 'package:ro_installer/ui/motion_policy.dart';
import 'package:ro_installer/ui/shell/stage_progress.dart';
import 'package:ro_installer/widgets/installer_layout.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  late InstallerTranslationCatalog catalog;
  setUpAll(() async {
    catalog = await InstallerTranslationCatalog.loadBundled();
  });

  test('stageFor maps the wizard steps', () {
    final state = InstallerState(translations: catalog);
    expect(stageFor(state), 0);
    state.nextStep();
    expect(stageFor(state), 1);
    state.nextStep();
    expect(stageFor(state), 2);
    state.beginInstallation();
    expect(stageFor(state), 3);
    state.dispose();
  });

  test('StageWithin reports per step', () {
    final within = StageWithin();
    var calls = 0;
    within.addListener(() => calls++);
    expect(within.of('Disk'), 0.5);
    within.report('Disk', 0.25);
    expect(within.of('Disk'), 0.25);
    expect(calls, 1);
    within.report('Disk', 0.25);
    expect(calls, 1);
    within.report('Disk', 2);
    expect(within.of('Disk'), 1.0);
    within.report('Disk', -1);
    expect(within.of('Disk'), 0.0);
    within.dispose();
  });

  testWidgets('layout follows the reported value', (tester) async {
    tester.view.physicalSize = const Size(1280, 800);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);
    final state = InstallerState(translations: catalog)..nextStep();
    final within = StageWithin();
    await tester.pumpWidget(
      ChangeNotifierProvider.value(
        value: state,
        child: MotionScope(
          policy: MotionPolicy(environment: const {}),
          child: StageWithinScope(
            within: within,
            child: MaterialApp(
              theme: AppTheme.darkTheme,
              home: const InstallerLayout(child: SizedBox()),
            ),
          ),
        ),
      ),
    );
    await tester.pumpAndSettle();
    expect(
      tester.widget<RoStageProgress>(find.byType(RoStageProgress)).within,
      0.5,
    );
    within.report('Disk', 0.25);
    await tester.pumpAndSettle();
    expect(
      tester.widget<RoStageProgress>(find.byType(RoStageProgress)).within,
      0.25,
    );
    state.dispose();
    within.dispose();
  });

  for (final language in ['tr', 'ar']) {
    for (final size in const [
      Size(800, 600),
      Size(1280, 720),
      Size(1280, 800),
      Size(1600, 1000),
    ]) {
      testWidgets('shell renders $language at $size without overflow', (
        tester,
      ) async {
        tester.view.physicalSize = size;
        tester.view.devicePixelRatio = 1;
        addTearDown(tester.view.resetPhysicalSize);
        addTearDown(tester.view.resetDevicePixelRatio);
        final state = InstallerState(translations: catalog)
          ..selectedLanguage = language;
        await tester.pumpWidget(
          ChangeNotifierProvider.value(
            value: state,
            child: MotionScope(
              policy: MotionPolicy(environment: const {}),
              child: MaterialApp(
                theme: AppTheme.darkTheme,
                builder: (context, child) => Directionality(
                  textDirection: language == 'ar'
                      ? TextDirection.rtl
                      : TextDirection.ltr,
                  child: child!,
                ),
                home: const InstallerLayout(child: SizedBox()),
              ),
            ),
          ),
        );
        // Idle shell must settle: no continuous animation.
        await tester.pumpAndSettle();
        expect(tester.takeException(), isNull);
        expect(find.byType(RoLogo), findsOneWidget);
        // Exit sits at the trailing edge of the top bar.
        final exit = tester.getRect(
          find.byKey(const ValueKey('pre-install-exit')),
        );
        if (language == 'ar') {
          expect(exit.left, lessThan(40));
        } else {
          expect(exit.right, greaterThan(size.width - 40));
        }
        expect(find.byType(RoStageProgress), findsOneWidget);
        for (final key in [
          'stage_language',
          'stage_disk',
          'stage_summary',
          'stage_install',
          'stage_done',
        ]) {
          expect(find.text(state.t(key)), findsOneWidget, reason: key);
        }
        await tester.pumpWidget(const SizedBox.shrink());
        state.dispose();
      });
    }
  }

  testWidgets('progress fill follows the stage', (tester) async {
    Future<double> fillFor(int stage) async {
      await tester.pumpWidget(
        MaterialApp(
          home: Scaffold(
            body: Align(
              alignment: Alignment.topLeft,
              child: SizedBox(
                width: 600,
                child: RoStageProgress(
                  stage: stage,
                  within: 0.5,
                  labels: const ['a', 'b', 'c', 'd', 'e'],
                ),
              ),
            ),
          ),
        ),
      );
      await tester.pumpAndSettle();
      return tester.getSize(find.byKey(const ValueKey('stage-fill'))).width;
    }

    final first = await fillFor(0);
    final second = await fillFor(1);
    final last = await fillFor(4);
    expect(first, greaterThan(0));
    expect(second, greaterThan(first));
    expect(last, closeTo(600 - 2 * RoStageProgress.inset, 1));
  });

  const five = ['Dil', 'Disk', 'Özet', 'Kurulum', 'Tamam'];

  testWidgets('rail reports stage and percent to screen readers', (
    tester,
  ) async {
    final handle = tester.ensureSemantics();
    await tester.pumpWidget(
      MotionScope(
        policy: MotionPolicy(environment: const {}),
        child: const MaterialApp(
          home: Scaffold(
            body: SizedBox(
              width: 600,
              child: RoStageProgress(stage: 1, within: .5, labels: five),
            ),
          ),
        ),
      ),
    );
    await tester.pumpAndSettle();
    final rail = find.byWidgetPredicate(
      (w) => w is Semantics && w.properties.value == '38%',
    );
    expect(rail, findsOneWidget);
    final data = tester.getSemantics(rail).getSemanticsData();
    expect(data.label, 'Disk');
    expect(data.value, '38%');
    handle.dispose();
  });

  testWidgets('fill gradient starts at the reading start in RTL', (
    tester,
  ) async {
    await tester.pumpWidget(
      MotionScope(
        policy: MotionPolicy(environment: const {}),
        child: const MaterialApp(
          home: Directionality(
            textDirection: TextDirection.rtl,
            child: Scaffold(
              body: SizedBox(
                width: 600,
                child: RoStageProgress(stage: 1, within: .5, labels: five),
              ),
            ),
          ),
        ),
      ),
    );
    await tester.pumpAndSettle();
    final box = tester.widget<DecoratedBox>(
      find.byKey(const ValueKey('stage-fill')),
    );
    final gradient = (box.decoration as BoxDecoration).gradient!;
    expect(
      (gradient as LinearGradient).begin,
      AlignmentDirectional.centerStart,
    );
  });
}
