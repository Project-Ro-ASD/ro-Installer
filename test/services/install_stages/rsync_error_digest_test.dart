import 'package:test/test.dart';
import 'package:ro_installer/services/install_stages/rsync_error_digest.dart';

void main() {
  group('redact', () {
    final cases = {
      // rsync xattrs.c: rsync_xal_set: lsetxattr(<full_fname>,"<name>")
      'rsync: [receiver] rsync_xal_set: lsetxattr(""/mnt/usr/libexec/secret-dir/tool"","security.selinux") failed: Operation not supported (95)':
          'rsync: [receiver] rsync_xal_set: lsetxattr(/mnt/usr/libexec/…, security.selinux) failed: Operation not supported (95)',
      'rsync: [receiver] rsync_xal_set: lsetxattr("/mnt/var/lib/x","trusted.overlay.origin") failed: Permission denied (13)':
          'rsync: [receiver] rsync_xal_set: lsetxattr(/mnt/var/lib/…, trusted.overlay.origin) failed: Permission denied (13)',
      // acls.c: set_acl: sys_acl_set_file(<fname>, <type>)
      'rsync: [generator] set_acl: sys_acl_set_file(usr/share/secret, ACL_TYPE_ACCESS): Operation not supported (95)':
          'rsync: [generator] set_acl: sys_acl_set_file(usr/share/…, ACL_TYPE_ACCESS): Operation not supported (95)',
      'rsync: [sender] get_xattr_names: llistxattr("/home/alice/notes",1024) failed: No such file or directory (2)':
          'rsync: [sender] get_xattr_names: llistxattr(/home/…, 1024) failed: No such file or directory (2)',
      // Real output (rsync 3.5.2 on this host).
      'rsync: [sender] send_files failed to open "/tmp/u/src/usr/lib/g": Permission denied (13)':
          'rsync: [sender] send_files failed to open /tmp/…: Permission denied (13)',
      'rsync: [receiver] write failed on "/mnt/etc/shadow-": No space left on device (28)':
          'rsync: [receiver] write failed on /mnt/etc/shadow-: No space left on device (28)',
      'rsync: [generator] recv_generator: mkdir "/mnt/srv/a b/c" failed: Input/output error (5)':
          'rsync: [generator] recv_generator: mkdir /mnt/srv/… failed: Input/output error (5)',
      'rsync error: some files/attrs were not transferred (see previous errors) (code 23) at main.c(1394) [sender=3.5.0-g483b5efc]':
          'rsync error: some files/attrs were not transferred (see previous errors) (code 23)',
      'rsync: connection unexpectedly closed (0 bytes received so far) [sender]':
          'rsync: connection …',
      'rsync: [sender] fixture-secret-23': 'rsync: [sender] …',
      'rsync: [weird] password=hunter2': 'rsync: …',
      'rsync_xal_set: lsetxattr("/mnt/usr/bin/ping","security.capability") failed: Invalid argument (22)':
          'rsync: rsync_xal_set: lsetxattr(/mnt/usr/bin/…, security.capability) failed: Invalid argument (22)',
    };
    cases.forEach((input, expected) {
      test(input, () => expect(RsyncErrorDigest.redact(input), expected));
    });

    test('a path-like last argument is not taken for an xattr name', () {
      final line = RsyncErrorDigest.redact(
        'rsync: [receiver] rsync_xal_set: lsetxattr("/mnt/usr/a","/home/bob/key") failed: Permission denied (13)',
      );
      expect(line, isNot(contains('bob')));
      expect(line, isNot(contains('key')));
    });
    test('names with unusual characters never survive', () {
      for (final path in [
        '/mnt/usr/Gizli Klasör/x',
        '/mnt/ünlü/x',
        '/mnt/../etc/x',
        '/root/.ssh/id_ed25519',
        '/var/home/carol/x',
      ]) {
        final out = RsyncErrorDigest.redactPath(path);
        expect(out, isNot(contains('Gizli')), reason: path);
        expect(out, isNot(contains('ünlü')), reason: path);
        expect(out, isNot(contains('..')), reason: path);
        expect(out, isNot(contains('ssh')), reason: path);
        expect(out, isNot(contains('carol')), reason: path);
      }
      expect(RsyncErrorDigest.redactPath('/mnt/usr/bin'), '/mnt/usr/bin');
      expect(RsyncErrorDigest.redactPath('"/usr/lib/x/y"'), '/usr/lib/…');
      expect(RsyncErrorDigest.redactPath(''), '…');
    });
    test('length is capped', () {
      final long =
          'rsync: [receiver] rsync_xal_set: lsetxattr("/mnt/usr/x","user.${'a' * 80}") failed: '
          '${'Operation not supported ' * 2}(95)';
      expect(
        RsyncErrorDigest.redact(long).length,
        lessThanOrEqualTo(RsyncErrorDigest.maxLineLength),
      );
      expect(
        RsyncErrorDigest.redact('rsync: ${'x' * 5000}').length,
        lessThanOrEqualTo(RsyncErrorDigest.maxLineLength),
      );
    });
  });

  group('digest', () {
    test('keeps the first distinct lines in order, counts the rest', () {
      final digest = RsyncErrorDigest(maxLines: 3);
      for (final line in [
        '      8281626012  99%   11.65MB/s    0:11:18 (xfr#164324, to-chk=0/223102)',
        'Number of files: 223102 (reg: 164324, dir: 16490, link: 42288)',
        'rsync: [receiver] rsync_xal_set: lsetxattr("/mnt/usr/a/1","security.selinux") failed: Operation not supported (95)',
        'rsync: [receiver] rsync_xal_set: lsetxattr("/mnt/usr/a/2","security.selinux") failed: Operation not supported (95)',
        'rsync: [generator] set_acl: sys_acl_set_file(var/log/journal, ACL_TYPE_DEFAULT): Operation not supported (95)',
        'rsync: [receiver] rsync_xal_set: lsetxattr("/mnt/usr/b","user.x") failed: Operation not permitted (1)',
        'rsync: [receiver] rsync_xal_set: lsetxattr("/mnt/opt/c","user.y") failed: Operation not permitted (1)',
        'rsync: [receiver] rsync_xal_set: lsetxattr("/mnt/usr/a/3","security.selinux") failed: Operation not supported (95)',
        'rsync error: some files/attrs were not transferred (see previous errors) (code 23) at main.c(1394) [sender=3.5.0]',
      ]) {
        digest.add(line);
      }
      expect(digest.total, 7);
      expect(digest.lines(), [
        'rsync: [receiver] rsync_xal_set: lsetxattr(/mnt/usr/a/…, security.selinux) failed: Operation not supported (95) (×3)',
        'rsync: [generator] set_acl: sys_acl_set_file(var/log/…, ACL_TYPE_DEFAULT): Operation not supported (95)',
        'rsync: [receiver] rsync_xal_set: lsetxattr(/mnt/usr/b, user.x) failed: Operation not permitted (1)',
        'rsync: 2 hata satırı daha gösterilmedi',
      ]);
    });
    test('no error line, no output', () {
      final digest = RsyncErrorDigest()
        ..add('Number of files: 3')
        ..add('sent 1 bytes  received 2 bytes');
      expect(digest.lines(), isEmpty);
    });
    test('a flood stays bounded', () {
      final same = RsyncErrorDigest();
      final distinct = RsyncErrorDigest();
      for (var i = 0; i < 200000; i++) {
        same.add('rsync: [sender] readlink_stat("/x/n$i") failed: Bad (5)');
        distinct.add('rsync: [sender] readlink_stat("/d$i/x") failed: Bad (5)');
      }
      expect(same.lines(), [
        'rsync: [sender] readlink_stat(/x/…) failed: Bad (5) (×200000)',
      ]);
      final lines = distinct.lines();
      expect(lines, hasLength(8));
      expect(
        lines.first,
        'rsync: [sender] readlink_stat(/d0/…) failed: Bad (5)',
      );
      expect(lines.last, 'rsync: 199993 hata satırı daha gösterilmedi');
    });
  });
}
