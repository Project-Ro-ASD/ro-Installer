/// Sizes are shown as GiB values labelled "GB": one decimal under 100, none
/// from 100 up.
String formatGb(int bytes) {
  final gb = bytes / (1024 * 1024 * 1024);
  return '${gb < 100 ? gb.toStringAsFixed(1) : gb.toStringAsFixed(0)} GB';
}

/// In a right-to-left paragraph, wraps each run of technical Latin text
/// (device paths, sizes, ranges, file systems, names like "Windows 11") in a
/// left-to-right isolate (U+2066 ... U+2069) so "/dev/vda" or "/boot: 2.0 GiB
/// ext4" keep their order. Left-to-right text is returned unchanged.
String isolateLtr(String text, {required bool rtl}) {
  if (!rtl) return text;
  return text.replaceAllMapped(
    RegExp(
      r'\(?[A-Za-z0-9/#@][A-Za-z0-9/_.#()@\-–:·,+ ]*[A-Za-z0-9)]|\(?[A-Za-z0-9/#@]\)?',
    ),
    (m) => '\u2066${m[0]}\u2069',
  );
}
