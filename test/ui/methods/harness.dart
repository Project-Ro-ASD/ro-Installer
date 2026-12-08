import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter/rendering.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:provider/provider.dart';
import 'package:ro_installer/l10n/installer_translation_catalog.dart';
import 'package:ro_installer/models/detected_systems.dart';
import 'package:ro_installer/models/gpt_disk_snapshot.dart';
import 'package:ro_installer/services/command_runner.dart';
import 'package:ro_installer/services/disk_service.dart';
import 'package:ro_installer/services/fake_command_runner.dart';
import 'package:ro_installer/services/helper_client.dart';
import 'package:ro_installer/services/helper_protocol.dart';
import 'package:ro_installer/state/installer_state.dart';
import 'package:ro_installer/theme/app_theme.dart';
import 'package:ro_installer/ui/controls/morph_checkbox.dart';
import 'package:ro_installer/ui/shell/stage_progress.dart';
import 'package:ro_installer/ui/steps/disk_step.dart';

const gib = 1024 * 1024 * 1024;

Map<String, dynamic> snapshotJson() =>
    jsonDecode(
          File('test/fixtures/gpt_probe_snapshot_v1.json').readAsStringSync(),
        )
        as Map<String, dynamic>;

/// The fixture disk with no free space at all (partition 2 runs to the end).
GptDiskSnapshot fullSnapshot() {
  final json = snapshotJson();
  final parts = (json['partitions'] as List).cast<Map<String, dynamic>>();
  parts.removeLast();
  parts.last['endSector'] = json['lastUsableSector'];
  return GptDiskSnapshot.fromJson(json);
}

/// The fixture disk with exactly one free gap (partition 7 removed).
GptDiskSnapshot oneGapSnapshot() {
  final json = snapshotJson();
  (json['partitions'] as List).removeLast();
  return GptDiskSnapshot.fromJson(json);
}

const _noSystemsFingerprint = 'aa';

String fp(String pair) => pair * 32;

Map<String, dynamic> systemJson(
  String kind,
  String label,
  String disk, [
  int number = 1,
]) => {
  'kind': kind,
  'label': label,
  'disk': disk,
  'partitionNumber': number,
  'partitionGuid': '12345678-1234-1234-1234-123456789abc',
  'espUuid': 'ABCD-1234',
  'loaderPath': '/EFI/Microsoft/Boot/bootmgfw.efi',
};

DetectedSystems scanOf(
  List<Map<String, dynamic>> systems, {
  List<Map<String, dynamic>> unreadable = const [],
  String fingerprint = _noSystemsFingerprint,
}) => DetectedSystems.fromJson({
  'systems': systems,
  'unreadable': unreadable,
  'systemsFingerprint': fp(fingerprint),
});

/// The helper as the old disk-page tests faked it (their `ProbeClient`,
/// `Probe` and `_Client` in one): systems scans from a list, the fresh device
/// probe, and the free-space read.
class MethodClient extends HelperClient {
  MethodClient({List<Object>? systems})
    : systemResults = systems ?? [scanOf([])],
      super(protocolVersion: 2);

  /// DetectedSystems or HelperException, one per scan (the last repeats).
  final List<Object> systemResults;
  int systemsCalls = 0;

  DeviceIdentity identity = DeviceIdentity(
    path: '/dev/vda',
    majorMinor: '252:0',
    size: 64 * gib,
    diskSequence: 11,
  );
  final probePaths = <String>[];
  Completer<DeviceIdentity>? probeAnswer;

  GptDiskSnapshot freeValue = GptDiskSnapshot.fromJson(snapshotJson());

  /// Answers for the next free-space reads, before [freeValue].
  final freeQueue = <GptDiskSnapshot>[];
  Future<GptDiskSnapshot>? freePending;
  HelperException? freeError;
  final freePaths = <String>[];

  @override
  Future<DetectedSystems> probeSystems() {
    final next =
        systemResults[systemsCalls < systemResults.length
            ? systemsCalls
            : systemResults.length - 1];
    systemsCalls++;
    if (next is HelperException) return Future.error(next);
    return Future.value(next as DetectedSystems);
  }

  @override
  Future<DeviceIdentity> probe(String disk) {
    probePaths.add(disk);
    return probeAnswer?.future ?? Future.value(identity);
  }

  @override
  Future<GptDiskSnapshot> probeFreeSpace(String disk) {
    freePaths.add(disk);
    if (freePending != null) return freePending!;
    if (freeError != null) return Future.error(freeError!);
    if (freeQueue.isNotEmpty) return Future.value(freeQueue.removeAt(0));
    return Future.value(freeValue);
  }
}

FakeCommandRunner oneDiskRunner({String? model = 'Fixture', int? size}) {
  final runner = FakeCommandRunner();
  runner.addResponseForCommand(
    'lsblk',
    stdout: jsonEncode({
      'blockdevices': [
        {
          'name': 'vda',
          'type': 'disk',
          'model': model,
          'size': size ?? 256 * gib,
          'rm': false,
          'mountpoints': [null],
        },
      ],
    }),
  );
  return runner;
}

/// Queues one disk-list read (the discovery's own lsblk call, so a disk's
/// analysis does not take it) listing `vda` with [sizes] (empty: no disk).
void addListing(FakeCommandRunner runner, List<int> sizes) {
  runner.addResponse(
    'lsblk',
    const ['-J', '-b', '-o', 'NAME,MODEL,SIZE,TYPE,RM,MOUNTPOINTS'],
    stdout: jsonEncode({
      'blockdevices': [
        for (final size in sizes)
          {
            'name': 'vda',
            'type': 'disk',
            'model': 'Fixture',
            'size': size,
            'rm': false,
            'mountpoints': [null],
          },
      ],
    }),
  );
}

