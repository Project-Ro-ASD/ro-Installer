import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:provider/provider.dart';
import 'package:ro_installer/l10n/installer_translation_catalog.dart';
import 'package:ro_installer/models/approved_full_disk_plan.dart';
import 'package:ro_installer/services/command_runner.dart';
import 'package:ro_installer/services/copy_progress.dart';
import 'package:ro_installer/services/fake_command_runner.dart';
import 'package:ro_installer/services/helper_client.dart';
import 'package:ro_installer/services/helper_protocol.dart';
import 'package:ro_installer/services/install_log_export_service.dart';
import 'package:ro_installer/services/session_report.dart';
import 'package:ro_installer/state/installer_state.dart';
import 'package:ro_installer/theme/app_theme.dart';
import 'package:ro_installer/ui/format.dart';
import 'package:ro_installer/ui/ring/ring.dart';
import 'package:ro_installer/ui/shell/stage_progress.dart';
import 'package:ro_installer/ui/steps/install_step.dart';

import '../services/helper_client_test.dart' as f;
import 'methods/harness.dart' show expectNaturalSize, expectUnderRingInside;
import 'real_fonts.dart';

typedef _Run =
    Future<void> Function(
      void Function(double, String) progress,
      void Function(CopyProgress) copy,
      void Function(FailureDetail) failure,
    );

/// A helper whose full-disk install does what the test says.
class _Helper extends HelperClient {
  _Helper(this.run) : super(protocolVersion: 2);
  final _Run run;
  int calls = 0;

  @override
  Future<void> installWithReport(
    DeviceIdentity identity,
    void Function(double, String) onProgress, {
    void Function(SessionReport? report, String status)? onReport,
    String? uiLanguage,
    void Function(CopyProgress)? onCopyProgress,
    void Function(FailureDetail)? onFailureDetail,
    ApprovedFullDiskPlan? confirmedPlan,
    String? systemsFingerprint,
  }) {
    calls++;
    return run(onProgress, onCopyProgress!, onFailureDetail!);
  }
}

Future<InstallLogExportResult> _noExport({
  required DateTime startedAt,
  required DateTime finishedAt,
  required bool success,
  required String finalStatus,
  required List<String> statusHistory,
  required List<String> technicalLogs,
  required Map<String, dynamic> installContext,
}) async => const InstallLogExportResult(success: false);

InstallerTranslationCatalog? _catalog;
const _view = Size(1280, 720);

class _Pumped {
  _Pumped(this.state, this.helper, this.within);
  final InstallerState state;
  final _Helper helper;
  final StageWithin within;
}

Widget _app(
  InstallerState state,
  _Helper helper,
  StageWithin within, {
  required bool rtl,
  required double chrome,
  Key? key,
  bool disableAnimations = false,
  SessionExporter exporter = _noExport,
}) => ChangeNotifierProvider.value(
  value: state,
  child: StageWithinScope(
    within: within,
    child: MaterialApp(
      theme: AppTheme.darkTheme,
      builder: (context, child) => MediaQuery(
        data: MediaQuery.of(
          context,
        ).copyWith(disableAnimations: disableAnimations),
        child: child!,
      ),
      home: Directionality(
        textDirection: rtl ? TextDirection.rtl : TextDirection.ltr,
        child: Scaffold(
          body: Column(
            children: [
              SizedBox(height: chrome),
              Expanded(
                child: InstallStep(
                  key: key,
                  helperClient: helper,
                  exportSession: exporter,
                ),
              ),
            ],
          ),
        ),
      ),
    ),
  ),
);

