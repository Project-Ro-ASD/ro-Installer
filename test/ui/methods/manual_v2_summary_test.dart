import 'dart:convert';
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:ro_installer/l10n/installer_translation_catalog.dart';
import 'package:ro_installer/models/manual_v2_selection.dart';
import 'package:ro_installer/models/manual_v2_validation.dart';
import 'package:ro_installer/state/installer_state.dart';
import 'package:ro_installer/ui/flow/manual_v2_draft.dart';
import 'package:ro_installer/ui/flow/manual_v2_lines.dart';
import 'package:ro_installer/ui/flow/summary_view.dart';
import 'package:ro_installer/ui/tokens.dart';

import 'manual_v2_harness.dart';

/// Task 9: the Summary lists every operation of a manual v2 plan, line by
/// line; deletes, formats and shrinks are red; all in 12 languages.
void main() {
  late InstallerTranslationCatalog catalog;
  setUpAll(() async {
    catalog = await InstallerTranslationCatalog.loadBundled();
  });

  InstallerState stateOf(String lang) => InstallerState(translations: catalog)
    ..selectedLanguage = lang
    ..selectedDisk = '/dev/vda';

  ManualV2Selection plan(
    ManualV2Draft d, {
    List<Map<String, dynamic>>? erased,
  }) {
    final built = d.build();
    expect(built.error, isNull);
    final s = ManualV2Selection(built.plan!);
    s.validation = ManualV2Validation.fromHelper(
      s.plan.intentJson,
      erased ?? const [],
      s.plan,
      eraseSystems: erased != null && erased.isNotEmpty,
    );
    return s;
  }

  test('every operation has its own line and the risky ones are red', () {
    final d = linuxDraft();
    d.delete(d.byNumber(2)!);
    d.fillRecommended();
    // The suggestion starts over; shrink the old home by hand afterwards.
    final home = d.byNumber(3)!..mount = '/home';
    d.normalise(home);
    d.setSize(home, 100 * 1024);
    final selection = plan(
      d,
      erased: [
        {'number': 2, 'kind': 'linux'},
      ],
    );
    final lines = manualV2Lines(stateOf('en'), selection);
    SummaryTone toneOf(String contains) =>
        lines.firstWhere((l) => l.text.contains(contains)).tone;
    expect(toneOf('Delete /dev/vda2'), SummaryTone.erase);
    expect(toneOf('Shrink /dev/vda3'), SummaryTone.erase);
    expect(toneOf('Create /dev/vda'), SummaryTone.ro);
    expect(toneOf('Keep /dev/vda1'), SummaryTone.keep);
    expect(toneOf('Linux system on /dev/vda2'), SummaryTone.erase);
    expect(manualV2Risky(selection), isTrue);
    // Growing is information, not red.
    final grown = linuxDraft();
    grown.delete(grown.byNumber(4)!);
    for (final (n, m) in [(1, '/boot/efi'), (2, '/'), (3, '/home')]) {
      grown.byNumber(n)!.mount = m;
      grown.normalise(grown.byNumber(n)!);
    }
    grown.setSize(grown.byNumber(3)!, 152 * 1024);
    final gs = ManualV2Selection(grown.build().plan!);
    expect(
      manualV2Lines(
        stateOf('en'),
        gs,
      ).firstWhere((l) => l.text.contains('Grow')).tone,
      SummaryTone.info,
    );
  });

  test('a new table and a format are listed and red', () {
    final d = windowsDraft()..wipe();
    d.fillRecommended();
    final lines = manualV2Lines(stateOf('en'), plan(d));
    expect(lines[1].tone, SummaryTone.erase);
    expect(lines[1].text, contains('new partition table'));
    expect(lines.where((l) => l.text.startsWith('Erased: /dev/vda')).length, 3);
    final f = linuxDraft();
    f.byNumber(1)!
      ..mount = '/boot/efi'
      ..format = true;
    f.normalise(f.byNumber(1)!);
    f.byNumber(2)!
      ..mount = '/'
      ..format = true;
    f.normalise(f.byNumber(2)!);
    final fl = manualV2Lines(stateOf('en'), plan(f));
    final formats = fl.where((l) => l.text.startsWith('Format')).toList();
    expect(formats.length, 2);
    expect(formats.every((l) => l.tone == SummaryTone.erase), isTrue);
  });

  test('encrypted systems are listed too', () {
    final d = windowsDraft();
    d.delete(d.byNumber(3)!);
    d.fillRecommended();
    final lines = manualV2Lines(
      stateOf('en'),
      plan(
        d,
        erased: [
          {'number': 3, 'kind': 'encrypted'},
        ],
      ),
    );
    expect(lines.last.text, contains('encrypted partition'));
    expect(lines.last.tone, SummaryTone.erase);
  });

  testWidgets('the Summary draws delete, format and shrink lines in red', (
    tester,
  ) async {
    final probe = V2Probe(value: linuxDisk());
    final state = await showManual(
      tester,
      probe,
      viewport: const Size(1600, 1400),
    );
    await selectRow(tester, 2);
    await tapKey(tester, 'm2-delete');
    await fill(tester);
    await devam(tester);
    final del = state.t('m2_sum_delete', {
      'part': '/dev/vda2',
      'size': '80.0 GB',
      'name': ' “old root”',
    });
    final red = tester
        .widgetList<Text>(find.byType(Text))
        .where((t) => (t.data ?? '').startsWith(del))
        .toList();
    expect(red, hasLength(1));
    expect(red.single.style!.color, RoColors.danger);
    final keep = tester
        .widgetList<Text>(find.byType(Text))
        .where((t) => (t.data ?? '').startsWith('Keep /dev/vda1'));
    expect(keep.single.style!.color, RoColors.text);
  });

  test('all new texts exist in 12 languages with the same placeholders', () {
    final en =
        jsonDecode(File('assets/i18n/en.json').readAsStringSync())
            as Map<String, dynamic>;
    final keys = en.keys.where((k) => k.startsWith('m2_')).toList();
    expect(keys.length, greaterThan(150));
    final ph = RegExp(r'\{([A-Za-z0-9_]+)\}');
    for (final locale in catalog.locales.map((l) => l.code)) {
      final t =
          jsonDecode(File('assets/i18n/$locale.json').readAsStringSync())
              as Map<String, dynamic>;
      for (final k in keys) {
        expect(t[k], isA<String>(), reason: '$locale $k');
        expect((t[k] as String).trim(), isNotEmpty, reason: '$locale $k');
        expect(
          ph.allMatches(t[k] as String).map((m) => m[1]).toSet(),
          ph.allMatches(en[k] as String).map((m) => m[1]).toSet(),
          reason: '$locale $k',
        );
        if (locale != 'en' && (en[k] as String).length > 25) {
          expect(t[k], isNot(en[k]), reason: '$locale $k is translated');
        }
      }
    }
  });

  test('the new texts address the user informally', () {
    final formal = {
      'de': RegExp(
        r'\b(Ihnen|Ihrem|Ihren|Ihrer)\b|\bSie (können|müssen|sollten|möchten|wollen|haben|sind)\b',
      ),
      'es': RegExp(r'\b(usted|ustedes)\b', caseSensitive: false),
      'fr': RegExp(r'\b(vous|votre|vos)\b', caseSensitive: false),
      'tr': RegExp(r'(sınız|siniz|sunuz|sünüz)\b'),
    };
    for (final MapEntry(key: locale, value: pattern) in formal.entries) {
      final t =
          jsonDecode(File('assets/i18n/$locale.json').readAsStringSync())
              as Map<String, dynamic>;
      for (final MapEntry(key: k, value: v) in t.entries) {
        if (!k.startsWith('m2_')) continue;
        expect(pattern.hasMatch(v as String), isFalse, reason: '$locale $k');
      }
    }
  });
}
