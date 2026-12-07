import 'package:flutter_test/flutter_test.dart';
import 'package:ro_installer/l10n/installer_translation_catalog.dart';
import 'package:ro_installer/models/detected_systems.dart';
import 'package:ro_installer/state/installer_state.dart';
import 'package:ro_installer/ui/flow/systems_summary.dart';

Map<String, dynamic> _system(String kind, String label, String disk) => {
  'kind': kind,
  'label': label,
  'disk': disk,
  'partitionNumber': 1,
  'partitionGuid': '11111111-2222-3333-4444-555555555555',
  'espUuid': 'ABCD-1234',
  'loaderPath': '/EFI/Microsoft/Boot/bootmgfw.efi',
};

DetectedSystems _scan(
  List<Map<String, dynamic>> systems, [
  List<Map<String, dynamic>> unreadable = const [],
]) => DetectedSystems.fromJson({
  'systems': systems,
  'unreadable': unreadable,
  'systemsFingerprint': 'ab' * 32,
});

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  late InstallerTranslationCatalog catalog;
  setUpAll(() async {
    catalog = await InstallerTranslationCatalog.loadBundled();
  });

  InstallerState stateFor(String method, String disk) =>
      InstallerState(translations: catalog)
        ..updateDiskParams(disk, 'btrfs', method);

  test('full mode on the Windows disk: Windows is erased, not kept', () {
    final scan = _scan([_system('windows', 'Windows 11', '/dev/sda')]);
    final summary = summarizeSystems(scan, stateFor('full', '/dev/sda'));
    expect(summary.erased.map((s) => s.label), ['Windows 11']);
    expect(summary.kept, isEmpty);
    expect(summary.showBitLocker, isFalse);
  });

  test('free mode: Windows is kept and the BitLocker note shows', () {
    final scan = _scan([_system('windows', 'Windows 11', '/dev/sda')]);
    final summary = summarizeSystems(scan, stateFor('free_space', '/dev/sda'));
    expect(summary.erased, isEmpty);
    expect(summary.kept.map((s) => s.label), ['Windows 11']);
    expect(summary.showBitLocker, isTrue);
    expect(summary.showMenuVisible, isTrue);
    expect(summary.showNone, isFalse);
  });

  test('no systems and nothing unreadable: "none" shows', () {
    final summary = summarizeSystems(_scan([]), stateFor('full', '/dev/sda'));
    expect(summary.showNone, isTrue);
    expect(summary.showMenuVisible, isFalse);
    expect(summary.anyUnreadable, isFalse);
  });

  test('an unreadable ESP on the full-disk target is moot', () {
    final scan = _scan([], [
      {'disk': '/dev/sda', 'partitionNumber': 1},
    ]);
    final summary = summarizeSystems(scan, stateFor('full', '/dev/sda'));
    expect(summary.anyUnreadable, isFalse);
    expect(summary.showNone, isTrue);
  });
}
