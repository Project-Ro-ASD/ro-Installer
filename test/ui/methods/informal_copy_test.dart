import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';

Map<String, dynamic> _strings(String locale) =>
    jsonDecode(File('assets/i18n/$locale.json').readAsStringSync())
        as Map<String, dynamic>;

void main() {
  // Texts shown on the Rehber screens address the user informally.
  test('Rehber texts use the informal address', () {
    final formal = <(String, String, Pattern)>[
      ('de', 'disk_tone_host_subtitle', RegExp(r'\bSie\b')),
      ('tr', 'disk_tone_host_subtitle', RegExp(r'(ın|in|un|ün)\.?$')),
      ('es', 'shrink_chkdsk_note', RegExp(r'\bsu disco\b')),
    ];
    for (final (locale, key, pattern) in formal) {
      final text = _strings(locale)[key] as String;
      expect(text, isNot(contains(pattern)), reason: '$locale $key: $text');
    }
  });

  // Every text the Summary shows (its lines, the approval texts it reuses,
  // the ticks and the notes) addresses the user informally in all 12
  // languages: no "Sie", "vous", "usted", "Вы", "您", "-nız"...
  const summaryKeys = [
    'summary_q_title',
    'summary_erase_check',
    'summary_erase_check_manual',
    'summary_nothing_written',
    'summary_full_intro',
    'summary_full_intro_safe',
    'summary_changed_note',
    'summary_disk_gone_note',
    'summary_action_erase',
    'summary_action_install',
    'disk_live_target_body',
    'disk_safe_confirm_body',
    'disk_danger_confirm_body',
    'disk_full_plan_summary',
    'disk_free_space_confirm_body',
    'replace_confirm_body',
    'shrink_confirm_body',
    'systems_erased',
    'shrink_backup_check',
    'replace_confirm_check',
    'manual_install',
    'replace_install',
    'shrink_install',
    'manual_esp_warning',
    'manual_root_warning',
    // The install screen (Phase 4).
    'install_step_title',
    'install_do_not_power_off',
    'install_success_title',
    'install_failed_title',
    'install_failed_at',
    'install_failed_hint',
    'install_untouched',
    'install_ready_reboot_status',
    'install_failed_log_hint',
    'install_copy_all',
    'install_restart',
  ];
  final formalMarkers = <String, RegExp>{
    'tr': RegExp(r'(nız|niz|nuz|nüz|sunuz|siniz|sünüz|sınız)\b|\bsizin\b'),
    'de': RegExp(r'\bSie\b|\bIhr(e|en|em|er|es)?\b|\bIhnen\b'),
    'es': RegExp(
      r'\busted(es)?\b|\bsus? (disco|unidad)|¿Desea\b|¿Confirma\b|¿Quiere\b',
      caseSensitive: false,
    ),
    'fr': RegExp(
      r'\b(vous|vos|votre|voulez|confirmez)\b',
      caseSensitive: false,
    ),
    'it': RegExp(r'\b(Lei|Suo|Sua|Suoi|Sue|Desidera|Vuole)\b'),
    'pt_BR': RegExp(r'\bsenhor|\bvocês\b', caseSensitive: false),
    'ru': RegExp(
      r'(?<!\p{L})(вы|вас|вам|вами|ваш\p{L}*|хотите)(?!\p{L})',
      caseSensitive: false,
      unicode: true,
    ),
    'zh_CN': RegExp('您'),
    'fa': RegExp('شما|کنید|خواهید|بدهید'),
    'ja': RegExp('あなた|お客様'),
    'ar': RegExp('حضرتك'),
  };

  test('Summary texts exist in all 12 languages', () {
    final locales =
        (jsonDecode(File('assets/i18n/locales.json').readAsStringSync())
                as List)
            .length;
    expect(locales, greaterThanOrEqualTo(12));
    for (final locale in [...formalMarkers.keys, 'en']) {
      final strings = _strings(locale);
      for (final key in summaryKeys) {
        expect(strings[key], isA<String>(), reason: '$locale $key');
        expect((strings[key] as String).trim(), isNotEmpty);
      }
    }
  });

  for (final entry in formalMarkers.entries) {
    test('Summary texts are informal in ${entry.key}', () {
      final strings = _strings(entry.key);
      for (final key in summaryKeys) {
        final text = strings[key] as String;
        expect(text, isNot(contains(entry.value)), reason: '${entry.key} $key');
      }
    });
  }
  test('Turkish and Japanese questions use the plain forms', () {
    expect(_strings('tr')['disk_danger_confirm_body'], contains('musun?'));
    expect(_strings('tr')['disk_safe_confirm_body'], contains('musun?'));
    expect(_strings('ja')['disk_danger_confirm_body'], isNot(contains('行動')));
  });
}
