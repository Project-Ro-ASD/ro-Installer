import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:provider/provider.dart';
import 'package:ro_installer/l10n/installer_translation_catalog.dart';
import 'package:ro_installer/models/detected_systems.dart';
import 'package:ro_installer/models/gpt_disk_snapshot.dart';
import 'package:ro_installer/models/manual_installation_plan.dart';
import 'package:ro_installer/models/shrink_candidate.dart';
import 'package:ro_installer/models/shrink_installation_plan.dart';
import 'package:ro_installer/screens/disk_selection_screen.dart';
import 'package:ro_installer/services/command_runner.dart';
import 'package:ro_installer/services/disk_service.dart';
import 'package:ro_installer/services/fake_command_runner.dart';
import 'package:ro_installer/services/helper_client.dart';
import 'package:ro_installer/state/installer_state.dart';
import 'package:ro_installer/theme/app_theme.dart';
import 'package:ro_installer/widgets/nebula_ui.dart';
import 'package:ro_installer/widgets/replace_partition_picker.dart';
import '../models/shrink_installation_plan_test.dart' as s;
import '../services/shrink_helper_client_test.dart' as h;

const gib = 1024 * 1024 * 1024;

class Probe extends HelperClient {
  Probe({
    this.twoEsps = false,
    this.recovery = false,
    this.resumable = false,
    this.failValidate = false,
    this.firstRow = const {},
    this.refused = const {'reason': 'hibernated'},
  }) : super(protocolVersion: 2);
  final bool twoEsps, recovery, resumable, failValidate;

  /// Changes to the first (shrinkable) row, and to the refused second one.
  final Map<String, dynamic> firstRow, refused;
  final calls = <String>[];
  final sizes = <int>[];
  late final Map<String, dynamic> fixture = () {
    final v = s.fixture();
    final p = (v['snapshot']['partitions'] as List)
        .cast<Map<String, dynamic>>()
        .firstWhere((p) => p['number'] == 7);
    if (twoEsps) p['typeGuid'] = ManualInstallationPlan.espTypeGuid;
    if (recovery) p['typeGuid'] = 'de94bba4-06d1-4d40-a16a-bfd50179d6ac';
    return v;
  }();
  GptDiskSnapshot get snapshot => s.snapshotOf(fixture);

  @override
  Future<DetectedSystems> probeSystems() async => DetectedSystems.fromJson({
    'systems': [],
    'unreadable': [],
    'systemsFingerprint': 'ab' * 32,
  });
  @override
  Future<GptDiskSnapshot> probeFreeSpace(String disk) async {
    calls.add('probe');
    return snapshot;
  }

  @override
  Future<ShrinkCandidates> describeShrinkCandidates(
    GptDiskSnapshot snapshot,
  ) async {
    calls.add('describe');
    final first = twoEsps
        ? h.row(changes: _refused('two_esps'))
        : resumable
        ? h.row(
            changes: {
              'state': 'resumable',
              'roMinBytes': 47 * gib,
              'roMaxBytes': 47 * gib,
              'roDefaultBytes': 47 * gib,
            },
          )
        : h.row(changes: firstRow);
    final rows = [
      first,
      if (!twoEsps && !recovery)
        h.row(
          changes: {
            'number': 7,
            'sizeBytes': (356515839 - 335544320 + 1) * 512,
            'label': 'Data',
            'system': null,
            ..._refused(refused['reason'] as String),
            ...refused,
          },
        ),
    ];
    final d = h.description(
      candidates: rows,
      esp: twoEsps ? null : 'default',
      espReason: twoEsps ? 'two_esps' : null,
    );
    return ShrinkCandidates.fromJson(
      d['candidates'],
      d['esp'],
      d['espReason'],
      snapshot,
    );
  }

