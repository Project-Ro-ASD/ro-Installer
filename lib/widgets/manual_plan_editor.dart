import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import '../models/manual_installation_plan.dart';
import '../state/installer_state.dart';
import '../ui/flow/disk_flow_controller.dart';
import '../ui/flow/manual_flow.dart';
import '../ui/rehber/rehber_scaffold.dart';
import '../ui/tokens.dart';
import 'nebula_ui.dart';

/// What a manual plan does to existing partitions, as text keys.
List<String> manualPlanWarnings(ManualInstallationPlan plan) => [
  if (!plan.boot.isNew || !plan.root.isNew) 'manual_root_warning',
  if (!plan.esp.isNew)
    plan.esp.formatOnInstall ? 'manual_esp_warning' : 'manual_reuse_warning',
  if (plan.parts.every((part) => part.isNew)) 'manual_new_only',
];

/// An editor for typed role selections; legacy partition maps are never read.
///
/// The planning lives in the flow's `manualFlow`; this widget shows it and
/// owns the six text fields, which it fills from the flow's strings.
class ManualPlanEditor extends StatefulWidget {
  const ManualPlanEditor({
    super.key,
    required this.flow,
    this.enabled = true,
    this.showGuide = true,
    this.showWarnings = true,
  });

  /// Owns the scan and the role targets (its `manualFlow`).
  final DiskFlowController flow;
  final bool enabled;

  /// The guide and the scan button; the Rehber question scans on entry and
  /// shows the guide under the ring.
  final bool showGuide;

  /// The plan's warnings (or "invalid") under the roles; the Rehber question
  /// shows them under its ring instead.
  final bool showWarnings;
  @override
  State<ManualPlanEditor> createState() => _ManualPlanEditorState();
}

class _ManualPlanEditorState extends State<ManualPlanEditor> {
  final _start = {
    for (final role in ManualFlow.roles) role: TextEditingController(),
  };
  final _size = {
    for (final role in ManualFlow.roles) role: TextEditingController(),
  };
  ManualFlow get _manual => widget.flow.manualFlow;
  InstallerState get state => widget.flow.state;

  @override
  void initState() {
    super.initState();
    // The flow changes the fields' strings; the page may not rebuild us.
    widget.flow.addListener(_onFlow);
  }

  @override
  void didUpdateWidget(ManualPlanEditor old) {
    super.didUpdateWidget(old);
    if (old.flow != widget.flow) {
      old.flow.removeListener(_onFlow);
      widget.flow.addListener(_onFlow);
    }
  }

  void _onFlow() {
    if (mounted) setState(() {});
  }

  @override
  void dispose() {
    widget.flow.removeListener(_onFlow);
    for (final controller in [..._start.values, ..._size.values]) {
      controller.dispose();
    }
    super.dispose();
  }

  /// Copies the flow's strings into the fields, only where they differ: the
  /// field being typed in already holds its text, so its caret stays.
  void _sync() {
    for (final role in ManualFlow.roles) {
      if (_start[role]!.text != _manual.start(role)) {
        _start[role]!.text = _manual.start(role);
      }
      if (_size[role]!.text != _manual.size(role)) {
        _size[role]!.text = _manual.size(role);
      }
    }
  }

