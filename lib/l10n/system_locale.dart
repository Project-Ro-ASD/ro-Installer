import 'dart:io';

/// The installer language the live session asks for.
///
/// Reads, in this order, `LC_ALL`, `LC_MESSAGES` and `LANG` from
/// [environment] (the first non-empty one decides, as in glibc), then the
/// same keys from [localeConf] (the text of `/etc/locale.conf`). The value is
/// matched against [availableCodes] (`tr`, `pt_BR`, ...): first the exact
/// `lang_REGION`, then the same language with another region (so `pt_PT`
/// gives `pt_BR`). `C`, `POSIX`, unknown or missing values give `en`.
String detectInstallerLanguage(
  Map<String, String> environment,
  List<String> availableCodes, {
  String? localeConf,
}) {
  const fallback = 'en';
  const keys = ['LC_ALL', 'LC_MESSAGES', 'LANG'];
  String? raw;
  for (final key in keys) {
    final value = environment[key]?.trim() ?? '';
    if (value.isNotEmpty) {
      raw = value;
      break;
    }
  }
  if (raw == null && localeConf != null) {
    final parsed = <String, String>{};
    for (final line in localeConf.split('\n')) {
      final trimmed = line.trim();
      if (trimmed.isEmpty || trimmed.startsWith('#')) continue;
      final eq = trimmed.indexOf('=');
      if (eq <= 0) continue;
      var value = trimmed.substring(eq + 1).trim();
      if (value.length >= 2 &&
          (value.startsWith('"') && value.endsWith('"') ||
              value.startsWith("'") && value.endsWith("'"))) {
        value = value.substring(1, value.length - 1);
      }
      parsed[trimmed.substring(0, eq).trim()] = value;
    }
    for (final key in keys) {
      final value = parsed[key] ?? '';
      if (value.isNotEmpty) {
        raw = value;
        break;
      }
    }
  }
  if (raw == null) return fallback;

  // "tr_TR.UTF-8@euro" -> "tr_TR"
  final base = raw.split('.').first.split('@').first.split(':').first;
  if (base.isEmpty || base == 'C' || base == 'POSIX') return fallback;
  final language = base.split('_').first;
  if (availableCodes.contains(base)) return base;
  for (final code in availableCodes) {
    if (code.split('_').first == language) return code;
  }
  return fallback;
}

/// [detectInstallerLanguage] for the running session, reading
/// `/etc/locale.conf` only when the environment has no locale.
String detectSessionLanguage(
  Map<String, String> environment,
  List<String> availableCodes,
) {
  String? conf;
  try {
    conf = File('/etc/locale.conf').readAsStringSync();
  } on Object {
    conf = null;
  }
  return detectInstallerLanguage(environment, availableCodes, localeConf: conf);
}
