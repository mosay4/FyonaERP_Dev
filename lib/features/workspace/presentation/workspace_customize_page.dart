import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:go_router/go_router.dart';

import '../../../core/theme/app_colors.dart';
import '../domain/workspace_features.dart';
import 'workspace_providers.dart';
import 'workspace_strings.dart';

/// «تخصيص الأعمال»: one tidy row per feature (icon, name, switch). Its
/// explanation shows only when the row is tapped. Opened from the profile,
/// a hidden page («تفعيلها») or Sara with `?focus=<feature>` — that row is
/// scrolled to, opened and highlighted.
class WorkspaceCustomizePage extends ConsumerStatefulWidget {
  const WorkspaceCustomizePage({super.key, this.focus});

  static const route = '/business/workspace';
  final WorkspaceFeature? focus;

  @override
  ConsumerState<WorkspaceCustomizePage> createState() => _WorkspaceCustomizePageState();
}

class _WorkspaceCustomizePageState extends ConsumerState<WorkspaceCustomizePage>
    with SingleTickerProviderStateMixin {
  final _keys = {for (final f in WorkspaceFeature.values) f: GlobalKey()};
  late final AnimationController _pulse =
      AnimationController(vsync: this, duration: const Duration(milliseconds: 900));
  WorkspaceFeature? _open;

  @override
  void initState() {
    super.initState();
    _open = widget.focus;
    final f = widget.focus;
    if (f != null) {
      WidgetsBinding.instance.addPostFrameCallback((_) async {
        final ctx = _keys[f]?.currentContext;
        if (ctx != null) {
          await Scrollable.ensureVisible(ctx,
              duration: const Duration(milliseconds: 450), alignment: 0.3, curve: Curves.easeOutCubic);
        }
        if (!mounted) return;
        _pulse.repeat(reverse: true);
        Future.delayed(const Duration(milliseconds: 3600), () {
          if (mounted) _pulse.animateTo(0);
        });
      });
    }
  }

  @override
  void dispose() {
    _pulse.dispose();
    super.dispose();
  }

  Future<void> _save(Set<WorkspaceFeature>? features) async {
    final p = ref.read(workspaceProfileProvider);
    HapticFeedback.selectionClick();
    await ref.read(workspaceProfileProvider.notifier).save(WorkspaceProfile(
          features: features == null || features.length == WorkspaceFeature.values.length
              ? null
              : features,
          activity: p.activity,
          answers: p.answers,
        ));
  }

  @override
  Widget build(BuildContext context) {
    final profile = ref.watch(workspaceProfileProvider);
    final can = ref.watch(canCustomizeWorkspaceProvider);
    final enabled = profile.enabled;
    final arabic = wsArabic(context);
    final total = WorkspaceFeature.values.length;

    return Scaffold(
      backgroundColor: AppColors.background,
      appBar: AppBar(
        title: Text(ws(context, 'title'),
            style: const TextStyle(fontFamily: 'Cairo', fontWeight: FontWeight.w800, fontSize: 17)),
        centerTitle: true,
        leading: BackButton(onPressed: () => context.canPop() ? context.pop() : context.go('/dashboard')),
      ),
      body: ListView(
        padding: const EdgeInsets.fromLTRB(16, 4, 16, 28),
        children: [
          // ── summary: one line ──
          Container(
            key: const Key('ws-summary'),
            padding: const EdgeInsets.fromLTRB(14, 10, 10, 10),
            decoration: BoxDecoration(
              color: AppColors.surface,
              borderRadius: BorderRadius.circular(16),
            ),
            child: Row(
              children: [
                SizedBox(
                  width: 40,
                  height: 40,
                  child: Stack(
                    alignment: Alignment.center,
                    children: [
                      CircularProgressIndicator(
                        value: enabled.length / total,
                        strokeWidth: 4,
                        backgroundColor: AppColors.border.withAlpha(120),
                        valueColor: const AlwaysStoppedAnimation(AppColors.primary),
                      ),
                      Text('${enabled.length}',
                          style: const TextStyle(
                              fontFamily: 'Cairo', fontWeight: FontWeight.w900, color: AppColors.primary)),
                    ],
                  ),
                ),
                const SizedBox(width: 12),
                Expanded(
                  child: Text('${enabled.length} / $total ${ws(context, 'shown')}',
                      style: TextStyle(
                          fontFamily: 'Cairo',
                          fontSize: 14,
                          fontWeight: FontWeight.w800,
                          color: AppColors.textPrimary)),
                ),
                if (can && enabled.length < total)
                  TextButton(
                    key: const Key('ws-all'),
                    style: TextButton.styleFrom(
                        minimumSize: const Size(0, 40),
                        padding: const EdgeInsets.symmetric(horizontal: 12),
                        foregroundColor: AppColors.primary),
                    onPressed: () => _save(null),
                    child: Text(ws(context, 'showAll'),
                        style: const TextStyle(fontFamily: 'Cairo', fontWeight: FontWeight.w800)),
                  ),
              ],
            ),
          ),
          if (!can)
            Padding(
              padding: const EdgeInsets.only(top: 10),
              child: Row(
                children: [
                  const Icon(Icons.lock_outline_rounded, size: 16, color: AppColors.warning),
                  const SizedBox(width: 6),
                  Expanded(
                    child: Text(ws(context, 'ownerOnly'),
                        style: const TextStyle(fontFamily: 'Cairo', fontSize: 12, color: AppColors.warning)),
                  ),
                ],
              ),
            ),
          // ── features, grouped ──
          for (final (group, feats) in kWorkspaceGroups) ...[
            Padding(
              padding: const EdgeInsetsDirectional.only(start: 6, top: 18, bottom: 6),
              child: Text(wsGroupName(group, arabic),
                  style: TextStyle(
                      fontFamily: 'Cairo', fontSize: 12.5, fontWeight: FontWeight.w800, color: AppColors.textTertiary)),
            ),
            Container(
              decoration: BoxDecoration(color: AppColors.surface, borderRadius: BorderRadius.circular(16)),
              clipBehavior: Clip.antiAlias,
              child: Column(
                children: [
                  for (var i = 0; i < feats.length; i++) ...[
                    if (i > 0) Divider(height: 1, indent: 62, color: AppColors.border.withAlpha(110)),
                    _row(context, feats[i], enabled, can),
                  ],
                ],
              ),
            ),
          ],
          // ── always shown + redo: quiet footer ──
          Padding(
            padding: const EdgeInsets.fromLTRB(6, 16, 6, 0),
            child: Row(
              children: [
                const Icon(Icons.push_pin_rounded, size: 15, color: AppColors.primary),
                const SizedBox(width: 6),
                Expanded(
                  child: Text('${ws(context, 'alwaysOn')}: ${ws(context, 'alwaysOnBody')}',
                      style: TextStyle(fontFamily: 'Cairo', fontSize: 11.5, color: AppColors.textTertiary)),
                ),
              ],
            ),
          ),
          if (can)
            Padding(
              padding: const EdgeInsets.only(top: 16),
              child: OutlinedButton.icon(
                key: const Key('ws-redo'),
                onPressed: () => context.push('/business-setup?redo=1'),
                style: OutlinedButton.styleFrom(
                  minimumSize: const Size.fromHeight(50),
                  side: BorderSide(color: AppColors.border),
                  shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(14)),
                ),
                icon: const Icon(Icons.quiz_outlined),
                label: Text(ws(context, 'redo'),
                    style: const TextStyle(fontFamily: 'Cairo', fontWeight: FontWeight.w700)),
              ),
            ),
        ],
      ),
    );
  }

  Widget _row(BuildContext context, WorkspaceFeature f, Set<WorkspaceFeature> enabled, bool can) {
    final on = enabled.contains(f);
    final open = _open == f;
    final focused = widget.focus == f;
    final inc = switch (f) {
      WorkspaceFeature.inventory => ws(context, 'f_inventory_inc'),
      WorkspaceFeature.sales => ws(context, 'f_sales_inc'),
      _ => null,
    };
    return AnimatedBuilder(
      key: _keys[f],
      animation: _pulse,
      builder: (context, child) => DecoratedBox(
        decoration: BoxDecoration(
          color: focused ? AppColors.primary.withAlpha((40 * _pulse.value).round()) : Colors.transparent,
        ),
        child: child,
      ),
      child: Material(
        type: MaterialType.transparency,
        child: InkWell(
          key: Key('ws-feature-${f.name}'),
          onTap: () => setState(() => _open = open ? null : f),
          onLongPress: () => setState(() => _open = f),
          child: Padding(
            padding: const EdgeInsets.fromLTRB(12, 8, 6, 8),
            child: Column(
              children: [
                Row(
                  children: [
                    AnimatedContainer(
                      duration: const Duration(milliseconds: 200),
                      width: 38,
                      height: 38,
                      decoration: BoxDecoration(
                        color: on ? AppColors.primary.withAlpha(24) : AppColors.surfaceVariant.withAlpha(150),
                        borderRadius: BorderRadius.circular(11),
                      ),
                      child: Icon(wsFeatureIcon(f),
                          color: on ? AppColors.primary : AppColors.textTertiary, size: 20),
                    ),
                    const SizedBox(width: 12),
                    Expanded(
                      child: Text(wsFeatureName(f, arabic: wsArabic(context)),
                          style: TextStyle(
                              fontFamily: 'Cairo',
                              fontSize: 14,
                              fontWeight: FontWeight.w700,
                              color: on ? AppColors.textPrimary : AppColors.textTertiary)),
                    ),
                    AnimatedRotation(
                      turns: open ? 0.5 : 0,
                      duration: const Duration(milliseconds: 200),
                      child: Icon(Icons.expand_more_rounded, size: 18, color: AppColors.textTertiary),
                    ),
                    Switch.adaptive(
                      key: Key('ws-switch-${f.name}'),
                      value: on,
                      activeTrackColor: AppColors.primary,
                      onChanged: can ? (v) => _save(WorkspaceRules.toggle(enabled, f, v)) : null,
                    ),
                  ],
                ),
                AnimatedSize(
                  duration: const Duration(milliseconds: 220),
                  curve: Curves.easeOutCubic,
                  alignment: Alignment.topCenter,
                  child: open
                      ? Padding(
                          key: Key('ws-details-${f.name}'),
                          padding: const EdgeInsetsDirectional.fromSTEB(50, 2, 8, 8),
                          child: Container(
                            width: double.infinity,
                            padding: const EdgeInsets.all(10),
                            decoration: BoxDecoration(
                              color: AppColors.primary.withAlpha(12),
                              borderRadius: BorderRadius.circular(12),
                            ),
                            child: Column(
                              crossAxisAlignment: CrossAxisAlignment.start,
                              children: [
                                Text(ws(context, 'f_${f.name}_help'),
                                    style: TextStyle(
                                        fontFamily: 'Cairo',
                                        fontSize: 12.5,
                                        height: 1.5,
                                        color: AppColors.textSecondary)),
                                if (inc != null)
                                  Padding(
                                    padding: const EdgeInsets.only(top: 4),
                                    child: Text(ws(context, 'includes', {'list': inc}),
                                        style: const TextStyle(
                                            fontFamily: 'Cairo',
                                            fontSize: 11.5,
                                            fontWeight: FontWeight.w700,
                                            color: AppColors.primary)),
                                  ),
                                Padding(
                                  padding: const EdgeInsets.only(top: 6),
                                  child: Row(
                                    children: [
                                      const Icon(Icons.shield_outlined, size: 13, color: AppColors.success),
                                      const SizedBox(width: 4),
                                      Expanded(
                                        child: Text(ws(context, 'dataSafeShort'),
                                            style: const TextStyle(
                                                fontFamily: 'Cairo', fontSize: 11, color: AppColors.success)),
                                      ),
                                    ],
                                  ),
                                ),
                              ],
                            ),
                          ),
                        )
                      : const SizedBox(width: double.infinity),
                ),
              ],
            ),
          ),
        ),
      ),
    );
  }
}

