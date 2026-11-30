import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:provider/provider.dart';
import 'package:ro_installer/l10n/installer_translation_catalog.dart';
import 'package:ro_installer/models/gpt_disk_snapshot.dart';
import 'package:ro_installer/models/manual_candidate.dart';
import 'package:ro_installer/models/manual_installation_plan.dart';
import 'package:ro_installer/screens/disk_selection_screen.dart';
import 'package:ro_installer/screens/installing_screen.dart';
import 'package:ro_installer/models/detected_systems.dart';
import 'package:ro_installer/services/helper_client.dart';
import 'package:ro_installer/services/disk_service.dart';
import 'package:ro_installer/services/command_runner.dart';
import 'package:ro_installer/services/fake_command_runner.dart';
import 'package:ro_installer/services/install_log_export_service.dart';
import 'package:ro_installer/state/installer_state.dart';
import 'package:ro_installer/theme/app_theme.dart';
import 'package:ro_installer/widgets/manual_plan_editor.dart';
import '../services/helper_client_test.dart' as f;

Map<String, dynamic> snapshotJson() =>
    jsonDecode(
          File('test/fixtures/gpt_probe_snapshot_v1.json').readAsStringSync(),
        )
        as Map<String, dynamic>;

class Probe extends HelperClient {
  Probe() : super(protocolVersion: 2);
  @override
  Future<DetectedSystems> probeSystems() async => DetectedSystems.fromJson({
    'systems': [],
    'unreadable': [],
    'systemsFingerprint': 'ab' * 32,
  });
  Future<GptDiskSnapshot>? pending;
  GptDiskSnapshot value = GptDiskSnapshot.fromJson(snapshotJson());
  final calls = <String>[];
  Future<ManualInstallationPlan>? validation;
  bool rejectValidation = false;
  HelperException? validationError;
  @override
  Future<ManualInstallationPlan> validateManualPlan(
    ManualInstallationPlan plan,
  ) async {
    calls.add('validate');
    if (validationError != null) throw validationError!;
    if (rejectValidation) throw const HelperException('DEVICE_CHANGED');
    return validation ?? plan;
  }

  @override
  Future<GptDiskSnapshot> probeFreeSpace(String disk) async {
    calls.add(disk);
    return pending ?? value;
  }

  /// Per partition number: what differs from a usable, unlabelled filesystem.
  Map<int, Map<String, dynamic>> content = {};
  Future<void>? describing;
  HelperException? describeError;
  @override
  Future<Map<int, ManualCandidate>> describeManualCandidates(
    GptDiskSnapshot snapshot,
  ) async {
    calls.add('describe');
    await describing;
    if (describeError != null) throw describeError!;
    final parts = snapshot.partitions.where(ManualCandidate.possible).toList()
      ..sort((a, b) => a.number.compareTo(b.number));
    return ManualCandidate.listFromJson([
      for (final p in parts)
        {
          'number': p.number,
          'state': 'known',
          'fileSystem': p.typeGuid == ManualInstallationPlan.espTypeGuid
              ? 'vfat'
              : 'ext4',
          'label': null,
          'usable': true,
          ...?content[p.number],
        },
    ], snapshot);
  }
}

