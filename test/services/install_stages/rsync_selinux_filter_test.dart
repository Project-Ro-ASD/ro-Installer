// Phase 2a / XFS kopya: what the manual v2 xattr rules do with a real rsync.
// Unprivileged: user.* names stand in for security.selinux (an `-x <name>`
// rule works the same for every name); the security.selinux part only runs
// where the temp directory carries SELinux labels.
import 'dart:io';

import 'package:ro_installer/services/install_stages/file_copy_stage.dart';
import 'package:test/test.dart';

String? _missingTools() {
  for (final tool in ['rsync', 'setfattr', 'getfattr']) {
    try {
      if (Process.runSync(tool, ['--version']).exitCode != 0) return tool;
    } on ProcessException {
      return tool;
    }
  }
  return null;
}

void main() {
  final missing = _missingTools();
  late Directory root;

  setUp(() => root = Directory.systemTemp.createTempSync('ro-xattr-'));
  tearDown(() => root.deleteSync(recursive: true));

  void setXattr(String path, String name, String value) {
    final r = Process.runSync('setfattr', ['-n', name, '-v', value, path]);
    if (r.exitCode != 0) throw StateError('setfattr: ${r.stderr}');
  }

  /// name -> value of [path] (getfattr's `-d` text form, values quoted).
  Map<String, String> xattrs(String path, {String match = '^user\\.'}) {
    final r = Process.runSync('getfattr', [
      '--absolute-names',
      '-d',
      '-m',
      match,
      path,
    ]);
    return {
      for (final line in (r.stdout as String).split('\n'))
        if (line.contains('='))
          line.substring(0, line.indexOf('=')): line.substring(
            line.indexOf('=') + 1,
          ),
    };
  }

  /// The real stage 5 argv with the temp trees in place of `/` and `/mnt/`.
  List<String> argv(String src, String dst, {required bool v2}) {
    final args = FileCopyStage.mainCopyArguments(
      const [],
      skipSelinuxLabels: v2,
    );
    return [...args.take(args.length - 2), '$src/', '$dst/'];
  }

  /// src/d/f with user.keep + user.lab; dst (the target root) and dst/d hold
  /// a user.lab and user.other of their own, like a fresh file system root
  /// carrying a name the live root does not list.
  (String, String)? tree() {
    final src = '${root.path}/src', dst = '${root.path}/dst';
    Directory('$src/d').createSync(recursive: true);
    Directory('$dst/d').createSync(recursive: true);
    File('$src/d/f').writeAsStringSync('a');
    try {
      setXattr('$src/d/f', 'user.keep', 'k');
    } on StateError {
      return null; // No user xattrs on this temp file system.
    }
    setXattr('$src/d/f', 'user.lab', 'source');
    setXattr(dst, 'user.lab', 'target');
    setXattr('$dst/d', 'user.lab', 'target-d');
    setXattr(dst, 'user.other', 'x');
    return (src, dst);
  }

  test('the v2 argv still syncs other names (copies, removes target-only '
      'ones) and leaves the target security.selinux alone', () {
    final t = tree();
    if (t == null) return markTestSkipped('no user xattrs in tmp');
    final (src, dst) = t;
    final selinuxBefore = xattrs(dst, match: '^security\\.selinux\$');
    final r = Process.runSync('rsync', argv(src, dst, v2: true));
    expect(r.exitCode, 0, reason: '${r.stderr}');
    expect(xattrs('$dst/d/f'), {'user.keep': '"k"', 'user.lab': '"source"'});
    expect(xattrs(dst), isEmpty, reason: 'target-only user.* removed');
    expect(xattrs('$dst/d'), isEmpty);
    expect(xattrs(dst, match: '^security\\.selinux\$'), selinuxBefore);
  }, skip: missing == null ? false : '$missing missing');

  test('an -x rule for one name: neither sent nor removed (what '
      'security.selinux gets in v2)', () {
    final t = tree();
    if (t == null) return markTestSkipped('no user xattrs in tmp');
    final (src, dst) = t;
    final args = argv(src, dst, v2: true);
    final filters = args.indexOf(FileCopyStage.selinuxLabelFilters.last);
    args.insert(filters + 1, '--filter=-x user.lab');
    final r = Process.runSync('rsync', args);
    expect(r.exitCode, 0, reason: '${r.stderr}');
    expect(xattrs('$dst/d/f'), {'user.keep': '"k"'}, reason: 'not sent');
    expect(xattrs(dst), {'user.lab': '"target"'}, reason: 'not removed');
    expect(xattrs('$dst/d'), {'user.lab': '"target-d"'});
  }, skip: missing == null ? false : '$missing missing');

  test('on an SELinux host: without the security.selinux rule rsync tries to '
      'remove the label and fails with 23 (the VM u3 line)', () {
    final t = tree();
    if (t == null) return markTestSkipped('no user xattrs in tmp');
    final (src, dst) = t;
    if (xattrs(dst, match: '^security\\.selinux\$').isEmpty) {
      return markTestSkipped('no SELinux labels in tmp');
    }
    // With any x rule rsync drops its own name defaults, so an
    // unprivileged run lists security.selinux like a root run does.
    final args = argv(src, dst, v2: true)
      ..remove('--filter=-x security.selinux');
    final r = Process.runSync('rsync', args);
    expect(r.exitCode, 23);
    expect(
      r.stderr,
      allOf(contains('fremovexattr'), contains('"security.selinux"')),
    );
    expect(r.stderr, contains('Permission denied (13)'));
  }, skip: missing == null ? false : '$missing missing');
}
