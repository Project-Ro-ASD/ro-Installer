import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import '../../models/manual_plan_v2.dart';
import '../../state/installer_state.dart';
import '../controls/morph_checkbox.dart';
import '../flow/manual_v2_draft.dart';
import '../flow/manual_v2_lines.dart';
import '../format.dart';
import '../tokens.dart';

/// Sizes below a whole GB read better in MB.
String manualV2SizeText(int bytes) {
  const gib = 1024 * 1024 * 1024;
  if (bytes < gib) return '${(bytes / (1024 * 1024)).round()} MB';
  final gb = bytes / gib;
  return '${gb < 100 ? gb.toStringAsFixed(1) : gb.toStringAsFixed(0)} GB';
}

String _gbField(int mib) {
  final gb = mib / 1024;
  var text = gb.toStringAsFixed(2);
  if (text.contains('.')) {
    text = text.replaceAll(RegExp(r'0+$'), '').replaceAll(RegExp(r'\.$'), '');
  }
  return text;
}

int? _mibOfGb(String text) {
  final gb = double.tryParse(text.trim().replaceAll(',', '.'));
  if (gb == null || gb.isNaN || gb.isInfinite || gb <= 0) return null;
  return (gb * 1024).round();
}

/// The edit sheet for one partition: opens from the right, works on a scratch
/// copy ([scratch]) and returns it on Save (null on cancel). Fields are
/// checked with the same canonicalisers the helper uses.
Future<DraftPart?> showManualV2Panel(
  BuildContext context, {
  required InstallerState state,
  required ManualV2Draft draft,
  required DraftPart scratch,
  required bool adding,
  required String title,
  required String subtitle,
}) => showGeneralDialog<DraftPart>(
  context: context,
  barrierDismissible: true,
  barrierLabel: state.t('close'),
  barrierColor: const Color(0x9E050508),
  transitionDuration: const Duration(milliseconds: 300),
  pageBuilder: (context, _, _) => Align(
    alignment: AlignmentDirectional.centerEnd,
    child: SizedBox(
      width: 480,
      height: double.infinity,
      child: ManualV2Panel(
        state: state,
        draft: draft,
        scratch: scratch,
        adding: adding,
        title: title,
        subtitle: subtitle,
      ),
    ),
  ),
  transitionBuilder: (context, animation, _, child) => SlideTransition(
    position: Tween(
      begin: const Offset(1, 0),
      end: Offset.zero,
    ).chain(CurveTween(curve: RoMotion.enter)).animate(animation),
    child: child,
  ),
);

class ManualV2Panel extends StatefulWidget {
  const ManualV2Panel({
    super.key,
    required this.state,
    required this.draft,
    required this.scratch,
    required this.adding,
    required this.title,
    required this.subtitle,
  });
  final InstallerState state;
  final ManualV2Draft draft;
  final DraftPart scratch;
  final bool adding;
  final String title, subtitle;

  @override
  State<ManualV2Panel> createState() => _ManualV2PanelState();
}

class _ManualV2PanelState extends State<ManualV2Panel> {
  late final DraftPart p = widget.scratch;
  ManualV2Draft get draft => widget.draft;
  InstallerState get s => widget.state;
  String t(String key, [Map<String, String> params = const {}]) =>
      s.t(key, params);

  /// Technical Latin text (paths, sizes, file systems) keeps its order in a
  /// right-to-left paragraph.
  String ltr(String text) =>
      isolateLtr(text, rtl: Directionality.of(context) == TextDirection.rtl);

  late final _custom = TextEditingController(
    text: manualV2Mounts.contains(p.mount) ? '' : (p.mount ?? ''),
  );
  late final _size = TextEditingController();
  late final _label = TextEditingController(text: p.label);
  late final _gpt = TextEditingController(text: p.gptName);
  late final _options = TextEditingController(text: p.options.join(','));
  late final _reserved = TextEditingController(text: '${p.reserved}');
  late int _mib;
  bool _fsTouched = false, _sizeTouched = false, _flagsTouched = false;

