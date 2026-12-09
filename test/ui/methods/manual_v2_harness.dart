import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:ro_installer/models/gpt_disk_snapshot.dart';
import 'package:ro_installer/models/manual_candidate.dart';
import 'package:ro_installer/models/manual_plan_v2.dart';
import 'package:ro_installer/models/manual_v2_validation.dart';
import 'package:ro_installer/services/helper_client.dart';
import 'package:ro_installer/state/installer_state.dart';

import '../manual_v2_support.dart';
import 'harness.dart';

export '../manual_v2_support.dart';

/// The helper of the manual v2 screen's tests: the disk table (`value`), the
/// description of its candidates and the plan admission, on top of the method
/// tests' client. `calls` lists the probe, the description and the admission
/// in order.
class V2Probe extends MethodClient {
  V2Probe({DiskTableSnapshot? value}) : value = value ?? windowsDisk();

  DiskTableSnapshot value;
  Future<DiskTableSnapshot>? pending;
  HelperException? probeError;
  final calls = <String>[];

  @override
  Future<DiskTableSnapshot> probeManualV2(String disk) {
    calls.add('probe');
    if (pending != null) return pending!;
    if (probeError != null) return Future.error(probeError!);
    return Future.value(value);
  }

  /// Per partition number: what differs from a usable, unlabelled file system.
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
          'fileSystem': p.typeGuid == espType
              ? 'vfat'
              : p.typeGuid == dataType
              ? 'ntfs'
              : 'ext4',
          'label': null,
          'usable': p.typeGuid != dataType,
          ...?content[p.number],
        },
    ], snapshot);
  }

  /// Admission: what was asked, and the answer.
  final validated = <ManualPlanV2>[];
  final erasedFlags = <bool>[];
  Future<void>? validating;
  HelperException? validationError;

  /// The systems the helper says the plan erases (numbers are the plan's).
  List<Map<String, dynamic>> erased = const [];
  @override
  Future<ManualV2Validation> validateManualPlanV2(
    ManualPlanV2 plan, {
    required String systemsFingerprint,
    bool eraseSystems = false,
  }) async {
    calls.add('validate');
    validated.add(plan);
    erasedFlags.add(eraseSystems);
    await validating;
    if (validationError != null) throw validationError!;
    if (erased.isNotEmpty && !eraseSystems) {
      throw const HelperException(
        'INVALID_REQUEST',
        'Manual plan refused: erase_systems',
      );
    }
    return ManualV2Validation.fromHelper(
      plan.intentJson,
      eraseSystems ? erased : const [],
      plan,
      eraseSystems: eraseSystems,
    );
  }
}

const v2Locales = [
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
];

Locale localeOf(String code) {
  final parts = code.split('_');
  return parts.length == 1 ? Locale(parts[0]) : Locale(parts[0], parts[1]);
}

/// The method question with manual picked and Devam pressed: the manual
/// question has opened and scanned.
Future<InstallerState> showManual(
  WidgetTester tester,
  V2Probe probe, {
  Size viewport = const Size(1600, 1100),
  String? locale,
  double chrome = 0,
  bool? home = false,
}) async {
  final state = await pumpDiskStep(
    tester,
    helper: probe,
    size: viewport,
    locale: locale == null ? null : localeOf(locale),
    chrome: chrome,
  );
  await openMethods(tester);
  await pickMethod(tester, 'manual');
  await tester.tap(primary);
  await tester.pumpAndSettle();
  // The old /home question, if the disk has one: answered unless [home] is
  // null.
  if (home != null &&
      find.byKey(const ValueKey('m2-home-dialog')).evaluate().isNotEmpty) {
    await tester.tap(find.byKey(ValueKey('m2-home-${home ? 'yes' : 'no'}')));
    await tester.pumpAndSettle();
  }
  return state;
}

Finder key(String k) => find.byKey(ValueKey(k));

Future<void> tapKey(WidgetTester tester, String k) async {
  await tester.ensureVisible(key(k));
  await tester.pumpAndSettle();
  await tester.tap(key(k));
  await tester.pumpAndSettle();
}

/// "Öneri ile doldur".
Future<void> fill(WidgetTester tester) => tapKey(tester, 'm2-fill');

/// Selects the row of existing partition [id] (ids follow the table order).
Future<void> selectRow(WidgetTester tester, int id) =>
    tapKey(tester, 'm2-row-$id');

/// Opens the edit sheet of the selected row.
Future<void> openEdit(WidgetTester tester) => tapKey(tester, 'm2-edit');

Future<void> saveSheet(WidgetTester tester) => tapKey(tester, 'm2-save');

/// Sets the size field of the open sheet, in GB.
Future<void> typeSize(WidgetTester tester, String gb) async {
  await tester.enterText(key('m2-size'), gb);
  await tester.pumpAndSettle();
}

/// Devam on the manual question: the helper admits the plan, then the Summary.
Future<void> devam(WidgetTester tester) async {
  await tester.tap(primary);
  await tester.pumpAndSettle();
}

/// The text of a requirement line.
String reqText(WidgetTester tester, String k) {
  final texts = tester
      .widgetList<Text>(
        find.descendant(of: key('m2-req-$k'), matching: find.byType(Text)),
      )
      .map((t) => t.data ?? '')
      .toList();
  return texts.join(' | ');
}

/// Formats the existing EFI partition (row 1) from its edit sheet.
Future<void> formatEsp(WidgetTester tester) async {
  await selectRow(tester, 1);
  await openEdit(tester);
  await tapKey(tester, 'm2-format');
  await saveSheet(tester);
}
