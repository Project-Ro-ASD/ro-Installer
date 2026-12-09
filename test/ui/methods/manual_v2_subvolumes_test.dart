import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:ro_installer/l10n/installer_translation_catalog.dart';
import 'package:ro_installer/models/manual_v2_selection.dart';
import 'package:ro_installer/state/installer_state.dart';
import 'package:ro_installer/ui/flow/manual_v2_draft.dart';
import 'package:ro_installer/ui/flow/manual_v2_lines.dart';
import 'package:ro_installer/ui/flow/summary_view.dart';

import '../real_fonts.dart';
import 'manual_v2_harness.dart';

/// Phase 2a / E: the root's Btrfs subvolume list in the edit sheet.
void main() {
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

  testWidgets('a new Btrfs root shows the standard list; edits reach the '
      'plan and warn about missing standard names', (tester) async {
    final state = await rootSheet(tester);
    expect(key('m2-subvolumes'), findsOneWidget);
    expect(key('m2-sv-reset'), findsNothing);
    expect(
      tester.widget<TextField>(key('m2-sv-name-1')).controller!.text,
      'home',
    );
    // root is fixed: no name field and no delete button.
    expect(key('m2-sv-name-0'), findsNothing);
    expect(key('m2-sv-delete-0'), findsNothing);
    await tapKey(tester, 'm2-sv-delete-1'); // home
    await tapKey(tester, 'm2-sv-add');
    await tester.enterText(key('m2-sv-name-4'), 'data');
    await tester.enterText(key('m2-sv-mount-4'), '/srv/data');
    await tester.pumpAndSettle();
    await tapKey(tester, 'm2-sv-compress-4');
    await tester.tap(find.text('zstd').last);
    await tester.pumpAndSettle();
    await tapKey(tester, 'm2-sv-add');
    await tester.enterText(key('m2-sv-name-5'), 'scratch');
    await tester.pumpAndSettle();
    expect(key('m2-sv-reset'), findsOneWidget);
    await saveSheet(tester);
    final plan = state.selectedManualV2!.plan;
    expect(
      [for (final v in plan.subvolumes!) v.json],
      [
        {'name': 'root', 'mountPoint': '/', 'compress': null},
        {'name': 'data', 'mountPoint': '/srv/data', 'compress': 'zstd'},
        {'name': 'scratch', 'mountPoint': null, 'compress': null},
        {'name': 'var_cache', 'mountPoint': '/var/cache', 'compress': null},
        {'name': 'var_log', 'mountPoint': '/var/log', 'compress': null},
        {'name': 'var_tmp', 'mountPoint': '/var/tmp', 'compress': null},
      ],
    );
    expect(key('m2-req-m2_req_subvol_warn'), findsOneWidget);
    expect(reqText(tester, 'm2_req_subvol_warn'), contains('home'));
    // Back to the standard list: nothing is sent.
    await selectRow(tester, 5);
    await openEdit(tester);
    await tapKey(tester, 'm2-sv-reset');
    await saveSheet(tester);
    expect(state.selectedManualV2!.plan.subvolumes, isNull);
    expect(key('m2-req-m2_req_subvol_warn'), findsNothing);
  });

  testWidgets('a bad row is named and blocks Save', (tester) async {
    final state = await rootSheet(tester);
    await tapKey(tester, 'm2-sv-add');
    await tester.enterText(key('m2-sv-name-5'), 'home');
    await tester.pumpAndSettle();
    expect(key('m2-sv-err-5'), findsOneWidget);
    expect(tester.widget<FilledButton>(key('m2-save')).onPressed, isNull);
    expect(
      tester.widget<Text>(key('m2-panel-msg')).data,
      state.t('m2_panel_err_subvol'),
    );
    await tester.enterText(key('m2-sv-name-5'), 'cache');
    await tester.enterText(key('m2-sv-mount-5'), '/boot');
    await tester.pumpAndSettle();
    expect(
      tester.widget<Text>(key('m2-sv-err-5')).data,
      contains(state.t('m2_sv_err_mount')),
    );
    await tester.enterText(key('m2-sv-mount-5'), '/srv/cache');
    await tester.pumpAndSettle();
    expect(key('m2-sv-err-5'), findsNothing);
    expect(tester.widget<FilledButton>(key('m2-save')).onPressed, isNotNull);
  });

  testWidgets('G/E review E2/E3: compression offers algorithms and off; a '
      'moved standard name is named and blocks Save', (tester) async {
    final state = await rootSheet(tester);
    await tapKey(tester, 'm2-sv-compress-4');
    for (final label in [
      state.t('m2_sv_compress_inherit'),
      'zstd',
      'lzo',
      'zlib',
      state.t('m2_sv_compress_none'),
    ]) {
      expect(find.text(label), findsWidgets, reason: label);
    }
    expect(find.textContaining('zstd:'), findsNothing);
    await tester.tap(find.text(state.t('m2_sv_compress_none')).last);
    await tester.pumpAndSettle();
    await tester.enterText(key('m2-sv-mount-2'), '/var/logs'); // var_log
    await tester.pumpAndSettle();
    expect(
      tester.widget<Text>(key('m2-sv-err-2')).data,
      contains(state.t('m2_sv_err_std')),
    );
    expect(tester.widget<FilledButton>(key('m2-save')).onPressed, isNull);
    await tester.enterText(key('m2-sv-mount-2'), '/var/log');
    await tester.pumpAndSettle();
    expect(key('m2-sv-err-2'), findsNothing);
    await saveSheet(tester);
    final plan = state.selectedManualV2!.plan;
    expect(
      plan.subvolumes!.firstWhere((v) => v.name == 'var_tmp').compress,
      'none',
    );
  });

  testWidgets('only a new Btrfs root has the list', (tester) async {
    await rootSheet(tester);
    await tapKey(tester, 'm2-fs-ext4');
    expect(key('m2-subvolumes'), findsNothing);
    await tapKey(tester, 'm2-fs-btrfs');
    expect(key('m2-subvolumes'), findsOneWidget);
    await tapKey(tester, 'm2-panel-close');
    await selectRow(tester, 4); // /boot
    await openEdit(tester);
    expect(key('m2-subvolumes'), findsNothing);
  });

  testWidgets('the rows are reachable with the keyboard', (tester) async {
    await rootSheet(tester);
    bool focusedIn(String k) {
      final focused = FocusManager.instance.primaryFocus?.context;
      return focused != null &&
          find
              .descendant(of: key(k), matching: find.byWidget(focused.widget))
              .evaluate()
              .isNotEmpty;
    }

    await tester.ensureVisible(key('m2-sv-mount-4'));
    await tester.pumpAndSettle();
    await tester.tap(key('m2-sv-mount-4'));
    await tester.pumpAndSettle();
    expect(focusedIn('m2-sv-mount-4'), isTrue);
    await tester.sendKeyEvent(LogicalKeyboardKey.tab);
    await tester.pumpAndSettle();
    expect(focusedIn('m2-sv-compress-4'), isTrue);
    await tester.sendKeyEvent(LogicalKeyboardKey.tab);
    await tester.pumpAndSettle();
    expect(focusedIn('m2-sv-delete-4'), isTrue);
    await tester.sendKeyEvent(LogicalKeyboardKey.enter);
    await tester.pumpAndSettle();
    expect(key('m2-sv-row-4'), findsNothing);
    expect(key('m2-sv-reset'), findsOneWidget);
  });

  for (final locale in v2Locales) {
    // The sheet is 480 px wide at every window size.
    testWidgets('$locale: the subvolume rows fit the sheet', (tester) async {
      await loadRealFonts();
      await rootSheet(tester, locale: locale);
      await tapKey(tester, 'm2-sv-add');
      await tester.enterText(key('m2-sv-name-5'), '.x');
      await tester.pumpAndSettle();
      await tester.ensureVisible(key('m2-sv-err-5'));
      await tester.pumpAndSettle();
      expect(tester.takeException(), isNull);
      expect(key('m2-sv-compress-0'), findsOneWidget);
    });
  }

  group('Summary', () {
    late InstallerTranslationCatalog catalog;
    setUpAll(() async {
      catalog = await InstallerTranslationCatalog.loadBundled();
    });

    test('an edited list is one line; the standard list none', () {
      final d = windowsDraft();
      d.fillRecommended();
      final root = d.parts.firstWhere((p) => p.mount == '/');
      final scratch = d.scratchOf(root);
      d.editSubvolumes(scratch)
        ..removeWhere((v) => v.name != 'root')
        ..add(DraftSubvolume('data', '/srv/data', 'zstd'))
        ..add(DraftSubvolume('scratch', '', null));
      d.commit(scratch);
      final selection = ManualV2Selection(d.build().plan!);
      for (final lang in v2Locales) {
        final state = InstallerState(translations: catalog)
          ..selectedLanguage = lang
          ..selectedDisk = '/dev/vda';
        final lines = manualV2Lines(
          state,
          selection,
        ).where((l) => l.text.contains('/srv/data')).toList();
        expect(lines, hasLength(1), reason: lang);
        expect(lines.single.tone, SummaryTone.ro);
        expect(
          lines.single.text,
          contains('root → /, data → /srv/data (zstd), scratch → —'),
          reason: lang,
        );
      }
      // G/E review E2: compression off is named in the reader's language.
      final cold = d.scratchOf(d.parts.firstWhere((p) => p.mount == '/'));
      d.editSubvolumes(cold).add(DraftSubvolume('cold', '/srv/cold', 'none'));
      d.commit(cold);
      final off = ManualV2Selection(d.build().plan!);
      for (final lang in v2Locales) {
        final state = InstallerState(translations: catalog)
          ..selectedLanguage = lang
          ..selectedDisk = '/dev/vda';
        final line = manualV2Lines(
          state,
          off,
        ).singleWhere((l) => l.text.contains('/srv/cold'));
        expect(
          line.text,
          contains('cold → /srv/cold (${state.t('m2_sv_compress_none')})'),
          reason: lang,
        );
        expect(state.t('m2_sv_compress_none'), isNot('m2_sv_compress_none'));
      }
      d.resetSubvolumes(d.parts.firstWhere((p) => p.mount == '/'));
      final state = InstallerState(translations: catalog)
        ..selectedLanguage = 'en'
        ..selectedDisk = '/dev/vda';
      expect(
        manualV2Lines(
          state,
          ManualV2Selection(d.build().plan!),
        ).where((l) => l.text.contains('subvolume')),
        isEmpty,
      );
    });
  });
}
