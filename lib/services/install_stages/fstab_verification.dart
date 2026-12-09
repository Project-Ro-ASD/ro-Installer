import '../command_runner.dart';
import 'stage_context.dart';

/// `findmnt --verify` of the target's /etc/fstab (stages 6 and 8).
///
/// findmnt resolves every target and source against the root it runs in.
/// From the live root, a v2 mount point that exists only under /mnt (`/data`,
/// `/windata`) is "unreachable on boot" and fails the check (VM fm9b/fm9c),
/// `nofail` or not. A v2 target is therefore verified inside the target
/// (`chroot /mnt`, after stage 6 bound /dev, /proc, /sys and /run there).
/// The v1 argv stays as it was: its fstab only has /, /boot and /boot/efi,
/// which exist on the live root too.
List<String> fstabVerifyCommand({required bool v2}) => v2
    ? const [
        'chroot',
        '/mnt',
        'findmnt',
        '--verify',
        '--tab-file',
        '/etc/fstab',
      ]
    : const ['findmnt', '--verify', '--tab-file', '/mnt/etc/fstab'];

/// Runs the check; on failure logs findmnt's own `[E]` lines (redacted,
/// capped; see [FindmntVerifyDigest]) as `HATA:` lines so they reach the
/// failure reason, then returns false. The caller logs its own summary.
Future<bool> verifyTargetFstab(StageContext ctx, {required bool v2}) async {
  final argv = fstabVerifyCommand(v2: v2);
  CommandResult result;
  try {
    result = await ctx.commandRunner.run(
      argv.first,
      argv.sublist(1),
      isMock: ctx.isMock,
      onLog: (event) => ctx.log(event.displayMessage),
    );
  } catch (_) {
    return false;
  }
  if (result.started && result.exitCode == 0) return true;
  if (result.started) {
    try {
      final digest = FindmntVerifyDigest();
      for (final line in '${result.stdout}\n${result.stderr}'.split('\n')) {
        digest.add(line);
      }
      for (final line in digest.lines()) {
        ctx.log('HATA: $line');
      }
    } catch (_) {
      /* Diagnostics never alter the result. */
    }
    ctx.log('HATA: findmnt --verify çıkış kodu ${result.exitCode}');
  } else {
    ctx.log('HATA: findmnt --verify başlatılamadı');
  }
  return false;
}

/// Redacted summary of `findmnt --verify` output: only the `[E]` lines, each
/// prefixed with the mount point heading it belongs to. A heading is kept
/// only when it looks like a plain mount point; a message keeps its fixed
/// text and, after its colon, only an errno text, a UUID/PARTUUID or a
/// kernel device name. Identical lines are counted; at most [maxLines]
/// distinct lines are kept, the rest is one count line.
class FindmntVerifyDigest {
  FindmntVerifyDigest({this.maxLines = 6});

  final int maxLines;
  static const maxLineLength = 200;

  final _counts = <String, int>{};
  var _total = 0;
  String _target = '?';

  int get total => _total;

  static final _heading = RegExp(r'^/[A-Za-z0-9._+/-]{0,100}$');
  static final _error = RegExp(r'^\s+\[E\]\s+(.*)$');
  static final _text = RegExp(r"^[A-Za-z][A-Za-z0-9 ,'()/_-]{0,100}$");
  static final _errno = RegExp(r"^[A-Z][A-Za-z ,'-]{1,60}$");
  static final _id = RegExp(r'^(?:UUID|PARTUUID)=[0-9A-Fa-f-]{4,40}$');
  static final _tag = RegExp(r'^(UUID|PARTUUID|LABEL|PARTLABEL)=');
  static final _device = RegExp(
    r'^/dev/(?:[a-z][a-z0-9]{0,20}|mapper/luks-[0-9a-f-]{36})$',
  );

  void add(String raw) {
    final line = raw.trimRight();
    if (line.isEmpty) return;
    if (!line.startsWith(' ') && !line.startsWith('\t')) {
      // A heading (the fstab target) or findmnt's summary; only a heading
      // that is a mount point is kept as is.
      if (line.startsWith('/')) {
        _target = _heading.hasMatch(line) ? line : '/…';
      } else if (!RegExp(r'^\d').hasMatch(line)) {
        _target = '?';
      }
      return;
    }
    final match = _error.firstMatch(line);
    if (match == null) return;
    _total++;
    var out = 'findmnt: $_target: [E] ${redact(match[1]!)}';
    if (out.length > maxLineLength) out = out.substring(0, maxLineLength);
    final count = _counts[out];
    if (count != null) {
      _counts[out] = count + 1;
    } else if (_counts.length < maxLines) {
      _counts[out] = 1;
    }
  }

  /// One `[E]` message, redacted.
  static String redact(String message) {
    final text = message.trim();
    final colon = text.indexOf(': ');
    final head = colon < 0 ? text : text.substring(0, colon);
    if (!_text.hasMatch(head)) return '…';
    if (colon < 0) return head;
    final tail = text.substring(colon + 2).trim();
    final String kept;
    if (_id.hasMatch(tail) || _device.hasMatch(tail) || _errno.hasMatch(tail)) {
      kept = tail;
    } else if (_tag.hasMatch(tail)) {
      kept = '${_tag.firstMatch(tail)![1]}=…';
    } else {
      kept = '…';
    }
    return '$head: $kept';
  }

  List<String> lines() {
    final kept = [
      for (final entry in _counts.entries)
        entry.value > 1 ? '${entry.key} (×${entry.value})' : entry.key,
    ];
    final shown = _counts.values.fold<int>(0, (sum, n) => sum + n);
    final rest = _total - shown;
    return [
      ...kept,
      if (rest > 0) 'findmnt: $rest hata satırı daha gösterilmedi',
    ];
  }
}