Future<_Pumped> _pump(
  WidgetTester t,
  _Run run, {
  String language = 'tr',
  double chrome = 0,
  bool disableAnimations = false,
  bool settle = true,
  bool wait = true,
  SessionExporter exporter = _noExport,
}) async {
  _catalog ??= await t.runAsync(InstallerTranslationCatalog.loadBundled);
  final runner = FakeCommandRunner();
  CommandRunner.setInstance(runner);
  addTearDown(CommandRunner.resetInstance);
  final state = InstallerState(translations: _catalog!)
    ..selectedLanguage = language
    ..selectedDisk = '/dev/vda'
    ..confirmedDevice = f.identity;
  expect(
    state.confirmPlan(
      ApprovedFullDiskPlan(f.identity),
      state.diskSelectionRevision,
    ),
    isTrue,
  );
  state.confirmedSystemsFingerprint = 'ab' * 32;
  final helper = _Helper(run);
  final within = StageWithin();
  t.view.physicalSize = _view;
  t.view.devicePixelRatio = 1;
  addTearDown(t.view.resetPhysicalSize);
  addTearDown(t.view.resetDevicePixelRatio);
  await t.pumpWidget(
    _app(
      state,
      helper,
      within,
      rtl: language == 'ar',
      chrome: chrome,
      disableAnimations: disableAnimations,
      exporter: exporter,
    ),
  );
  if (!wait) return _Pumped(state, helper, within);
  // The controller waits a second before it asks the helper.
  await t.pump(const Duration(seconds: 1));
  await t.pump(const Duration(milliseconds: 50));
  // A running install shows a spinner that never settles.
  if (settle) {
    await t.pump(const Duration(seconds: 1));
    await t.pump(const Duration(seconds: 1));
  }
  return _Pumped(state, helper, within);
}

/// Lets everything that is going to happen happen: the finish screen's
/// ambient lights never stop, so `pumpAndSettle` would not return.
Future<void> _finish(WidgetTester t) async {
  for (var i = 0; i < 35; i++) {
    await t.pump(const Duration(milliseconds: 100));
  }
}

/// A run that reports [stageKey] at [fraction] and then waits for [gate].
_Run _hold(String stageKey, double fraction, Completer<void> gate) =>
    (progress, copy, failure) async {
      progress(fraction, stageKey);
      await gate.future;
    };

List<String> _tail(int n, {int width = 200}) => [
  for (var i = 0; i < n; i++)
    'line${i.toString().padLeft(2, '0')} ${'x' * (width - 7)}',
];

_Run _fail(FailureDetail detail) => (progress, copy, failure) async {
  progress(0.4, 'install_stage_formatting');
  failure(detail);
  throw const HelperException('INSTALL_FAILED');
};

