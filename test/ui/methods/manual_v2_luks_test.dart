import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:ro_installer/l10n/installer_translation_catalog.dart';
import 'package:ro_installer/models/manual_v2_luks.dart';
import 'package:ro_installer/models/manual_v2_selection.dart';
import 'package:ro_installer/state/installer_state.dart';
import 'package:ro_installer/ui/flow/manual_v2_draft.dart';
import 'package:ro_installer/ui/flow/manual_v2_flow.dart';
import 'package:ro_installer/ui/flow/manual_v2_lines.dart';
import 'package:ro_installer/ui/flow/summary_view.dart';

import '../real_fonts.dart';
import 'manual_v2_harness.dart';

/// Phase 2a / F: LUKS encryption in the edit sheet, the passphrase fields,
/// the requirement lines and the Summary.
void main() {
  const secret = 'Correct-Horse 42';

  /// "Öneri ile doldur" on the Windows disk: ESP 1 kept, /boot row 4, root 5.
  Future<InstallerState> rootSheet(
    WidgetTester tester, {
    String? locale,
  }) async {
    final state = await showManual(tester, V2Probe(), locale: locale);
    await fill(tester);
    await selectRow(tester, 5);
    await openEdit(tester);
    return state;
  }

  tearDown(() => ManualV2Flow.luksEnabled = manualV2LuksImplemented);

  testWidgets('this build has no LUKS: the toggle is there, disabled, and '
      'says it is being tested', (tester) async {
    expect(manualV2LuksImplemented, isFalse);
    final state = await rootSheet(tester);
    expect(key('m2-encrypt'), findsOneWidget);
    await tapKey(tester, 'm2-encrypt');
    expect(
      tester.widget<Text>(key('m2-encrypt-help')).data,
      state.t('m2_panel_encrypt_off'),
    );
    await saveSheet(tester);
    expect(
      state.selectedManualV2!.plan.partitions.any((p) => p.encrypt),
      isFalse,
    );
    expect(key('m2-luks'), findsNothing);
  });

  testWidgets('with LUKS: ticking encrypt asks for the passphrase twice; the '
      'plan is published only with a valid one, which never shows', (
    tester,
  ) async {
    ManualV2Flow.luksEnabled = true;
    final state = await rootSheet(tester);
    expect(
      tester.widget<Text>(key('m2-encrypt-help')).data,
      state.t('m2_panel_encrypt_help'),
    );
    expect(key('m2-encrypt-old'), findsNothing);
    await tapKey(tester, 'm2-encrypt');
    // Review 7: the old content is not wiped by encrypting.
    expect(
      tester
          .widget<Text>(
            find.descendant(
              of: key('m2-encrypt-old'),
              matching: find.byType(Text),
            ),
          )
          .data,
      state.t('m2_panel_encrypt_old'),
    );
    await saveSheet(tester);
    expect(key('m2-luks'), findsOneWidget);
    expect(key('m2-luks-layout'), findsOneWidget);
    expect(key('m2-req-m2_req_luks_ok'), findsOneWidget);
    expect(key('m2-req-m2_req_luks_pass_err'), findsOneWidget);
    expect(
      state.selectedManualV2,
      isNull,
      reason: 'nothing is published without a passphrase',
    );
    await tester.enterText(key('m2-luks-pass'), secret);
    await tester.pumpAndSettle();
    expect(key('m2-req-m2_req_luks_match_err'), findsOneWidget);
    await tester.enterText(key('m2-luks-pass2'), secret);
    await tester.pumpAndSettle();
    expect(key('m2-req-m2_req_luks_match_err'), findsNothing);
    expect(key('m2-req-m2_req_luks_pass_err'), findsNothing);
    final selection = state.selectedManualV2!;
    expect(
      [
        for (final p in selection.plan.partitions)
          if (p.encrypt) p.mountPoint,
      ],
      ['/'],
    );
    expect(selection.passphrase, isNotNull);
    expect(selection.passphrase.toString(), isNot(contains(secret)));
    expect(selection.plan.request.json.toString(), isNot(contains(secret)));
    // The fields are obscured: no widget shows the passphrase as text.
    expect(
      find.byWidgetPredicate(
        (w) =>
            w is Text && (w.data ?? '').contains(secret) ||
            w is RichText && w.text.toPlainText().contains(secret),
      ),
      findsNothing,
    );
    expect(tester.widget<TextField>(key('m2-luks-pass')).obscureText, isTrue);
    // Another edit publishes a new selection; the old buffer is zeroed.
    await tester.enterText(key('m2-luks-pass2'), '${secret}x');
    await tester.enterText(key('m2-luks-pass'), '${secret}x');
    await tester.pumpAndSettle();
    expect(selection.passphrase!.disposed, isTrue);
    expect(state.selectedManualV2!.passphrase!.disposed, isFalse);
    // Review 3: a blocked edit publishes nothing and zeroes the last buffer.
    final last = state.selectedManualV2!;
    await tester.enterText(key('m2-luks-pass2'), 'different-one');
    await tester.pumpAndSettle();
    expect(state.selectedManualV2, isNull);
    expect(last.passphrase!.disposed, isTrue);
  });

  testWidgets('an encrypted root without /boot blocks (both languages refuse '
      'encrypt_boot)', (tester) async {
    ManualV2Flow.luksEnabled = true;
    final state = await rootSheet(tester);
    await tapKey(tester, 'm2-encrypt');
    await saveSheet(tester);
    await tester.enterText(key('m2-luks-pass'), secret);
    await tester.enterText(key('m2-luks-pass2'), secret);
    await tester.pumpAndSettle();
    expect(key('m2-req-m2_req_luks_boot_err'), findsNothing);
    await selectRow(tester, 4); // the /boot row of the suggestion
    await openEdit(tester);
    await tapKey(tester, 'm2-mount-none');
    await saveSheet(tester);
    expect(key('m2-req-m2_req_luks_boot_err'), findsOneWidget);
    expect(reqText(tester, 'm2_req_luks_boot_err'), isNotEmpty);
    expect(state.selectedManualV2, isNull);
  });

  for (final locale in v2Locales) {
    testWidgets('$locale: the encryption toggle and the passphrase card fit', (
      tester,
    ) async {
      await loadRealFonts();
      ManualV2Flow.luksEnabled = true;
      await rootSheet(tester, locale: locale);
      await tapKey(tester, 'm2-encrypt');
      await saveSheet(tester);
      await tester.ensureVisible(key('m2-luks'));
      await tester.pumpAndSettle();
      expect(tester.takeException(), isNull);
      expect(key('m2-luks-show'), findsOneWidget);
    });
  }

  group('Summary', () {
    late InstallerTranslationCatalog catalog;
    setUpAll(() async {
      catalog = await InstallerTranslationCatalog.loadBundled();
    });

    test('one line names the encrypted mount points in every language', () {
      final s = windowsDisk();
      final d = ManualV2Draft(
        snapshot: s,
        candidates: candidatesFor(s, {1: 'vfat', 3: 'ntfs'}),
        luksEnabled: true,
      )..fillRecommended();
      d.parts.firstWhere((p) => p.mount == '/').encrypt = true;
      final selection = ManualV2Selection(d.build().plan!)
        ..passphrase = LuksPassphrase.fromText(secret);
      for (final lang in v2Locales) {
        final state = InstallerState(translations: catalog)
          ..selectedLanguage = lang
          ..selectedDisk = '/dev/vda';
        final lines = manualV2Lines(state, selection);
        final line = lines.singleWhere(
          (l) => l.text == state.t('m2_sum_luks', {'mounts': '/'}),
        );
        expect(line.tone, SummaryTone.ro, reason: lang);
        expect(state.t('m2_sum_luks'), isNot('m2_sum_luks'));
        expect(lines.any((l) => l.text.contains(secret)), isFalse);
      }
      final plain = ManualV2Selection(
        (ManualV2Draft(
          snapshot: s,
          luksEnabled: true,
        )..fillRecommended()).build().plan!,
      );
      final state = InstallerState(translations: catalog)
        ..selectedLanguage = 'en'
        ..selectedDisk = '/dev/vda';
      expect(
        manualV2Lines(state, plain).where((l) => l.text.contains('LUKS')),
        isEmpty,
      );
    });
  });
}