  /// Phase 2a / E: one (name, mount) controller pair per subvolume row, by a
  /// stable row id (rows can be deleted from the middle).
  final _svIds = <int>[];
  final _svCtrl = <int, (TextEditingController, TextEditingController)>{};
  var _svNext = 0;

  @override
  void initState() {
    super.initState();
    _mib = p.isNew
        ? p.sizeMiB!
        : p.sizeMiB ?? (p.endSector - p.startSector + 1) ~/ draft.spm;
    _size.text = _gbField(_mib);
  }

  @override
  void dispose() {
    for (final c in [_custom, _size, _label, _gpt, _options, _reserved]) {
      c.dispose();
    }
    for (final (a, b) in _svCtrl.values) {
      a.dispose();
      b.dispose();
    }
    super.dispose();
  }

  // ---- derived ----
  bool get _formatted => p.formatted;
  bool get _protected => !p.isNew && p.protected;
  int get _room => draft.maxMiB(p);
  int get _curMiB => (p.endSector - p.startSector + 1) ~/ draft.spm;

  /// (lo, hi) the size may take, or null when it is locked.
  (int, int)? get _bounds {
    if (p.isNew) {
      final lo = draft.minMiB(p), hi = _room;
      return hi >= lo ? (lo, hi) : null;
    }
    if (_formatted || _protected) return null;
    final cur = _curMiB;
    final lo = draft.canShrink(p)
        ? (draft.minMiB(p) < cur ? draft.minMiB(p) : cur)
        : cur;
    final hi = draft.canGrow(p) ? (_room > cur ? _room : cur) : cur;
    return lo < hi ? (lo, hi) : null;
  }

  String? get _mountError {
    try {
      canonicalMountPoint(p.mount);
      return null;
    } on ManualPlanV2Error {
      return 'm2_panel_err_mount';
    }
  }

  String? get _error {
    if (_mountError != null) return _mountError;
    final fs = p.finalFs ?? 'none';
    try {
      if (_formatted) {
        canonicalLabel(p.label, fs);
        canonicalGptName(p.gptName);
      }
    } on ManualPlanV2Error catch (e) {
      return e.code == 'label' ? 'm2_panel_err_label' : 'm2_panel_err_gpt';
    }
    try {
      canonicalMountOptions(p.options, fs, p.mount);
    } on ManualPlanV2Error {
      return 'm2_panel_err_options';
    }
    final b = _bounds;
    if (b != null && (_mib < b.$1 || _mib > b.$2)) return 'm2_panel_err_size';
    if (draft.subvolumesEditable(p) && draft.subvolumeProblems(p).isNotEmpty) {
      return 'm2_panel_err_subvol';
    }
    return null;
  }

  void _refresh() {
    draft.normalise(p);
    if (p.isNew) {
      final b = _bounds;
      if (!_sizeTouched && b != null) {
        _mib = ManualV2Draft.defaultSizeMiB(p.mount, _room).clamp(b.$1, b.$2);
        _size.text = _gbField(_mib);
      }
    }
    setState(() {});
  }

  void _setMount(String? mount, {bool fromText = false}) {
    p.mount = mount;
    if (!fromText) _custom.text = '';
    if (!_fsTouched && p.formatted) p.fs = autoFileSystem(mount);
    if (!_flagsTouched) {
      p.flags.remove('esp');
    }
    _refresh();
  }

  // ---- building blocks ----
  Widget _pill(
    Key key,
    String label,
    bool on,
    VoidCallback? onTap, {
    bool mono = false,
  }) => Semantics(
    button: true,
    selected: on,
    enabled: onTap != null,
    child: GestureDetector(
      key: key,
      onTap: onTap,
      child: Container(
        height: 34,
        padding: const EdgeInsets.symmetric(horizontal: 13),
        decoration: BoxDecoration(
          color: on
              ? const Color(0xFF2E2848)
              : onTap == null
              ? RoColors.surface
              : const Color(0xFF242234),
          borderRadius: BorderRadius.circular(17),
          border: Border.all(
            color: on
                ? RoColors.accent
                : onTap == null
                ? const Color(0xFF2A2935)
                : const Color(0xFF3F3C57),
            width: 1.5,
          ),
        ),
        // Only as wide as the label (a Container with an alignment would
        // take the whole row).
        child: Center(
          widthFactor: 1,
          child: Text(
            ltr(label),
            style: TextStyle(
              fontSize: 13,
              fontWeight: FontWeight.w600,
              fontFamily: mono ? 'monospace' : null,
              color: onTap == null ? RoColors.disabled : RoColors.text,
            ),
          ),
        ),
      ),
    ),
  );