/// The long-press explanation (questions, options, activities).
Future<void> showWorkspaceExplanation(BuildContext context,
    {required IconData icon, required String title, required String body}) {
  return showModalBottomSheet<void>(
    context: context,
    backgroundColor: AppColors.surface,
    shape: const RoundedRectangleBorder(borderRadius: BorderRadius.vertical(top: Radius.circular(24))),
    builder: (ctx) => Padding(
      key: const Key('ws-explain'),
      padding: const EdgeInsets.fromLTRB(20, 14, 20, 28),
      child: Column(
        mainAxisSize: MainAxisSize.min,
        children: [
          Container(
              width: 40,
              height: 4,
              decoration: BoxDecoration(color: AppColors.border, borderRadius: BorderRadius.circular(2))),
          const SizedBox(height: 18),
          Container(
            width: 56,
            height: 56,
            decoration:
                BoxDecoration(color: AppColors.primary.withAlpha(24), borderRadius: BorderRadius.circular(16)),
            child: Icon(icon, color: AppColors.primary, size: 28),
          ),
          const SizedBox(height: 12),
          Text(title,
              textAlign: TextAlign.center,
              style: TextStyle(
                  fontFamily: 'Cairo', fontSize: 16, fontWeight: FontWeight.w800, color: AppColors.textPrimary)),
          const SizedBox(height: 8),
          Text(body,
              textAlign: TextAlign.center,
              style: TextStyle(fontFamily: 'Cairo', fontSize: 13.5, height: 1.6, color: AppColors.textSecondary)),
        ],
      ),
    ),
  );
}
