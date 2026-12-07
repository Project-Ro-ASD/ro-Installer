import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:ro_installer/services/command_runner.dart';
import 'package:ro_installer/services/disk_service.dart';
import 'package:ro_installer/services/fake_command_runner.dart';
import 'package:ro_installer/services/helper_protocol.dart';
import 'package:ro_installer/state/installer_state.dart';
import 'package:ro_installer/ui/flow/disk_flow_controller.dart';
import 'package:ro_installer/ui/format.dart';
import 'package:ro_installer/ui/methods/summary_question.dart';
import 'package:ro_installer/ui/ring/ring.dart';
import 'package:ro_installer/ui/steps/disk_step.dart';

import '../real_fonts.dart';
import 'harness.dart';
import 'manual_port_test.dart' as mp;
import 'replace_port_test.dart' as rp;
import 'shrink_port_test.dart' as sp;

// The Summary at 1280x720 (with and without the shell's 120 px of header) in
// the long languages: it never scrolls, the primary action stays on screen,
// the ticks, the erased systems, the intro, the notes and the red live-disk
// block render at natural size (no scale-down), and the block under the ring
// stays inside its room. Where it does not fit the layout changes, never the
// text size.

const _locales = [Locale('tr'), Locale('ar'), Locale('de'), Locale('ru')];
const _view = Size(1280, 720);

/// Five systems on /dev/vda with long names.
List<Map<String, dynamic>> _five() => [
  systemJson('windows', 'Windows 11 Pro (Boot Manager)', '/dev/vda', 1),
  systemJson('linux', 'Ubuntu 24.04 LTS Desktop', '/dev/vda', 2),
  systemJson('linux', 'Fedora Linux 43 Workstation', '/dev/vda', 3),
  systemJson('linux', 'openSUSE Tumbleweed', '/dev/vda', 4),
  systemJson('linux', 'Arch Linux (btrfs, @home)', '/dev/vda', 5),
];

Future<void> _tick(WidgetTester t, String key) async {
  final check = find.byKey(ValueKey(key));
  await t.tap(check);
  await t.pumpAndSettle();
}

/// Everything the Summary shows is on screen at natural size, nothing
/// scrolls, the action is visible.
void _expectFits(WidgetTester t, {List<String> keys = const []}) {
  expect(t.takeException(), isNull);
  final left = find.byKey(const ValueKey('rehber-left'));
  final scrollable = t.state<ScrollableState>(
    find.descendant(of: left, matching: find.byType(Scrollable)),
  );
  expect(scrollable.position.maxScrollExtent, 0, reason: 'left scrolls');
  expectUnderRingInside(t);
  final view = Offset.zero & _view;
  for (final key in ['summary-action', 'summary-back', ...keys]) {
    final rect = t.getRect(find.byKey(ValueKey(key)));
    expect(view.expandToInclude(rect), view, reason: key);
  }
  final texts = find.descendant(
    of: find.byType(SummaryQuestion),
    matching: find.byType(Text),
  );
  expect(texts, findsWidgets);
  for (final element in texts.evaluate()) {
    // The number in the middle of the ring scales with the ring (it is the
    // ring's own caption, not a warning); every other text must not.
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
    final rect = t.getRect(text);
    final label = (element.widget as Text).data ?? '';
    expect(view.expandToInclude(rect), view, reason: label);
    expectNaturalSize(t, text, label);
  }
}

Future<InstallerState> _full(
  WidgetTester t,
  Locale locale,
  double chrome, {
  List<Object>? systems,
  int probeSize = 64,
  int listings = 1,
}) async {
  final runner = FakeCommandRunner();
  for (var i = 0; i < listings; i++) {
    addListing(runner, [64 * gib]);
  }
  CommandRunner.setInstance(runner);
  final client = MethodClient(systems: systems ?? [scanOf(_five())])
    ..identity = DeviceIdentity(
      path: '/dev/vda',
      majorMinor: '252:0',
      size: probeSize * gib,
      diskSequence: 11,
    );
  return pumpDiskStep(
    t,
    helper: client,
    disks: DiskService(commandRunner: runner),
    size: _view,
    locale: locale,
    chrome: chrome,
  );
}

DiskFlowController _flowOf(WidgetTester t) =>
    (t.state(find.byType(DiskStep)) as dynamic).flow as DiskFlowController;

