import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:provider/provider.dart';
import 'package:ro_installer/l10n/installer_translation_catalog.dart';
import 'package:ro_installer/models/detected_systems.dart';
import 'package:ro_installer/models/gpt_disk_snapshot.dart';
import 'package:ro_installer/models/manual_installation_plan.dart';
import 'package:ro_installer/models/replace_candidate.dart';
import 'package:ro_installer/models/replace_installation_plan.dart';
import 'package:ro_installer/screens/disk_selection_screen.dart';
import 'package:ro_installer/services/command_runner.dart';
import 'package:ro_installer/services/disk_service.dart';
import 'package:ro_installer/services/fake_command_runner.dart';
import 'package:ro_installer/services/helper_client.dart';
import 'package:ro_installer/state/installer_state.dart';
import 'package:ro_installer/theme/app_theme.dart';
import 'package:ro_installer/widgets/nebula_ui.dart';
import 'package:ro_installer/widgets/replace_partition_picker.dart';
import '../models/replace_installation_plan_test.dart' as r;
import '../services/replace_helper_client_test.dart' as h;

class Probe extends HelperClient {
  Probe({
    this.leftovers,
    this.twoEsps = false,
    this.rows,
    this.failValidate = false,
  }) : super(protocolVersion: 2);
  final List<Map<String, dynamic>>? leftovers;
  final bool twoEsps;
  final bool failValidate;
  final List<Map<String, dynamic>>? rows;
  final calls = <String>[];
  late final Map<String, dynamic> fixture = () {
    final v = r.fixture();
    if (twoEsps) {
      r.partition(v, 7)['typeGuid'] = ManualInstallationPlan.espTypeGuid;
    }
    if (leftovers != null) {
      v['plan']['leftovers'] = leftovers;
      v['plan']['leftoverBytes'] = 0;
    }
    return v;
  }();
  GptDiskSnapshot get snapshot => r.snapshotOf(fixture);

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
  Future<ReplaceCandidates> describeReplaceCandidates(
    GptDiskSnapshot snapshot,
  ) async {
    calls.add('describe');
    if (twoEsps) {
      final parts = [...snapshot.partitions]
        ..sort((a, b) => a.number.compareTo(b.number));
      final base = h.rows();
      return ReplaceCandidates.fromJson(
        [
          for (var i = 0; i < parts.length; i++)
            {
              ...base[i],
              'typeGuid': parts[i].typeGuid,
              'replaceable': false,
              'reason': 'esp',
            },
        ],
        null,
        'two_esps',
        snapshot,
      );
    }
    final d = h.description(candidates: rows);
    return ReplaceCandidates.fromJson(
      d['candidates'],
      d['esp'],
      d['espReason'],
      snapshot,
    );
  }

  @override
  Future<ReplaceInstallationPlan> validateReplacePlan(
    GptDiskSnapshot snapshot,
    ReplaceCandidate candidate, {
    required String systemsFingerprint,
  }) async {
    calls.add('validate:${candidate.number}');
    if (failValidate) throw const HelperException('DEVICE_CHANGED');
    return ReplaceInstallationPlan.fromHelper(fixture['plan'], snapshot);
  }
}

