import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:go_router/go_router.dart';

import '../../../../core/desktop/desktop_frame.dart' show DeskColors;
import '../../../../core/desktop/desktop_shortcuts.dart';
import '../../../../core/localization/app_localizations.dart';
import '../../../../core/router/route_names.dart';
import '../../../../core/theme/app_colors.dart';

/// Profile → «اختصارات الكمبيوتر» (owner 11-12): every shortcut on one page,
/// grouped, each with its keys drawn as keyboard caps. Click the caps and
/// press two keys to change it; the switch turns it off; one switch turns all
/// of them off; «الافتراضي» brings the original set back.
class DesktopShortcutsPage extends ConsumerWidget {
  const DesktopShortcutsPage({super.key});

  static const _icons = <DesktopAction, IconData>{
    DesktopAction.newSale: Icons.point_of_sale_rounded,
    DesktopAction.newPurchase: Icons.shopping_cart_outlined,
    DesktopAction.closeSession: Icons.close_rounded,
    DesktopAction.nextSession: Icons.swap_horiz_rounded,
    DesktopAction.home: Icons.home_rounded,
    DesktopAction.invoices: Icons.receipt_long_outlined,
    DesktopAction.customers: Icons.people_alt_outlined,
    DesktopAction.suppliers: Icons.local_shipping_outlined,
    DesktopAction.inventory: Icons.inventory_2_outlined,
    DesktopAction.banks: Icons.account_balance_outlined,
    DesktopAction.debts: Icons.monetization_on_outlined,
    DesktopAction.reports: Icons.assessment_outlined,
    DesktopAction.employees: Icons.badge_outlined,
    DesktopAction.toggleMenu: Icons.view_sidebar_outlined,
    DesktopAction.shortcuts: Icons.keyboard_alt_outlined,
  };

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final l10n = AppLocalizations.of(context);
    final state = ref.watch(desktopShortcutsProvider);
    final notifier = ref.read(desktopShortcutsProvider.notifier);
    return Scaffold(
      backgroundColor: AppColors.background,
      body: Center(
        child: ConstrainedBox(
          constraints: const BoxConstraints(maxWidth: 920),
          child: ListView(
            padding: const EdgeInsets.fromLTRB(24, 20, 24, 40),
            children: [
              Row(
                children: [
                  IconButton(
                    tooltip: l10n.translate('back'),
                    onPressed: () => context.canPop()
                        ? context.pop()
                        : context.go(RouteNames.dashboard),
                    icon: const Icon(Icons.arrow_back_rounded),
                  ),
                  const SizedBox(width: 4),
                  Text(
                    l10n.translate('deskShortcutsTitle'),
                    style: TextStyle(
                      fontFamily: 'Cairo',
                      fontSize: 20,
                      fontWeight: FontWeight.w800,
                      color: AppColors.textPrimary,
                    ),
                  ),
                ],
              ),
              const SizedBox(height: 14),
              _Hero(
                enabled: state.enabled,
                onToggle: notifier.setEnabled,
                onReset: () async {
                  final ok = await showDialog<bool>(
                    context: context,
                    builder: (ctx) => AlertDialog(
                      shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(20)),
                      content: Text(l10n.translate('deskShortcutsResetAsk'),
                          style: const TextStyle(fontFamily: 'Cairo')),
                      actions: [
                        TextButton(
                          onPressed: () => Navigator.pop(ctx, false),
                          child: Text(l10n.translate('cancel')),
                        ),
                        FilledButton(
                          style: FilledButton.styleFrom(
            minimumSize: const Size(0, 44), // the app theme makes buttons full-width
            backgroundColor: DeskColors.blood),
                          onPressed: () => Navigator.pop(ctx, true),
                          child: Text(l10n.translate('deskShortcutsReset')),
                        ),
                      ],
                    ),
                  );
                  if (ok == true) notifier.resetAll();
                },
              ),
              const SizedBox(height: 18),
              for (final group in kDesktopShortcutGroups.entries) ...[
                Padding(
                  padding: const EdgeInsetsDirectional.fromSTEB(6, 10, 6, 8),
                  child: Text(
                    l10n.translate(group.key),
                    style: TextStyle(
                      fontFamily: 'Cairo',
                      fontSize: 13,
                      fontWeight: FontWeight.w800,
                      color: AppColors.textSecondary,
                    ),
                  ),
                ),
                Container(
                  decoration: BoxDecoration(
                    color: AppColors.surface,
                    borderRadius: BorderRadius.circular(18),
                    border: Border.all(color: AppColors.border),
                  ),
                  child: Column(
                    children: [
                      for (var i = 0; i < group.value.length; i++) ...[
                        if (i > 0) Divider(height: 1, color: AppColors.divider, indent: 64),
                        _ShortcutRow(
                          action: group.value[i],
                          icon: _icons[group.value[i]]!,
                          keys: state.keys[group.value[i]]!,
                          on: state.isOn(group.value[i]),
                          allEnabled: state.enabled,
                          onToggle: (v) => notifier.setOn(group.value[i], v),
                          onEdit: () => _edit(context, ref, group.value[i]),
                        ),
                      ],
                    ],
                  ),
                ),
              ],
              const SizedBox(height: 16),
              Text(
                l10n.translate('deskShortcutsFoot'),
                textAlign: TextAlign.center,
                style: TextStyle(fontFamily: 'Cairo', fontSize: 11.5, color: AppColors.textTertiary),
              ),
            ],
          ),
        ),
      ),
    );
  }

  Future<void> _edit(BuildContext context, WidgetRef ref, DesktopAction action) async {
    final combo = await showDialog<DesktopKeys>(
      context: context,
      builder: (_) => _RecordDialog(action: action),
    );
    if (combo == null) return;
    final state = ref.read(desktopShortcutsProvider);
    final other = state.conflict(action, combo);
    ref.read(desktopShortcutsProvider.notifier).bind(action, combo);
    if (other != null && context.mounted) {
      final l10n = AppLocalizations.of(context);
      ScaffoldMessenger.of(context).showSnackBar(SnackBar(
        behavior: SnackBarBehavior.floating,
        content: Text(
          l10n.translate('deskShortcutSwapped', params: {
            'other': l10n.translate(desktopActionLabelKey(other)),
          }),
          style: const TextStyle(fontFamily: 'Cairo'),
        ),
      ));
    }
  }
}

