import 'dart:convert';
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:ro_installer/models/detected_systems.dart';
import 'package:ro_installer/services/helper_client.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:provider/provider.dart';
import 'package:ro_installer/l10n/installer_translation_catalog.dart';
import 'package:ro_installer/ui/steps/disk_step.dart';
import 'package:ro_installer/services/command_runner.dart';
import 'package:ro_installer/services/fake_command_runner.dart';
import 'package:ro_installer/state/installer_state.dart';
import 'package:ro_installer/models/approved_full_disk_plan.dart';
import 'package:ro_installer/models/gpt_disk_snapshot.dart';
import 'package:ro_installer/models/manual_installation_plan.dart';
import 'package:ro_installer/services/helper_protocol.dart';
import 'package:ro_installer/services/disk_service.dart';
import 'package:ro_installer/theme/app_theme.dart';

void main() {
  group('InstallerState interactive wizard', () {
    const expectedSteps = ['Welcome', 'Disk', 'Install'];
    late InstallerState state;
    late FakeCommandRunner runner;

    setUp(() {
      runner = FakeCommandRunner();
      CommandRunner.setInstance(runner);
      state = InstallerState(translations: _catalog());
    });

    tearDown(() {
      state.dispose();
      CommandRunner.resetInstance();
    });

    test('fresh state exposes only the transitional wizard steps', () {
      expect(state.steps, expectedSteps);
      expect(state.currentStep, 0);
      expect(state.partitionMethod, 'full');
    });
    test(
      'disk setters invalidate snapshot and revision while language keeps approval',
      () {
        final plan = ApprovedFullDiskPlan(
          DeviceIdentity(
            path: '/dev/vda',
            majorMinor: '252:0',
            size: 68719476736,
            diskSequence: 11,
          ),
        );
        for (final change in <void Function()>[
          () => state.updateDiskParams('/dev/vda', 'btrfs', 'full'),
          () => state.updateFileSystem('btrfs'),
          () => state.updatePartitionMethod('full'),
          () => state.updateLinuxDiskSize(60),
          () => state.updateFreeSpaceSelection({}),
          () => state.selectDisk({'name': '/dev/vda'}),
          () => state.clearDiskSelection(),
        ]) {
          state.updateDiskParams('/dev/vda', 'btrfs', 'full');
          final revision = state.diskSelectionRevision;
          expect(state.confirmPlan(plan, revision), true);
          state.updateLanguage('en');
          expect(state.confirmedPlan, same(plan));
          change();
          expect(state.confirmedPlan, isNull);
          expect(state.confirmedDevice, isNull);
          expect(state.diskSelectionRevision, greaterThan(revision));
          expect(state.confirmPlan(plan, revision), false);
        }
      },
    );
    test(
      'changing selection away and back rejects an older dialog approval',
      () {
        final plan = ApprovedFullDiskPlan(
          DeviceIdentity(
            path: '/dev/vda',
            majorMinor: '252:0',
            size: 68719476736,
            diskSequence: 11,
          ),
        );
        state.updateDiskParams('/dev/vda', 'btrfs', 'full');
        final old = state.diskSelectionRevision;
        state.updateDiskParams('/dev/vdb', 'btrfs', 'full');
        state.updateDiskParams('/dev/vda', 'btrfs', 'full');
        expect(state.confirmPlan(plan, old), false);
        expect(state.confirmedPlan, isNull);
        expect(state.confirmPlan(plan, state.diskSelectionRevision), true);
        state.beginInstallation();
        final revision = state.diskSelectionRevision;
        state.updateDiskParams('/dev/vdb', 'ext4', 'manual');
        state.updateFileSystem('ext4');
        state.updatePartitionMethod('manual');
        state.updateFreeSpaceSelection({'start': 1});
        state.updateLinuxDiskSize(50);
        state.clearDiskSelection();
        expect(state.diskSelectionRevision, revision);
        expect(state.confirmedPlan, same(plan));
        expect(state.selectedDisk, '/dev/vda');
      },
    );

    test('legacy storage data does not expose removed pages', () {
      state.partitionMethod = 'manual';
      state.manualPartitions.add({'mountPoint': '/'});

      expect(state.partitionMethod, 'manual');
      expect(state.manualPartitions, isNotEmpty);
      expect(state.steps, expectedSteps);
    });

    testWidgets('construction does not start network commands or polling', (
      tester,
    ) async {
      expect(runner.commandLog, isEmpty);
      await tester.pump(const Duration(seconds: 11));
      expect(runner.commandLog, isEmpty);
    });

    testWidgets('disk UI exposes only the existing standard-path controls', (
      tester,
    ) async {
      tester.view.physicalSize = const Size(1600, 1400);
      tester.view.devicePixelRatio = 1;
      addTearDown(tester.view.resetPhysicalSize);
      addTearDown(tester.view.resetDevicePixelRatio);
      runner.addResponseForCommand(
        'lsblk',
        stdout:
            '{"blockdevices":[{"name":"test","type":"disk","size":128849018880,"model":"Test disk","rm":false,"mountpoints":[null]}]}',
      );
      await tester.pumpWidget(
        ChangeNotifierProvider.value(
          value: state,
          child: MaterialApp(
            theme: AppTheme.darkTheme,
            home: Scaffold(
              body: DiskStep(
                diskService: DiskService(commandRunner: runner),
                helperClient: _NoSystemsClient(),
              ),
            ),
          ),
        ),
      );
      await tester.pumpAndSettle();
      // The disk question, then the method question for that disk.
      await tester.tap(find.byKey(const ValueKey('disk-/dev/test')));
      await tester.pumpAndSettle();
      await tester.tap(find.byKey(const ValueKey('rehber-primary')));
      await tester.pumpAndSettle();

      expect(find.text('method_full_title'), findsOneWidget);
      expect(find.text('disk_alongside'), findsNothing);
      expect(find.text('install_type_standard'), findsNothing);
      expect(find.text('install_type_advanced'), findsNothing);
      expect(find.text('type_adv_desc'), findsNothing);
      expect(find.text('disk_manual'), findsNothing);
      expect(find.text('method_free_title'), findsOneWidget);
      expect(runner.wasCommandCalled('nmcli'), isFalse);
    });

  test(
    'manual approval is immutable across language changes and blocked while installing',
    () {
      final state = InstallerState(translations: _catalog())
        ..selectedDisk = '/dev/vda'
        ..partitionMethod = 'manual';
      final plan = ManualInstallationPlan.build(
        snapshot: _existingSnapshot(),
        esp: const ManualPartitionChoice.existing(
          number: 1,
          formatOnInstall: false,
        ),
        boot: const ManualPartitionChoice.existing(
          number: 8,
          formatOnInstall: true,
        ),
        root: const ManualPartitionChoice.existing(
          number: 2,
          formatOnInstall: true,
        ),
      );
      expect(state.selectManualPlan(plan), true);
      final revision = state.diskSelectionRevision;
      state.updateLanguage('tr');
      expect(state.confirmManualPlan(plan, revision), true);
      state.beginInstallation();
      expect(state.selectManualPlan(plan), false);
      state.updatePartitionMethod('full');
      expect(state.confirmedManualPlan, same(plan));
      expect(state.partitionMethod, 'manual');
    },
  );

    test('navigation follows the shortened wizard and stops at Install', () {
      for (final step in expectedSteps) {
        expect(state.steps[state.currentStep], step);
        state.nextStep();
      }
      expect(state.currentStep, expectedSteps.length - 1);

      state.previousStep();
      expect(state.steps[state.currentStep], 'Disk');
      state.previousStep();
      expect(state.steps[state.currentStep], 'Welcome');
      state.previousStep();
      expect(state.currentStep, 0);
    });
  });

  group('InstallerState UI language', () {
    late InstallerState state;

    setUp(() {
      state = InstallerState(translations: _catalog());
    });

    tearDown(() {
      state.dispose();
    });

    test(
      'language only updates the UI and preserves disk/storage selection',
      () {
        state.selectedDisk = '/dev/vda';
        state.updateLanguage('ja');
        expect(state.selectedLanguage, 'ja');
        expect(state.selectedLocale.locale, 'ja_JP.UTF-8');
        expect(state.selectedDisk, '/dev/vda');
        expect(state.partitionMethod, 'full');
        expect(state.steps, ['Welcome', 'Disk', 'Install']);
        state.updateLanguage('unsupported');
        expect(state.selectedLanguage, 'ja');
      },
    );

    test('interactive partition updates retain standard-path restrictions', () {
      state.updateFreeSpaceSelection({
        'startSector': 2048,
        'endSector': 4096,
        'sizeBytes': 1024,
      });
      state.updatePartitionMethod('free_space');

      expect(state.partitionMethod, 'free_space');
      expect(state.selectedFreeSpace, isEmpty);

      state.updatePartitionMethod('manual');
      expect(state.partitionMethod, 'manual');
      expect(state.selectedManualPlan, isNull);
      expect(state.confirmedManualPlan, isNull);

      state.updatePartitionMethod('alongside');
      expect(state.partitionMethod, 'manual');
    });
  });
}

