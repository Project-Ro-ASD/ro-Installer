import 'dart:convert';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:provider/provider.dart';
import 'package:ro_installer/l10n/installer_translation_catalog.dart';
import 'package:ro_installer/models/approved_full_disk_plan.dart';
import 'package:ro_installer/ui/steps/install_step.dart';
import 'package:ro_installer/services/command_runner.dart';
import 'package:ro_installer/services/copy_progress.dart';
import 'package:ro_installer/services/disk_service.dart';
import 'package:ro_installer/services/fake_command_runner.dart';
import 'package:ro_installer/services/helper_client.dart';
import 'package:ro_installer/services/helper_protocol.dart';
import 'package:ro_installer/services/install_log_export_service.dart';
import 'package:ro_installer/services/session_report.dart';
import 'package:ro_installer/state/installer_state.dart';
import 'package:ro_installer/theme/app_theme.dart';
import 'package:ro_installer/widgets/helper_error_text.dart';

import 'harness.dart';

const _fingerprintA = 'aa';

void main() {
  late InstallerTranslationCatalog catalog;
  setUpAll(() async {
    catalog = await InstallerTranslationCatalog.loadBundled();
  });

  /// The method question of a 64 GiB disk, with [method] picked (no Devam).
  Future<InstallerState> show(
    WidgetTester tester,
    MethodClient client, {
    String method = 'full',
  }) async {
    final runner = FakeCommandRunner();
    runner.addResponseForCommand(
      'lsblk',
      stdout: jsonEncode({
        'blockdevices': [
          {
            'name': 'vda',
            'type': 'disk',
            'size': 68719476736,
            'rm': false,
            'mountpoints': [null],
          },
        ],
      }),
    );
    CommandRunner.setInstance(runner);
    final state = await pumpDiskStep(
      tester,
      helper: client,
      disks: DiskService(commandRunner: runner),
      size: const Size(1600, 1100),
    );
    await openMethods(tester);
    // A disk with partitions offers no method until one is tapped.
    await pickMethod(tester, method);
    return state;
  }

  Color? colorOf(WidgetTester tester, String text) =>
      tester.widget<Text>(find.text(text).first).style?.color;

  testWidgets('no systems shows the hidden boot menu hint', (tester) async {
    final client = MethodClient(systems: [scanOf([])]);
    final state = await show(tester, client);
    expect(find.text(state.t('systems_title')), findsOneWidget);
    expect(find.text(state.t('systems_none')), findsOneWidget);
    expect(find.text(state.t('systems_bitlocker_note')), findsNothing);
    expect(client.systemsCalls, 1);
    state.dispose();
  });

  testWidgets('windows on another disk is kept with the BitLocker note', (
    tester,
  ) async {
    final client = MethodClient(
      systems: [
        scanOf([systemJson('windows', 'Windows Boot Manager', '/dev/vdb')]),
      ],
    );
    final state = await show(tester, client);
    expect(find.text(state.t('systems_kept')), findsOneWidget);
    expect(find.text(state.t('systems_erased')), findsNothing);
    expect(find.textContaining('Windows Boot Manager'), findsOneWidget);
    expect(find.text(state.t('systems_menu_visible')), findsOneWidget);
    expect(find.text(state.t('systems_bitlocker_note')), findsOneWidget);
    expect(find.text(state.t('systems_none')), findsNothing);
    state.dispose();
  });

  testWidgets('free space mode keeps systems on the target disk', (
    tester,
  ) async {
    final client = MethodClient(
      systems: [
        scanOf([systemJson('windows', 'Windows Boot Manager', '/dev/vda')]),
      ],
    );
    final state = await show(tester, client, method: 'free_space');
    expect(find.text(state.t('systems_kept')), findsOneWidget);
    expect(find.text(state.t('systems_erased')), findsNothing);
    expect(client.systemsCalls, 1, reason: 'mode change must not rescan');
    state.dispose();
  });

  testWidgets(
    'full mode erases target disk systems and repeats them in the dialog',
    (tester) async {
      final client = MethodClient(
        systems: [
          scanOf([systemJson('windows', 'Windows Boot Manager', '/dev/vda')]),
        ],
      );
      final state = await show(tester, client);
      expect(find.text(state.t('systems_erased')), findsOneWidget);
      expect(find.text(state.t('systems_kept')), findsNothing);
      expect(colorOf(tester, state.t('systems_erased')), Colors.redAccent);
      // Erased disk leaves nothing kept and nothing unreadable.
      expect(find.text(state.t('systems_none')), findsOneWidget);
      expect(find.text(state.t('systems_bitlocker_note')), findsNothing);
      await tester.tap(primary);
      await tester.pumpAndSettle();
      // The Summary takes the method question's place (the dialog sat over
      // it): its erased list is the one on screen now.
      expect(find.text(state.t('systems_erased')), findsOneWidget);
      expect(find.textContaining('Windows Boot Manager'), findsOneWidget);
      expect(state.confirmedSystemsFingerprint, isNull);
      await approveSummary(tester);
      expect(state.confirmedSystemsFingerprint, fp(_fingerprintA));
      expect(state.currentStep, 2);
      state.dispose();
    },
  );

  testWidgets('cancelling the dialog does not set the fingerprint', (
    tester,
  ) async {
    final client = MethodClient(systems: [scanOf([])]);
    final state = await show(tester, client);
    await tester.tap(primary);
    await tester.pumpAndSettle();
    await leaveSummary(tester);
    expect(state.confirmedSystemsFingerprint, isNull);
    state.dispose();
  });

  testWidgets('unreadable partitions keep the menu visible and do not block', (
    tester,
  ) async {
    final client = MethodClient(
      systems: [
        scanOf(
          [],
          unreadable: [
            {'disk': '/dev/vdb', 'partitionNumber': 1},
          ],
        ),
      ],
    );
    final state = await show(tester, client);
    expect(find.text(state.t('systems_unreadable')), findsOneWidget);
    expect(find.text(state.t('systems_menu_visible')), findsOneWidget);
    expect(find.text(state.t('systems_none')), findsNothing);
    await tester.tap(primary);
    await tester.pumpAndSettle();
    expect(summaryAction, findsOneWidget);
    state.dispose();
  });

  testWidgets(
    'unreadable entries on the erased disk are ignored in full mode',
    (tester) async {
      final client = MethodClient(
        systems: [
          scanOf(
            [],
            unreadable: [
              {'disk': '/dev/vda', 'partitionNumber': 1},
            ],
          ),
        ],
      );
      final state = await show(tester, client);
      expect(find.text(state.t('systems_unreadable')), findsNothing);
      expect(find.text(state.t('systems_none')), findsOneWidget);
      state.dispose();
    },
  );

  testWidgets(
    'unreadable entries on the target disk count in free space mode',
    (tester) async {
      final client = MethodClient(
        systems: [
          scanOf(
            [],
            unreadable: [
              {'disk': '/dev/vda', 'partitionNumber': 1},
            ],
          ),
        ],
      );
      final state = await show(tester, client, method: 'free_space');
      expect(find.text(state.t('systems_unreadable')), findsOneWidget);
      state.dispose();
    },
  );

  testWidgets('a failed scan blocks install until a rescan succeeds', (
    tester,
  ) async {
    final client = MethodClient(
      systems: [
        const HelperException('HELPER_FAILED'),
        scanOf([], fingerprint: 'bb'),
      ],
    );
    final state = await show(tester, client);
    expect(find.text(state.t('systems_probe_failed')), findsOneWidget);
    await tester.tap(primary, warnIfMissed: false);
    await tester.pumpAndSettle();
    expect(summaryAction, findsNothing);
    await tester.ensureVisible(find.text(state.t('systems_rescan')));
    await tester.tap(find.text(state.t('systems_rescan')));
    await tester.pumpAndSettle();
    expect(find.text(state.t('systems_probe_failed')), findsNothing);
    expect(find.text(state.t('systems_none')), findsOneWidget);
    await tester.tap(primary);
    await tester.pumpAndSettle();
    await approveSummary(tester);
    expect(state.confirmedSystemsFingerprint, fp('bb'));
    state.dispose();
  });

  testWidgets('rescan clears a previously confirmed fingerprint', (
    tester,
  ) async {
    final client = MethodClient(systems: [scanOf([])]);
    final state = await show(tester, client);
    state.confirmedSystemsFingerprint = fp('cc');
    await tester.ensureVisible(find.text(state.t('systems_rescan')));
    await tester.tap(find.text(state.t('systems_rescan')));
    await tester.pumpAndSettle();
    expect(state.confirmedSystemsFingerprint, isNull);
    expect(client.systemsCalls, 2);
    state.dispose();
  });

  testWidgets(
    'device changed at install offers a rescan back to the disk step',
    (tester) async {
      final state = InstallerState(translations: catalog)
        ..selectedLanguage = 'en'
        ..updateDiskParams('/dev/vda', 'btrfs', 'full');
      final identity = DeviceIdentity(
        path: '/dev/vda',
        majorMinor: '252:0',
        size: 68719476736,
        diskSequence: 11,
      );
      state.confirmPlan(
        ApprovedFullDiskPlan(identity),
        state.diskSelectionRevision,
      );
      state.confirmedSystemsFingerprint = fp('aa');
      state
        ..nextStep()
        ..nextStep();
      await tester.pumpWidget(
        ChangeNotifierProvider.value(
          value: state,
          child: MaterialApp(
            theme: AppTheme.darkTheme,
            home: Scaffold(
              body: InstallStep(
                helperClient: _ChangedClient(),
                exportSession:
                    ({
                      required startedAt,
                      required finishedAt,
                      required success,
                      required finalStatus,
                      required statusHistory,
                      required technicalLogs,
                      required installContext,
                    }) async => const InstallLogExportResult(success: true),
              ),
            ),
          ),
        ),
      );
      await tester.pump();
      await tester.pump(const Duration(seconds: 1));
      await tester.pump(const Duration(seconds: 1));
      await tester.pump(const Duration(seconds: 2));
      await tester.pump(const Duration(seconds: 3));
      expect(find.text(state.t('systems_changed')), findsOneWidget);
      await tester.ensureVisible(find.text(state.t('systems_rescan')));
      await tester.pump();
      await tester.tap(find.text(state.t('systems_rescan')));
      await tester.pump();
      expect(state.currentStep, 1);
      expect(state.installationActive, false);
      expect(state.confirmedSystemsFingerprint, isNull);
      await tester.pumpWidget(const SizedBox.shrink());
      state.dispose();
    },
  );

  test('manual ESP refusals map to their own texts', () {
    final state = InstallerState(translations: catalog)
      ..selectedLanguage = 'en';
    expect(
      helperErrorText(
        state,
        const HelperException(
          'INVALID_REQUEST',
          'ESP contains another operating system.',
        ),
      ),
      state.t('manual_esp_has_os'),
    );
    expect(
      helperErrorText(
        state,
        const HelperException(
          'INVALID_REQUEST',
          'ESP could not be inspected and cannot be formatted.',
        ),
      ),
      state.t('manual_esp_unreadable'),
    );
    expect(
      helperErrorText(
        state,
        const HelperException(
          'INVALID_REQUEST',
          'The old /boot was not unmounted cleanly.',
        ),
      ),
      state.t('replace_boot_unclean'),
    );
    expect(
      helperErrorText(state, const HelperException('INVALID_REQUEST')),
      '${state.t('helper_error')} (INVALID_REQUEST)',
    );
    expect(
      helperErrorText(state, const HelperException('DEVICE_CHANGED')),
      '${state.t('helper_error')} (DEVICE_CHANGED)',
    );
  });
}

class _ChangedClient extends HelperClient {
  _ChangedClient() : super(protocolVersion: 2);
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
  }) async {
    throw const HelperException('DEVICE_CHANGED');
  }
}