void main() {
  late InstallerTranslationCatalog catalog;
  setUpAll(() async {
    catalog = await InstallerTranslationCatalog.loadBundled();
  });

  Future<InstallerState> show(WidgetTester tester, Probe probe) async {
    tester.view.physicalSize = const Size(1600, 1400);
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
    final method = find.text(state.t('replace_method').replaceAll('\n', ' '));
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

  Future<void> pick(WidgetTester tester, int number) async {
    final row = find.byKey(ValueKey('replace-row-$number'));
    await tester.ensureVisible(row);
    await tester.tap(row);
    await tester.pumpAndSettle();
  }

  testWidgets('rows that cannot be replaced are greyed with their reason', (
    tester,
  ) async {
    final probe = Probe();
    final state = await show(tester, probe);
    expect(state.partitionMethod, 'replace');
    expect(
      find.text(state.t('replace_reason_esp')),
      findsOneWidget,
      reason: 'ESP row names why',
    );
    expect(find.byKey(const ValueKey('replace-reason-2')), findsNothing);
    await tester.tap(find.byKey(const ValueKey('replace-row-1')));
    await tester.pumpAndSettle();
    expect(probe.calls.where((c) => c.startsWith('validate')), isEmpty);
    expect(state.selectedReplacePlan, isNull);
    // Unread used space is said, not shown as zero.
    expect(
      find.textContaining(state.t('replace_used_unreadable')),
      findsWidgets,
    );
  });

  testWidgets('every reason has a text in every language', (tester) async {
    for (final reason in ReplaceReason.values) {
      for (final code in ['tr', 'en', 'de', 'ja']) {
        final text = catalog.translate(code, 'replace_reason_${reason.wire}');
        expect(text, isNot(startsWith('replace_reason_')), reason: code);
      }
    }
  });

  testWidgets(
    'picking shows layout, leftovers and warnings; the tick gates next',
    (tester) async {
      final probe = Probe();
      final state = await show(tester, probe);
      await pick(tester, 2);
      expect(probe.calls, contains('validate:2'));
      expect(state.selectedReplacePlan, isNotNull);
      expect(find.byKey(const ValueKey('replace-summary')), findsOneWidget);
      expect(
        find.text(state.t('replace_leftover_delete', {'name': 'ubuntu'})),
        findsOneWidget,
      );
      expect(
        find.text(state.t('replace_os_warning', {'system': 'Windows 11'})),
        findsOneWidget,
      );
      expect(
        find.text(state.t('replace_windows_firmware_note')),
        findsOneWidget,
      );
      expect(
        find.text(state.t('replace_layout_boot', {'size': '2.0 GiB'})),
        findsOneWidget,
      );
      expect(nextEnabled(tester, state), isFalse);
      final check = find.byKey(const ValueKey('replace-confirm-check'));
      await tester.ensureVisible(check);
      await tester.tap(check);
      await tester.pumpAndSettle();
      expect(nextEnabled(tester, state), isTrue);
      // Choosing again (even the same row) takes the tick away.
      await pick(tester, 2);
      expect(nextEnabled(tester, state), isFalse);
      await tester.ensureVisible(check);
      await tester.tap(check);
      await tester.pumpAndSettle();
      await tester.tap(next(state));
      await tester.pumpAndSettle();
      expect(state.confirmedReplacePlan, isNull);
      await tester.tap(find.text(state.t('replace_install')));
      await tester.pumpAndSettle();
      expect(
        identical(state.confirmedReplacePlan, state.selectedReplacePlan),
        isTrue,
      );
      expect(state.currentStep, 2);
    },
  );

  testWidgets('cancelling the dialog confirms nothing', (tester) async {
    final state = await show(tester, Probe());
    await pick(tester, 2);
    final check = find.byKey(const ValueKey('replace-confirm-check'));
    await tester.ensureVisible(check);
    await tester.tap(check);
    await tester.pumpAndSettle();
    await tester.tap(next(state));
    await tester.pumpAndSettle();
    await tester.tap(find.text(state.t('cancel')));
    await tester.pumpAndSettle();
    expect(state.confirmedReplacePlan, isNull);
    expect(state.currentStep, 1);
  });

  testWidgets('an EFI/fedora that is not provably ours blocks the install', (
    tester,
  ) async {
    final state = await show(
      tester,
      Probe(
        leftovers: [
          {'action': 'keep', 'directory': 'Fedora', 'kind': 'linux'},
        ],
      ),
    );
    await pick(tester, 2);
    expect(find.byKey(const ValueKey('replace-fedora-taken')), findsOneWidget);
    final check = find.byKey(const ValueKey('replace-confirm-check'));
    await tester.ensureVisible(check);
    await tester.tap(check, warnIfMissed: false);
    await tester.pumpAndSettle();
    expect(nextEnabled(tester, state), isFalse);
  });

  testWidgets('two ESPs make the whole option unavailable with its text', (
    tester,
  ) async {
    final state = await show(tester, Probe(twoEsps: true));
    expect(find.byKey(const ValueKey('replace-esp-two')), findsOneWidget);
    expect(find.byKey(const ValueKey('replace-row-2')), findsNothing);
    expect(nextEnabled(tester, state), isFalse);
  });

  testWidgets('a systems rescan drops the pick and the tick', (tester) async {
    final state = await show(tester, Probe());
    await pick(tester, 2);
    final check = find.byKey(const ValueKey('replace-confirm-check'));
    await tester.ensureVisible(check);
    await tester.tap(check);
    await tester.pumpAndSettle();
    expect(nextEnabled(tester, state), isTrue);
    final rescan = find.text(state.t('systems_rescan'));
    await tester.ensureVisible(rescan);
    await tester.tap(rescan);
    await tester.pumpAndSettle();
    expect(state.selectedReplacePlan, isNull);
    expect(find.byKey(const ValueKey('replace-summary')), findsNothing);
    expect(nextEnabled(tester, state), isFalse);
  });

  testWidgets('a refused validation leaves nothing selected', (tester) async {
    final state = await show(tester, Probe(failValidate: true));
    await pick(tester, 2);
    expect(state.selectedReplacePlan, isNull);
    expect(find.byKey(const ValueKey('replace-summary')), findsNothing);
    expect(nextEnabled(tester, state), isFalse);
  });

  testWidgets('leaving the method and coming back leaves next disabled', (
    tester,
  ) async {
    final state = await show(tester, Probe());
    await pick(tester, 2);
    final check = find.byKey(const ValueKey('replace-confirm-check'));
    await tester.ensureVisible(check);
    await tester.tap(check);
    await tester.pumpAndSettle();
    expect(nextEnabled(tester, state), isTrue);
    state.updatePartitionMethod('full');
    await tester.pumpAndSettle();
    state.updatePartitionMethod('replace');
    await tester.pumpAndSettle();
    expect(state.selectedReplacePlan, isNull);
    expect(nextEnabled(tester, state), isFalse);
  });

  testWidgets(
    'the dialog names label, size, leftovers, linked /boot and old Ro-ASD',
    (tester) async {
      final state = await show(
        tester,
        Probe(
          rows: h.rows(
            changes: {
              2: {'linkedBoot': 'abcd-1234'},
              7: {'label': 'RoASD_Root'},
            },
          ),
        ),
      );
      await pick(tester, 2);
      final linked = state.t('replace_linked_boot', {'n': '1'});
      final old = state.t('replace_kept_roasd', {'list': '#7 RoASD_Root'});
      expect(find.text(linked), findsOneWidget);
      expect(find.text(old), findsOneWidget);
      final check = find.byKey(const ValueKey('replace-confirm-check'));
      await tester.ensureVisible(check);
      await tester.tap(check);
      await tester.pumpAndSettle();
      await tester.tap(next(state));
      await tester.pumpAndSettle();
      final dialog = find.byType(Dialog);
      String inDialog() => tester
          .widgetList<Text>(
            find.descendant(of: dialog, matching: find.byType(Text)),
          )
          .map((t) => t.data ?? '')
          .join('\n');
      final text = inDialog();
      final size = replaceSize(166721536 * 512);
      expect(text, contains('Windows 11 #2'));
      expect(
        text,
        contains(state.t('replace_leftover_delete', {'name': 'ubuntu'})),
      );
      expect(text, contains(linked));
      expect(text, contains(old));
      expect(text, contains(size));
    },
  );

  testWidgets('a /boot partition that is not on this disk is said so', (
    tester,
  ) async {
    final state = await show(
      tester,
      Probe(
        rows: h.rows(
          changes: {
            2: {'linkedBoot': 'ffff-0000'},
          },
        ),
      ),
    );
    await pick(tester, 2);
    expect(find.text(state.t('replace_linked_boot_missing')), findsOneWidget);
  });
}