void main() {
  late InstallerTranslationCatalog catalog;
  setUpAll(() async {
    catalog = await InstallerTranslationCatalog.loadBundled();
  });
  Future<InstallerState> show(
    WidgetTester tester,
    Probe probe, {
    Size viewport = const Size(1600, 1100),
  }) async {
    tester.view.physicalSize = viewport;
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);
    final runner = FakeCommandRunner();
    CommandRunner.setInstance(runner);
    addTearDown(CommandRunner.resetInstance);
    runner.addResponseForCommand(
      'lsblk',
      stdout: jsonEncode({
        'blockdevices': [
          {
            'name': 'vda',
            'type': 'disk',
            'model': 'Fixture',
            'size': 256 * 1024 * 1024 * 1024,
            'rm': false,
            'mountpoints': [null],
          },
        ],
      }),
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
    await tester.ensureVisible(
      find.text(state.t('manual_method').replaceAll('\n', ' ')),
    );
    await tester.tap(find.text(state.t('manual_method').replaceAll('\n', ' ')));
    await tester.pumpAndSettle();
    return state;
  }

  Future<void> scan(WidgetTester tester, InstallerState state) async {
    await tester.ensureVisible(find.text(state.t('disk_free_space_probe')));
    await tester.tap(find.text(state.t('disk_free_space_probe')));
    await tester.pumpAndSettle();
  }

  testWidgets(
    'manual proposal validates before confirmation and sends only typed intent',
    (tester) async {
      final probe = Probe();
      final state = await show(tester, probe);
      expect(state.partitionMethod, 'manual');
      expect(state.selectedManualPlan, isNull);
      await scan(tester, state);
      final plan = state.selectedManualPlan!;
      expect(plan.root.formatOnInstall, true);
      expect(
        plan.esp.formatOnInstall,
        true,
      ); // This fixture has no existing ESP.
      expect(state.confirmedManualPlan, isNull);
      await tester.tap(find.text(state.t('next')));
      await tester.pumpAndSettle();
      expect(probe.calls.last, 'validate');
      // Nothing existing is touched: no talk of erasing or of broken systems.
      expect(find.textContaining(state.t('manual_new_only')), findsWidgets);
      for (final key in [
        'manual_root_warning',
        'manual_esp_warning',
        'manual_erase',
      ]) {
        expect(find.textContaining(state.t(key)), findsNothing, reason: key);
      }
      await tester.tap(find.text(state.t('cancel')));
      await tester.pumpAndSettle();
      expect(state.currentStep, 1);
      expect(state.confirmedManualPlan, isNull);
      await tester.tap(find.text(state.t('next')));
      await tester.pumpAndSettle();
      await tester.ensureVisible(find.text(state.t('manual_install_new')));
      await tester.tap(find.text(state.t('manual_install_new')));
      await tester.pumpAndSettle();
      expect(state.currentStep, 2);
      expect(identical(state.confirmedManualPlan, plan), true);
    },
  );
  testWidgets('invalid or overlapping new ranges revoke the proposal', (
    tester,
  ) async {
    final state = await show(tester, Probe());
    await scan(tester, state);
    final input = find.byKey(const ValueKey('manual-root-size'));
    await tester.ensureVisible(input);
    await tester.enterText(input, '1');
    await tester.pumpAndSettle();
    expect(state.selectedManualPlan, isNull);
    expect(state.confirmedManualPlan, isNull);
    expect(find.text(state.t('manual_invalid')), findsOneWidget);
    await tester.enterText(input, '40960');
    await tester.pumpAndSettle();
    expect(state.selectedManualPlan, isNotNull);
  });
  testWidgets('pending inventory cannot survive a mode revision', (
    tester,
  ) async {
    final probe = Probe(), pending = Completer<GptDiskSnapshot>();
    probe.pending = pending.future;
    final state = await show(tester, probe);
    await tester.ensureVisible(find.text(state.t('disk_free_space_probe')));
    await tester.tap(find.text(state.t('disk_free_space_probe')));
    await tester.pump();
    state.updatePartitionMethod('full');
    state.updatePartitionMethod('manual');
    pending.complete(probe.value);
    await tester.pumpAndSettle();
    expect(state.selectedManualPlan, isNull);
    expect(find.byKey(const ValueKey('manual-root')), findsNothing);
  });
  testWidgets('helper refusal never opens an approval dialog', (tester) async {
    final probe = Probe()..rejectValidation = true;
    final state = await show(tester, probe);
    await scan(tester, state);
    await tester.tap(find.text(state.t('next')));
    await tester.pumpAndSettle();
    expect(find.text(state.t('manual_confirm')), findsNothing);
    expect(state.currentStep, 1);
    expect(state.confirmedManualPlan, isNull);
  });
  for (final entry in {
    'ESP contains another operating system.': 'manual_esp_has_os',
    'ESP could not be inspected and cannot be formatted.':
        'manual_esp_unreadable',
  }.entries) {
    testWidgets('manual ESP refusal "${entry.value}" is explained', (
      tester,
    ) async {
      final probe = Probe()
        ..validationError = HelperException('INVALID_REQUEST', entry.key);
      final state = await show(tester, probe);
      await scan(tester, state);
      await tester.tap(find.text(state.t('next')));
      await tester.pumpAndSettle();
      expect(find.text(state.t(entry.value)), findsOneWidget);
      expect(find.text(state.t('manual_confirm')), findsNothing);
      expect(state.currentStep, 1);
    });
  }
  testWidgets('away and back invalidates a pending manual validation', (
    tester,
  ) async {
    final probe = Probe(), pending = Completer<ManualInstallationPlan>();
    final state = await show(tester, probe);
    await scan(tester, state);
    final old = state.selectedManualPlan!;
    probe.validation = pending.future;
    await tester.tap(find.text(state.t('next')));
    await tester.pump();
    state.updatePartitionMethod('full');
    state.updatePartitionMethod('manual');
    pending.complete(old);
    await tester.pumpAndSettle();
    expect(find.text(state.t('manual_confirm')), findsNothing);
    expect(state.confirmedManualPlan, isNull);
  });
  GptDiskSnapshot existingSnapshot() => GptDiskSnapshot.fromJson(
    (jsonDecode(
          File('test/fixtures/manual_ownership_v1.json').readAsStringSync(),
        )
        as List)[0]['snapshot'],
  );
  testWidgets(
    'existing EFI defaults to preservation and formatting is explicit',
    (tester) async {
      final probe = Probe()..value = existingSnapshot();
      final state = await show(tester, probe);
      await scan(tester, state);
      expect(state.selectedManualPlan!.esp.formatOnInstall, false);
      expect(state.selectedManualPlan!.root.formatOnInstall, true);
      expect(state.selectedManualPlan!.esp.isNew, false);
      // Erasing an existing partition is never a default.
      expect(state.selectedManualPlan!.boot.isNew, true);
      expect(state.selectedManualPlan!.root.isNew, true);
      final revision = state.diskSelectionRevision;
      final checkbox = find.byType(CheckboxListTile);
      await tester.ensureVisible(checkbox);
      await tester.tap(checkbox);
      await tester.pumpAndSettle();
      expect(state.selectedManualPlan!.esp.formatOnInstall, true);
      expect(state.diskSelectionRevision, greaterThan(revision));
      expect(state.confirmedManualPlan, isNull);
    },
  );
  Future<void> choose(WidgetTester tester, String role, String value) async {
    final dropdown = tester.widget<DropdownButton<String>>(
      find.byKey(ValueKey('manual-$role')),
    );
    expect(dropdown.items!.map((i) => i.value), contains(value));
    dropdown.onChanged!(value);
    await tester.pumpAndSettle();
  }

  List<String?> options(WidgetTester tester, String role) => tester
      .widget<DropdownButton<String>>(find.byKey(ValueKey('manual-$role')))
      .items!
      .map((i) => i.value)
      .toList();

  testWidgets('three roles in one gap default to ESP, /boot, rest = root', (
    tester,
  ) async {
    final state = await show(tester, Probe());
    await scan(tester, state);
    final plan = state.selectedManualPlan!;
    int mib(ManualPartitionBinding p) =>
        (p.endSector - p.startSector + 1) ~/ 2048;
    expect(plan.parts.every((p) => p.isNew), true);
    expect(mib(plan.esp), 512);
    expect(mib(plan.boot), 2048);
    expect(plan.boot.startSector, plan.esp.endSector + 1);
    expect(plan.root.startSector, plan.boot.endSector + 1);
    final gap = plan.snapshot.freeExtents.firstWhere(
      (g) =>
          plan.esp.startSector >= g.startSector &&
          plan.esp.endSector <= g.endSector,
    );
    expect(plan.root.endSector, lessThanOrEqualTo(gap.endSector));
    expect(gap.endSector - plan.root.endSector, lessThan(2048));
  });
  testWidgets('with no free space boot and root stay unselected', (
    tester,
  ) async {
    final json = existingSnapshot().json;
    var number = 20;
    for (final gap in existingSnapshot().freeExtents) {
      (json['partitions'] as List).add({
        'number': number,
        'startSector': gap.startSector,
        'endSector': gap.endSector,
        'typeGuid': 'ebd0a0a2-b9e5-4433-87c0-68b6b72699c7',
        'partitionGuid':
            '$number$number$number$number-0000-4000-8000-000000000000',
        'attributesHex': '0000000000000000',
      });
      number++;
    }
    final probe = Probe()..value = GptDiskSnapshot.fromJson(json);
    final state = await show(tester, probe);
    await scan(tester, state);
    for (final (role, value) in [
      ('esp', 'existing:1'),
      ('boot', null),
      ('root', null),
    ]) {
      expect(
        tester
            .widget<DropdownButton<String>>(
              find.byKey(ValueKey('manual-$role')),
            )
            .value,
        value,
      );
    }
    expect(state.selectedManualPlan, isNull);
    expect(find.text(state.t('manual_choose_target')), findsWidgets);
    expect(options(tester, 'boot'), ['existing:2', 'existing:8']);
    await choose(tester, 'boot', 'existing:8');
    expect(state.selectedManualPlan, isNull);
    await choose(tester, 'root', 'existing:2');
    final plan = state.selectedManualPlan!;
    expect(plan.parts.map((p) => p.number), [1, 8, 2]);
    expect(plan.boot.formatOnInstall, true);
  });
  testWidgets('a partition chosen for one role is not offered to another', (
    tester,
  ) async {
    final state = await show(tester, Probe()..value = existingSnapshot());
    await scan(tester, state);
    expect(options(tester, 'boot'), contains('existing:2'));
    await choose(tester, 'root', 'existing:2');
    expect(options(tester, 'boot'), isNot(contains('existing:2')));
    await choose(tester, 'boot', 'existing:8');
    expect(state.selectedManualPlan!.parts.map((p) => p.number), [1, 8, 2]);
  });
  DropdownMenuItem<String> option(
    WidgetTester tester,
    String role,
    String value,
  ) => tester
      .widget<DropdownButton<String>>(find.byKey(ValueKey('manual-$role')))
      .items!
      .singleWhere((i) => i.value == value);
  String optionText(WidgetTester tester, String role, String value) =>
      (option(tester, role, value).child as Text).data!;

  testWidgets('existing candidates show filesystem and label', (tester) async {
    final probe = Probe()
      ..value = existingSnapshot()
      ..content = {
        1: {'label': 'SYSTEM'},
        2: {'fileSystem': 'btrfs', 'label': 'my home'},
        8: {'label': null},
      };
    final state = await show(tester, probe);
    await scan(tester, state);
    expect(optionText(tester, 'esp', 'existing:1'), contains('vfat'));
    expect(optionText(tester, 'esp', 'existing:1'), contains('SYSTEM'));
    expect(
      optionText(tester, 'root', 'existing:2'),
      matches(RegExp(r'/dev/vda2 · \d+ MiB · btrfs · “\u2068my home\u2069”')),
    );
    expect(optionText(tester, 'boot', 'existing:8'), endsWith('MiB · ext4'));
    for (final value in ['existing:2', 'existing:8']) {
      expect(option(tester, 'boot', value).enabled, true);
    }
  });
  testWidgets('a target the helper would refuse is explained, not offered', (
    tester,
  ) async {
    Map<String, Object?> row(String state, [String? fs]) => {
      'state': state,
      'fileSystem': fs,
      'usable': false,
    };
    String unusable(InstallerState s, String types) =>
        s.t('manual_fs_unusable', {'types': types});
    const linux = 'ext4, XFS, Btrfs';
    for (final (content, role, number, reason)
        in <
          (
            Map<String, Object?>,
            String,
            int,
            List<String> Function(InstallerState),
          )
        >[
          (
            row('unrecognized'),
            'boot',
            8,
            (s) => [s.t('manual_fs_none'), unusable(s, linux)],
          ),
          (
            row('known', 'swap'),
            'boot',
            8,
            (s) => ['swap', unusable(s, linux)],
          ),
          (
            row('known', 'vfat'),
            'boot',
            8,
            (s) => ['vfat', unusable(s, linux)],
          ),
          // A supported type that is refused: never "supported: Btrfs".
          (
            row('known', 'btrfs'),
            'boot',
            8,
            (s) => ['btrfs', s.t('manual_fs_btrfs')],
          ),
          (
            row('unknown'),
            'boot',
            8,
            (s) => [s.t('manual_fs_unknown'), s.t('manual_fs_unverified')],
          ),
          (row('busy'), 'boot', 8, (s) => [s.t('manual_fs_busy')]),
          (
            row('unrecognized'),
            'esp',
            1,
            (s) => [s.t('manual_fs_none'), unusable(s, 'FAT32')],
          ),
          (
            row('known', 'vfat'),
            'esp',
            1,
            (s) => ['vfat', unusable(s, 'FAT32')],
          ),
          (row('busy'), 'esp', 1, (s) => [s.t('manual_fs_busy')]),
        ]) {
      final state = await show(
        tester,
        Probe()
          ..value = existingSnapshot()
          ..content = {number: content},
      );
      await scan(tester, state);
      final value = 'existing:$number';
      expect(option(tester, role, value).enabled, false);
      expect(
        optionText(tester, role, value),
        endsWith(' MiB · ${reason(state).join(' · ')}'),
      );
      await tester.pumpWidget(const SizedBox());
    }
  });
  test('no signature is never called empty, unconfirmed never damaged', () {
    const words = {
      'en': (['empty', 'blank'], ['damaged', 'spans']),
      'tr': (['boş'], ['hasarlı', 'yayılmış']),
      'de': (['leer'], ['beschädigt']),
    };
    for (final MapEntry(key: code, value: (empty, damaged)) in words.entries) {
      for (final word in empty) {
        expect(
          catalog.translate(code, 'manual_fs_none'),
          isNot(contains(word)),
        );
      }
      for (final word in damaged) {
        expect(
          catalog.translate(code, 'manual_fs_btrfs'),
          isNot(contains(word)),
        );
      }
    }
    for (final locale in catalog.locales) {
      expect(
        catalog.translate(locale.code, 'manual_fs_btrfs'),
        contains('Btrfs'),
      );
    }
  });
  for (final stateName in ['unknown', 'busy']) {
    testWidgets('an ESP that is $stateName is shown, the choice is left open', (
      tester,
    ) async {
      final state = await show(
        tester,
        Probe()
          ..value = existingSnapshot()
          ..content = {
            1: {'state': stateName, 'fileSystem': null, 'usable': false},
          },
      );
      await scan(tester, state);
      final dropdown = tester.widget<DropdownButton<String>>(
        find.byKey(const ValueKey('manual-esp')),
      );
      expect(dropdown.value, isNull);
      expect(state.selectedManualPlan, isNull);
      // Visible without opening the list.
      expect(
        tester
            .widget<Text>(find.byKey(const ValueKey('manual-esp-unread')))
            .data,
        optionText(tester, 'esp', 'existing:1'),
      );
      final gap = options(tester, 'esp').firstWhere((v) => v != 'existing:1')!;
      await choose(tester, 'esp', gap);
      expect(state.selectedManualPlan!.esp.isNew, true);
      expect(find.byKey(const ValueKey('manual-esp-unread')), findsNothing);
    });
  }
  testWidgets('a readable ESP that is no FAT32 still allows a new one', (
    tester,
  ) async {
    final state = await show(
      tester,
      Probe()
        ..value = existingSnapshot()
        ..content = {
          1: {'state': 'unrecognized', 'fileSystem': null, 'usable': false},
        },
    );
    await scan(tester, state);
    expect(state.selectedManualPlan!.esp.isNew, true);
  });
  testWidgets('without one usable target the hint is shown as well', (
    tester,
  ) async {
    final json = existingSnapshot().json;
    var number = 20;
    for (final gap in existingSnapshot().freeExtents) {
      (json['partitions'] as List).add({
        'number': number,
        'startSector': gap.startSector,
        'endSector': gap.endSector,
        'typeGuid': 'ebd0a0a2-b9e5-4433-87c0-68b6b72699c7',
        'partitionGuid':
            '$number$number$number$number-0000-4000-8000-000000000000',
        'attributesHex': '0000000000000000',
      });
      number++;
    }
    const refused = {
      'state': 'unrecognized',
      'fileSystem': null,
      'usable': false,
    };
    final probe = Probe()
      ..value = GptDiskSnapshot.fromJson(json)
      ..content = {2: refused, 8: refused};
    final state = await show(tester, probe);
    await scan(tester, state);
    expect(find.byKey(const ValueKey('manual-esp-none')), findsNothing);
    for (final role in ['boot', 'root']) {
      expect(options(tester, role), isNotEmpty);
      expect(find.byKey(ValueKey('manual-$role-none')), findsOneWidget);
    }
    expect(state.selectedManualPlan, isNull);
  });
  testWidgets('warnings name exactly what happens to existing partitions', (
    tester,
  ) async {
    final state = await show(tester, Probe()..value = existingSnapshot());
    await scan(tester, state);
    List<String> warnings() => manualPlanWarnings(state.selectedManualPlan!);
    expect(warnings(), ['manual_reuse_warning']);
    final checkbox = find.byType(CheckboxListTile);
    await tester.ensureVisible(checkbox);
    await tester.tap(checkbox);
    await tester.pumpAndSettle();
    expect(warnings(), ['manual_esp_warning']);
    await tester.tap(find.text(state.t('next')));
    await tester.pumpAndSettle();
    expect(find.textContaining(state.t('manual_erase')), findsOneWidget);
    expect(find.text(state.t('manual_install')), findsOneWidget);
    await tester.tap(find.text(state.t('cancel')));
    await tester.pumpAndSettle();
    await choose(tester, 'root', 'existing:2');
    expect(warnings(), ['manual_root_warning', 'manual_esp_warning']);
  });
  testWidgets('a small EFI partition is shown with the reason, never chosen', (
    tester,
  ) async {
    for (final state0 in ['known', 'unknown', 'busy']) {
      final json =
          jsonDecode(jsonEncode(existingSnapshot().json))
              as Map<String, dynamic>;
      final esp = (json['partitions'] as List).first as Map<String, dynamic>;
      final sector = json['logicalSectorBytes'] as int;
      // The usual Windows layout: 100 MiB.
      esp['endSector'] =
          (esp['startSector'] as int) + 100 * 1048576 ~/ sector - 1;
      final probe = Probe()..value = GptDiskSnapshot.fromJson(json);
      if (state0 != 'known') {
        probe.content = {
          1: {'state': state0, 'fileSystem': null, 'usable': false},
        };
      }
      final state = await show(tester, probe);
      await scan(tester, state);
      expect(option(tester, 'esp', 'existing:1').enabled, false);
      expect(
        optionText(tester, 'esp', 'existing:1'),
        endsWith(
          ' · 100 MiB · ${state.t('manual_too_small', {'size': '512'})}',
        ),
      );
      // It is known to be useless, so a new ESP is suggested beside it.
      expect(state.selectedManualPlan!.esp.isNew, true, reason: state0);
      await tester.pumpWidget(const SizedBox());
    }
  });
  testWidgets('a disk without possible targets needs no second helper call', (
    tester,
  ) async {
    final probe = Probe();
    final state = await show(tester, probe);
    await scan(tester, state);
    expect(
      probe.calls.contains('describe'),
      probe.value.partitions.any(ManualCandidate.possible),
    );
    final json = snapshotJson()..['partitions'] = [];
    final empty = Probe()..value = GptDiskSnapshot.fromJson(json);
    await tester.pumpWidget(const SizedBox());
    final second = await show(tester, empty);
    await scan(tester, second);
    expect(empty.calls, isNot(contains('describe')));
    expect(second.selectedManualPlan, isNotNull);
  });
  testWidgets('a failed or outdated description offers nothing', (
    tester,
  ) async {
    final probe = Probe()
      ..value = existingSnapshot()
      ..describeError = const HelperException('DEVICE_CHANGED');
    final state = await show(tester, probe);
    await scan(tester, state);
    expect(find.byKey(const ValueKey('manual-root')), findsNothing);
    expect(find.textContaining('DEVICE_CHANGED'), findsOneWidget);
    expect(state.selectedManualPlan, isNull);
    final gate = Completer<void>();
    probe
      ..describeError = null
      ..describing = gate.future;
    await tester.tap(find.text(state.t('disk_free_space_probe')));
    await tester.pump();
    state.updatePartitionMethod('full');
    state.updatePartitionMethod('manual');
    gate.complete();
    await tester.pumpAndSettle();
    expect(find.byKey(const ValueKey('manual-root')), findsNothing);
    expect(state.selectedManualPlan, isNull);
  });
  testWidgets('the description never enters the plan', (tester) async {
    final plans = <Object>[];
    for (final content in [
      <int, Map<String, dynamic>>{},
      {
        2: {'fileSystem': 'xfs', 'label': 'x'},
      },
    ]) {
      final state = await show(
        tester,
        Probe()
          ..value = existingSnapshot()
          ..content = content,
      );
      await scan(tester, state);
      await choose(tester, 'root', 'existing:2');
      plans.add(jsonEncode(state.selectedManualPlan!.json));
      await tester.pumpWidget(const SizedBox());
    }
    expect(plans[0], plans[1]);
  });
  Future<void> type(WidgetTester tester, String field, String value) async {
    final input = find.byKey(ValueKey('manual-$field'));
    await tester.ensureVisible(input);
    await tester.enterText(input, value);
    await tester.pumpAndSettle();
  }

  String typed(WidgetTester tester, String field) => tester
      .widget<TextField>(find.byKey(ValueKey('manual-$field')))
      .controller!
      .text;
  testWidgets('moving one role keeps the values typed for the others', (
    tester,
  ) async {
    final state = await show(tester, Probe()..value = existingSnapshot());
    await scan(tester, state);
    final gap = tester
        .widget<DropdownButton<String>>(
          find.byKey(const ValueKey('manual-root')),
        )
        .value!;
    await choose(tester, 'boot', 'existing:8');
    final start = int.parse(typed(tester, 'root-start'));
    // Leaves 3000 MiB free before the root partition.
    await type(tester, 'root-start', '${start + 3000}');
    await type(tester, 'root-size', '41000');
    expect(state.selectedManualPlan, isNotNull);
    await choose(tester, 'boot', gap);
    expect(typed(tester, 'root-start'), '${start + 3000}');
    expect(typed(tester, 'root-size'), '41000');
    expect(typed(tester, 'boot-start'), isNot('${start + 3000}'));
    final plan = state.selectedManualPlan!;
    expect(plan.boot.isNew, true);
    // Away again: still kept.
    await choose(tester, 'boot', 'existing:8');
    expect(typed(tester, 'root-size'), '41000');
    // The same choice once more is no move at all.
    await choose(tester, 'root', gap);
    expect(typed(tester, 'root-size'), '41000');
  });
  testWidgets('values that would overlap are laid out again', (tester) async {
    final state = await show(tester, Probe()..value = existingSnapshot());
    await scan(tester, state);
    final gap = tester
        .widget<DropdownButton<String>>(
          find.byKey(const ValueKey('manual-root')),
        )
        .value!;
    await choose(tester, 'boot', 'existing:8');
    final start = int.parse(typed(tester, 'root-start'));
    // Nothing is left in this gap once root takes all of it.
    final size = int.parse(typed(tester, 'root-size'));
    await type(tester, 'root-start', '$start');
    await type(tester, 'root-size', '${size - 100}');
    await choose(tester, 'boot', gap);
    final plan = state.selectedManualPlan!;
    expect(plan.boot.isNew, true);
    expect(plan.root.startSector, plan.boot.endSector + 1);
  });
  testWidgets('a small role takes the smallest piece beside typed ranges', (
    tester,
  ) async {
    final state = await show(tester, Probe()..value = existingSnapshot());
    await scan(tester, state);
    final gap = tester
        .widget<DropdownButton<String>>(
          find.byKey(const ValueKey('manual-root')),
        )
        .value!;
    final start = int.parse(typed(tester, 'boot-start'));
    final end =
        int.parse(typed(tester, 'root-start')) +
        int.parse(typed(tester, 'root-size'));
    await choose(tester, 'root', 'existing:2');
    // Pieces around the typed /boot: a large one, then 1000 MiB.
    await type(tester, 'boot-start', '${end - 3048}');
    await choose(tester, 'esp', gap);
    expect(typed(tester, 'boot-start'), '${end - 3048}');
    expect(typed(tester, 'esp-start'), '${end - 1000}');
    expect(end - 3048 - start, greaterThan(1000));
  });
  testWidgets('a new scan forgets typed values', (tester) async {
    final state = await show(tester, Probe());
    await scan(tester, state);
    final size = typed(tester, 'root-size');
    await type(tester, 'root-size', '41000');
    await scan(tester, state);
    expect(typed(tester, 'root-size'), size);
  });
  testWidgets('choosing a gap lays out every role in it again', (tester) async {
    final state = await show(tester, Probe()..value = existingSnapshot());
    await scan(tester, state);
    await choose(tester, 'boot', 'existing:8');
    final alone = state.selectedManualPlan!;
    expect(alone.boot.isNew, false);
    final gap = tester
        .widget<DropdownButton<String>>(
          find.byKey(const ValueKey('manual-root')),
        )
        .value!;
    await choose(tester, 'boot', gap);
    final plan = state.selectedManualPlan!;
    expect(plan.boot.isNew, true);
    expect(plan.root.startSector, plan.boot.endSector + 1);
  });
  const guideKeys = [
    'manual_guide_title',
    'manual_guide_efi',
    'manual_guide_boot',
    'manual_guide_root',
    'manual_guide_warning',
  ];
  testWidgets('the layout guidance is shown above the roles, without hover', (
    tester,
  ) async {
    final state = await show(tester, Probe());
    for (final key in guideKeys) {
      expect(find.text(state.t(key)), findsOneWidget);
    }
    await scan(tester, state);
    final firstRole = tester.getTopLeft(
      find.byKey(const ValueKey('manual-esp')),
    );
    var last = double.negativeInfinity;
    for (final key in guideKeys) {
      final top = tester.getTopLeft(find.text(state.t(key))).dy;
      expect(top, greaterThan(last));
      expect(top, lessThan(firstRole.dy));
      last = top;
    }
    expect(
      find.byType(Tooltip).evaluate().where((e) {
        final message = (e.widget as Tooltip).message ?? '';
        return guideKeys.any((key) => message.contains(state.t(key)));
      }),
      isEmpty,
    );
  });
  test('the guidance states the limits the planner enforces', () {
    const mib = 1048576;
    final limits = {
      for (final role in ManualPartitionRole.values)
        role: ManualInstallationPlan.minimumBytesOf(role),
    };
    expect(limits[ManualPartitionRole.esp], 512 * mib);
    expect(limits[ManualPartitionRole.boot], 2 * 1024 * mib);
    expect(limits[ManualPartitionRole.root], 40 * 1024 * mib);
    for (final locale in catalog.locales.map((l) => l.code)) {
      for (final (key, parts) in [
        ('manual_guide_efi', ['EFI', '512 MiB', 'FAT32']),
        ('manual_guide_boot', ['/boot', '2 GiB', 'ext4']),
        ('manual_guide_root', ['/', '40 GiB', 'Btrfs']),
      ]) {
        for (final part in parts) {
          expect(
            catalog.translate(locale, key),
            contains(part),
            reason: '$locale $key',
          );
        }
      }
      expect(catalog.missingKeys(locale), isEmpty, reason: locale);
      if (locale != 'en') {
        for (final key in [
          ...guideKeys,
          'manual_no_target',
          'manual_fs_none',
          'manual_fs_unknown',
          'manual_fs_unusable',
          'manual_fs_unverified',
          'manual_fs_btrfs',
          'manual_fs_busy',
          'manual_too_small',
          'manual_new_only',
          'manual_install_new',
        ]) {
          expect(
            catalog.translate(locale, key),
            isNot(catalog.translate('en', key)),
            reason: '$locale $key',
          );
        }
      }
    }
  });
  for (final locale in [
    'ar',
    'de',
    'en',
    'es',
    'fa',
    'fr',
    'it',
    'ja',
    'pt_BR',
    'ru',
    'tr',
    'zh_CN',
  ]) {
    for (final size in const [Size(1000, 800), Size(800, 600)]) {
      testWidgets('guidance fits $locale at ${size.width}x${size.height}', (
        tester,
      ) async {
        final state = await show(tester, Probe(), viewport: size);
        state.updateLanguage(locale);
        await tester.pumpAndSettle();
        await scan(tester, state);
        for (final key in guideKeys) {
          final text = find.text(state.t(key));
          await tester.ensureVisible(text);
          await tester.pumpAndSettle();
          final box = tester.getRect(text);
          expect(box.left, greaterThanOrEqualTo(0));
          expect(box.right, lessThanOrEqualTo(size.width));
        }
        await tester.ensureVisible(find.byKey(const ValueKey('manual-root')));
        // Overflow would already have been thrown by the framework.
        expect(tester.takeException(), isNull);
      });
    }
  }
  testWidgets('a role without any candidate shows the hint', (tester) async {
    final json = snapshotJson();
    json['partitions'] = [
      {
        'number': 1,
        'startSector': json['firstUsableSector'],
        'endSector': json['lastUsableSector'],
        'typeGuid': 'ebd0a0a2-b9e5-4433-87c0-68b6b72699c7',
        'partitionGuid': '22222222-2222-2222-2222-222222222222',
        'attributesHex': '0000000000000000',
      },
    ];
    final state = await show(
      tester,
      Probe()..value = GptDiskSnapshot.fromJson(json),
      viewport: const Size(800, 600),
    );
    await scan(tester, state);
    expect(find.text(state.t('manual_no_target')), findsNWidgets(3));
    expect(state.selectedManualPlan, isNull);
    expect(tester.takeException(), isNull);
  });
  testWidgets('/boot below 2 GiB revokes the proposal', (tester) async {
    final state = await show(tester, Probe());
    await scan(tester, state);
    final input = find.byKey(const ValueKey('manual-boot-size'));
    await tester.ensureVisible(input);
    await tester.enterText(input, '2047');
    await tester.pumpAndSettle();
    expect(state.selectedManualPlan, isNull);
    await tester.enterText(input, '2048');
    await tester.pumpAndSettle();
    expect(state.selectedManualPlan, isNotNull);
  });
  testWidgets('the confirmation names /boot and its partition', (tester) async {
    final state = await show(tester, Probe());
    await scan(tester, state);
    final plan = state.selectedManualPlan!;
    await tester.tap(find.text(state.t('next')));
    await tester.pumpAndSettle();
    expect(
      find.textContaining('/boot: ${plan.boot.target} · 2048 MiB'),
      findsOneWidget,
    );
  });
  testWidgets('a changed selection cannot accept an already open dialog', (
    tester,
  ) async {
    final state = await show(tester, Probe());
    await scan(tester, state);
    await tester.tap(find.text(state.t('next')));
    await tester.pumpAndSettle();
    state.updatePartitionMethod('full');
    state.updatePartitionMethod('manual');
    await tester.ensureVisible(find.text(state.t('manual_install_new')));
    await tester.tap(find.text(state.t('manual_install_new')));
    await tester.pumpAndSettle();
    expect(state.currentStep, 1);
    expect(state.confirmedManualPlan, isNull);
  });
  for (final locale in [
    'ar',
    'de',
    'en',
    'es',
    'fa',
    'fr',
    'it',
    'ja',
    'pt_BR',
    'ru',
    'tr',
    'zh_CN',
  ]) {
    testWidgets('manual editor and confirmation fit $locale at 1600x1000', (
      tester,
    ) async {
      final state = await show(tester, Probe());
      tester.view.physicalSize = const Size(1600, 1000);
      state.updateLanguage(locale);
      await tester.pumpAndSettle();
      await scan(tester, state);
      await tester.tap(find.text(state.t('next')));
      await tester.pumpAndSettle();
      expect(find.text(state.t('manual_confirm')), findsOneWidget);
      await tester.ensureVisible(find.text(state.t('cancel')));
      await tester.tap(find.text(state.t('cancel')));
      await tester.pumpAndSettle();
    });
  }
  for (final installed in [true, false]) {
    testWidgets(
      'install screen requires manual terminal installed=$installed',
      (tester) async {
        tester.view.physicalSize = const Size(1600, 1000);
        tester.view.devicePixelRatio = 1;
        addTearDown(tester.view.resetPhysicalSize);
        addTearDown(tester.view.resetDevicePixelRatio);
        final state = InstallerState(translations: catalog)
          ..selectedLanguage = 'en'
          ..selectedDisk = '/dev/vda'
          ..partitionMethod = 'manual';
        final plan = ManualInstallationPlan.build(
          snapshot: existingSnapshot(),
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
        state.selectManualPlan(plan);
        state.confirmManualPlan(plan, state.diskSelectionRevision);
        state.confirmedSystemsFingerprint = 'ab' * 32;
        final process = f.FakeHelperProcess(
          f.messages([
            {
              'protocolVersion': 2,
              'type': 'result',
              'operation': 'install-manual',
              'ok': true,
              'installed': installed,
            },
          ]),
        );
        bool? exported;
        await tester.pumpWidget(
          ChangeNotifierProvider.value(
            value: state,
            child: MaterialApp(
              theme: AppTheme.darkTheme,
              home: Scaffold(
                body: InstallingScreen(
                  helperClient: HelperClient(
                    protocolVersion: 2,
                    start: (_, _) async => process,
                  ),
                  exportSession:
                      ({
                        required startedAt,
                        required finishedAt,
                        required success,
                        required finalStatus,
                        required statusHistory,
                        required technicalLogs,
                        required installContext,
                      }) async {
                        exported = success;
                        return const InstallLogExportResult(success: true);
                      },
                ),
              ),
            ),
          ),
        );
        await tester.pump();
        await tester.pump(const Duration(seconds: 1));
        await tester.pump(const Duration(seconds: 1));
        expect(exported, installed);
        final request = jsonDecode(process.sent);
        expect(request['operation'], 'install-manual');
        expect(request['confirmedPlan'], plan.intentJson);
        expect(request['confirmedSystemsFingerprint'], 'ab' * 32);
        expect(request.containsKey('manualPartitions'), false);
        await tester.pumpWidget(const SizedBox());
        await tester.pump(const Duration(seconds: 10));
      },
    );
  }
  testWidgets('compact manual controls remain usable at 1000x800', (
    tester,
  ) async {
    final state = await show(tester, Probe(), viewport: const Size(1000, 800));
    await scan(tester, state);
    expect(state.selectedManualPlan, isNotNull);
    await tester.tap(find.text(state.t('next')));
    await tester.pumpAndSettle();
    await tester.ensureVisible(find.text(state.t('manual_install_new')));
    await tester.tap(find.text(state.t('manual_install_new')));
    await tester.pumpAndSettle();
    expect(state.confirmedManualPlan, isNotNull);
  });
  test(
    'manual approval is immutable across language changes and blocked while installing',
    () {
      final state = InstallerState(translations: catalog)
        ..selectedDisk = '/dev/vda'
        ..partitionMethod = 'manual';
      final plan = ManualInstallationPlan.build(
        snapshot: existingSnapshot(),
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
}
