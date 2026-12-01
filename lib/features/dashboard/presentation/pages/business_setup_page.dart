import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:go_router/go_router.dart';
import 'package:shared_preferences/shared_preferences.dart';

import '../../../../core/localization/app_localizations.dart';
import '../../../../core/network/api_client.dart';
import '../../../../core/router/route_names.dart';
import '../../../../core/services/currency/business_currency_scope.dart'
    show bizEnabledCurrenciesProvider;
import '../../../../core/theme/app_colors.dart';
import '../../../../core/utils/currency_formatter.dart' show currencyName;
import '../../../auth/presentation/providers/auth_provider.dart';
import '../../../inventory/presentation/providers/warehouse_settings.dart';
import '../../../reports/data/business_report_rates.dart';
import '../../../subscription/presentation/providers/subscription_providers.dart';
import '../../../workspace/domain/workspace_features.dart';
import '../../../workspace/presentation/workspace_customize_page.dart'
    show showWorkspaceExplanation;
import '../../../workspace/presentation/workspace_providers.dart';
import '../../../workspace/presentation/workspace_strings.dart';

/// «تخصيص قسم الأعمال» — FYONA Smart Workspace (owner, 01-12).
///
/// Short branching questions (activity → only what the activity does not
/// answer) → the features that will show (switches) → stock details (when
/// inventory is on) → currency. «جميع المميزات» and «تخطي» are always there;
/// long-press any question or option for a full explanation. Every choice is
/// a real setting and can be changed later from the profile.
class BusinessSetupPage extends ConsumerStatefulWidget {
  const BusinessSetupPage({super.key, this.redo = false});

  /// Opened again from «تخصيص الأعمال»: no currency step, back on finish.
  final bool redo;

  @override
  ConsumerState<BusinessSetupPage> createState() => _BusinessSetupPageState();
}

class _BusinessSetupPageState extends ConsumerState<BusinessSetupPage> {
  int _step = 0;
  bool _forward = true;
  bool _saving = false;
  String? _activity;
  final Map<String, bool> _answers = {};
  Set<WorkspaceFeature>? _features; // null → computed from the answers
  String _currency = 'SAR';

  List<String> get _steps {
    final out = ['intro', 'activity'];
    if (_activity != null) {
      out.addAll(WorkspaceQuestionnaire.questionsFor(_activity!, _answers).map((q) => 'q:${q.id}'));
      out.add('review');
      if (_chosen.contains(WorkspaceFeature.inventory)) out.add('stock');
    }
    if (!widget.redo) out.add('currency');
    return out;
  }

  Set<WorkspaceFeature> get _chosen =>
      _features ?? WorkspaceQuestionnaire.featuresFor(_activity ?? 'other', _answers);

  String get _current => _steps[_step.clamp(0, _steps.length - 1)];

  void _go(int delta) {
    HapticFeedback.selectionClick();
    setState(() {
      _forward = delta > 0;
      _step = (_step + delta).clamp(0, _steps.length - 1);
    });
  }

  Future<void> _finish({bool everything = false}) async {
    if (_saving) return;
    setState(() => _saving = true);
    try {
      await ref.read(workspaceProfileProvider.notifier).save(WorkspaceProfile(
            features: everything || _chosen.length == WorkspaceFeature.values.length ? null : _chosen,
            activity: _activity,
            answers: Map.of(_answers),
          ));
      if (widget.redo) {
        if (mounted) context.pop();
        return;
      }
      try {
        final sp = await SharedPreferences.getInstance();
        if (_activity != null) await sp.setString('biz_setup_activity', _activity!);
        await sp.setString('biz_setup_currency', _currency);
      } catch (_) {}
      await ref.read(dioProvider).post('/subscription/business-setup/complete');
      ref.invalidate(subscriptionStatusProvider);
      await ref.read(authProvider.notifier).setUsageMode('business');
      if (mounted) context.go(RouteNames.dashboard);
    } catch (_) {
      if (mounted) {
        ScaffoldMessenger.of(context).showSnackBar(SnackBar(
          content: Text(AppLocalizations.of(context).translate('coreNetworkError'),
              style: const TextStyle(fontFamily: 'Cairo')),
        ));
      }
    } finally {
      if (mounted) setState(() => _saving = false);
    }
  }

