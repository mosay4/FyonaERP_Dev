import 'dart:math';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../../core/services/connectivity_service.dart';
import '../domain/gold_models.dart';
import 'gold_providers.dart';
import 'gold_theme.dart';

Future<bool?> showGoldEntrySheet(BuildContext context, GoldEntryKind kind, GoldKarat karat) =>
    showModalBottomSheet<bool>(
      context: context,
      isScrollControlled: true,
      backgroundColor: GoldTheme.surface(context),
      showDragHandle: true,
      builder: (_) => GoldEntrySheet(kind: kind, karat: karat),
    );

String goldNewId() {
  final r = Random.secure();
  return List.generate(16, (_) => r.nextInt(256).toRadixString(16).padLeft(2, '0')).join();
}

/// Adds a purchase or records a sale. Saved on the device at once; a sale
/// larger than the grams held in that karat is refused.
class GoldEntrySheet extends ConsumerStatefulWidget {
  const GoldEntrySheet({super.key, required this.kind, required this.karat});
  final GoldEntryKind kind;
  final GoldKarat karat;

  @override
  ConsumerState<GoldEntrySheet> createState() => _GoldEntrySheetState();
}

class _GoldEntrySheetState extends ConsumerState<GoldEntrySheet> {
  late GoldKarat _karat = widget.karat;
  GoldItemType _type = GoldItemType.jewelry;
  final _grams = TextEditingController();
  final _price = TextEditingController();
  final _making = TextEditingController();
  bool _hasMaking = false;
  bool _priceTouched = false;
  bool _saving = false;
  bool _estimating = false;
  String? _estimateNote;
  String? _error;
  DateTime _at = DateTime.now();

  bool get _sell => widget.kind == GoldEntryKind.sell;

  @override
  void dispose() {
    _grams.dispose();
    _price.dispose();
    _making.dispose();
    super.dispose();
  }

  double? _num(TextEditingController c) =>
      double.tryParse(c.text.trim().replaceAll(',', '').replaceAll('٫', '.'));

  void _prefill(GoldQuote? q) {
    if (_priceTouched || q == null) return;
    final v = q.gramPrice(_karat);
    final text = v.toStringAsFixed(2);
    if (_price.text != text) _price.text = text;
  }

  Future<void> _estimate() async {
    final grams = _num(_grams) ?? 0;
    if (!ref.read(connectivityServiceProvider).isOnline) {
      setState(() => _estimateNote = gt(context, 'التقدير يحتاج إنترنت. اكتب المصنعية بنفسك.', 'The estimate needs internet. Enter the charge yourself.'));
      return;
    }
    setState(() => _estimating = true);
    try {
      final market = ref.read(goldMarketProvider);
      final r = await ref.read(goldApiProvider).makingCharge(
            country: market.country,
            karat: _karat.value,
            grams: grams <= 0 ? 10 : grams,
            type: _type.name,
            currency: ref.read(goldCurrencyProvider),
          );
      final making = r['making_charge'];
      final perGram = making is Map && making['per_gram'] is Map ? making['per_gram'] as Map : const {};
      final mid = perGram['mid'] as num?;
      final lo = perGram['low'] as num?;
      final hi = perGram['high'] as num?;
      if (mid != null && mounted) {
        _making.text = mid.toStringAsFixed(2);
        setState(() => _estimateNote = lo != null && hi != null
            ? gt(context, 'تقدير: من ${lo.toStringAsFixed(1)} إلى ${hi.toStringAsFixed(1)} للجرام. عدّله لو عندك الرقم الفعلي.',
                'Estimate: ${lo.toStringAsFixed(1)}–${hi.toStringAsFixed(1)} per gram. Edit it if you know the real one.')
            : gt(context, 'قيمة تقديرية، تقدر تعدّلها.', 'An estimate; you can edit it.'));
      }
    } catch (_) {
      if (mounted) setState(() => _estimateNote = gt(context, 'تعذّر التقدير الآن.', 'No estimate right now.'));
    } finally {
      if (mounted) setState(() => _estimating = false);
    }
  }