class _Hero extends StatelessWidget {
  const _Hero({required this.enabled, required this.onToggle, required this.onReset});
  final bool enabled;
  final ValueChanged<bool> onToggle;
  final VoidCallback onReset;

  @override
  Widget build(BuildContext context) {
    final l10n = AppLocalizations.of(context);
    return Container(
      padding: const EdgeInsets.all(20),
      decoration: BoxDecoration(
        borderRadius: BorderRadius.circular(22),
        gradient: const LinearGradient(
          begin: Alignment.topLeft,
          end: Alignment.bottomRight,
          colors: [DeskColors.garnet, DeskColors.blood, DeskColors.liver],
        ),
        boxShadow: [
          BoxShadow(color: DeskColors.blood.withAlpha(60), blurRadius: 24, offset: const Offset(0, 10)),
        ],
      ),
      child: Row(
        children: [
          Container(
            width: 58,
            height: 58,
            decoration: BoxDecoration(
              color: Colors.white.withAlpha(30),
              borderRadius: BorderRadius.circular(18),
              border: Border.all(color: Colors.white.withAlpha(60)),
            ),
            child: const Icon(Icons.keyboard_alt_rounded, color: Colors.white, size: 30),
          ),
          const SizedBox(width: 16),
          Expanded(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Text(
                  l10n.translate('deskShortcutsHeroTitle'),
                  style: const TextStyle(
                    fontFamily: 'Cairo',
                    fontSize: 16,
                    fontWeight: FontWeight.w800,
                    color: Colors.white,
                  ),
                ),
                const SizedBox(height: 2),
                Text(
                  l10n.translate('deskShortcutsHeroBody'),
                  style: TextStyle(
                    fontFamily: 'Cairo',
                    fontSize: 12,
                    height: 1.5,
                    color: Colors.white.withAlpha(215),
                  ),
                ),
              ],
            ),
          ),
          const SizedBox(width: 12),
          Column(
            children: [
              Switch(
                value: enabled,
                onChanged: onToggle,
                activeThumbColor: DeskColors.champagne,
                activeTrackColor: Colors.white.withAlpha(90),
              ),
              TextButton.icon(
                onPressed: onReset,
                style: TextButton.styleFrom(foregroundColor: Colors.white),
                icon: const Icon(Icons.restart_alt_rounded, size: 18),
                label: Text(l10n.translate('deskShortcutsReset'),
                    style: const TextStyle(fontFamily: 'Cairo', fontWeight: FontWeight.w700)),
              ),
            ],
          ),
        ],
      ),
    );
  }
}

