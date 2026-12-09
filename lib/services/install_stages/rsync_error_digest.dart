/// Redacted summary of an rsync run's own error lines, for the failure
/// reason (stage HATA lines -> session `reason` -> failure-detail frame).
///
/// rsync output can carry secrets in file names, so nothing is passed through
/// as is. A recognised line keeps its shape: role, function, system call,
/// errno text and number, an xattr name or ACL type, and the path cut below
/// its first levels (`/usr/lib/…`). Anything else keeps at most the leading
/// identifier. Identical redacted lines are counted, not repeated; only the
/// first [maxLines] distinct ones are kept, the rest is a count.
class RsyncErrorDigest {
  RsyncErrorDigest({this.maxLines = 7});

  /// Distinct redacted lines kept, in order of first appearance.
  final int maxLines;

  /// A redacted line never exceeds this many characters.
  static const maxLineLength = 180;

  final _counts = <String, int>{};
  var _total = 0;

  /// Total rsync error lines seen.
  int get total => _total;

  /// Whether [line] is one of rsync's own error lines.
  static bool isErrorLine(String line) {
    final text = line.trimLeft();
    return text.startsWith('rsync:') ||
        text.startsWith('rsync_xal_set') ||
        text.startsWith('rsync error');
  }

  /// Feeds one output line; ignores anything that is not an error line.
  void add(String line) {
    if (!isErrorLine(line)) return;
    _total++;
    final redacted = redact(line);
    final count = _counts[redacted];
    if (count != null) {
      _counts[redacted] = count + 1;
    } else if (_counts.length < maxLines) {
      _counts[redacted] = 1;
    }
  }

  /// The kept lines (`… (×n)` when repeated) and, when lines were left out,
  /// one closing count line. Empty when there was no error line.
  List<String> lines() {
    final kept = [
      for (final entry in _counts.entries)
        entry.value > 1 ? '${entry.key} (×${entry.value})' : entry.key,
    ];
    final shown = _counts.values.fold<int>(0, (sum, n) => sum + n);
    final rest = _total - shown;
    return [
      ...kept,
      if (rest > 0) 'rsync: $rest hata satırı daha gösterilmedi',
    ];
  }

  static const _roles = {'sender', 'receiver', 'generator'};
  static final _errno = RegExp(
    r"^(.*?): ([A-Z][A-Za-z0-9 ,'/-]{1,60}) \((\d{1,4})\)$",
  );
  static final _ident = RegExp(r'^[a-z_][a-z0-9_]{0,40}$');
  static final _callShape = RegExp(
    r'^(?:([a-z_][a-z0-9_]{0,40}): )?([a-z_][a-z0-9_]{0,40})\((.*)\)( failed)?$',
  );
  static final _quotedShape = RegExp(
    r'^([a-z_][a-z0-9_]{0,40}(?::? [a-z_][a-z0-9_]{0,40}){0,5}) "(.*)"( failed)?$',
  );
  static final _xattrName = RegExp(
    r'^(?:security|system|trusted|user)\.[A-Za-z0-9_.@+-]{1,80}$',
  );
  static final _aclType = RegExp(r'^ACL_TYPE_[A-Z]{1,16}$');
  static final _number = RegExp(r'^\d{1,10}$');
  static final _component = RegExp(r'^[A-Za-z0-9._+-]{1,40}$');
  static final _summary = RegExp(
    r"^rsync error: ([a-z][a-z /(),'-]{0,100}?) \(code (\d{1,3})\)",
  );

  /// Top-level directories whose direct children are system names, never
  /// user or secret names.
  static const _systemTops = {
    'usr',
    'etc',
    'var',
    'opt',
    'boot',
    'srv',
    'lib',
    'lib64',
    'bin',
    'sbin',
  };

  /// One error line, redacted (see the class comment).
  static String redact(String line) {
    final text = line.trim();
    String out;
    if (text.startsWith('rsync error')) {
      final match = _summary.firstMatch(text);
      out = match == null
          ? 'rsync error: …'
          : 'rsync error: ${match[1]} (code ${match[2]})';
    } else {
      var body = text.startsWith('rsync:')
          ? text.substring('rsync:'.length).trimLeft()
          : text;
      var role = '';
      final roleMatch = RegExp(r'^\[([a-z]{1,12})\] ').firstMatch(body);
      if (roleMatch != null && _roles.contains(roleMatch[1])) {
        role = '[${roleMatch[1]}] ';
        body = body.substring(roleMatch.end);
      }
      out = 'rsync: $role${_redactBody(body)}';
    }
    return out.length > maxLineLength
        ? '${out.substring(0, maxLineLength - 1)}…'
        : out;
  }

  static String _redactBody(String body) {
    final errnoMatch = _errno.firstMatch(body);
    final head = errnoMatch == null ? body : errnoMatch[1]!;
    final errno = errnoMatch == null
        ? ''
        : ': ${errnoMatch[2]} (${errnoMatch[3]})';

    final call = _callShape.firstMatch(head);
    if (call != null) {
      final prefix = call[1] == null ? '' : '${call[1]}: ';
      final failed = call[4] ?? '';
      return '$prefix${call[2]}(${_redactArguments(call[3]!)})$failed$errno';
    }
    final quoted = _quotedShape.firstMatch(head);
    if (quoted != null) {
      final failed = quoted[3] ?? '';
      return '${quoted[1]} ${redactPath(quoted[2]!)}$failed$errno';
    }
    // Unknown shape: only a leading identifier survives.
    final first = RegExp(r'^([a-z_][a-z0-9_]{0,40})[:( ]').firstMatch(head);
    final name = first != null && _ident.hasMatch(first[1]!)
        ? '${first[1]} '
        : '';
    return '$name…$errno';
  }

  /// `path` or `path,<xattr name | ACL type | number>`; the path is cut.
  static String _redactArguments(String arguments) {
    final comma = arguments.lastIndexOf(',');
    if (comma >= 0) {
      final last = _unquote(arguments.substring(comma + 1).trim());
      if (_xattrName.hasMatch(last) ||
          _aclType.hasMatch(last) ||
          _number.hasMatch(last)) {
        return '${redactPath(arguments.substring(0, comma))}, $last';
      }
    }
    return redactPath(arguments);
  }

  static String _unquote(String value) {
    var text = value.trim();
    while (text.length >= 2 && text.startsWith('"') && text.endsWith('"')) {
      text = text.substring(1, text.length - 1);
    }
    return text;
  }

  /// A path cut to its first levels: `/mnt` (the target root) and one
  /// top-level directory are kept; a second level only below a system
  /// directory; anything deeper becomes `…`. Names with unusual characters
  /// never survive.
  static String redactPath(String raw) {
    final path = _unquote(raw);
    if (path.isEmpty) return '…';
    final absolute = path.startsWith('/');
    final parts = path.split('/').where((p) => p.isNotEmpty).toList();
    final kept = <String>[];
    var index = 0;
    if (absolute && parts.isNotEmpty && parts.first == 'mnt') {
      kept.add('mnt');
      index = 1;
    }
    var levels = 0;
    while (index < parts.length && levels < 2) {
      final part = parts[index];
      if (!_component.hasMatch(part) || part == '..' || part == '.') break;
      if (levels == 1 && !_systemTops.contains(kept.last)) break;
      kept.add(part);
      index++;
      levels++;
    }
    final cut = index < parts.length;
    final prefix = absolute ? '/' : '';
    if (kept.isEmpty) return '$prefix…';
    return '$prefix${kept.join('/')}${cut ? '/…' : ''}';
  }
}