void main() {
  setUp(() => TestWidgetsFlutterBinding.ensureInitialized());

  testWidgets('stage list marks done and running, the ring shows the percent', (
    t,
  ) async {
    final gate = Completer<void>();
    final p = await _pump(t, _hold('install_stage_file_copy', .42, gate));
    expect(find.text('Ro-ASD kuruluyor'), findsOneWidget);
    // Disk checked, preparation, partitions: done. Copying: running.
    expect(find.byIcon(Icons.check_rounded), findsNWidgets(3));
    final running = t.widget<Text>(find.text('Dosyalar kopyalanıyor').first);
    expect(running.style?.fontWeight, FontWeight.w700);
    final pending = t.widget<Text>(find.text('Sistem ayarlanıyor'));
    expect(pending.style?.fontWeight, FontWeight.w500);
    expect(find.text('%42'), findsOneWidget);
    expect(find.text('Bilgisayarı kapatma.'), findsOneWidget);
    expect(p.within.stageOverride, 3);
    expect(p.within.of('Install'), closeTo(.42, 1e-9));
    // No back button, and the action is the (disabled) installing button.
    expect(
      find.byKey(const ValueKey('rehber-back')).hitTestable(),
      findsNothing,
    );
    gate.complete();
    await _finish(t);
  });

  testWidgets('no copy measurement; the live log follows the helper', (
    t,
  ) async {
    final gate = Completer<void>();
    final pumped = await _pump(t, (progress, copy, failure) async {
      progress(.5, 'install_stage_file_copy');
      copy(
        const CopyProgress(
          phase: 'main',
          bytesProcessed: 3 * 1073741824,
          bytesPerSecond: 1073741824,
          etaSeconds: 12,
        ),
      );
      await gate.future;
    });
    await t.pump();
    // The stage list and the percentage are the whole report: no size, rate
    // or estimate, and no activity lines.
    expect(find.textContaining(formatGb(3 * 1073741824)), findsNothing);
    expect(find.textContaining('~0:12'), findsNothing);
    expect(find.byKey(const ValueKey('install-line')), findsNothing);

    await t.tap(find.byKey(const ValueKey('install-live-logs')));
    await t.pump();
    await t.pump(const Duration(milliseconds: 300));
    expect(find.text(pumped.state.t('install_logs_title')), findsOneWidget);
    // A line that arrives while the dialog is open shows up in it.
    debugInstallRunOf(pumped.state)!.pushLog('[TEST] canli satir');
    await t.pump();
    expect(find.byKey(const ValueKey('install-live-log')), findsOneWidget);
    expect(find.textContaining('[TEST] canli satir'), findsOneWidget);

    await t.tap(find.text(pumped.state.t('close')));
    await t.pump(const Duration(milliseconds: 300));
    gate.complete();
    await _finish(t);
  });

  testWidgets('the rail stands at Tamam on success and at Kurulum on failure', (
    t,
  ) async {
    final ok = await _pump(t, (progress, copy, failure) async {
      progress(.9, 'install_stage_cleanup');
    });
    await _finish(t);
    expect(ok.within.stageOverride, 4);
    expect(find.byKey(const ValueKey('install-line')), findsNothing);
    await t.pumpWidget(const SizedBox.shrink());

    final bad = await _pump(
      t,
      _fail(
        FailureDetail(untouched: true, tool: 'sfdisk', stage: 3, lines: ['x']),
      ),
    );
    await _finish(t);
    expect(bad.within.stageOverride, 3);
    expect(find.byKey(const ValueKey('install-line')), findsNothing);
  });

  for (final untouched in [true, false]) {
    testWidgets(
      'the error screen says what to do next (untouched: $untouched)',
      (t) async {
        await _pump(
          t,
          _fail(
            FailureDetail(
              untouched: untouched,
              tool: 'sfdisk',
              stage: 3,
              lines: ['boom'],
            ),
          ),
        );
        final next = find.byKey(const ValueKey('install-failed-next'));
        expect(next, findsOneWidget);
        final text = (t.widget<Text>(next).data)!;
        final state = Provider.of<InstallerState>(
          t.element(find.byType(InstallStep)),
          listen: false,
        );
        expect(
          text,
          state.t(
            untouched
                ? 'install_failed_next_untouched'
                : 'install_failed_next_touched',
          ),
        );
        expect(find.byKey(const ValueKey('install-export')), findsOneWidget);
        expect(find.byKey(const ValueKey('install-copy-all')), findsOneWidget);
      },
    );
  }

  testWidgets('export logs writes the record again and shows where', (t) async {
    final calls = <bool>[];
    final finished = <DateTime>[];
    Future<InstallLogExportResult> exporter({
      required DateTime startedAt,
      required DateTime finishedAt,
      required bool success,
      required String finalStatus,
      required List<String> statusHistory,
      required List<String> technicalLogs,
      required Map<String, dynamic> installContext,
    }) async {
      calls.add(success);
      finished.add(finishedAt);
      return calls.length < 3
          ? const InstallLogExportResult(success: false)
          : const InstallLogExportResult(success: true, logPath: '/tmp/x.log');
    }

    await _pump(
      t,
      _fail(
        FailureDetail(untouched: false, tool: 'sfdisk', stage: 3, lines: ['a']),
      ),
      exporter: exporter,
    );
    await _finish(t);
    expect(calls, [false], reason: 'the automatic export at the end');
    await t.tap(find.byKey(const ValueKey('install-export')));
    await t.pump();
    await t.pump();
    expect(calls, [false, false]);
    expect(find.text('Kayıtlar dışa aktarılamadı.'), findsOneWidget);
    await t.tap(find.byKey(const ValueKey('install-export')));
    await t.pump();
    await t.pump();
    expect(calls, [false, false, false], reason: "the outcome stays failed");
    expect(find.textContaining('/tmp/x.log'), findsOneWidget);
    // Every record carries the moment the run ended, not the click.
    expect(finished.toSet(), hasLength(1));
  });

  testWidgets('success shows the reboot button that reboots', (t) async {
    final p = await _pump(t, (progress, copy, failure) async {
      progress(.9, 'install_stage_cleanup');
    });
    await _finish(t);
    // The finish screen has taken the ring's place: no "Kurulum bitti." list,
    // no percent; the rail stands at "Tamam".
    expect(find.text('Hazırsın.'), findsOneWidget);
    expect(find.text('Yeniden başlat'), findsOneWidget);
    expect(find.text('%100'), findsNothing);
    expect(p.within.stageOverride, 4);
    expect(p.helper.calls, 1);
    await t.tap(find.byKey(const ValueKey('install-action')));
    // The button spins until the machine goes down.
    await t.pump(const Duration(milliseconds: 500));
    final runner = CommandRunner.instance as FakeCommandRunner;
    expect(
      runner.commandLog.map((c) => '${c.command} ${c.args.join(' ')}'),
      contains('systemctl reboot'),
    );
  });

  testWidgets('export is off while the computer restarts', (t) async {
    await _pump(t, (progress, copy, failure) async {
      progress(.9, 'install_stage_cleanup');
    });
    await _finish(t);
    TextButton export() =>
        t.widget<TextButton>(find.byKey(const ValueKey('install-export')));
    expect(export().onPressed, isNotNull);
    await t.tap(find.byKey(const ValueKey('install-action')));
    await t.pump(const Duration(milliseconds: 500));
    expect(export().onPressed, isNull);
  });

  for (final untouched in [true, false]) {
    testWidgets('failure shows the last 8 lines (untouched: $untouched)', (
      t,
    ) async {
      {
        final lines = _tail(20, width: 40);
        await _pump(
          t,
          _fail(
            FailureDetail(
              untouched: untouched,
              tool: 'sfdisk',
              stage: 3,
              lines: lines,
            ),
          ),
        );
        expect(find.text('Kurulum tamamlanamadı'), findsOneWidget);
        expect(find.textContaining('\u2066${lines[19]}'), findsOneWidget);
        expect(find.textContaining('\u2066${lines[12]}'), findsOneWidget);
        expect(find.textContaining('\u2066${lines[11]}'), findsNothing);
        expect(find.textContaining('\u2066${lines[0]}'), findsNothing);
        expect(find.text('Son hata veren program: sfdisk'), findsOneWidget);
        expect(
          find.text('Bu deneme diskine hiçbir şey yazmadan durdu.'),
          untouched ? findsOneWidget : findsNothing,
        );
        expect(find.byType(SelectionArea), findsOneWidget);
        // The tail is monospace.
        final tail = t.widget<Text>(find.textContaining('\u2066${lines[19]}'));
        expect(tail.style?.fontFamily, 'monospace');
      }
    });
  }

  testWidgets(
    'copy all puts the tool, the stage and all 20 lines on the clipboard',
    (t) async {
      final lines = _tail(20, width: 30);
      String? copied;
      t.binding.defaultBinaryMessenger.setMockMethodCallHandler(
        SystemChannels.platform,
        (call) async {
          if (call.method == 'Clipboard.setData') {
            copied = (call.arguments as Map)['text'] as String;
          }
          return null;
        },
      );
      addTearDown(
        () => t.binding.defaultBinaryMessenger.setMockMethodCallHandler(
          SystemChannels.platform,
          null,
        ),
      );
      await _pump(
        t,
        _fail(
          FailureDetail(
            untouched: false,
            tool: 'mkfs.btrfs',
            stage: 3,
            lines: lines,
          ),
        ),
      );
      await t.tap(find.byKey(const ValueKey('install-copy-all')));
      await _finish(t);
      expect(copied, isNotNull);
      expect(copied, contains('mkfs.btrfs'));
      expect(copied, contains('Bölümler oluşturuluyor'));
      for (final line in lines) {
        expect(copied, contains(line));
      }
    },
  );

  // Final review I2: "failed at" comes from the stage the progress stopped
  // in (the stage list's source), whatever stage the tail names.
  testWidgets('failed at uses the progress stage, not the tail stage', (
    t,
  ) async {
    String? copied;
    t.binding.defaultBinaryMessenger.setMockMethodCallHandler(
      SystemChannels.platform,
      (call) async {
        if (call.method == 'Clipboard.setData') {
          copied = (call.arguments as Map)['text'] as String;
        }
        return null;
      },
    );
    addTearDown(
      () => t.binding.defaultBinaryMessenger.setMockMethodCallHandler(
        SystemChannels.platform,
        null,
      ),
    );
    final p = await _pump(t, (progress, copy, failure) async {
      progress(.5, 'install_stage_file_copy');
      failure(
        const FailureDetail(
          untouched: false,
          tool: 'umount',
          stage: 9,
          lines: ['umount: target is busy'],
        ),
      );
      throw const HelperException('INSTALL_FAILED');
    });
    final copying = p.state.t('install_u_copy');
    final failedAt = p.state.t('install_failed_at', {'stage': copying});
    expect(find.text(failedAt), findsOneWidget);
    // Not the tail's stage (9, cleanup).
    expect(
      find.text(
        p.state.t('install_failed_at', {'stage': p.state.t('install_u_final')}),
      ),
      findsNothing,
    );
    expect(find.text('Son hata veren program: umount'), findsOneWidget);
    await t.tap(find.byKey(const ValueKey('install-copy-all')));
    await _finish(t);
    expect(copied, contains(failedAt));
    expect(copied, contains('Son hata veren program: umount'));
  });

  // Final review M2: a run lives exactly as long as its state.
  testWidgets('disposing the state disposes a pending run; it never starts', (
    t,
  ) async {
    final gate = Completer<void>();
    final p = await _pump(
      t,
      _hold('install_stage_file_copy', .5, gate),
      wait: false,
    );
    await t.pump(const Duration(milliseconds: 300));
    final run = debugInstallRunOf(p.state)!;
    await t.pumpWidget(const SizedBox());
    p.state.dispose();
    expect(run.isDisposed, isTrue);
    await t.pump(const Duration(seconds: 3));
    expect(p.helper.calls, 0);
    gate.complete();
  });

  testWidgets('a finished run that is replaced is disposed', (t) async {
    final p = await _pump(t, (progress, copy, failure) async {
      throw const HelperException('DEVICE_CHANGED');
    });
    final first = debugInstallRunOf(p.state)!;
    await t.tap(find.byKey(const ValueKey('install-action')));
    await _finish(t);
    expect(p.state.installationActive, isFalse);
    expect(first.isDisposed, isFalse);
    // The user confirms again and comes back to the install step.
    p.state
      ..selectedDisk = '/dev/vda'
      ..confirmedDevice = f.identity;
    expect(
      p.state.confirmPlan(
        ApprovedFullDiskPlan(f.identity),
        p.state.diskSelectionRevision,
      ),
      isTrue,
    );
    p.state.confirmedSystemsFingerprint = 'ab' * 32;
    await t.pumpWidget(
      _app(
        p.state,
        p.helper,
        p.within,
        rtl: false,
        chrome: 0,
        key: UniqueKey(),
      ),
    );
    await t.pump(const Duration(seconds: 3));
    expect(first.isDisposed, isTrue);
    final second = debugInstallRunOf(p.state)!;
    expect(second, isNot(same(first)));
    expect(p.helper.calls, 2);
    await t.pumpWidget(const SizedBox());
    p.state.dispose();
    expect(second.isDisposed, isTrue);
  });

  testWidgets('a failure without detail names the stage and gives the hint', (
    t,
  ) async {
    await _pump(t, (progress, copy, failure) async {
      progress(.5, 'install_stage_file_copy');
      throw const HelperException('INSTALL_FAILED');
    });
    expect(find.text('Kurulum tamamlanamadı'), findsOneWidget);
    expect(find.textContaining('Dosyalar kopyalanıyor'), findsWidgets);
    expect(find.byKey(const ValueKey('install-failed-hint')), findsOneWidget);
    // The hint is said once: the line under the ring does not repeat it.
    expect(
      find.text('Kurulum hatası. Ayrıntılar için loglara göz at.'),
      findsNothing,
    );
    expect(find.byKey(const ValueKey('install-tail')), findsNothing);
    expect(find.byKey(const ValueKey('install-copy-all')), findsNothing);
    expect(
      find.text('Bu deneme diskine hiçbir şey yazmadan durdu.'),
      findsNothing,
    );
    expect(find.text('Logları İncele'), findsOneWidget);
  });

  testWidgets('systems changed offers the rescan', (t) async {
    final p = await _pump(t, (progress, copy, failure) async {
      throw const HelperException('DEVICE_CHANGED');
    });
    expect(find.text('Yeniden tara'), findsOneWidget);
    await t.tap(find.byKey(const ValueKey('install-action')));
    await _finish(t);
    expect(p.state.installationActive, isFalse);
  });

  testWidgets('remounting never starts a second installation', (t) async {
    final gate = Completer<void>();
    final p = await _pump(t, _hold('install_stage_file_copy', .5, gate));
    expect(p.helper.calls, 1);
    await t.pumpWidget(
      _app(
        p.state,
        p.helper,
        p.within,
        rtl: false,
        chrome: 0,
        key: UniqueKey(),
      ),
    );
    await t.pump(const Duration(seconds: 3));
    expect(p.helper.calls, 1);
    expect(find.text('%50'), findsOneWidget);
    gate.complete();
    await _finish(t);
    // A finished (still active) install is shown again as finished.
    await t.pumpWidget(
      _app(
        p.state,
        p.helper,
        p.within,
        rtl: false,
        chrome: 0,
        key: UniqueKey(),
      ),
    );
    await t.pump(const Duration(seconds: 3));
    expect(p.helper.calls, 1);
    expect(find.text('Hazırsın.'), findsOneWidget);
  });

  testWidgets('remounting inside the start delay does not start twice', (
    t,
  ) async {
    final gate = Completer<void>();
    final p = await _pump(
      t,
      _hold('install_stage_file_copy', .5, gate),
      wait: false,
    );
    await t.pump(const Duration(milliseconds: 300));
    expect(p.helper.calls, 0);
    await t.pumpWidget(
      _app(
        p.state,
        p.helper,
        p.within,
        rtl: false,
        chrome: 0,
        key: UniqueKey(),
      ),
    );
    await t.pump(const Duration(seconds: 3));
    expect(p.helper.calls, 1);
    gate.complete();
    await _finish(t);
    expect(p.helper.calls, 1);
  });

  testWidgets('reduced motion leaves no continuous animation', (t) async {
    final gate = Completer<void>();
    await _pump(
      t,
      _hold('install_stage_file_copy', .5, gate),
      disableAnimations: true,
    );
    expect(t.hasRunningAnimations, isFalse);
    expect(find.byKey(const ValueKey('morph-spinner')), findsNothing);
    gate.complete();
    await _finish(t);
  });

  group('layout at 1280x720', () {
    void expectFits(WidgetTester t, {required bool tail}) {
      expect(t.takeException(), isNull);
      final left = find.byKey(const ValueKey('rehber-left'));
      final scrollable = t.state<ScrollableState>(
        find.descendant(of: left, matching: find.byType(Scrollable)),
      );
      expect(scrollable.position.maxScrollExtent, 0, reason: 'left scrolls');
      expect(
        find.descendant(of: left, matching: find.byType(FittedBox)),
        findsNothing,
      );
      expectUnderRingInside(t);
      final view = Offset.zero & _view;
      final action = t.getRect(find.byKey(const ValueKey('install-action')));
      expect(view.expandToInclude(action), view, reason: 'action');
      final texts = find.descendant(
        of: find.byType(InstallStep),
        matching: find.byType(Text),
      );
      for (final element in texts.evaluate()) {
        if (find
            .ancestor(
              of: find.byWidget(element.widget),
              matching: find.byType(RoRing),
            )
            .evaluate()
            .isNotEmpty) {
          continue;
        }
        final text = find.byWidget(element.widget);
        final label = (element.widget as Text).data ?? '';
        expect(view.expandToInclude(t.getRect(text)), view, reason: label);
        expectNaturalSize(t, text, label);
      }
    }

    /// The finish screen: nothing scrolls, nothing is shrunk or cut off.
    void expectDoneFits(WidgetTester t) {
      expect(t.takeException(), isNull);
      final done = find.byKey(const ValueKey('install-done'));
      expect(done, findsOneWidget);
      final scrollable = t.state<ScrollableState>(
        find.descendant(of: done, matching: find.byType(Scrollable)),
      );
      expect(scrollable.position.maxScrollExtent, 0, reason: 'done scrolls');
      expect(
        find.descendant(of: done, matching: find.byType(FittedBox)),
        findsNothing,
      );
      final view = Offset.zero & _view;
      final action = t.getRect(find.byKey(const ValueKey('install-action')));
      expect(view.expandToInclude(action), view, reason: 'action');
      for (final element
          in find
              .descendant(of: done, matching: find.byType(Text))
              .evaluate()) {
        final text = find.byWidget(element.widget);
        final label = (element.widget as Text).data ?? '';
        expect(view.expandToInclude(t.getRect(text)), view, reason: label);
        expectNaturalSize(t, text, label);
      }
    }

    for (final language in const ['tr', 'ar', 'de']) {
      for (final chrome in const [0.0, 120.0]) {
        final tag = '$language, chrome ${chrome.toInt()}';

        testWidgets('failure, 20 lines of 200 characters ($tag)', (t) async {
          await loadRealFonts();
          await _pump(
            t,
            _fail(
              FailureDetail(
                untouched: true,
                tool: 'mkfs.btrfs',
                stage: 3,
                lines: _tail(20),
              ),
            ),
            language: language,
            chrome: chrome,
          );
          expect(find.byKey(const ValueKey('install-tail')), findsOneWidget);
          expectFits(t, tail: true);
        }, skip: !realFontsInstalled);

        testWidgets('failure with the rescan too ($tag)', (t) async {
          await loadRealFonts();
          await _pump(
            t,
            (progress, copy, failure) async {
              progress(.4, 'install_stage_formatting');
              failure(
                FailureDetail(
                  untouched: true,
                  tool: 'mkfs.btrfs',
                  stage: 3,
                  lines: _tail(20),
                ),
              );
              throw const HelperException('DEVICE_CHANGED');
            },
            language: language,
            chrome: chrome,
          );
          expectFits(t, tail: true);
        }, skip: !realFontsInstalled);

        testWidgets('running and success ($tag)', (t) async {
          await loadRealFonts();
          final gate = Completer<void>();
          await _pump(
            t,
            _hold('install_stage_file_copy', .5, gate),
            language: language,
            chrome: chrome,
          );
          expectFits(t, tail: false);
          gate.complete();
          await _finish(t);
          expectDoneFits(t);
        }, skip: !realFontsInstalled);
      }
    }
  });
}