  Future<void> _scan() async {
    final error = await _manual.scan();
    if (error != null && mounted) {
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(content: Text('${state.t('helper_error')} (${error.code})')),
      );
    }
  }

  /// The two number fields of a role placed in a gap.
  List<Widget> _fields(
    String role, {
    required double width,
    bool dense = false,
  }) {
    return [
      for (final entry in {
        'start': _start[role]!,
        'size': _size[role]!,
      }.entries)
        SizedBox(
          width: width,
          child: TextField(
            key: ValueKey('manual-$role-${entry.key}'),
            enabled: widget.enabled,
            controller: entry.value,
            keyboardType: TextInputType.number,
            inputFormatters: [
              FilteringTextInputFormatter.digitsOnly,
              LengthLimitingTextInputFormatter(10),
            ],
            decoration: InputDecoration(
              labelText: state.t('manual_${entry.key}'),
              isDense: dense,
            ),
            onChanged: (text) => _manual.type(role, entry.key, text),
          ),
        ),
    ];
  }

  Widget _dropdown(
    String role,
    Map<String, ({String text, bool usable})> options, {
    required bool rehber,
  }) {
    final dropdown = DropdownButton<String>(
      key: ValueKey('manual-$role'),
      isExpanded: true,
      itemHeight: null, // Wrap: the end of the line says why not.
      value: _manual.selected(role),
      hint: Text(state.t('manual_choose_target')),
      underline: rehber ? const SizedBox.shrink() : null,
      dropdownColor: rehber ? RoColors.surface : null,
      borderRadius: rehber ? BorderRadius.circular(12) : null,
      items: options.entries
          .map(
            (entry) => DropdownMenuItem(
              value: entry.key,
              enabled: entry.value.usable,
              child: Text(
                entry.value.text,
                style: entry.value.usable
                    ? null
                    : TextStyle(color: Theme.of(context).disabledColor),
              ),
            ),
          )
          .toList(),
      onChanged: !widget.enabled
          ? null
          : (value) => _manual.choose(role, value),
    );
    if (!rehber) return dropdown;
    return DecoratedBox(
      decoration: BoxDecoration(
        color: RoColors.surface,
        borderRadius: BorderRadius.circular(12),
      ),
      child: Padding(
        padding: const EdgeInsets.symmetric(horizontal: 12),
        child: dropdown,
      ),
    );
  }

  Widget _role(String role) {
    final options = _manual.options(role);
    final density = context.dependOnInheritedWidgetOfExactType<RehberDensity>();
    final rehber = density != null;
    final compact = density?.compact ?? false;
    final inGap = _manual.selected(role)?.startsWith('gap:') == true;
    final heading = switch (role) {
      'esp' => 'EFI · /boot/efi · FAT32',
      'boot' => 'Boot · /boot · ext4',
      _ => 'Root · / · Btrfs',
    };
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        SizedBox(height: rehber ? (compact ? 8 : 14) : 12),
        Text(
          heading,
          style: rehber
              ? const TextStyle(
                  fontSize: 15,
                  fontWeight: FontWeight.w700,
                  color: RoColors.text,
                )
              : null,
        ),
        if (rehber) SizedBox(height: compact ? 4 : 6),
        // Without candidates a dropdown cannot open; say what to do instead.
        if (options.values.every((option) => !option.usable))
          Text(state.t('manual_no_target'), key: ValueKey('manual-$role-none')),
        if (role == 'esp' && _manual.unreadEsp != null)
          Text(_manual.unreadEsp!, key: const ValueKey('manual-esp-unread')),
        if (options.isNotEmpty && rehber && inGap)
          // The gap's range sits beside the dropdown while the room allows.
          LayoutBuilder(
            builder: (context, c) {
              final dropdown = _dropdown(role, options, rehber: true);
              if (c.maxWidth >= 480) {
                return Row(
                  crossAxisAlignment: CrossAxisAlignment.center,
                  children: [
                    Expanded(child: dropdown),
                    for (final field in _fields(role, width: 140, dense: true))
                      Padding(
                        padding: const EdgeInsetsDirectional.only(start: 8),
                        child: field,
                      ),
                  ],
                );
              }
              return Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  dropdown,
                  SizedBox(height: compact ? 6 : 10),
                  Wrap(
                    spacing: 8,
                    runSpacing: 6,
                    children: _fields(role, width: 140, dense: true),
                  ),
                ],
              );
            },
          )
        else ...[
          if (options.isNotEmpty) _dropdown(role, options, rehber: rehber),
          if (inGap) ...[
            // Room for the floating field labels below the dropdown's line.
            const SizedBox(height: 10),
            Wrap(
              spacing: 12,
              runSpacing: 8,
              children: _fields(role, width: 155),
            ),
          ],
        ],
        if (role == 'esp' &&
            _manual.selected(role)?.startsWith('existing:') == true)
          Material(
            type: MaterialType.transparency,
            child: CheckboxListTile(
              contentPadding: EdgeInsets.zero,
              dense: rehber,
              value: _manual.formatEsp,
              title: Text(state.t('manual_format_esp')),
              onChanged: !widget.enabled
                  ? null
                  : (value) => _manual.setFormatEsp(value == true),
            ),
          ),
      ],
    );
  }

  @override
  Widget build(BuildContext context) {
    _sync();
    final manual = _manual;
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        if (widget.showGuide) ...[
          const SizedBox(height: 12),
          Text(
            state.t('manual_guide_title'),
            style: Theme.of(context).textTheme.titleSmall,
          ),
          for (final part in ['efi', 'boot', 'root', 'warning'])
            Padding(
              padding: const EdgeInsets.only(top: 6),
              child: Text(state.t('manual_guide_$part')),
            ),
          const SizedBox(height: 12),
          NebulaSecondaryButton(
            label: state.t(
              manual.loading
                  ? 'disk_free_space_loading'
                  : 'disk_free_space_probe',
            ),
            icon: Icons.search_rounded,
            onPressed: manual.loading || !widget.enabled ? null : _scan,
          ),
        ],
        if (manual.snapshot != null) ...[
          for (final role in ManualFlow.roles) _role(role),
          const SizedBox(height: 8),
          if (widget.showWarnings &&
              !manual.invalid &&
              state.selectedManualPlan != null)
            Text(
              manualPlanWarnings(
                state.selectedManualPlan!,
              ).map(state.t).join('\n'),
            ),
          if (widget.showWarnings && manual.invalid)
            Text(
              state.t('manual_invalid'),
              style: TextStyle(color: Theme.of(context).colorScheme.error),
            ),
        ],
      ],
    );
  }
}
