import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:ro_installer/services/install_stages/manual_v2_execution.dart';
import 'package:ro_installer/state/installer_state.dart';
import 'package:ro_installer/ui/methods/method_question.dart';

import 'harness.dart';

void main() {
  test('the default build has the manual v2 install gate off', () {
    // If this flips, the gate below must be re-read: the option follows it.
    expect(manualV2MountingImplemented, isFalse);
  });

  testWidgets('Elle bölümleme is dimmed and only explained while the gate '
      'is off', (tester) async {
    final wasShown = showManualMethod;
    showManualMethod = manualV2MountingImplemented;
    addTearDown(() => showManualMethod = wasShown);
    final state = await pumpDiskStep(
      tester,
      helper: MethodClient(),
      size: const Size(1600, 1400),
    );
    await openMethods(tester);
    for (final m in const ['shrink', 'full', 'free_space', 'replace']) {
      expect(find.byKey(ValueKey('method-$m')), findsOneWidget, reason: m);
    }
    expect(find.byKey(const ValueKey('method-manual')), findsOneWidget);
    expect(find.text(state.t('method_manual_soon_sub')), findsOneWidget);
    await tester.tap(find.byKey(const ValueKey('method-manual')));
    await tester.pumpAndSettle();
    expect(
      find.byKey(const ValueKey('method-manual-soon-dialog')),
      findsOneWidget,
    );
    expect(find.text(state.t('method_manual_soon_body')), findsOneWidget);
    expect(state.partitionMethod, isNot('manual'));
    await tester.tap(find.text(state.t('close')));
    await tester.pumpAndSettle();
    expect(
      find.byKey(const ValueKey('method-manual-soon-dialog')),
      findsNothing,
    );
    expect(state.partitionMethod, isNot('manual'));
    await tester.pumpWidget(const SizedBox.shrink());
    state.dispose();
  });

  testWidgets('Elle bölümleme shows when the gate is on', (tester) async {
    final wasShown = showManualMethod;
    showManualMethod = true;
    addTearDown(() => showManualMethod = wasShown);
    final state = await pumpDiskStep(
      tester,
      helper: MethodClient(),
      size: const Size(1600, 1400),
    );
    await openMethods(tester);
    expect(find.byKey(const ValueKey('method-manual')), findsOneWidget);
    expect(find.text(state.t('method_manual_soon_sub')), findsNothing);
    await tester.pumpWidget(const SizedBox.shrink());
    state.dispose();
  });
}