class _ShortcutRow extends StatefulWidget {
  const _ShortcutRow({
    required this.action,
    required this.icon,
    required this.keys,
    required this.on,
    required this.allEnabled,
    required this.onToggle,
    required this.onEdit,
  });

  final DesktopAction action;
  final IconData icon;
  final DesktopKeys keys;
  final bool on;
  final bool allEnabled;
  final ValueChanged<bool> onToggle;
  final VoidCallback onEdit;

  @override
  State<_ShortcutRow> createState() => _ShortcutRowState();
}

class _ShortcutRowState extends State<_ShortcutRow> {
  bool _hover = false;

  @override
  Widget build(BuildContext context) {
    final l10n = AppLocalizations.of(context);
    final dim = !widget.on;
    return MouseRegion(
      onEnter: (_) => setState(() => _hover = true),
      onExit: (_) => setState(() => _hover = false),
      child: AnimatedContainer(
        duration: const Duration(milliseconds: 150),
        color: _hover ? AppColors.primary.withAlpha(10) : Colors.transparent,
        padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 12),
        child: Row(
          children: [
            Container(
              width: 36,
              height: 36,
              decoration: BoxDecoration(
                color: AppColors.primary.withAlpha(dim ? 10 : 22),
                borderRadius: BorderRadius.circular(11),
              ),
              child: Icon(widget.icon, size: 19, color: AppColors.primary.withAlpha(dim ? 110 : 255)),
            ),
            const SizedBox(width: 12),
            Expanded(
              child: Text(
                l10n.translate(desktopActionLabelKey(widget.action)),
                style: TextStyle(
                  fontFamily: 'Cairo',
                  fontSize: 13.5,
                  fontWeight: FontWeight.w700,
                  color: dim ? AppColors.textTertiary : AppColors.textPrimary,
                ),
              ),
            ),
            Tooltip(
              message: l10n.translate('deskShortcutEdit'),
              child: InkWell(
                borderRadius: BorderRadius.circular(10),
                onTap: widget.onEdit,
                child: Padding(
                  padding: const EdgeInsets.all(4),
                  child: Opacity(
                    opacity: dim ? 0.45 : 1,
                    child: KeyCaps(keys: widget.keys),
                  ),
                ),
              ),
            ),
            const SizedBox(width: 10),
            Switch(
              value: widget.on,
              onChanged: widget.allEnabled ? widget.onToggle : null,
              activeThumbColor: AppColors.primary,
            ),
          ],
        ),
      ),
    );
  }
}

/// Keys drawn as keyboard caps: [Ctrl] + [N].
class KeyCaps extends StatelessWidget {
  const KeyCaps({super.key, required this.keys});
  final DesktopKeys keys;

  @override
  Widget build(BuildContext context) {
    final parts = keys.label.split(' + ');
    return Directionality(
      textDirection: TextDirection.ltr,
      child: Row(
        mainAxisSize: MainAxisSize.min,
        children: [
          for (var i = 0; i < parts.length; i++) ...[
            if (i > 0)
              Padding(
                padding: const EdgeInsets.symmetric(horizontal: 4),
                child: Text('+', style: TextStyle(color: AppColors.textTertiary, fontWeight: FontWeight.w700)),
              ),
            _Cap(parts[i]),
          ],
        ],
      ),
    );
  }
}

class _Cap extends StatelessWidget {
  const _Cap(this.text);
  final String text;