InstallerTranslationCatalog _catalog() {
  return InstallerTranslationCatalog(
    <String, Map<String, String>>{
      'en': <String, String>{'next': 'Next'},
      'tr': <String, String>{'next': 'Ileri'},
      'es': <String, String>{'next': 'Siguiente'},
      'ja': <String, String>{'next': 'Next'},
      'pt_BR': <String, String>{'next': 'Next'},
    },
    locales: const <InstallerLocale>[
      InstallerLocale(
        code: 'en',
        locale: 'en_US.UTF-8',
        nativeName: 'English',
        englishName: 'English',
      ),
      InstallerLocale(
        code: 'tr',
        locale: 'tr_TR.UTF-8',
        nativeName: 'Türkçe',
        englishName: 'Turkish',
      ),
      InstallerLocale(
        code: 'es',
        locale: 'es_ES.UTF-8',
        nativeName: 'Español',
        englishName: 'Spanish',
      ),
      InstallerLocale(
        code: 'ja',
        locale: 'ja_JP.UTF-8',
        nativeName: '日本語',
        englishName: 'Japanese',
      ),
      InstallerLocale(
        code: 'pt_BR',
        locale: 'pt_BR.UTF-8',
        nativeName: 'Português do Brasil',
        englishName: 'Brazilian Portuguese',
      ),
    ],
  );
}

class _NoSystemsClient extends HelperClient {
  _NoSystemsClient()
    : super(
        protocolVersion: 2,
        // Every other helper call fails as it does on a machine without
        // pkexec. Without this, a machine that has /usr/bin/pkexec starts it
        // for real: the process outlives the test body, and when its start
        // completes inside the test zone the helper client's two-minute read
        // timer is still pending at the end ("A Timer is still pending").
        start: (executable, arguments) async =>
            throw StateError('no helper process in unit tests'),
      );
  @override
  Future<DetectedSystems> probeSystems() async => DetectedSystems.fromJson({
    'systems': [],
    'unreadable': [],
    'systemsFingerprint': 'ab' * 32,
  });
}

GptDiskSnapshot _existingSnapshot() => GptDiskSnapshot.fromJson(
  (jsonDecode(File('test/fixtures/manual_ownership_v1.json').readAsStringSync())
      as List)[0]['snapshot'],
);
