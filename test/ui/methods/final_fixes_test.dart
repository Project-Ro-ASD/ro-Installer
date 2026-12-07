import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:ro_installer/models/gpt_disk_snapshot.dart';
import 'package:ro_installer/services/helper_client.dart';
import 'package:ro_installer/state/installer_state.dart';
import 'package:ro_installer/ui/controls/morph_button.dart';
import 'package:ro_installer/ui/disk/disk_layout.dart';
import 'package:ro_installer/ui/disk/layout_marks.dart';
import 'package:ro_installer/ui/rehber/rehber_option.dart';
import 'package:ro_installer/ui/ring/ring.dart';
import 'package:ro_installer/ui/tokens.dart';

import 'harness.dart';
import 'replace_port_test.dart' show Probe;
import 'replace_port_test.dart' as rp;
import 'shrink_port_test.dart' as sp;

const _methods = ['shrink', 'full', 'free_space', 'replace', 'manual'];
const _lastGap = 356515840; // start sector of the fixture's larger gap

/// The fixture disk with no partitions at all.
GptDiskSnapshot emptySnapshot() {
  final json = snapshotJson();
  json['partitions'] = <Object>[];
  return GptDiskSnapshot.fromJson(json);
}

bool _selected(WidgetTester t, String method) =>
    t.widget<RehberOption>(find.byKey(ValueKey('method-$method'))).selected;

bool _devam(WidgetTester t) =>
    t.widget<RoMorphButton>(primary).onPressed != null;

Finder get _back => find.byKey(const ValueKey('rehber-back'));

bool _backEnabled(WidgetTester t) =>
    t.widget<TextButton>(_back).onPressed != null;

/// Whether the answer row [i] takes taps (a disabled one has no detector).
bool _answerEnabled(WidgetTester t, int i) => find
    .descendant(
      of: find.byKey(ValueKey('rehber-answer-$i')),
      matching: find.byType(GestureDetector),
    )
    .evaluate()
    .isNotEmpty;

/// [snapshot] without its partitions: what an outdated layout read saw.
GptDiskSnapshot _bare(GptDiskSnapshot snapshot) {
  final json = snapshot.json;
  json['partitions'] = <Object>[];
  return GptDiskSnapshot.fromJson(json);
}

/// The replace fake whose first read (the layout under the disk question)
/// saw an empty disk; the replace scan reads the real one.
class _StaleReplace extends rp.Probe {
  int reads = 0;
  @override
  Future<GptDiskSnapshot> probeFreeSpace(String disk) async =>
      reads++ == 0 ? _bare(snapshot) : super.probeFreeSpace(disk);
}

class _StaleShrink extends sp.Probe {
  int reads = 0;
  @override
  Future<GptDiskSnapshot> probeFreeSpace(String disk) async =>
      reads++ == 0 ? _bare(snapshot) : super.probeFreeSpace(disk);
}

List<double> _values(WidgetTester t) => [
  for (final s in t.widget<RoRing>(find.byType(RoRing)).segments) s.value,
];

Finder get _methodQuestion => find.byKey(const ValueKey('disk-method'));

