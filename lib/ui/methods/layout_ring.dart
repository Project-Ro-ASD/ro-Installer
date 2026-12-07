import 'package:flutter/material.dart';

import '../../state/installer_state.dart';
import '../disk/disk_layout.dart';
import '../format.dart';
import '../tokens.dart';

/// The text of a ring's centre: a big [top] line over a small [bottom] one.
Widget ringCenter(String top, String bottom) => SizedBox(
  width: 420 * .6,
  child: Column(
    mainAxisSize: MainAxisSize.min,
    children: [
      FittedBox(
        fit: BoxFit.scaleDown,
        child: Text(
          top,
          style: const TextStyle(
            fontFamily: 'Inter Display',
            fontFamilyFallback: ['Inter'],
            fontSize: 52,
            fontWeight: FontWeight.w800,
            color: RoColors.text,
          ),
        ),
      ),
      FittedBox(
        fit: BoxFit.scaleDown,
        child: Text(
          bottom,
          style: const TextStyle(fontSize: 14, color: RoColors.muted),
        ),
      ),
    ],
  ),
);

/// What goes under a ring: its [children] at natural size, [width] wide,
/// centred in the room the scaffold leaves. They are never scaled; should a
/// font ever make them taller than that room they spill over instead of
/// shrinking (the layout tests measure that this does not happen).
Widget underRingBlock({
  required double width,
  required List<Widget> children,
}) => OverflowBox(
  maxHeight: double.infinity,
  child: SizedBox(
    width: width,
    child: Column(mainAxisSize: MainAxisSize.min, children: children),
  ),
);

String layoutKindName(InstallerState state, LayoutKind kind) =>
    state.t(switch (kind) {
      LayoutKind.efi => 'layout_efi',
      LayoutKind.windows => 'layout_windows',
      LayoutKind.windowsSystem => 'layout_windows_system',
      LayoutKind.linux => 'layout_linux',
      LayoutKind.other => 'layout_other',
      LayoutKind.free => 'layout_free',
    });

/// One legend entry: a colour chip, a name and a size.
typedef LegendEntry = ({Color color, String name, int bytes});

/// The legend under the ring, scaled down to the ring's width.
class LayoutLegend extends StatelessWidget {
  const LayoutLegend({super.key, required this.entries});
  final List<LegendEntry> entries;

  @override
  Widget build(BuildContext context) => FittedBox(
    fit: BoxFit.scaleDown,
    child: SizedBox(
      width: 420,
      child: Wrap(
        alignment: WrapAlignment.center,
        spacing: 16,
        runSpacing: 6,
        children: [
          for (final e in entries)
            Row(
              mainAxisSize: MainAxisSize.min,
              children: [
                Container(
                  width: 12,
                  height: 12,
                  decoration: BoxDecoration(
                    color: e.color,
                    borderRadius: BorderRadius.circular(3),
                  ),
                ),
                const SizedBox(width: 6),
                Flexible(
                  child: Text(
                    e.name,
                    overflow: TextOverflow.ellipsis,
                    style: const TextStyle(fontSize: 13, color: RoColors.muted),
                  ),
                ),
                const SizedBox(width: 6),
                Text(
                  formatGb(e.bytes),
                  style: const TextStyle(
                    fontSize: 13,
                    fontWeight: FontWeight.w700,
                    color: RoColors.text,
                  ),
                ),
              ],
            ),
        ],
      ),
    ),
  );
}

/// The legend of a layout's kinds.
List<LegendEntry> layoutLegend(InstallerState state, DiskLayout layout) => [
  for (final e in layout.totals.entries)
    (
      color: layoutColor(e.key),
      name: layoutKindName(state, e.key),
      bytes: e.value,
    ),
];

/// The largest free slice of [layout], or null.
LayoutSlice? largestFree(DiskLayout layout) {
  LayoutSlice? best;
  for (final s in layout.slices) {
    if (s.kind == LayoutKind.free && (best == null || s.bytes > best.bytes)) {
      best = s;
    }
  }
  return best;
}