  Future<void> _save() async {
    final grams = _num(_grams);
    final price = _num(_price);
    final making = _hasMaking && !_sell ? (_num(_making) ?? 0) : 0.0;
    if (grams == null || grams <= 0) {
      setState(() => _error = gt(context, 'اكتب الوزن بالجرام', 'Enter the weight in grams'));
      return;
    }
    if (price == null || price <= 0) {
      setState(() => _error = gt(context, 'اكتب سعر الجرام', 'Enter the price per gram'));
      return;
    }
    final q = ref.read(goldQuoteProvider);
    final currency = ref.read(goldCurrencyProvider);
    // USD rate of this moment (the live or last saved quote in this currency).
    final rate = q != null && q.currency == currency ? q.fx : (currency == 'USD' ? 1.0 : null);
    if (rate == null) {
      setState(() => _error = gt(context, 'ما عندنا سعر صرف محفوظ لهذه العملة. افتح المحفظة مرة والإنترنت شغّال.',
          'No saved exchange rate for this currency yet. Open the wallet once online.'));
      return;
    }
    setState(() {
      _saving = true;
      _error = null;
    });
    try {
      final store = await ref.read(goldStoreProvider.future);
      await store.add(GoldEntry(
        id: goldNewId(),
        kind: widget.kind,
        karat: _karat,
        grams: grams,
        pricePerGram: price,
        makingPerGram: making,
        currency: currency,
        usdRate: rate,
        at: _at.toUtc(),
        type: _type,
      ));
      ref.read(goldRevisionProvider.notifier).state++;
      HapticFeedback.mediumImpact();
      GoldSfx.play(_sell ? 'down' : 'up');
      if (mounted) Navigator.pop(context, true);
    } on GoldRuleError catch (e) {
      setState(() => _error = switch (e.code) {
            'sell_exceeds_holding' => gt(context, 'الكمية أكبر من اللي عندك من عيار ${_karat.value}', 'More than you hold in ${_karat.value}K'),
            _ => gt(context, 'تحقق من الأرقام', 'Check the numbers'),
          });
    } catch (_) {
      setState(() => _error = gt(context, 'تعذّر الحفظ', 'Could not save'));
    } finally {
      if (mounted) setState(() => _saving = false);
    }
  }