  @override
  Widget build(BuildContext context) {
    ref.watch(businessReportRateWarmupProvider);
    final steps = _steps;
    final current = _current;
    final last = _step >= steps.length - 1;
    final currencies =
        (ref.watch(bizEnabledCurrenciesProvider).valueOrNull ?? const <String>['SAR']).toList();
    if (currencies.isNotEmpty && !currencies.contains(_currency)) _currency = currencies.first;

    return Scaffold(
      backgroundColor: AppColors.background,
      appBar: AppBar(
        backgroundColor: AppColors.background,
        surfaceTintColor: Colors.transparent,
        elevation: 0,
        centerTitle: true,
        automaticallyImplyLeading: widget.redo,
        title: Text(ws(context, 'title'),
            style: TextStyle(
                fontFamily: 'Cairo', fontSize: 16, fontWeight: FontWeight.w800, color: AppColors.textPrimary)),
        actions: [
          TextButton(
            key: const Key('ws-skip'),
            onPressed: _saving ? null : () => _finish(everything: true),
            child: Text(ws(context, 'skip'),
                style: TextStyle(fontFamily: 'Cairo', color: AppColors.textSecondary)),
          ),
        ],
      ),
      body: Column(
        children: [
          Padding(
            padding: const EdgeInsets.fromLTRB(20, 4, 20, 0),
            child: ClipRRect(
              borderRadius: BorderRadius.circular(4),
              child: TweenAnimationBuilder<double>(
                tween: Tween(end: (_step + 1) / steps.length),
                duration: const Duration(milliseconds: 380),
                curve: Curves.easeOutCubic,
                builder: (_, v, _) => LinearProgressIndicator(
                  value: v,
                  minHeight: 5,
                  backgroundColor: AppColors.border.withAlpha(120),
                  valueColor: const AlwaysStoppedAnimation(AppColors.primary),
                ),
              ),
            ),
          ),
          Expanded(
            child: AnimatedSwitcher(
              duration: const Duration(milliseconds: 320),
              switchInCurve: Curves.easeOutCubic,
              switchOutCurve: Curves.easeInCubic,
              transitionBuilder: (child, anim) {
                final dir = Directionality.of(context) == TextDirection.rtl ? -1.0 : 1.0;
                final begin = Offset((_forward ? 0.18 : -0.18) * dir, 0);
                return FadeTransition(
                  opacity: anim,
                  child: SlideTransition(
                      position: Tween(begin: begin, end: Offset.zero).animate(anim), child: child),
                );
              },
              child: KeyedSubtree(
                key: ValueKey(current),
                child: SingleChildScrollView(
                  padding: const EdgeInsets.fromLTRB(18, 18, 18, 18),
                  child: switch (current) {
                    'intro' => _intro(context),
                    'activity' => _activityStep(context),
                    'review' => _review(context),
                    'stock' => _stockStep(context),
                    'currency' => _currencyStep(context, currencies),
                    _ => _question(context, current.substring(2)),
                  },
                ),
              ),
            ),
          ),
          _bar(context, last, current),
        ],
      ),
    );
  }

  // ── steps ──