  Map<String, dynamic> _refused(String reason) => {
    'shrinkable': false,
    'reason': reason,
    'state': null,
    'usedBytes': null,
    'minimumBytes': null,
    'keepFloorBytes': null,
    'roMinBytes': null,
    'roMaxBytes': null,
    'roDefaultBytes': null,
    'inspectionFingerprint': null,
  };

  @override
  Future<ShrinkInstallationPlan> validateShrinkPlan(
    GptDiskSnapshot snapshot,
    ShrinkCandidate candidate,
    int roBytes, {
    required String systemsFingerprint,
  }) async {
    calls.add('validate:${candidate.number}');
    sizes.add(roBytes);
    if (failValidate) throw const HelperException('DEVICE_CHANGED');
    return ShrinkInstallationPlan.fromHelper(fixture['plan'], snapshot);
  }
}

void main() {
  late InstallerTranslationCatalog catalog;
  setUpAll(() async {
    catalog = await InstallerTranslationCatalog.loadBundled();
  });

  Future<InstallerState> show(WidgetTester tester, Probe probe) async {
    tester.view.physicalSize = const Size(1600, 1800);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);
    final runner = FakeCommandRunner();
    CommandRunner.setInstance(runner);
    addTearDown(CommandRunner.resetInstance);
    runner.addResponseForCommand(
      'lsblk',
      stdout:
          '{"blockdevices":[{"name":"vda","type":"disk","model":"Fixture",'
          '"size":274877906944,"rm":false,"mountpoints":[null]}]}',
    );
    final state = InstallerState(translations: catalog)
      ..selectedLanguage = 'en'
      ..nextStep();
    await tester.pumpWidget(
      ChangeNotifierProvider.value(
        value: state,
        child: MaterialApp(
          theme: AppTheme.darkTheme,
          home: Scaffold(
            body: DiskSelectionScreen(
              diskService: DiskService(commandRunner: runner),
              helperClient: probe,
            ),
          ),
        ),
      ),
    );
    await tester.pumpAndSettle();
    final method = find.text(state.t('shrink_option').replaceAll('\n', ' '));
    await tester.ensureVisible(method);
    await tester.tap(method);
    await tester.pumpAndSettle();
    await tester.ensureVisible(find.text(state.t('disk_free_space_probe')));
    await tester.tap(find.text(state.t('disk_free_space_probe')));
    await tester.pumpAndSettle();
    return state;
  }

  Finder next(InstallerState state) => find.text(state.t('next'));
  bool nextEnabled(WidgetTester tester, InstallerState state) =>
      tester
          .widget<NebulaPrimaryButton>(
            find.widgetWithText(NebulaPrimaryButton, state.t('next')),
          )
          .onPressed !=
      null;

  Future<void> tapKey(WidgetTester tester, String key) async {
    final f = find.byKey(ValueKey(key));
    await tester.ensureVisible(f);
    await tester.tap(f);
    await tester.pumpAndSettle();
  }

  Future<void> pick(WidgetTester tester, int number) =>
      tapKey(tester, 'shrink-row-$number');

  Future<void> typeSize(WidgetTester tester, String text) async {
    final f = find.byKey(const ValueKey('shrink-field'));
    await tester.ensureVisible(f);
    await tester.enterText(f, text);
    await tester.pumpAndSettle();
  }

  Slider slider(WidgetTester tester) =>
      tester.widget<Slider>(find.byKey(const ValueKey('shrink-slider')));

  Future<void> prepare(WidgetTester tester) =>
      tapKey(tester, 'shrink-plan-button');

  testWidgets('rows that cannot be shrunk are greyed with what to do', (
    tester,
  ) async {
    final probe = Probe();
    final state = await show(tester, probe);
    expect(state.partitionMethod, 'shrink');
    expect(
      find.text(state.t('shrink_reason_hibernated')),
      findsOneWidget,
      reason: 'the refused row says why and what to do',
    );
    expect(find.byKey(const ValueKey('shrink-reason-2')), findsNothing);
    await tester.ensureVisible(find.byKey(const ValueKey('shrink-row-7')));
    await tester.tap(find.byKey(const ValueKey('shrink-row-7')));
    await tester.pumpAndSettle();
    expect(find.byKey(const ValueKey('shrink-controls')), findsNothing);
    expect(probe.calls.where((c) => c.startsWith('validate')), isEmpty);
    expect(state.selectedShrinkPlan, isNull);
  });

  for (final fs in ['ntfs', 'ext4', 'btrfs']) {
    testWidgets('a $fs row shows its file system', (tester) async {
      await show(
        tester,
        Probe(
          firstRow: {'fileSystem': fs},
          refused: {'reason': 'cannot_shrink', 'fileSystem': 'xfs'},
        ),
      );
      expect(find.textContaining('${fs.toUpperCase()} · '), findsOneWidget);
      expect(find.textContaining('XFS · '), findsOneWidget);
    });
  }

  for (final reason in ['cannot_shrink', 'multi_device', 'busy_fs']) {
    testWidgets('the $reason row says what to do', (tester) async {
      final state = await show(
        tester,
        Probe(
          refused: {
            'reason': reason,
            'fileSystem': reason == 'cannot_shrink' ? 'xfs' : 'btrfs',
          },
        ),
      );
      expect(find.text(state.t('shrink_reason_$reason')), findsOneWidget);
      if (reason != 'busy_fs') {
        expect(state.t('shrink_reason_$reason'), contains('mode'));
      }
    });
  }

  testWidgets('shares_boot_dir is shown on the shrinkable-looking system row', (
    tester,
  ) async {
    final state = await show(
      tester,
      Probe(
        firstRow: {
          'fileSystem': 'btrfs',
          'system': {'kind': 'linux', 'name': 'Fedora'},
          'shrinkable': false,
          'reason': 'shares_boot_dir',
          'state': null,
          'usedBytes': null,
          'minimumBytes': null,
          'keepFloorBytes': null,
          'roMinBytes': null,
          'roMaxBytes': null,
          'roDefaultBytes': null,
          'inspectionFingerprint': null,
        },
      ),
    );
    expect(find.text(state.t('shrink_reason_shares_boot_dir')), findsOneWidget);
  });

  for (final fs in ['ntfs', 'ext4', 'btrfs']) {
    for (final reason in ['dirty', 'hibernated']) {
      testWidgets('$fs $reason row uses its own wording', (tester) async {
        final state = await show(
          tester,
          Probe(refused: {'reason': reason, 'fileSystem': fs}),
        );
        final key = 'shrink_reason_$reason${fs == 'ntfs' ? '' : '_linux'}';
        final other = 'shrink_reason_$reason${fs == 'ntfs' ? '_linux' : ''}';
        expect(find.text(state.t(key)), findsOneWidget);
        expect(find.text(state.t(other)), findsNothing);
        expect(state.t(key), isNot(key));
      });
    }
  }

  testWidgets('Windows lines stay off a Linux row', (tester) async {
    final state = await show(
      tester,
      Probe(
        recovery: true,
        firstRow: {
          'fileSystem': 'ext4',
          'system': {'kind': 'linux', 'name': 'Fedora'},
        },
      ),
    );
    await pick(tester, 2);
    await prepare(tester);
    expect(find.byKey(const ValueKey('shrink-summary')), findsOneWidget);
    expect(find.text(state.t('shrink_chkdsk_note')), findsNothing);
    expect(find.text(state.t('shrink_recovery_note')), findsNothing);
    // Hibernation the probe cannot see: the user is asked to make sure.
    expect(find.text(state.t('shrink_linux_hibernation_check')), findsWidgets);
  });

  testWidgets('neutral texts name no single system in any language', (
    tester,
  ) async {
    for (final code in ['en', 'tr', 'de', 'es', 'fr']) {
      for (final key in ['shrink_option', 'shrink_guide']) {
        final text = catalog.translate(code, key);
        expect(text.contains('Windows'), isFalse, reason: '$code $key');
        expect(text.contains('NTFS'), isFalse, reason: '$code $key');
      }
    }
    expect(
      catalog.translate('tr', 'shrink_option'),
      'Bir bölümü küçült ve yanına kur',
    );
  });

  testWidgets('every reason has a text in every language', (tester) async {
    for (final reason in ShrinkReason.values) {
      for (final code in [
        'tr',
        'en',
        'de',
        'es',
        'fr',
        'it',
        'pt_BR',
        'ru',
        'ja',
        'zh_CN',
        'ar',
        'fa',
      ]) {
        final text = catalog.translate(code, 'shrink_reason_${reason.wire}');
        expect(text, isNot(startsWith('shrink_reason_')), reason: code);
      }
    }
  });

  testWidgets('the slider spans the row bounds and starts at the default', (
    tester,
  ) async {
    await show(tester, Probe());
    await pick(tester, 2);
    final value = slider(tester);
    expect(value.min, 42 * gib);
    expect(value.max, 49 * gib);
    expect(value.value, 45 * gib);
    expect(
      tester.widget<TextField>(find.byKey(const ValueKey('shrink-field'))),
      isA<TextField>(),
    );
    expect(find.text('45.0'), findsOneWidget);
  });

  testWidgets('the field clamps to the bounds and moves the slider', (
    tester,
  ) async {
    final state = await show(tester, Probe());
    await pick(tester, 2);
    await typeSize(tester, '1000');
    expect(slider(tester).value, 49 * gib);
    expect(
      find.text(state.t('shrink_ro_size', {'size': replaceSize(49 * gib)})),
      findsOneWidget,
    );
    await typeSize(tester, '1');
    expect(slider(tester).value, 42 * gib);
    await typeSize(tester, '44,5');
    expect(slider(tester).value, (44.5 * gib).round());
    await tester.testTextInput.receiveAction(TextInputAction.done);
    await tester.pumpAndSettle();
    expect(find.text('44.5'), findsOneWidget);
    // Both sizes are shown.
    expect(
      find.textContaining(state.t('shrink_ro_size', {'size': ''})),
      findsOneWidget,
    );
    expect(
      find.textContaining(
        state.t('shrink_keep_size', {'label': 'Windows 11 #2', 'size': ''}),
      ),
      findsOneWidget,
    );
  });

  testWidgets('the helper gets the clamped size; the tick gates next', (
    tester,
  ) async {
    final probe = Probe();
    final state = await show(tester, probe);
    await pick(tester, 2);
    await typeSize(tester, '1000');
    expect(nextEnabled(tester, state), isFalse);
    await prepare(tester);
    expect(probe.calls, contains('validate:2'));
    expect(probe.sizes.single, 49 * gib);
    expect(state.selectedShrinkPlan, isNotNull);
    expect(find.byKey(const ValueKey('shrink-summary')), findsOneWidget);
    expect(find.text(state.t('shrink_chkdsk_note')), findsOneWidget);
    expect(find.text(state.t('shrink_recovery_note')), findsNothing);
    expect(find.text(state.t('shrink_linux_hibernation_check')), findsNothing);
    expect(
      find.text(state.t('replace_layout_boot', {'size': '2.0 GiB'})),
      findsOneWidget,
    );
    // Planned but not ticked: still no way on.
    expect(nextEnabled(tester, state), isFalse);
    await tapKey(tester, 'shrink-backup-check');
    expect(nextEnabled(tester, state), isTrue);
    await tester.tap(next(state));
    await tester.pumpAndSettle();
    expect(state.confirmedShrinkPlan, isNull);
    await tester.tap(find.text(state.t('shrink_install')).last);
    await tester.pumpAndSettle();
    expect(
      identical(state.confirmedShrinkPlan, state.selectedShrinkPlan),
      isTrue,
    );
    expect(state.currentStep, 2);
  });

  testWidgets('changing the size or the row takes the plan and tick away', (
    tester,
  ) async {
    final state = await show(tester, Probe());
    await pick(tester, 2);
    await prepare(tester);
    await tapKey(tester, 'shrink-backup-check');
    expect(nextEnabled(tester, state), isTrue);
    await typeSize(tester, '43');
    expect(state.selectedShrinkPlan, isNull);
    expect(find.byKey(const ValueKey('shrink-summary')), findsNothing);
    expect(nextEnabled(tester, state), isFalse);
    await prepare(tester);
    await tapKey(tester, 'shrink-backup-check');
    expect(nextEnabled(tester, state), isTrue);
    await pick(tester, 2);
    expect(state.selectedShrinkPlan, isNull);
    expect(nextEnabled(tester, state), isFalse);
  });

  testWidgets('cancelling the dialog confirms nothing', (tester) async {
    final state = await show(tester, Probe());
    await pick(tester, 2);
    await prepare(tester);
    await tapKey(tester, 'shrink-backup-check');
    await tester.tap(next(state));
    await tester.pumpAndSettle();
    await tester.tap(find.text(state.t('cancel')));
    await tester.pumpAndSettle();
    expect(state.confirmedShrinkPlan, isNull);
    expect(state.currentStep, 1);
  });

  testWidgets('a resumable row has one size and says so', (tester) async {
    final state = await show(tester, Probe(resumable: true));
    await pick(tester, 2);
    expect(find.text(state.t('shrink_resume_note')), findsOneWidget);
    expect(slider(tester).onChanged, isNull);
    expect(
      tester
          .widget<TextField>(find.byKey(const ValueKey('shrink-field')))
          .enabled,
      isFalse,
    );
    expect(find.text('47.0'), findsOneWidget);
  });

  testWidgets('a recovery partition right after N is said to stay as it is', (
    tester,
  ) async {
    final state = await show(tester, Probe(recovery: true));
    await pick(tester, 2);
    await prepare(tester);
    expect(find.text(state.t('shrink_recovery_note')), findsOneWidget);
  });

  testWidgets('two ESPs make the whole option unavailable with its text', (
    tester,
  ) async {
    final state = await show(tester, Probe(twoEsps: true));
    expect(find.byKey(const ValueKey('shrink-esp-two')), findsOneWidget);
    expect(find.byKey(const ValueKey('shrink-row-2')), findsNothing);
    expect(nextEnabled(tester, state), isFalse);
  });

  testWidgets('a refused validation leaves nothing selected', (tester) async {
    final state = await show(tester, Probe(failValidate: true));
    await pick(tester, 2);
    await prepare(tester);
    expect(state.selectedShrinkPlan, isNull);
    expect(find.byKey(const ValueKey('shrink-summary')), findsNothing);
    expect(nextEnabled(tester, state), isFalse);
  });

  testWidgets('a systems rescan drops the plan and the tick', (tester) async {
    final state = await show(tester, Probe());
    await pick(tester, 2);
    await prepare(tester);
    await tapKey(tester, 'shrink-backup-check');
    expect(nextEnabled(tester, state), isTrue);
    final rescan = find.text(state.t('systems_rescan'));
    await tester.ensureVisible(rescan);
    await tester.tap(rescan);
    await tester.pumpAndSettle();
    expect(state.selectedShrinkPlan, isNull);
    expect(find.byKey(const ValueKey('shrink-summary')), findsNothing);
    expect(nextEnabled(tester, state), isFalse);
  });

  testWidgets('leaving the method and coming back leaves next disabled', (
    tester,
  ) async {
    final state = await show(tester, Probe());
    await pick(tester, 2);
    await prepare(tester);
    await tapKey(tester, 'shrink-backup-check');
    state.updatePartitionMethod('full');
    await tester.pumpAndSettle();
    state.updatePartitionMethod('shrink');
    await tester.pumpAndSettle();
    expect(state.selectedShrinkPlan, isNull);
    expect(nextEnabled(tester, state), isFalse);
  });
}