  Widget _label0(String text) => Padding(
    padding: const EdgeInsets.only(bottom: 8),
    child: Text(
      text,
      style: const TextStyle(
        fontSize: 13,
        fontWeight: FontWeight.w700,
        color: Color(0xFFD6D4E2),
      ),
    ),
  );

  Widget _help(String text, {Key? key, Color color = RoColors.muted}) =>
      Padding(
        padding: const EdgeInsets.only(top: 7),
        child: Text(
          ltr(text),
          key: key,
          style: TextStyle(fontSize: 12.5, height: 1.4, color: color),
        ),
      );

  Widget _note(String text, {Key? key, Color color = RoColors.warn}) =>
      Container(
        key: key,
        margin: const EdgeInsets.only(top: 10),
        padding: const EdgeInsets.all(11),
        decoration: BoxDecoration(
          color: color.withValues(alpha: .1),
          borderRadius: BorderRadius.circular(10),
        ),
        child: Text(
          ltr(text),
          style: TextStyle(fontSize: 13, height: 1.4, color: color),
        ),
      );

  InputDecoration _field(String hint) => InputDecoration(
    hintText: hint,
    hintStyle: const TextStyle(color: RoColors.disabled),
    isDense: true,
    contentPadding: const EdgeInsets.symmetric(horizontal: 14, vertical: 12),
    filled: true,
    fillColor: RoColors.surface,
    border: OutlineInputBorder(
      borderRadius: BorderRadius.circular(9),
      borderSide: BorderSide.none,
    ),
  );

  /// The subvolume rows' fields: as [_field], a little lower.
  InputDecoration _svField(String hint) => _field(hint).copyWith(
    contentPadding: const EdgeInsets.symmetric(horizontal: 10, vertical: 9),
  );