void main() {
  for (final locale in _locales) {
    for (final chrome in const [0.0, 120.0]) {
      final tag = '${locale.languageCode}, chrome ${chrome.toInt()}';

      testWidgets('full disk, five erased systems, tick ($tag)', (t) async {
        await loadRealFonts();
        final state = await _full(t, locale, chrome);
        await chooseMethod(t, 'full');
        expect(find.byKey(const ValueKey('summary-erased')), findsOneWidget);
        expect(find.text(state.t('systems_erased')), findsOneWidget);
        expect(
          find.text(
            isolateLtr(
              'Arch Linux (btrfs, @home)',
              rtl: locale.languageCode == 'ar',
            ),
          ),
          findsOneWidget,
        );
        await _tick(t, 'summary-erase-check');
        _expectFits(
          t,
          keys: const [
            'summary-erase-check',
            'summary-erased',
            'summary-nothing-written',
          ],
        );
      }, skip: !realFontsInstalled);

      testWidgets('full disk, changed note ($tag)', (t) async {
        await loadRealFonts();
        final state = await _full(
          t,
          locale,
          chrome,
          systems: [
            scanOf(_five()),
            scanOf(_five(), fingerprint: 'cd'),
          ],
        );
        await chooseMethod(t, 'full');
        await _tick(t, 'summary-erase-check');
        await _flowOf(t).probeSystems();
        await t.pumpAndSettle();
        expect(find.text(state.t('summary_changed_note')), findsOneWidget);
        await _tick(t, 'summary-erase-check');
        _expectFits(
          t,
          keys: const [
            'summary-changed-note',
            'summary-erase-check',
            'summary-erased',
          ],
        );
      }, skip: !realFontsInstalled);

      testWidgets('full disk, disk gone note ($tag)', (t) async {
        await loadRealFonts();
        final state = await _full(
          t,
          locale,
          chrome,
          probeSize: 65,
          listings: 2,
        );
        await chooseMethod(t, 'full');
        await _tick(t, 'summary-erase-check');
        await t.tap(summaryAction);
        await t.pumpAndSettle();
        expect(find.text(state.t('summary_disk_gone_note')), findsOneWidget);
        _expectFits(
          t,
          keys: const [
            'summary-changed-note',
            'summary-erase-check',
            'summary-erased',
          ],
        );
      }, skip: !realFontsInstalled);

      testWidgets('full disk, live disk block ($tag)', (t) async {
        await loadRealFonts();
        final state = await _full(t, locale, chrome);
        await chooseMethod(t, 'full');
        state.selectedDiskDetails = {
          ...state.selectedDiskDetails!,
          'isLive': true,
        };
        state.notifyListeners();
        await t.pumpAndSettle();
        expect(find.text(state.t('disk_live_target_body')), findsOneWidget);
        _expectFits(t, keys: const ['summary-live', 'summary-erased']);
      }, skip: !realFontsInstalled);

      testWidgets('shrink: intro, lines, backup tick ($tag)', (t) async {
        await loadRealFonts();
        final state = await pumpDiskStep(
          t,
          helper: sp.Probe(recovery: true),
          size: _view,
          locale: locale,
          chrome: chrome,
        );
        await chooseMethod(t, 'shrink');
        // The single row goes straight to the size question: Devam makes
        // the plan, the next Devam opens the Summary.
        await t.tap(primary);
        await t.pumpAndSettle();
        await t.tap(primary);
        await t.pumpAndSettle();
        expect(find.byKey(const ValueKey('summary-intro')), findsOneWidget);
        await _tick(t, 'shrink-backup-check');
        expect(state.t('summary_q_title'), isNotEmpty);
        _expectFits(
          t,
          keys: const [
            'summary-intro',
            'shrink-backup-check',
            'summary-nothing-written',
          ],
        );
      }, skip: !realFontsInstalled);

      testWidgets('replace: intro, lines, tick ($tag)', (t) async {
        await loadRealFonts();
        await pumpDiskStep(
          t,
          helper: rp.Probe(),
          size: _view,
          locale: locale,
          chrome: chrome,
        );
        await chooseMethod(t, 'replace');
        await t.tap(find.byKey(const ValueKey('replace-row-2')));
        await t.pumpAndSettle();
        await t.tap(primary);
        await t.pumpAndSettle();
        expect(find.byKey(const ValueKey('summary-intro')), findsOneWidget);
        await _tick(t, 'replace-confirm-check');
        _expectFits(
          t,
          keys: const [
            'summary-intro',
            'replace-confirm-check',
            'summary-nothing-written',
          ],
        );
      }, skip: !realFontsInstalled);

      testWidgets('manual: formatted kept partition, erase tick ($tag)', (
        t,
      ) async {
        await loadRealFonts();
        final probe = mp.Probe()..value = mp.existingSnapshot();
        await pumpDiskStep(
          t,
          helper: probe,
          size: _view,
          locale: locale,
          chrome: chrome,
        );
        await chooseMethod(t, 'manual');
        await t.tap(find.byType(CheckboxListTile));
        await t.pumpAndSettle();
        await t.tap(primary);
        await t.pumpAndSettle();
        await _tick(t, 'summary-erase-check');
        _expectFits(
          t,
          keys: const ['summary-erase-check', 'summary-nothing-written'],
        );
      }, skip: !realFontsInstalled);

      testWidgets('free space: no tick ($tag)', (t) async {
        await loadRealFonts();
        final client = MethodClient()..freeValue = oneGapSnapshot();
        await pumpDiskStep(
          t,
          helper: client,
          size: _view,
          locale: locale,
          chrome: chrome,
        );
        await chooseMethod(t, 'free_space');
        _expectFits(t, keys: const ['summary-nothing-written']);
      }, skip: !realFontsInstalled);
    }
  }
}