InstallerTranslationCatalog? _catalog;

/// Pumps [DiskStep] (the disk question first) in a real-size window and
/// returns its state; the caller disposes nothing (the widget tree owns it
/// until the test ends).
Future<InstallerState> pumpDiskStep(
  WidgetTester t, {
  required HelperClient helper,
  DiskService? disks,
  Size size = const Size(1280, 800),
  Locale? locale,
  void Function(InstallerState state)? prepare,
  double chrome = 0,
  StageWithin? within,
}) async {
  _catalog ??= await t.runAsync(InstallerTranslationCatalog.loadBundled);
  if (disks == null) {
    final runner = oneDiskRunner();
    CommandRunner.setInstance(runner);
    disks = DiskService(commandRunner: runner);
  }
  addTearDown(CommandRunner.resetInstance);
  final state = InstallerState(translations: _catalog!)
    ..selectedLanguage = 'en';
  if (locale != null) {
    state.updateLanguage(
      locale.countryCode == null
          ? locale.languageCode
          : '${locale.languageCode}_${locale.countryCode}',
    );
  }
  state.nextStep();
  prepare?.call(state);
  t.view.physicalSize = size;
  t.view.devicePixelRatio = 1;
  addTearDown(t.view.resetPhysicalSize);
  addTearDown(t.view.resetDevicePixelRatio);
  final rtl = locale?.languageCode == 'ar' || locale?.languageCode == 'fa';
  Widget scoped(Widget child) =>
      within == null ? child : StageWithinScope(within: within, child: child);
  await t.pumpWidget(
    ChangeNotifierProvider.value(
      value: state,
      child: scoped(
        MaterialApp(
          theme: AppTheme.darkTheme,
          home: Directionality(
            textDirection: rtl ? TextDirection.rtl : TextDirection.ltr,
            child: Scaffold(
              // `chrome` stands in for the shell's header and progress bar.
              body: Column(
                children: [
                  SizedBox(height: chrome),
                  Expanded(
                    child: DiskStep(diskService: disks, helperClient: helper),
                  ),
                ],
              ),
            ),
          ),
        ),
      ),
    ),
  );
  await t.pumpAndSettle();
  return state;
}

Finder get primary => find.byKey(const ValueKey('rehber-primary'));

/// From the disk question to the method question.
Future<void> openMethods(WidgetTester t) async {
  await t.tap(primary);
  await t.pumpAndSettle();
}

/// Taps a method option (no Devam).
Future<void> pickMethod(WidgetTester t, String method) async {
  await t.tap(find.byKey(ValueKey('method-$method')));
  await t.pumpAndSettle();
}

/// Picks the first safe disk (already selected by the step), Devam, the
/// method, Devam.
Future<void> chooseMethod(WidgetTester t, String method) async {
  await openMethods(t);
  await pickMethod(t, method);
  await t.tap(primary);
  await t.pumpAndSettle();
}

/// The text is drawn at its style's size. `getMaxScaleOnAxis` alone is
/// blind to a 2D shrink (the z axis stays 1), so the x and y axes are
/// measured too.
void expectNaturalSize(WidgetTester tester, Finder text, String reason) {
  final matrix = tester.renderObject(text).getTransformTo(null);
  expect(matrix.getMaxScaleOnAxis(), closeTo(1.0, 1e-6), reason: reason);
  expect(matrix.getColumn(0).length, closeTo(1.0, 1e-6), reason: reason);
  expect(matrix.getColumn(1).length, closeTo(1.0, 1e-6), reason: reason);
}

/// The block under the ring (an `OverflowBox` that never scales) lies
/// inside the room the scaffold gives it: nothing spills over.
void expectUnderRingInside(WidgetTester tester) {
  final box = find.descendant(
    of: find.byKey(const ValueKey('rehber-ring')),
    matching: find.byType(OverflowBox),
  );
  expect(box, findsOneWidget, reason: 'one block under the ring');
  final outer = tester.renderObject<RenderBox>(box);
  final child = (outer as RenderObjectWithChildMixin<RenderBox>).child!;
  final room = outer.localToGlobal(Offset.zero) & outer.size;
  final block = child.localToGlobal(Offset.zero) & child.size;
  expect(block.top, greaterThanOrEqualTo(room.top - 0.5), reason: 'top');
  expect(block.bottom, lessThanOrEqualTo(room.bottom + 0.5), reason: 'bottom');
  expect(block.left, greaterThanOrEqualTo(room.left - 0.5), reason: 'left');
  expect(block.right, lessThanOrEqualTo(room.right + 0.5), reason: 'right');
}

/// The Summary's destructive button and its "Önceki soru".
Finder get summaryAction => find.byKey(const ValueKey('summary-action'));
Finder get summaryBack => find.byKey(const ValueKey('summary-back'));

/// On the Summary: gives the one tick it asks for (if not given yet) and
/// presses its button; the approval dialog's "confirm" in the old tests.
Future<void> approveSummary(WidgetTester tester) async {
  for (final key in const [
    'summary-erase-check',
    'shrink-backup-check',
    'replace-confirm-check',
  ]) {
    final check = find.byKey(ValueKey(key));
    if (check.evaluate().isEmpty) continue;
    if (!tester.widget<RoMorphCheckbox>(check).value) {
      await tester.ensureVisible(check);
      await tester.tap(check);
      await tester.pumpAndSettle();
    }
  }
  await tester.tap(summaryAction);
  await tester.pumpAndSettle();
}

/// On the Summary: "Önceki soru"; the approval dialog's "cancel" in the old
/// tests.
Future<void> leaveSummary(WidgetTester tester) async {
  await tester.tap(summaryBack);
  await tester.pumpAndSettle();
}