  Widget _mountSection() {
    final onlyEfi = _protected;
    final isNone = p.mount == null;
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        _label0(t('m2_panel_mount')),
        Wrap(
          spacing: 7,
          runSpacing: 7,
          children: [
            for (final m in manualV2Mounts)
              _pill(
                ValueKey('m2-mount-$m'),
                m == '/' ? t('m2_mount_root') : m,
                p.mount == m,
                onlyEfi && m != '/boot/efi' ? null : () => _setMount(m),
                mono: m != '/',
              ),
            _pill(
              const ValueKey('m2-mount-none'),
              t('m2_mount_reserve'),
              isNone,
              () => _setMount(null),
            ),
          ],
        ),
        if (!onlyEfi) ...[
          const SizedBox(height: 10),
          TextField(
            key: const ValueKey('m2-mount-custom'),
            controller: _custom,
            decoration: _field(t('m2_mount_custom_hint')),
            autocorrect: false,
            enableSuggestions: false,
            onChanged: (v) {
              final text = v.trim();
              _setMount(text.isEmpty ? null : text, fromText: true);
            },
          ),
        ],
        _help(t('m2_mount_help_${_mountHelpKey()}')),
        if (_mountError != null)
          _note(
            t(_mountError!),
            key: const ValueKey('m2-mount-error'),
            color: RoColors.danger,
          ),
      ],
    );
  }

  String _mountHelpKey() {
    final m = p.mount;
    if (m == null) return 'none';
    if (manualV2Mounts.contains(m)) {
      return switch (m) {
        '/' => 'root',
        '/boot/efi' => 'efi',
        '/boot' => 'boot',
        '/home' => 'home',
        'swap' => 'swap',
        _ => 'misc',
      };
    }
    return 'custom';
  }

  Widget _formatSection() {
    if (p.isNew) return const SizedBox.shrink();
    final locked = _protected;
    final forced =
        !_protected &&
        p.mount != null &&
        (p.existingFs == null ||
            !(ManualPlanV2Rules.mountFileSystems[p.mount] ??
                    ManualPlanV2Rules.customFileSystems)
                .contains(p.existingFs));
    return Padding(
      padding: const EdgeInsets.only(top: 16),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          RoMorphCheckbox(
            key: const ValueKey('m2-format'),
            value: p.format,
            enabled: !(locked || forced),
            label: t('m2_panel_format'),
            onChanged: (v) {
              p.format = v;
              if (v) {
                p.sizeMiB = null;
                _mib = _curMiB;
                _size.text = _gbField(_mib);
                if (!_fsTouched) p.fs = autoFileSystem(p.mount);
                p.flags.removeAll(['msftdata', 'esp', 'bios_grub']);
              }
              _refresh();
            },
          ),
          _help(
            t(
              _protected
                  ? 'm2_panel_format_locked'
                  : forced
                  ? 'm2_panel_format_forced'
                  : p.format
                  ? 'm2_panel_format_on'
                  : 'm2_panel_format_off',
            ),
          ),
          if (p.format)
            _note(
              t('m2_panel_format_note', {
                'part': manualV2PartName(s.selectedDisk, p.number!),
              }),
              key: const ValueKey('m2-format-note'),
            )
          else if (p.mount != null &&
              ManualPlanV2Rules.emptyProofMountPoints.contains(p.mount))
            // Phase 2a / D: only an empty partition is admitted there.
            _note(
              t('m2_panel_kept_empty_note', {'mount': p.mount!}),
              key: const ValueKey('m2-kept-note'),
            )
          else if (p.mount == '/tmp')
            _note(
              t('m2_panel_kept_system_note', {'mount': p.mount!}),
              key: const ValueKey('m2-kept-note'),
            ),
        ],
      ),
    );
  }

  Widget _fsSection() {
    final fmt = _formatted;
    final allowed = fileSystemsFor(p.mount);
    const all = ['btrfs', 'ext4', 'xfs', 'vfat', 'swap', 'none'];
    return Padding(
      padding: const EdgeInsets.only(top: 16),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          _label0(t('m2_panel_fs')),
          Wrap(
            spacing: 7,
            runSpacing: 7,
            children: [
              for (final fs in all)
                if (fs != 'none' || p.mount == null)
                  _pill(
                    ValueKey('m2-fs-$fs'),
                    fs == 'none' ? t('m2_fs_none') : manualV2FsText(fs),
                    fmt && p.fs == fs,
                    fmt && allowed.contains(fs)
                        ? () {
                            _fsTouched = true;
                            p.fs = fs;
                            _refresh();
                          }
                        : null,
                  ),
            ],
          ),
          _help(
            fmt
                ? t('m2_fs_help_${p.fs}')
                : t('m2_panel_fs_current', {
                    'fs': manualV2FsText(p.existingFs ?? ''),
                  }),
          ),
        ],
      ),
    );
  }

  // ---- LUKS encryption (phase 2a / F) ----

  /// For a new Btrfs/ext4/XFS file system with a mount point other than
  /// /boot. Disabled ("test aşamasında") unless the build has LUKS.
  Widget _encryptSection() {
    if (!draft.encryptable(p)) return const SizedBox.shrink();
    final on = draft.luksEnabled;
    return Padding(
      padding: const EdgeInsets.only(top: 16),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          RoMorphCheckbox(
            key: const ValueKey('m2-encrypt'),
            value: on && p.encrypt,
            enabled: on,
            label: t('m2_panel_encrypt'),
            onChanged: (v) {
              p.encrypt = v;
              _refresh();
            },
          ),
          _help(
            t(on ? 'm2_panel_encrypt_help' : 'm2_panel_encrypt_off'),
            key: const ValueKey('m2-encrypt-help'),
          ),
          // Review 7: encryption is no wipe of what was there before.
          if (on && p.encrypt)
            _note(
              t('m2_panel_encrypt_old'),
              key: const ValueKey('m2-encrypt-old'),
            ),
        ],
      ),
    );
  }

  // ---- Btrfs subvolumes (phase 2a / E) ----

  /// Controllers for every row of the shown list (made on first sight).
  void _svSync(List<DraftSubvolume> list) {
    while (_svIds.length < list.length) {
      final v = list[_svIds.length];
      final id = _svNext++;
      _svIds.add(id);
      _svCtrl[id] = (
        TextEditingController(text: v.name),
        TextEditingController(text: v.mount ?? ''),
      );
    }
  }

  void _svDrop(int index) {
    final id = _svIds.removeAt(index);
    final (a, b) = _svCtrl.remove(id)!;
    a.dispose();
    b.dispose();
  }

  Widget _subvolumeSection() {
    if (!draft.subvolumesEditable(p)) return const SizedBox.shrink();
    final list = draft.subvolumesOf(p);
    _svSync(list);
    final problems = draft.subvolumeProblems(p);
    final edited = p.subvolumes != null;
    Widget row(int i) {
      final v = list[i];
      final (name, mount) = _svCtrl[_svIds[i]]!;
      final root = i == 0 && v.name == 'root';
      final problem = problems[i];
      return Padding(
        key: ValueKey('m2-sv-row-$i'),
        padding: const EdgeInsets.only(bottom: 6),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Row(
              children: [
                SizedBox(
                  width: 112,
                  child: root
                      ? Padding(
                          padding: const EdgeInsetsDirectional.only(start: 14),
                          child: Text(
                            'root',
                            style: const TextStyle(
                              fontFamily: 'monospace',
                              color: RoColors.muted,
                            ),
                          ),
                        )
                      : TextField(
                          key: ValueKey('m2-sv-name-$i'),
                          controller: name,
                          decoration: _svField(t('m2_sv_name_hint')),
                          style: const TextStyle(fontFamily: 'monospace'),
                          autocorrect: false,
                          enableSuggestions: false,
                          onChanged: (text) {
                            draft.editSubvolumes(p)[i].name = text.trim();
                            setState(() {});
                          },
                        ),
                ),
                const SizedBox(width: 6),
                Expanded(
                  child: root
                      ? Text(
                          ltr('/'),
                          style: const TextStyle(
                            fontFamily: 'monospace',
                            color: RoColors.muted,
                          ),
                        )
                      : TextField(
                          key: ValueKey('m2-sv-mount-$i'),
                          controller: mount,
                          decoration: _svField(t('m2_sv_mount_hint')),
                          style: const TextStyle(fontFamily: 'monospace'),
                          autocorrect: false,
                          enableSuggestions: false,
                          onChanged: (text) {
                            draft.editSubvolumes(p)[i].mount = text;
                            setState(() {});
                          },
                        ),
                ),
                const SizedBox(width: 6),
                DropdownButton<String?>(
                  key: ValueKey('m2-sv-compress-$i'),
                  value: manualV2SubvolumeCompressions.contains(v.compress)
                      ? v.compress
                      : null,
                  isDense: true,
                  underline: const SizedBox.shrink(),
                  hint: Text(t('m2_sv_compress')),
                  items: [
                    for (final c in manualV2SubvolumeCompressions)
                      DropdownMenuItem(
                        value: c,
                        child: Text(switch (c) {
                          null => t('m2_sv_compress_inherit'),
                          'none' => t('m2_sv_compress_none'),
                          _ => c,
                        }, style: const TextStyle(fontSize: 13)),
                      ),
                  ],
                  onChanged: (c) {
                    draft.editSubvolumes(p)[i].compress = c;
                    setState(() {});
                  },
                ),
                SizedBox(
                  width: 40,
                  child: root
                      ? null
                      : IconButton(
                          key: ValueKey('m2-sv-delete-$i'),
                          tooltip: t('m2_sv_delete'),
                          iconSize: 18,
                          onPressed: () {
                            draft.editSubvolumes(p).removeAt(i);
                            _svDrop(i);
                            setState(() {});
                          },
                          icon: const Icon(Icons.close_rounded),
                        ),
                ),
              ],
            ),
            if (problem != null)
              _help(
                t(problem),
                key: ValueKey('m2-sv-err-$i'),
                color: RoColors.danger,
              ),
          ],
        ),
      );
    }

    return Padding(
      key: const ValueKey('m2-subvolumes'),
      padding: const EdgeInsets.only(top: 16),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          _label0(t('m2_sv_title')),
          for (var i = 0; i < list.length; i++) row(i),
          Wrap(
            spacing: 8,
            children: [
              TextButton.icon(
                key: const ValueKey('m2-sv-add'),
                onPressed: list.length >= ManualPlanV2Rules.subvolumesLimit
                    ? null
                    : () {
                        draft
                            .editSubvolumes(p)
                            .add(DraftSubvolume('', '', null));
                        setState(() {});
                      },
                icon: const Icon(Icons.add_rounded, size: 18),
                label: Text(t('m2_sv_add')),
              ),
              if (edited)
                TextButton(
                  key: const ValueKey('m2-sv-reset'),
                  onPressed: () {
                    p.subvolumes = null;
                    while (_svIds.isNotEmpty) {
                      _svDrop(0);
                    }
                    setState(() {});
                  },
                  child: Text(t('m2_sv_reset')),
                ),
            ],
          ),
          _help(t('m2_sv_help')),
        ],
      ),
    );
  }

  Widget _sizeSection() {
    final b = _bounds;
    final err = b != null && (_mib < b.$1 || _mib > b.$2);
    final shrink = !p.isNew && b != null && _mib < _curMiB;
    final grow = !p.isNew && b != null && _mib > _curMiB;
    final bytes = _mib * 1024 * 1024;
    return Padding(
      padding: const EdgeInsets.only(top: 16),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          _label0(t('m2_panel_size')),
          Wrap(
            crossAxisAlignment: WrapCrossAlignment.center,
            spacing: 8,
            runSpacing: 4,
            children: [
              SizedBox(
                width: 110,
                child: TextField(
                  key: const ValueKey('m2-size'),
                  controller: _size,
                  enabled: b != null,
                  style: TextStyle(
                    color: b == null ? RoColors.disabled : RoColors.text,
                  ),
                  decoration: _field('GB'),
                  keyboardType: const TextInputType.numberWithOptions(
                    decimal: true,
                  ),
                  inputFormatters: [
                    FilteringTextInputFormatter.allow(RegExp(r'[0-9.,]')),
                  ],
                  onChanged: (v) {
                    _sizeTouched = true;
                    _mib = _mibOfGb(v) ?? 0;
                    if (b != null && _mib >= b.$1 && _mib <= b.$2) {
                      draft.setSize(p, _mib);
                    }
                    setState(() {});
                  },
                ),
              ),
              const Text('GB', style: TextStyle(color: RoColors.muted)),
              TextButton(
                key: const ValueKey('m2-size-max'),
                onPressed: b == null || b.$2 == _mib
                    ? null
                    : () {
                        _sizeTouched = true;
                        _mib = b.$2;
                        _size.text = _gbField(_mib);
                        draft.setSize(p, _mib);
                        setState(() {});
                      },
                child: Text(t(p.isNew ? 'm2_size_rest' : 'm2_size_largest')),
              ),
            ],
          ),
          _help(
            b == null
                ? t(
                    _protected
                        ? 'm2_size_locked_protected'
                        : _formatted && !p.isNew
                        ? 'm2_size_locked_format'
                        : 'm2_size_locked',
                  )
                // An old partition: the UI does not know its used space, so
                // how small it may get is only checked at Devam.
                : !p.isNew && b.$1 < _curMiB
                ? t('m2_size_range_check', {
                    'max': manualV2SizeText(b.$2 * 1024 * 1024),
                  })
                : t('m2_size_range', {
                    'min': manualV2SizeText(b.$1 * 1024 * 1024),
                    'max': manualV2SizeText(b.$2 * 1024 * 1024),
                  }),
            key: const ValueKey('m2-size-help'),
          ),
          if (!p.isNew && b == null && !_formatted && !_protected)
            _help(t('m2_size_grow_hint')),
          if (shrink)
            _note(
              t('m2_size_shrink_note', {'size': manualV2SizeText(bytes)}),
              key: const ValueKey('m2-shrink-note'),
            )
          else if (grow)
            _note(
              t('m2_size_grow_note'),
              key: const ValueKey('m2-grow-note'),
              color: RoColors.muted,
            ),
          if (err)
            _help(
              t('m2_panel_err_size'),
              key: const ValueKey('m2-size-error'),
              color: RoColors.danger,
            ),
        ],
      ),
    );
  }

  Widget _flagsSection() {
    if (!_formatted) return const SizedBox.shrink();
    return Padding(
      padding: const EdgeInsets.only(top: 16),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          _label0(t('m2_panel_flags')),
          for (final f in ManualPlanV2Rules.flags)
            Padding(
              padding: const EdgeInsets.only(bottom: 4),
              child: RoMorphCheckbox(
                key: ValueKey('m2-flag-$f'),
                value: p.flags.contains(f),
                enabled: _flagAllowed(f),
                label: ltr('$f — ${t('m2_flag_$f')}'),
                onChanged: (v) {
                  _flagsTouched = true;
                  v ? p.flags.add(f) : p.flags.remove(f);
                  // The type flags exclude one another.
                  if (v && ManualPlanV2Rules.typeFlags.contains(f)) {
                    p.flags.removeWhere(
                      (o) => o != f && ManualPlanV2Rules.typeFlags.contains(o),
                    );
                  }
                  if (v && f == 'esp' && p.fs != 'vfat') p.fs = 'vfat';
                  _refresh();
                },
              ),
            ),
        ],
      ),
    );
  }

  bool _flagAllowed(String f) {
    final m = p.mount;
    return switch (f) {
      'esp' => m == null || m == '/boot/efi',
      'bios_grub' => m == null,
      'msftdata' =>
        p.fs != 'swap' && m != '/' && m != '/boot' && m != '/boot/efi',
      _ => true,
    };
  }

  Widget _advanced() {
    final fmt = _formatted;
    return Padding(
      padding: const EdgeInsets.only(top: 16),
      child: Material(
        color: RoColors.surface,
        borderRadius: BorderRadius.circular(12),
        clipBehavior: Clip.antiAlias,
        child: Theme(
          data: Theme.of(context).copyWith(dividerColor: Colors.transparent),
          child: ExpansionTile(
            key: const ValueKey('m2-advanced'),
            title: Text(
              t('m2_panel_advanced'),
              style: const TextStyle(
                fontSize: 13.5,
                fontWeight: FontWeight.w700,
              ),
            ),
            childrenPadding: const EdgeInsets.fromLTRB(14, 0, 14, 16),
            expandedCrossAxisAlignment: CrossAxisAlignment.start,
            children: [
              if (fmt) ...[
                _label0(t('m2_adv_label')),
                TextField(
                  key: const ValueKey('m2-label'),
                  controller: _label,
                  decoration: _field('Ro-ASD'),
                  onChanged: (v) {
                    p.label = v;
                    setState(() {});
                  },
                ),
                const SizedBox(height: 12),
                _label0(t('m2_adv_gpt')),
                TextField(
                  key: const ValueKey('m2-gpt'),
                  controller: _gpt,
                  decoration: _field('ro-root'),
                  onChanged: (v) {
                    p.gptName = v;
                    setState(() {});
                  },
                ),
                const SizedBox(height: 12),
              ],
              _label0(t('m2_adv_options')),
              Wrap(
                spacing: 7,
                runSpacing: 7,
                children: [
                  for (final o in const [
                    'noatime',
                    'nodev',
                    'nosuid',
                    'noexec',
                  ])
                    _pill(
                      ValueKey('m2-opt-$o'),
                      o,
                      p.options.contains(o),
                      p.mount == null || p.mount == 'swap'
                          ? null
                          : () {
                              p.options = p.options.contains(o)
                                  ? [...p.options.where((x) => x != o)]
                                  : [...p.options, o];
                              _options.text = p.options.join(',');
                              setState(() {});
                            },
                      mono: true,
                    ),
                ],
              ),
              const SizedBox(height: 8),
              TextField(
                key: const ValueKey('m2-options'),
                controller: _options,
                enabled: p.mount != null && p.mount != 'swap',
                decoration: _field('compress=zstd:1,noatime'),
                autocorrect: false,
                enableSuggestions: false,
                onChanged: (v) {
                  p.options = mountOptionsFromText(v);
                  setState(() {});
                },
              ),
              _help(t('m2_adv_options_help')),
              if (fmt && p.fs == 'ext4') ...[
                const SizedBox(height: 12),
                _label0(t('m2_adv_reserved')),
                SizedBox(
                  width: 110,
                  child: TextField(
                    key: const ValueKey('m2-reserved'),
                    controller: _reserved,
                    decoration: _field('5'),
                    keyboardType: TextInputType.number,
                    inputFormatters: [FilteringTextInputFormatter.digitsOnly],
                    onChanged: (v) {
                      p.reserved = (int.tryParse(v) ?? 0).clamp(0, 50);
                      setState(() {});
                    },
                  ),
                ),
                _help(t('m2_adv_reserved_help')),
              ],
            ],
          ),
        ),
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    final error = _error;
    return Material(
      color: const Color(0xFF121118),
      child: SafeArea(
        child: FocusScope(
          autofocus: true,
          child: Column(
            key: const ValueKey('m2-panel'),
            children: [
              Padding(
                padding: const EdgeInsets.fromLTRB(24, 20, 12, 8),
                child: Row(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Expanded(
                      child: Column(
                        crossAxisAlignment: CrossAxisAlignment.start,
                        children: [
                          Text(
                            widget.title,
                            style: const TextStyle(
                              fontSize: 20,
                              fontWeight: FontWeight.w800,
                              color: RoColors.text,
                            ),
                          ),
                          const SizedBox(height: 4),
                          Text(
                            ltr(widget.subtitle),
                            style: const TextStyle(
                              fontSize: 13,
                              color: RoColors.muted,
                            ),
                          ),
                        ],
                      ),
                    ),
                    IconButton(
                      key: const ValueKey('m2-panel-close'),
                      tooltip: t('close'),
                      onPressed: () => Navigator.of(context).pop(),
                      icon: const Icon(Icons.close_rounded),
                    ),
                  ],
                ),
              ),
              Expanded(
                child: SingleChildScrollView(
                  padding: const EdgeInsets.fromLTRB(24, 4, 24, 20),
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      _mountSection(),
                      _formatSection(),
                      _fsSection(),
                      _encryptSection(),
                      _subvolumeSection(),
                      _sizeSection(),
                      _flagsSection(),
                      _advanced(),
                    ],
                  ),
                ),
              ),
              Container(
                padding: const EdgeInsets.fromLTRB(24, 12, 24, 16),
                decoration: const BoxDecoration(
                  border: Border(top: BorderSide(color: RoColors.border)),
                ),
                child: Row(
                  children: [
                    Expanded(
                      child: Text(
                        error == null ? '' : t(error),
                        key: const ValueKey('m2-panel-msg'),
                        style: const TextStyle(
                          fontSize: 12.5,
                          color: RoColors.danger,
                        ),
                      ),
                    ),
                    TextButton(
                      key: const ValueKey('m2-cancel'),
                      onPressed: () => Navigator.of(context).pop(),
                      child: Text(t('cancel')),
                    ),
                    const SizedBox(width: 8),
                    FilledButton(
                      key: const ValueKey('m2-save'),
                      onPressed: error == null
                          ? () {
                              if (_bounds != null) draft.setSize(p, _mib);
                              Navigator.of(context).pop(p);
                            }
                          : null,
                      child: Text(t(widget.adding ? 'm2_add' : 'm2_save')),
                    ),
                  ],
                ),
              ),
            ],
          ),
        ),
      ),
    );
  }
}