  Widget _title(String text, {String? hint}) => Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Text(text,
              style: TextStyle(
                  fontFamily: 'Cairo', fontSize: 20, fontWeight: FontWeight.w900, color: AppColors.textPrimary)),
          if (hint != null)
            Padding(
              padding: const EdgeInsets.only(top: 4),
              child: Text(hint,
                  style: TextStyle(fontFamily: 'Cairo', fontSize: 12.5, color: AppColors.textTertiary)),
            ),
          const SizedBox(height: 16),
        ],
      );

  Widget _intro(BuildContext context) => Column(
        children: [
          const SizedBox(height: 24),
          TweenAnimationBuilder<double>(
            tween: Tween(begin: 0.6, end: 1),
            duration: const Duration(milliseconds: 700),
            curve: Curves.elasticOut,
            builder: (_, v, child) => Transform.scale(scale: v, child: child),
            child: Container(
              width: 96,
              height: 96,
              decoration: BoxDecoration(
                gradient: const LinearGradient(
                    colors: [Color(0xFFC01838), AppColors.primary, Color(0xFF7A1020)],
                    begin: Alignment.topRight,
                    end: Alignment.bottomLeft),
                borderRadius: BorderRadius.circular(28),
                boxShadow: [BoxShadow(color: AppColors.primary.withAlpha(80), blurRadius: 24, offset: const Offset(0, 10))],
              ),
              child: const Icon(Icons.dashboard_customize_rounded, color: Colors.white, size: 46),
            ),
          ),
          const SizedBox(height: 22),
          Text(ws(context, 'introTitle'),
              textAlign: TextAlign.center,
              style: TextStyle(
                  fontFamily: 'Cairo', fontSize: 21, fontWeight: FontWeight.w900, color: AppColors.textPrimary)),
          const SizedBox(height: 8),
          Text(ws(context, 'introBody'),
              textAlign: TextAlign.center,
              style: TextStyle(fontFamily: 'Cairo', fontSize: 14, height: 1.6, color: AppColors.textSecondary)),
          const SizedBox(height: 22),
          OutlinedButton.icon(
            key: const Key('ws-all-features'),
            onPressed: _saving ? null : () => _finishAll(),
            style: OutlinedButton.styleFrom(
              minimumSize: const Size.fromHeight(48),
              side: BorderSide(color: AppColors.primary.withAlpha(120)),
              shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(14)),
            ),
            icon: const Icon(Icons.apps_rounded, color: AppColors.primary),
            label: Column(
              children: [
                Text(ws(context, 'allFeatures'),
                    style: const TextStyle(
                        fontFamily: 'Cairo', fontWeight: FontWeight.w800, color: AppColors.primary)),
                Text(ws(context, 'allFeaturesHint'),
                    style: TextStyle(fontFamily: 'Cairo', fontSize: 11, color: AppColors.textTertiary)),
              ],
            ),
          ),
          const SizedBox(height: 14),
          Text(ws(context, 'laterNote'),
              textAlign: TextAlign.center,
              style: TextStyle(fontFamily: 'Cairo', fontSize: 11.5, color: AppColors.textTertiary)),
        ],
      );

  /// «جميع المميزات»: everything shown; first entry still picks a currency.
  void _finishAll() {
    if (widget.redo || !_steps.contains('currency')) {
      _finish(everything: true);
      return;
    }
    setState(() {
      _features = WorkspaceFeature.values.toSet();
      _forward = true;
      _step = _steps.indexOf('currency');
    });
  }

  Widget _activityStep(BuildContext context) => Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          _title(ws(context, 'activityQ'), hint: ws(context, 'activityHint')),
          LayoutBuilder(builder: (context, c) {
            final cols = c.maxWidth > 560 ? 4 : 3;
            const gap = 10.0;
            final w = (c.maxWidth - gap * (cols - 1)) / cols;
            return Wrap(
              spacing: gap,
              runSpacing: gap,
              children: [
                for (final a in kWorkspaceActivities)
                  SizedBox(width: w, child: _activityTile(context, a.id)),
              ],
            );
          }),
        ],
      );

  Widget _activityTile(BuildContext context, String id) {
    final selected = _activity == id;
    return AnimatedScale(
      scale: selected ? 1.03 : 1,
      duration: const Duration(milliseconds: 180),
      child: Material(
        color: selected ? AppColors.primary.withAlpha(22) : AppColors.surface,
        borderRadius: BorderRadius.circular(16),
        child: InkWell(
          key: Key('ws-act-$id'),
          borderRadius: BorderRadius.circular(16),
          onTap: () {
            HapticFeedback.selectionClick();
            setState(() {
              if (_activity != id) {
                _answers.clear();
                _features = null;
              }
              _activity = id;
            });
            Future.delayed(const Duration(milliseconds: 180), () {
              if (mounted && _current == 'activity') _go(1);
            });
          },
          onLongPress: () => showWorkspaceExplanation(context,
              icon: wsActivityIcon(id), title: ws(context, 'act_$id'), body: ws(context, 'act_${id}_help')),
          child: Container(
            height: 96,
            padding: const EdgeInsets.all(8),
            decoration: BoxDecoration(
              borderRadius: BorderRadius.circular(16),
              border: Border.all(
                  color: selected ? AppColors.primary : AppColors.border.withAlpha(120),
                  width: selected ? 1.6 : 1),
            ),
            child: Column(
              mainAxisAlignment: MainAxisAlignment.center,
              children: [
                Icon(wsActivityIcon(id),
                    color: selected ? AppColors.primary : AppColors.textSecondary, size: 28),
                const SizedBox(height: 6),
                Text(ws(context, 'act_$id'),
                    textAlign: TextAlign.center,
                    maxLines: 2,
                    overflow: TextOverflow.ellipsis,
                    style: TextStyle(
                        fontFamily: 'Cairo',
                        fontSize: 11.5,
                        height: 1.25,
                        fontWeight: FontWeight.w700,
                        color: selected ? AppColors.primary : AppColors.textPrimary)),
              ],
            ),
          ),
        ),
      ),
    );
  }

  static const _qIcons = {
    'stock': Icons.inventory_2_rounded,
    'purchases': Icons.shopping_cart_checkout_rounded,
    'credit': Icons.people_alt_rounded,
    'returns': Icons.assignment_return_rounded,
    'team': Icons.badge_rounded,
    'branches': Icons.storefront_rounded,
  };

  Widget _question(BuildContext context, String id) {
    final answer = _answers[id];
    Widget option(bool yes) {
      final selected = answer == yes;
      return Expanded(
        child: Material(
          color: selected ? AppColors.primary : AppColors.surface,
          borderRadius: BorderRadius.circular(16),
          child: InkWell(
            key: Key('ws-$id-${yes ? 'yes' : 'no'}'),
            borderRadius: BorderRadius.circular(16),
            onTap: () {
              HapticFeedback.selectionClick();
              setState(() {
                _answers[id] = yes;
                _features = null;
              });
              Future.delayed(const Duration(milliseconds: 200), () {
                if (mounted && _current == 'q:$id') _go(1);
              });
            },
            onLongPress: () => showWorkspaceExplanation(context,
                icon: _qIcons[id] ?? Icons.help_outline, title: ws(context, 'q_$id'), body: ws(context, 'q_${id}_help')),
            child: Container(
              height: 64,
              alignment: Alignment.center,
              decoration: BoxDecoration(
                borderRadius: BorderRadius.circular(16),
                border: Border.all(color: selected ? AppColors.primary : AppColors.border),
              ),
              child: Row(
                mainAxisAlignment: MainAxisAlignment.center,
                children: [
                  Icon(yes ? Icons.check_circle_rounded : Icons.cancel_outlined,
                      color: selected ? Colors.white : (yes ? AppColors.success : AppColors.textTertiary)),
                  const SizedBox(width: 8),
                  Text(ws(context, yes ? 'yes' : 'no'),
                      style: TextStyle(
                          fontFamily: 'Cairo',
                          fontSize: 16,
                          fontWeight: FontWeight.w800,
                          color: selected ? Colors.white : AppColors.textPrimary)),
                ],
              ),
            ),
          ),
        ),
      );
    }

    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        const SizedBox(height: 12),
        Center(
          child: Container(
            width: 76,
            height: 76,
            decoration: BoxDecoration(
                color: AppColors.primary.withAlpha(22), borderRadius: BorderRadius.circular(24)),
            child: Icon(_qIcons[id] ?? Icons.help_outline, color: AppColors.primary, size: 38),
          ),
        ),
        const SizedBox(height: 18),
        GestureDetector(
          onLongPress: () => showWorkspaceExplanation(context,
              icon: _qIcons[id] ?? Icons.help_outline, title: ws(context, 'q_$id'), body: ws(context, 'q_${id}_help')),
          child: Text(ws(context, 'q_$id'),
              key: Key('ws-q-$id'),
              textAlign: TextAlign.center,
              style: TextStyle(
                  fontFamily: 'Cairo', fontSize: 19, fontWeight: FontWeight.w800, color: AppColors.textPrimary)),
        ),
        const SizedBox(height: 6),
        Text(ws(context, 'q_${id}_help'),
            textAlign: TextAlign.center,
            maxLines: 3,
            overflow: TextOverflow.ellipsis,
            style: TextStyle(fontFamily: 'Cairo', fontSize: 12.5, height: 1.5, color: AppColors.textTertiary)),
        const SizedBox(height: 22),
        Row(children: [option(true), const SizedBox(width: 12), option(false)]),
      ],
    );
  }

  Widget _review(BuildContext context) {
    final chosen = _chosen;
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        _title(ws(context, 'reviewTitle'), hint: ws(context, 'reviewHint')),
        for (final f in WorkspaceFeature.values)
          Padding(
            padding: const EdgeInsets.only(bottom: 8),
            child: Material(
              color: AppColors.surface,
              borderRadius: BorderRadius.circular(14),
              child: InkWell(
                key: Key('ws-review-${f.name}'),
                borderRadius: BorderRadius.circular(14),
                onTap: () => setState(() => _features = WorkspaceRules.toggle(chosen, f, !chosen.contains(f))),
                onLongPress: () => showWorkspaceExplanation(context,
                    icon: wsFeatureIcon(f),
                    title: wsFeatureName(f, arabic: wsArabic(context)),
                    body: ws(context, 'f_${f.name}_help')),
                child: Padding(
                  padding: const EdgeInsets.fromLTRB(12, 6, 4, 6),
                  child: Row(
                    children: [
                      Icon(wsFeatureIcon(f),
                          color: chosen.contains(f) ? AppColors.primary : AppColors.textTertiary, size: 22),
                      const SizedBox(width: 10),
                      Expanded(
                        child: Text(wsFeatureName(f, arabic: wsArabic(context)),
                            style: TextStyle(
                                fontFamily: 'Cairo',
                                fontWeight: FontWeight.w700,
                                color: chosen.contains(f) ? AppColors.textPrimary : AppColors.textTertiary)),
                      ),
                      Switch.adaptive(
                        value: chosen.contains(f),
                        activeTrackColor: AppColors.primary,
                        onChanged: (v) => setState(() => _features = WorkspaceRules.toggle(chosen, f, v)),
                      ),
                    ],
                  ),
                ),
              ),
            ),
          ),
        const SizedBox(height: 4),
        Text(ws(context, 'dataSafe'),
            style: TextStyle(fontFamily: 'Cairo', fontSize: 11.5, height: 1.5, color: AppColors.textTertiary)),
      ],
    );
  }

  Widget _stockStep(BuildContext context) {
    final l10n = AppLocalizations.of(context);
    final w = ref.watch(warehouseSettingsProvider);
    final n = ref.read(warehouseSettingsProvider.notifier);
    Widget sw(String label, bool value, ValueChanged<bool> onChanged) => Padding(
          padding: const EdgeInsets.symmetric(vertical: 2),
          child: Row(
            children: [
              Expanded(
                child: Text(label,
                    style: TextStyle(
                        fontFamily: 'Cairo', fontSize: 13.5, fontWeight: FontWeight.w600, color: AppColors.textPrimary)),
              ),
              Switch.adaptive(value: value, activeTrackColor: AppColors.primary, onChanged: onChanged),
            ],
          ),
        );
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        _title(l10n.translate('bizSetupStockTitle')),
        Container(
          padding: const EdgeInsets.all(12),
          decoration: BoxDecoration(color: AppColors.surface, borderRadius: BorderRadius.circular(16)),
          child: Column(children: [
            sw(l10n.translate('bizSetupBarcode'), w.barcode, n.setBarcode),
            sw(l10n.translate('bizSetupLow'), w.lowStockAlert, n.setLowStock),
            sw(l10n.translate('bizSetupExpiry'), w.expiry, n.setExpiry),
            sw(l10n.translate('bizSetupImages'), w.productImages, n.setProductImages),
            sw(l10n.translate('bizSetupCostProfit'), w.showCost, (v) {
              n.setShowCost(v);
              n.setShowProfit(v);
            }),
            sw(l10n.translate('bizSetupMultiCcy'), w.multiCurrency, n.setMultiCurrency),
          ]),
        ),
      ],
    );
  }

  Widget _currencyStep(BuildContext context, List<String> currencies) => Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          _title(ws(context, 'currencyTitle')),
          Wrap(
            spacing: 8,
            runSpacing: 8,
            children: [
              for (final c in currencies)
                ChoiceChip(
                  key: Key('ws-ccy-$c'),
                  label: Text(currencyName(c), style: const TextStyle(fontFamily: 'Cairo', fontSize: 13)),
                  selected: _currency == c,
                  onSelected: (_) => setState(() => _currency = c),
                ),
            ],
          ),
        ],
      );

  Widget _bar(BuildContext context, bool last, String current) {
    final canNext = switch (current) {
      'activity' => _activity != null,
      _ when current.startsWith('q:') => _answers.containsKey(current.substring(2)),
      _ => true,
    };
    return Container(
      padding: EdgeInsets.fromLTRB(16, 10, 16, 12 + MediaQuery.of(context).padding.bottom),
      decoration: BoxDecoration(
        color: AppColors.surface,
        border: Border(top: BorderSide(color: AppColors.border)),
      ),
      child: Row(
        children: [
          if (_step > 0) ...[
            Expanded(
              child: SizedBox(
                height: 48,
                child: OutlinedButton(
                  key: const Key('ws-back'),
                  onPressed: _saving ? null : () => _go(-1),
                  child: Text(ws(context, 'back'),
                      style: const TextStyle(fontFamily: 'Cairo', fontWeight: FontWeight.w700)),
                ),
              ),
            ),
            const SizedBox(width: 10),
          ],
          Expanded(
            flex: _step > 0 ? 1 : 2,
            child: SizedBox(
              height: 48,
              child: FilledButton(
                key: const Key('ws-next'),
                style: FilledButton.styleFrom(backgroundColor: AppColors.primary),
                onPressed: _saving || !canNext ? null : (last ? () => _finish() : () => _go(1)),
                child: _saving
                    ? const SizedBox(
                        width: 20, height: 20, child: CircularProgressIndicator(strokeWidth: 2, color: Colors.white))
                    : Text(ws(context, last ? (widget.redo ? 'save' : 'finish') : (_step == 0 ? 'start' : 'next')),
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: const TextStyle(fontFamily: 'Cairo', fontWeight: FontWeight.w800)),
              ),
            ),
          ),
        ],
      ),
    );
  }
}
