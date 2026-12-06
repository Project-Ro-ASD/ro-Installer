/// Sizes are shown as GiB values labelled "GB": one decimal under 100, none
/// from 100 up.
String formatGb(int bytes) {
  final gb = bytes / (1024 * 1024 * 1024);
  return '${gb < 100 ? gb.toStringAsFixed(1) : gb.toStringAsFixed(0)} GB';
}