  @override
  Widget build(BuildContext context) {
    final q = ref.watch(goldQuoteProvider);
    _prefill(q);
    final currency = ref.watch(goldCurrencyProvider);
    final held = ref.watch(goldPortfolioProvider).valueOrNull?.held(_karat) ?? 0;
    final total = (_num(_grams) ?? 0) * ((_num(_price) ?? 0) + (_hasMaking && !_sell ? (_num(_making) ?? 0) : 0));
    return Padding(
      padding: EdgeInsets.only(bottom: MediaQuery.of(context).viewInsets.bottom),
      child: SingleChildScrollView(
        padding: const EdgeInsets.fromLTRB(18, 0, 18, 22),
        child: Column(crossAxisAlignment: CrossAxisAlignment.stretch, children: [
          Text(_sell ? gt(context, 'تسجيل بيع', 'Record a sale') : gt(context, 'إضافة ذهب', 'Add gold'),
              textAlign: TextAlign.center, style: GoldTheme.style(context, size: 18, weight: FontWeight.w900)),
          const SizedBox(height: 14),
          Wrap(spacing: 8, runSpacing: 8, alignment: WrapAlignment.center, children: [
            for (final k in GoldKarat.values)
              ChoiceChip(
                label: Text('${k.value}K'),
                selected: k == _karat,
                selectedColor: GoldTheme.gold,
                labelStyle: GoldTheme.style(context, size: 12, weight: FontWeight.w800,
                    color: k == _karat ? GoldTheme.burgundyDeep : null),
                onSelected: (_) => setState(() {
                  _karat = k;
                  _priceTouched = false;
                }),
              ),
          ]),
          if (_sell)
            Padding(
              padding: const EdgeInsets.only(top: 8),
              child: Text(gt(context, 'عندك ${goldGrams(held)} من عيار ${_karat.value}', 'You hold ${goldGrams(held)} of ${_karat.value}K'),
                  textAlign: TextAlign.center, style: GoldTheme.style(context, size: 12, color: GoldTheme.muted(context))),
            ),
          const SizedBox(height: 12),
          if (!_sell)
            SegmentedButton<GoldItemType>(
              segments: [
                ButtonSegment(value: GoldItemType.jewelry, label: Text(gt(context, 'مشغولات', 'Jewelry'))),
                ButtonSegment(value: GoldItemType.coin, label: Text(gt(context, 'جنيهات', 'Coins'))),
                ButtonSegment(value: GoldItemType.bar, label: Text(gt(context, 'سبائك', 'Bars'))),
              ],
              selected: {_type},
              onSelectionChanged: (s) => setState(() => _type = s.first),
            ),
          const SizedBox(height: 12),
          _field(context, _grams, gt(context, 'الوزن (جرام)', 'Weight (grams)'), key: 'gold-grams'),
          _field(context, _price, gt(context, 'سعر الجرام بدون مصنعية ($currency)', 'Price per gram without making ($currency)'),
              key: 'gold-price', onChanged: (_) => _priceTouched = true),
          if (!_sell) ...[
            SwitchListTile(
              contentPadding: EdgeInsets.zero,
              value: _hasMaking,
              activeThumbColor: GoldTheme.gold,
              title: Text(gt(context, 'فيه مصنعية', 'There is a making charge'), style: GoldTheme.style(context)),
              onChanged: (v) => setState(() => _hasMaking = v),
            ),
            if (_hasMaking) ...[
              Row(children: [
                Expanded(child: _field(context, _making, gt(context, 'المصنعية للجرام ($currency)', 'Making per gram ($currency)'))),
                const SizedBox(width: 8),
                TextButton.icon(
                  onPressed: _estimating ? null : _estimate,
                  icon: _estimating
                      ? const SizedBox(width: 14, height: 14, child: CircularProgressIndicator(strokeWidth: 2))
                      : const Icon(Icons.auto_awesome_motion_rounded, size: 18),
                  label: Text(gt(context, 'تقدير', 'Estimate')),
                ),
              ]),
              if (_estimateNote != null)
                Text(_estimateNote!, style: GoldTheme.style(context, size: 11.5, color: GoldTheme.muted(context))),
              Text(gt(context, 'المصنعية تكلفة مدفوعة، ما تنحسب ربح ولا ترجع عند البيع.',
                      'Making is a cost you paid; it is not profit and is not paid back on resale.'),
                  style: GoldTheme.style(context, size: 11, color: GoldTheme.muted(context))),
            ],
          ],
          ListTile(
            contentPadding: EdgeInsets.zero,
            leading: const Icon(Icons.event_rounded),
            title: Text(MaterialLocalizations.of(context).formatMediumDate(_at), style: GoldTheme.style(context)),
            onTap: () async {
              final d = await showDatePicker(
                context: context,
                initialDate: _at,
                firstDate: DateTime(1970),
                lastDate: DateTime.now(),
              );
              if (d != null) setState(() => _at = DateTime(d.year, d.month, d.day, _at.hour, _at.minute));
            },
          ),
          if (total > 0)
            Text(gt(context, 'الإجمالي ${goldMoney(total, currency)}', 'Total ${goldMoney(total, currency)}'),
                textAlign: TextAlign.center, style: GoldTheme.style(context, weight: FontWeight.w800)),
          if (_error != null)
            Padding(
              padding: const EdgeInsets.only(top: 8),
              child: Text(_error!, textAlign: TextAlign.center, style: GoldTheme.style(context, color: GoldTheme.down)),
            ),
          const SizedBox(height: 14),
          SizedBox(
            height: 52,
            child: DecoratedBox(
              decoration: BoxDecoration(gradient: GoldTheme.goldGradient, borderRadius: BorderRadius.circular(14)),
              child: TextButton(
                key: const Key('gold-save'),
                onPressed: _saving ? null : _save,
                child: Text(gt(context, 'حفظ', 'Save'),
                    style: GoldTheme.style(context, size: 16, weight: FontWeight.w900, color: GoldTheme.burgundyDeep)),
              ),
            ),
          ),
        ]),
      ),
    );
  }

  Widget _field(BuildContext c, TextEditingController ctl, String label, {String? key, ValueChanged<String>? onChanged}) =>
      Padding(
        padding: const EdgeInsets.only(bottom: 10),
        child: TextField(
          key: key == null ? null : Key(key),
          controller: ctl,
          keyboardType: const TextInputType.numberWithOptions(decimal: true),
          inputFormatters: [FilteringTextInputFormatter.allow(RegExp(r'[0-9.,٫]'))],
          onChanged: (v) {
            onChanged?.call(v);
            setState(() {});
          },
          style: GoldTheme.style(c, size: 15),
          decoration: InputDecoration(
            labelText: label,
            border: OutlineInputBorder(borderRadius: BorderRadius.circular(12)),
          ),
        ),
      );
}