void main() {
  group('method preselection', () {
    testWidgets('a disk with a system shows no method picked', (t) async {
      final client = MethodClient(
        systems: [
          scanOf([systemJson('windows', 'Windows Boot Manager', '/dev/vda')]),
        ],
      );
      await pumpDiskStep(t, helper: client, size: const Size(1600, 1400));
      await openMethods(t);
      for (final m in _methods) {
        expect(_selected(t, m), isFalse, reason: m);
      }
      expect(_devam(t), isFalse);
      await t.sendKeyEvent(LogicalKeyboardKey.enter);
      await t.pumpAndSettle();
      expect(_methodQuestion, findsOneWidget);
      expect(find.byType(Dialog), findsNothing);
      expect(client.probePaths, isEmpty);

      await pickMethod(t, 'full');
      expect(_selected(t, 'full'), isTrue);
      expect(_devam(t), isTrue);
    });

    testWidgets('a disk with partitions and no system shows no method '
        'picked', (t) async {
      await pumpDiskStep(
        t,
        helper: MethodClient(),
        size: const Size(1600, 1400),
      );
      await openMethods(t);
      for (final m in _methods) {
        expect(_selected(t, m), isFalse, reason: m);
      }
      expect(_devam(t), isFalse);
    });

    testWidgets('an empty disk shows "full" picked', (t) async {
      final client = MethodClient()..freeValue = emptySnapshot();
      await pumpDiskStep(t, helper: client, size: const Size(1600, 1400));
      await openMethods(t);
      expect(_selected(t, 'full'), isTrue);
      expect(_devam(t), isTrue);
    });

    testWidgets('a layout still loading is not known empty', (t) async {
      final client = MethodClient()
        ..freePending = Completer<GptDiskSnapshot>().future;
      await pumpDiskStep(t, helper: client, size: const Size(1600, 1400));
      await openMethods(t);
      for (final m in _methods) {
        expect(_selected(t, m), isFalse, reason: m);
      }
      expect(_devam(t), isFalse);
    });

    testWidgets('going back to the disk question resets the pick', (t) async {
      await pumpDiskStep(
        t,
        helper: MethodClient(),
        size: const Size(1600, 1400),
      );
      await openMethods(t);
      await pickMethod(t, 'replace');
      expect(_devam(t), isTrue);
      await t.tap(_back);
      await t.pumpAndSettle();
      await openMethods(t);
      for (final m in _methods) {
        expect(_selected(t, m), isFalse, reason: m);
      }
      expect(_devam(t), isFalse);
    });
  });

  testWidgets('while a replace validation runs nothing jumps', (t) async {
    final probe = Probe()..hold = Completer<void>();
    final state = await pumpDiskStep(
      t,
      helper: probe,
      size: const Size(1600, 1400),
    );
    await chooseMethod(t, 'replace');
    final question = find.byKey(const ValueKey('disk-replacePartition'));
    expect(question, findsOneWidget);
    final answers = find
        .byWidgetPredicate(
          (w) =>
              w.key is ValueKey<String> &&
              (w.key! as ValueKey<String>).value.startsWith('rehber-answer-'),
        )
        .evaluate()
        .length;
    expect(answers, 3);
    await t.tap(find.byKey(const ValueKey('replace-row-2')));
    await t.pump();
    await t.pump();
    expect(probe.calls, contains('validate:2'));
    expect(_backEnabled(t), isFalse);
    for (var i = 0; i < answers; i++) {
      expect(_answerEnabled(t, i), isFalse, reason: 'answer $i');
    }
    await t.sendKeyEvent(LogicalKeyboardKey.escape);
    await t.pump();
    expect(question, findsOneWidget);

    probe.hold!.complete();
    await t.pumpAndSettle();
    expect(state.selectedReplacePlan, isNotNull);
    expect(_backEnabled(t), isTrue);
    for (var i = 0; i < answers; i++) {
      expect(_answerEnabled(t, i), isTrue, reason: 'answer $i');
    }
  });

  group('systems block', () {
    testWidgets('a failed systems scan is shown as a warning', (t) async {
      final state = await pumpDiskStep(
        t,
        helper: MethodClient(systems: [const HelperException('INTERNAL')]),
        size: const Size(1600, 1400),
      );
      await openMethods(t);
      final text = t.widget<Text>(find.text(state.t('systems_probe_failed')));
      expect(text.style?.color, RoColors.warn);
    });

    testWidgets('"Yeniden tara" waits for a running Devam scan', (t) async {
      final client = MethodClient();
      final state = await pumpDiskStep(
        t,
        helper: client,
        size: const Size(1600, 1400),
      );
      await openMethods(t);
      await pickMethod(t, 'free_space');
      final read = Completer<GptDiskSnapshot>();
      client.freePending = read.future;
      await t.tap(primary);
      await t.pump();
      final rescan = find.widgetWithText(TextButton, state.t('systems_rescan'));
      expect(t.widget<TextButton>(rescan).onPressed, isNull);
      client.freePending = null;
      read.complete(client.freeValue);
      await t.pumpAndSettle();
      // The scan found two gaps: the free-space question is open now.
      expect(find.byKey(const ValueKey('disk-freeSpace')), findsOneWidget);
    });
  });

  testWidgets('the largest free gap is preselected', (t) async {
    final state = await pumpDiskStep(
      t,
      helper: MethodClient(),
      size: const Size(1600, 1400),
    );
    await chooseMethod(t, 'free_space');
    expect(find.byKey(const ValueKey('disk-freeSpace')), findsOneWidget);
    expect(state.selectedFreeSpacePlan!.selectedExtent.startSector, _lastGap);
  });

  group('a method changed under a sub-question', () {
    testWidgets('replace: back to the method question', (t) async {
      final state = await pumpDiskStep(
        t,
        helper: Probe(),
        size: const Size(1600, 1400),
      );
      await chooseMethod(t, 'replace');
      expect(
        find.byKey(const ValueKey('disk-replacePartition')),
        findsOneWidget,
      );
      state.updatePartitionMethod('full');
      await t.pumpAndSettle();
      expect(_methodQuestion, findsOneWidget);
      expect(_devam(t), isFalse);
    });

    testWidgets('free space: back to the method question', (t) async {
      final client = MethodClient();
      final state = await pumpDiskStep(
        t,
        helper: client,
        size: const Size(1600, 1400),
      );
      await chooseMethod(t, 'free_space');
      expect(find.byKey(const ValueKey('disk-freeSpace')), findsOneWidget);
      state.updatePartitionMethod('full');
      // Devam on the open question must not confirm the full-disk method.
      if (_devam(t)) {
        await t.tap(primary);
      }
      await t.pumpAndSettle();
      expect(_methodQuestion, findsOneWidget);
      expect(client.probePaths, isEmpty);
      expect(find.byType(Dialog), findsNothing);
    });
  });

  group('rings draw the disk the question read', () {
    testWidgets('replace', (t) async {
      final probe = _StaleReplace();
      await pumpDiskStep(t, helper: probe, size: const Size(1600, 1400));
      await chooseMethod(t, 'replace');
      expect(
        find.byKey(const ValueKey('disk-replacePartition')),
        findsOneWidget,
      );
      final fresh = paintLayout(
        DiskLayout.fromSnapshot(probe.snapshot),
        const [],
      ).segments.map((s) => s.value).toList();
      expect(fresh.length, greaterThan(1));
      expect(_values(t), fresh);
    });

    testWidgets('shrink', (t) async {
      final probe = _StaleShrink();
      await pumpDiskStep(t, helper: probe, size: const Size(1600, 1400));
      await chooseMethod(t, 'shrink');
      expect(
        find.byKey(const ValueKey('disk-shrinkPartition')),
        findsOneWidget,
      );
      final fresh = paintLayout(
        DiskLayout.fromSnapshot(probe.snapshot),
        const [],
      ).segments.map((s) => s.value).toList();
      expect(fresh.length, greaterThan(1));
      expect(_values(t), fresh);
    });
  });
}
