import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:go_router/go_router.dart';

import '../../../core/theme/app_colors.dart';
import '../domain/workspace_features.dart';
import 'workspace_providers.dart';
import 'workspace_strings.dart';

/// «تخصيص الأعمال»: every business feature with its switch. Opened from the
/// profile, from a hidden page («تفعيلها») or from Sara with `?focus=<feature>`
/// — that switch is scrolled to and highlighted.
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
  Set<WorkspaceFeature>? _draft;

  @override
  void initState() {
    super.initState();
    final f = widget.focus;
    if (f != null) {
      WidgetsBinding.instance.addPostFrameCallback((_) async {
        final ctx = _keys[f]?.currentContext;
        if (ctx != null) {
          await Scrollable.ensureVisible(ctx,
              duration: const Duration(milliseconds: 450), alignment: 0.3, curve: Curves.easeOutCubic);
        }
        if (mounted) _pulse.repeat(reverse: true, period: const Duration(milliseconds: 900));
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

  Future<void> _set(Set<WorkspaceFeature> next, {bool everything = false}) async {
    final p = ref.read(workspaceProfileProvider);
    setState(() => _draft = everything ? null : next);
    await ref.read(workspaceProfileProvider.notifier).save(WorkspaceProfile(
          features: everything ? null : next,
          activity: p.activity,
          answers: p.answers,
        ));
    if (!mounted) return;
    HapticFeedback.selectionClick();
  }

  @override
  Widget build(BuildContext context) {
    final profile = ref.watch(workspaceProfileProvider);
    final can = ref.watch(canCustomizeWorkspaceProvider);
    final enabled = _draft ?? profile.enabled;
    final arabic = wsArabic(context);

    return Scaffold(
      backgroundColor: AppColors.background,
      appBar: AppBar(
        title: Text(ws(context, 'title'),
            style: const TextStyle(fontFamily: 'Cairo', fontWeight: FontWeight.w800)),
        centerTitle: true,
        leading: BackButton(onPressed: () => context.canPop() ? context.pop() : context.go('/dashboard')),
      ),
      body: ListView(
        padding: const EdgeInsets.fromLTRB(16, 8, 16, 28),
        children: [
          _hero(context, enabled, can),
          const SizedBox(height: 12),
          if (!can) _note(Icons.lock_outline_rounded, ws(context, 'ownerOnly'), AppColors.warning),
          for (final (group, feats) in kWorkspaceGroups) ...[
            Padding(
              padding: const EdgeInsetsDirectional.only(start: 4, top: 14, bottom: 6),
              child: Text(wsGroupName(group, arabic),
                  style: TextStyle(
                      fontFamily: 'Cairo',
                      fontSize: 13,
                      fontWeight: FontWeight.w800,
                      color: AppColors.textSecondary)),
            ),
            for (final f in feats) _featureCard(context, f, enabled, can),
          ],
          const SizedBox(height: 14),
          _alwaysOn(context),
          const SizedBox(height: 10),
          _note(Icons.shield_outlined, ws(context, 'dataSafe'), AppColors.success),
          if (can) ...[
            const SizedBox(height: 16),
            OutlinedButton.icon(
              key: const Key('ws-redo'),
              onPressed: () => context.push('/business-setup?redo=1'),
              style: OutlinedButton.styleFrom(
                minimumSize: const Size.fromHeight(48),
                side: BorderSide(color: AppColors.border),
                shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(14)),
              ),
              icon: const Icon(Icons.quiz_outlined),
              label: Text(ws(context, 'redo'),
                  style: const TextStyle(fontFamily: 'Cairo', fontWeight: FontWeight.w700)),
            ),
          ],
        ],
      ),
    );
  }

  Widget _hero(BuildContext context, Set<WorkspaceFeature> enabled, bool can) {
    final all = enabled.length == WorkspaceFeature.values.length;
    return Container(
      padding: const EdgeInsets.all(16),
      decoration: BoxDecoration(
        gradient: const LinearGradient(
            colors: [Color(0xFFC01838), AppColors.primary, Color(0xFF7A1020)],
            begin: Alignment.topRight,
            end: Alignment.bottomLeft),
        borderRadius: BorderRadius.circular(20),
      ),
      child: Row(
        children: [
          Container(
            width: 48,
            height: 48,
            decoration: BoxDecoration(
                color: Colors.white.withAlpha(30), borderRadius: BorderRadius.circular(14)),
            child: const Icon(Icons.dashboard_customize_rounded, color: Colors.white),
          ),
          const SizedBox(width: 12),
          Expanded(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Text('${enabled.length} / ${WorkspaceFeature.values.length}',
                    style: const TextStyle(
                        fontFamily: 'Cairo', fontSize: 20, fontWeight: FontWeight.w900, color: Colors.white)),
                Text(ws(context, 'tileSub'),
                    style: TextStyle(fontFamily: 'Cairo', fontSize: 12, color: Colors.white.withAlpha(200))),
              ],
            ),
          ),
          if (can && !all)
            FilledButton(
              key: const Key('ws-all'),
              style: FilledButton.styleFrom(
                  backgroundColor: Colors.white,
                  foregroundColor: AppColors.primary,
                  shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(12))),
              onPressed: () => _set(WorkspaceFeature.values.toSet(), everything: true),
              child: Text(ws(context, 'allFeatures'),
                  style: const TextStyle(fontFamily: 'Cairo', fontWeight: FontWeight.w800)),
            ),
        ],
      ),
    );
  }

  Widget _featureCard(BuildContext context, WorkspaceFeature f, Set<WorkspaceFeature> enabled, bool can) {
    final on = enabled.contains(f);
    final needsTrade = f == WorkspaceFeature.returns &&
        !enabled.contains(WorkspaceFeature.sales) &&
        !enabled.contains(WorkspaceFeature.purchases);
    final inc = switch (f) {
      WorkspaceFeature.inventory => ws(context, 'f_inventory_inc'),
      WorkspaceFeature.sales => ws(context, 'f_sales_inc'),
      _ => null,
    };
    final focused = widget.focus == f;
    return AnimatedBuilder(
      key: _keys[f],
      animation: _pulse,
      builder: (context, child) {
        final glow = focused ? _pulse.value : 0.0;
        return Container(
          margin: const EdgeInsets.only(bottom: 8),
          decoration: BoxDecoration(
            color: AppColors.surface,
            borderRadius: BorderRadius.circular(16),
            border: Border.all(
              color: focused
                  ? Color.lerp(AppColors.primary.withAlpha(120), AppColors.primary, glow)!
                  : (on ? AppColors.primary.withAlpha(60) : AppColors.border.withAlpha(120)),
              width: focused ? 1.6 + glow : 1,
            ),
            boxShadow: [
              if (focused)
                BoxShadow(color: AppColors.primary.withAlpha((70 * glow).round()), blurRadius: 18),
            ],
          ),
          child: child,
        );
      },
      child: Material(
        type: MaterialType.transparency,
        child: InkWell(
          key: Key('ws-feature-${f.name}'),
          borderRadius: BorderRadius.circular(16),
          onTap: can ? () => _set(WorkspaceRules.toggle(enabled, f, !on)) : null,
          onLongPress: () => _explain(context, f),
          child: Padding(
            padding: const EdgeInsets.fromLTRB(12, 10, 6, 10),
            child: Row(
              children: [
                AnimatedContainer(
                  duration: const Duration(milliseconds: 200),
                  width: 42,
                  height: 42,
                  decoration: BoxDecoration(
                    color: (on ? AppColors.primary : AppColors.textTertiary).withAlpha(on ? 26 : 20),
                    borderRadius: BorderRadius.circular(12),
                  ),
                  child: Icon(wsFeatureIcon(f),
                      color: on ? AppColors.primary : AppColors.textTertiary, size: 22),
                ),
                const SizedBox(width: 12),
                Expanded(
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Text(wsFeatureName(f, arabic: wsArabic(context)),
                          style: TextStyle(
                              fontFamily: 'Cairo',
                              fontSize: 14,
                              fontWeight: FontWeight.w800,
                              color: on ? AppColors.textPrimary : AppColors.textSecondary)),
                      Text(ws(context, 'f_${f.name}_help'),
                          style: TextStyle(
                              fontFamily: 'Cairo', fontSize: 11.5, height: 1.4, color: AppColors.textTertiary)),
                      if (inc != null)
                        Text(ws(context, 'includes', {'list': inc}),
                            style: TextStyle(
                                fontFamily: 'Cairo',
                                fontSize: 11,
                                fontWeight: FontWeight.w700,
                                color: AppColors.primary.withAlpha(200))),
                      if (needsTrade)
                        Text(ws(context, 'needsSales'),
                            style: const TextStyle(
                                fontFamily: 'Cairo', fontSize: 11, color: AppColors.warning)),
                    ],
                  ),
                ),
                Switch.adaptive(
                  key: Key('ws-switch-${f.name}'),
                  value: on,
                  activeTrackColor: AppColors.primary,
                  onChanged: can ? (v) => _set(WorkspaceRules.toggle(enabled, f, v)) : null,
                ),
              ],
            ),
          ),
        ),
      ),
    );
  }

  void _explain(BuildContext context, WorkspaceFeature f) {
    HapticFeedback.mediumImpact();
    showWorkspaceExplanation(context,
        icon: wsFeatureIcon(f),
        title: wsFeatureName(f, arabic: wsArabic(context)),
        body: ws(context, 'f_${f.name}_help'));
  }

  Widget _alwaysOn(BuildContext context) => Container(
        padding: const EdgeInsets.all(12),
        decoration: BoxDecoration(
          color: AppColors.surfaceVariant.withAlpha(120),
          borderRadius: BorderRadius.circular(14),
        ),
        child: Row(
          children: [
            const Icon(Icons.push_pin_rounded, color: AppColors.primary, size: 20),
            const SizedBox(width: 10),
            Expanded(
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Text(ws(context, 'alwaysOn'),
                      style: TextStyle(
                          fontFamily: 'Cairo', fontWeight: FontWeight.w800, color: AppColors.textPrimary)),
                  Text(ws(context, 'alwaysOnBody'),
                      style: TextStyle(fontFamily: 'Cairo', fontSize: 11.5, color: AppColors.textTertiary)),
                ],
              ),
            ),
          ],
        ),
      );

  Widget _note(IconData icon, String text, Color color) => Container(
        margin: const EdgeInsets.only(bottom: 4),
        padding: const EdgeInsets.all(12),
        decoration: BoxDecoration(
          color: color.withAlpha(20),
          borderRadius: BorderRadius.circular(14),
        ),
        child: Row(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Icon(icon, color: color, size: 18),
            const SizedBox(width: 8),
            Expanded(
              child: Text(text,
                  style: TextStyle(fontFamily: 'Cairo', fontSize: 12, height: 1.5, color: color)),
            ),
          ],
        ),
      );
}

/// The long-press explanation (questions, options, features).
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
              decoration:
                  BoxDecoration(color: AppColors.border, borderRadius: BorderRadius.circular(2))),
          const SizedBox(height: 18),
          Container(
            width: 56,
            height: 56,
            decoration: BoxDecoration(
                color: AppColors.primary.withAlpha(24), borderRadius: BorderRadius.circular(16)),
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