  @override
  Widget build(BuildContext context) {
    final dark = Theme.of(context).brightness == Brightness.dark;
    // A fixed height: `alignment` would otherwise stretch the cap to fill a
    // taller parent (the capture box in the edit dialog).
    return Container(
      height: 30,
      constraints: const BoxConstraints(minWidth: 30),
      padding: const EdgeInsets.symmetric(horizontal: 9),
      decoration: BoxDecoration(
        color: dark ? const Color(0xFF2A2C33) : Colors.white,
        borderRadius: BorderRadius.circular(8),
        border: Border.all(color: dark ? const Color(0xFF3A3D45) : const Color(0xFFD9CFD2)),
        boxShadow: [
          BoxShadow(
            color: dark ? Colors.black.withAlpha(120) : const Color(0xFFCDBFC3),
            offset: const Offset(0, 2),
          ),
        ],
      ),
      alignment: Alignment.center,
      child: Text(
        text,
        style: TextStyle(
          fontFamily: 'Cairo',
          fontSize: 12,
          fontWeight: FontWeight.w800,
          color: AppColors.textPrimary,
        ),
      ),
    );
  }
}

/// «Press the two keys now» — records Ctrl/Alt (+Shift) + one key.
class _RecordDialog extends StatefulWidget {
  const _RecordDialog({required this.action});
  final DesktopAction action;

  @override
  State<_RecordDialog> createState() => _RecordDialogState();
}

class _RecordDialogState extends State<_RecordDialog> {
  final _focus = FocusNode();
  DesktopKeys? _combo;
  bool _needsModifier = false;

  static final _modifiers = {
    LogicalKeyboardKey.controlLeft,
    LogicalKeyboardKey.controlRight,
    LogicalKeyboardKey.altLeft,
    LogicalKeyboardKey.altRight,
    LogicalKeyboardKey.shiftLeft,
    LogicalKeyboardKey.shiftRight,
    LogicalKeyboardKey.metaLeft,
    LogicalKeyboardKey.metaRight,
  };

  @override
  void dispose() {
    _focus.dispose();
    super.dispose();
  }

  KeyEventResult _onKey(FocusNode node, KeyEvent event) {
    if (event is! KeyDownEvent) return KeyEventResult.handled;
    if (event.logicalKey == LogicalKeyboardKey.escape) {
      Navigator.pop(context);
      return KeyEventResult.handled;
    }
    if (_modifiers.contains(event.logicalKey)) return KeyEventResult.handled;
    final hw = HardwareKeyboard.instance;
    final combo = DesktopKeys(event.logicalKey,
        ctrl: hw.isControlPressed, alt: hw.isAltPressed, shift: hw.isShiftPressed);
    setState(() {
      _needsModifier = !combo.usable;
      _combo = combo.usable ? combo : null;
    });
    return KeyEventResult.handled;
  }

  @override
  Widget build(BuildContext context) {
    final l10n = AppLocalizations.of(context);
    return AlertDialog(
      shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(22)),
      title: Text(
        l10n.translate(desktopActionLabelKey(widget.action)),
        style: const TextStyle(fontFamily: 'Cairo', fontWeight: FontWeight.w800),
      ),
      content: Focus(
        focusNode: _focus,
        autofocus: true,
        onKeyEvent: _onKey,
        child: SizedBox(
          width: 360,
          child: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              Container(
                height: 84,
                width: double.infinity,
                decoration: BoxDecoration(
                  color: AppColors.primary.withAlpha(12),
                  borderRadius: BorderRadius.circular(16),
                  border: Border.all(color: AppColors.primary.withAlpha(60)),
                ),
                alignment: Alignment.center,
                child: _combo == null
                    ? Text(
                        l10n.translate('deskShortcutPress'),
                        style: TextStyle(fontFamily: 'Cairo', color: AppColors.textSecondary),
                      )
                    : KeyCaps(keys: _combo!),
              ),
              if (_needsModifier) ...[
                const SizedBox(height: 10),
                Text(
                  l10n.translate('deskShortcutNeedCtrl'),
                  style: const TextStyle(fontFamily: 'Cairo', fontSize: 12, color: AppColors.danger),
                ),
              ],
            ],
          ),
        ),
      ),
      actions: [
        TextButton(
          onPressed: () => Navigator.pop(context),
          child: Text(l10n.translate('cancel')),
        ),
        FilledButton(
          style: FilledButton.styleFrom(
            minimumSize: const Size(0, 44), // the app theme makes buttons full-width
            backgroundColor: DeskColors.blood),
          onPressed: _combo == null ? null : () => Navigator.pop(context, _combo),
          child: Text(l10n.translate('save')),
        ),
      ],
    );
  }
}
