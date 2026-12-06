import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../../core/services/connectivity_service.dart';
import '../../../core/utils/currency_formatter.dart' show appLocale;
import '../data/gold_background.dart';
import '../../../shared/services/notification_service.dart';
import '../domain/gold_models.dart';
import 'gold_providers.dart';
import 'gold_theme.dart';

/// The user's alert choices. Everything is OFF until the user turns it on.
class GoldAlertSettings {
  const GoldAlertSettings({
    this.up = false,
    this.down = false,
    this.opportunity = false,
    this.trend = false,
    this.risk = false,
    this.events = false,
    this.movePct = 1.0,
    this.targets = const [],
  });

  final bool up, down, opportunity, trend, risk, events;

  /// A move of at least this many percent from the last alert's price.
  final double movePct;
  final List<GoldTarget> targets;

  bool get any => up || down || opportunity || trend || risk || events || targets.isNotEmpty;

  GoldAlertSettings copyWith({
    bool? up, bool? down, bool? opportunity, bool? trend, bool? risk, bool? events,
    double? movePct, List<GoldTarget>? targets,
  }) =>
      GoldAlertSettings(
        up: up ?? this.up,
        down: down ?? this.down,
        opportunity: opportunity ?? this.opportunity,
        trend: trend ?? this.trend,
        risk: risk ?? this.risk,
        events: events ?? this.events,
        movePct: movePct ?? this.movePct,
        targets: targets ?? this.targets,
      );

  Map<String, Object?> toJson() => {
        'up': up, 'down': down, 'opportunity': opportunity, 'trend': trend,
        'risk': risk, 'events': events, 'move_pct': movePct,
        'targets': [for (final t in targets) t.toJson()],
      };

  static GoldAlertSettings fromJson(Map<String, Object?>? j) => j == null
      ? const GoldAlertSettings()
      : GoldAlertSettings(
          up: j['up'] == true,
          down: j['down'] == true,
          opportunity: j['opportunity'] == true,
          trend: j['trend'] == true,
          risk: j['risk'] == true,
          events: j['events'] == true,
          movePct: ((j['move_pct'] as num?) ?? 1.0).toDouble().clamp(0.2, 10),
          targets: [
            for (final t in (j['targets'] as List? ?? const []))
              if (t is Map) GoldTarget.fromJson(Map<String, Object?>.from(t)),
          ],
        );
}

/// «Tell me when 21K reaches 300 SAR».
class GoldTarget {
  const GoldTarget({required this.karat, required this.price, required this.currency, required this.above});
  final GoldKarat karat;
  final double price;
  final String currency;

  /// Fires when the price goes at/above [price] (else at/below).
  final bool above;

  Map<String, Object?> toJson() => {'karat': karat.value, 'price': price, 'currency': currency, 'above': above};
  static GoldTarget fromJson(Map<String, Object?> j) => GoldTarget(
        karat: GoldKarat.of((j['karat'] as num?)?.toInt() ?? 24),
        price: ((j['price'] as num?) ?? 0).toDouble(),
        currency: '${j['currency'] ?? 'USD'}',
        above: j['above'] != false,
      );
}

/// What would fire for [q] — pure, so the rules are testable.
/// Returns the alerts and the new remembered state.
({List<(String kind, String key, String ar, String en)> fire, Map<String, Object?> state}) goldAlertDecide(
  GoldAlertSettings s,
  GoldQuote q,
  Map<String, Object?> state, {
  List<Map<String, Object?>> events = const [],
  DateTime? now,
}) {
  final t = (now ?? DateTime.now()).toUtc();
  final fired = Map<String, Object?>.from((state['fired'] as Map?) ?? const {});
  final out = <(String, String, String, String)>[];
  bool cool(String key, Duration d) {
    final last = DateTime.tryParse('${fired[key] ?? ''}');
    return last == null || t.difference(last) >= d;
  }

  void add(String kind, String key, String ar, String en, {Duration cooldown = const Duration(hours: 2)}) {
    if (!cool(key, cooldown)) return;
    fired[key] = t.toIso8601String();
    out.add((kind, key, ar, en));
  }

  var refSpot = (state['ref_spot'] as num?)?.toDouble();
  if (refSpot == null || refSpot <= 0) {
    refSpot = q.spotUsdPerOunce;
  } else {
    final pct = (q.spotUsdPerOunce - refSpot) / refSpot * 100;
    if (pct.abs() >= s.movePct) {
      final up = pct > 0;
      if ((up && s.up) || (!up && s.down)) {
        add(up ? 'up' : 'down', up ? 'move_up' : 'move_down',
            'الذهب ${up ? 'ارتفع' : 'انخفض'} ${pct.abs().toStringAsFixed(1)}% — الجرام ٢٤ ${goldMoney(q.gramPrice(GoldKarat.k24), q.currency, digits: 2)}',
            'Gold ${up ? 'rose' : 'fell'} ${pct.abs().toStringAsFixed(1)}% — 24K gram ${goldMoney(q.gramPrice(GoldKarat.k24), q.currency, digits: 2)}',
            cooldown: const Duration(minutes: 30));
      }
      refSpot = q.spotUsdPerOunce; // the next move counts from here
    }
  }
  for (final target in s.targets) {
    if (target.currency != q.currency) continue;
    final price = q.gramPrice(target.karat);
    final hit = target.above ? price >= target.price : price <= target.price;
    final key = 'target_${target.karat.value}_${target.price}_${target.above}';
    if (hit) {
      add(target.above ? 'up' : 'down', key,
          'عيار ${target.karat.value} وصل ${goldMoney(price, q.currency, digits: 2)} (هدفك ${goldMoney(target.price, q.currency, digits: 2)})',
          '${target.karat.value}K reached ${goldMoney(price, q.currency, digits: 2)} (your target ${goldMoney(target.price, q.currency, digits: 2)})',
          cooldown: const Duration(hours: 12));
    }
  }
  for (final e in events) {
    final kind = '${e['kind'] ?? ''}';
    final id = '${e['id'] ?? ''}';
    if (id.isEmpty || fired.containsKey('event_$id')) continue;
    final on = switch (kind) {
      'opportunity' || 'opportunity_buy' || 'opportunity_sell' => s.opportunity,
      // Big moves are already the user's own rise/fall alerts (on device).
      'big_move_up' || 'big_move_down' => false,
      'trend_change' => s.trend,
      'risk_up' => s.risk,
      'economic_event' || 'event' => s.events,
      _ => false,
    };
    if (!on) continue;
    add(kind.startsWith('opportunity') ? 'opportunity' : 'alert', 'event_$id',
        '${e['ar'] ?? (e['title'] is Map ? (e['title'] as Map)['ar'] : null) ?? e['text'] ?? ''}',
        '${e['en'] ?? (e['title'] is Map ? (e['title'] as Map)['en'] : null) ?? e['text'] ?? ''}',
        cooldown: Duration.zero);
  }
  // Never more than 6 alerts a day (no noise).
  final today = '${t.year}-${t.month}-${t.day}';
  var count = state['day'] == today ? ((state['count'] as num?) ?? 0).toInt() : 0;
  final allowed = out.take((6 - count).clamp(0, 6)).toList();
  count += allowed.length;
  return (
    fire: allowed,
    state: {'ref_spot': refSpot, 'fired': fired, 'day': today, 'count': count, 'events_since': state['events_since']},
  );
}

abstract final class GoldAlertEngine {
  static bool _busy = false;

  /// Copies the alert choices for the background (and joins/leaves the
  /// market topic).
  static Future<void> mirror(T Function<T>(ProviderListenable<T>) read) async {
    final store = await read(goldStoreProvider.future);
    await GoldBackground.mirror(
      enabled: read(goldEnabledProvider),
      currency: read(goldCurrencyProvider),
      settings: GoldAlertSettings.fromJson(await store.getJson('alerts')),
      lang: appLocale,
    );
  }

  static Future<GoldAlertSettings> settings(WidgetRef ref) async {
    final store = await ref.read(goldStoreProvider.future);
    return GoldAlertSettings.fromJson(await store.getJson('alerts'));
  }

  /// Checks [q] (and the server's market events) against the user's alerts.
  static Future<void> check(WidgetRef ref, GoldQuote q) => checkWith(ref.read, q);

  static Future<void> checkWith(T Function<T>(ProviderListenable<T>) read, GoldQuote q) async {
    if (_busy || !read(goldEnabledProvider)) return;
    _busy = true;
    try {
      final store = await read(goldStoreProvider.future);
      final s = GoldAlertSettings.fromJson(await store.getJson('alerts'));
      if (!s.any) return;
      // One state for the open app and the background (no double alerts).
      final state = await GoldBackground.loadState();
      var events = <Map<String, Object?>>[];
      if ((s.opportunity || s.trend || s.risk || s.events) && read(connectivityServiceProvider).isOnline) {
        try {
          final doc = await read(goldApiProvider).events(since: state['events_since'] as String?);
          events = [
            for (final e in (doc['events'] as List? ?? const []))
              if (e is Map) Map<String, Object?>.from(e),
          ];
        } catch (_) {}
      }
      final r = goldAlertDecide(s, q, state, events: events);
      final next = {...r.state, 'events_since': events.isEmpty ? state['events_since'] : '${events.last['ts'] ?? state['events_since'] ?? ''}'};
      await GoldBackground.saveState(next);
      final ar = WidgetsBinding.instance.platformDispatcher.locale.languageCode == 'ar';
      for (final (kind, _, textAr, textEn) in r.fire) {
        try {
          await read(notificationServiceProvider).showGoldAlert(kind, ar ? 'محفظة الذهب' : 'Gold Wallet', ar ? textAr : textEn);
        } catch (_) {}
      }
    } catch (_) {
    } finally {
      _busy = false;
    }
  }
}

/// The Gold Wallet's life outside its screens (only while it is turned on):
/// - connection back → refresh everything saved for offline use, then
///   check the alerts against the new price and events (catch-up);
/// - app back to the foreground / every 15 min → the same refresh;
/// - every minute while open → the price check for alerts (online), or the
///   last saved price (offline: a target set at or past it still fires).
final goldAlertRuntimeProvider = Provider<void>((ref) {
  if (!ref.watch(goldEnabledProvider)) {
    unawaited(GoldBackground.disable().catchError((_) {}));
    return;
  }
  final connectivity = ref.read(connectivityServiceProvider);
  // Keep the background copy of the alert choices current.
  unawaited(() async {
    try {
      await GoldAlertEngine.mirror(ref.read);
    } catch (_) {}
  }());

  Future<void> sync({bool force = false}) async {
    try {
      await GoldSync.refreshAll(ref.read, force: force);
      final store = await ref.read(goldStoreProvider.future);
      final cur = ref.read(goldCurrencyProvider);
      final q = GoldQuote.fromJson(await store.getJson('last_quote_$cur'));
      if (q != null) await GoldAlertEngine.checkWith(ref.read, q);
    } catch (_) {}
  }

  var minutes = 0;
  Future<void> tick() async {
    // In the background (process still alive, e.g. Android builds without
    // push): every 5 minutes instead of every minute.
    minutes++;
    if (WidgetsBinding.instance.lifecycleState == AppLifecycleState.paused && minutes % 5 != 0) return;
    try {
      final store = await ref.read(goldStoreProvider.future);
      // No alert turned on: no request at all.
      if (!GoldAlertSettings.fromJson(await store.getJson('alerts')).any) return;
      final cur = ref.read(goldCurrencyProvider);
      GoldQuote? q;
      if (connectivity.isOnline) {
        try {
          q = await ref.read(goldApiProvider).price(cur);
          if (q != null) await store.setJson('last_quote_$cur', q.toJson());
        } catch (_) {}
      }
      q ??= GoldQuote.fromJson(await store.getJson('last_quote_$cur'));
      if (q != null) await GoldAlertEngine.checkWith(ref.read, q);
    } catch (_) {}
  }

  unawaited(sync(force: true));
  final sub = connectivity.onConnectivityChanged.listen((online) {
    if (online) unawaited(sync(force: true));
  });
  final life = AppLifecycleListener(onResume: () => unawaited(sync()));
  final minute = Timer.periodic(const Duration(minutes: 1), (_) => tick());
  final quarter = Timer.periodic(const Duration(minutes: 15), (_) => sync());
  ref.onDispose(() {
    sub.cancel();
    life.dispose();
    minute.cancel();
    quarter.cancel();
  });
});

class GoldAlertsPage extends ConsumerStatefulWidget {
  const GoldAlertsPage({super.key});
  @override
  ConsumerState<GoldAlertsPage> createState() => _GoldAlertsPageState();
}

class _GoldAlertsPageState extends ConsumerState<GoldAlertsPage> {
  GoldAlertSettings? _s;

  @override
  void initState() {
    super.initState();
    GoldAlertEngine.settings(ref).then((s) {
      if (mounted) setState(() => _s = s);
    });
  }

  Future<void> _save(GoldAlertSettings s) async {
    setState(() => _s = s);
    final store = await ref.read(goldStoreProvider.future);
    await store.setJson('alerts', s.toJson());
    await GoldAlertEngine.mirror(ref.read);
  }

  @override
  Widget build(BuildContext context) {
    final s = _s;
    return Scaffold(
      backgroundColor: GoldTheme.page(context),
      appBar: AppBar(
        backgroundColor: Colors.transparent,
        foregroundColor: GoldTheme.text(context),
        centerTitle: true,
        title: Text(gt(context, 'التنبيهات', 'Alerts'), style: GoldTheme.style(context, size: 17, weight: FontWeight.w800)),
      ),
      body: s == null
          ? const Center(child: CircularProgressIndicator(color: GoldTheme.gold))
          : ListView(padding: const EdgeInsets.all(16), children: [
              Text(gt(context, 'كل التنبيهات مطفأة إلى أن تشغّلها. لكل نوع صوت خاص، وما يتكرر نفس التنبيه.',
                      'Every alert is off until you turn it on. Each kind has its own sound, and none repeats.'),
                  style: GoldTheme.style(context, size: 12, color: GoldTheme.muted(context))),
              const SizedBox(height: 12),
              GoldCard(
                padding: EdgeInsets.zero,
                child: Column(children: [
                  _sw(gt(context, 'ارتفاع الذهب', 'Gold rises'), 'up', s.up, (v) => _save(s.copyWith(up: v))),
                  _sw(gt(context, 'انخفاض الذهب', 'Gold falls'), 'down', s.down, (v) => _save(s.copyWith(down: v))),
                  _sw(gt(context, 'فرصة شراء أو بيع محتملة', 'Possible buy or sell opportunity'), 'opportunity', s.opportunity,
                      (v) => _save(s.copyWith(opportunity: v))),
                  _sw(gt(context, 'تغيّر اتجاه السوق', 'Market trend changes'), 'alert', s.trend, (v) => _save(s.copyWith(trend: v))),
                  _sw(gt(context, 'ارتفاع المخاطر', 'Risk rises'), 'alert', s.risk, (v) => _save(s.copyWith(risk: v))),
                  _sw(gt(context, 'أحداث اقتصادية مؤثرة', 'Market-moving events'), 'alert', s.events, (v) => _save(s.copyWith(events: v))),
                ]),
              ),
              if (s.up || s.down) ...[
                const SizedBox(height: 12),
                GoldCard(
                  child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
                    Text(gt(context, 'حجم الحركة: ${s.movePct.toStringAsFixed(1)}%', 'Move size: ${s.movePct.toStringAsFixed(1)}%'),
                        style: GoldTheme.style(context, weight: FontWeight.w700)),
                    Slider(
                      value: s.movePct,
                      min: .2,
                      max: 5,
                      divisions: 24,
                      activeColor: GoldTheme.gold,
                      onChanged: (v) => setState(() => _s = s.copyWith(movePct: v)),
                      onChangeEnd: (v) => _save(s.copyWith(movePct: v)),
                    ),
                  ]),
                ),
              ],
              const SizedBox(height: 12),
              GoldCard(
                child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
                  Row(children: [
                    Expanded(child: Text(gt(context, 'وصول السعر لقيمة تحددها', 'Price reaches your value'),
                        style: GoldTheme.style(context, weight: FontWeight.w700))),
                    IconButton(
                      key: const Key('gold-add-target'),
                      icon: const Icon(Icons.add_circle_rounded, color: GoldTheme.gold),
                      onPressed: () => _addTarget(s),
                    ),
                  ]),
                  for (final t in s.targets)
                    ListTile(
                      contentPadding: EdgeInsets.zero,
                      leading: Icon(t.above ? Icons.north_rounded : Icons.south_rounded,
                          color: t.above ? GoldTheme.up : GoldTheme.down),
                      title: Text('${t.karat.value}K ${t.above ? '≥' : '≤'} ${goldMoney(t.price, t.currency, digits: 2)}',
                          style: GoldTheme.style(context)),
                      trailing: IconButton(
                        icon: const Icon(Icons.close_rounded),
                        onPressed: () => _save(s.copyWith(targets: [...s.targets]..remove(t))),
                      ),
                    ),
                ]),
              ),
            ]),
    );
  }

  Widget _sw(String label, String sound, bool v, ValueChanged<bool> on) => SwitchListTile(
        value: v,
        activeThumbColor: GoldTheme.gold,
        title: Text(label, style: GoldTheme.style(context)),
        onChanged: (x) {
          if (x) GoldSfx.play(sound);
          on(x);
        },
      );

  Future<void> _addTarget(GoldAlertSettings s) async {
    final q = ref.read(goldQuoteProvider);
    final currency = ref.read(goldCurrencyProvider);
    var karat = GoldKarat.k24;
    var above = true;
    final ctl = TextEditingController(text: q == null ? '' : q.gramPrice(karat).toStringAsFixed(2));
    final ok = await showDialog<bool>(
      context: context,
      builder: (c) => StatefulBuilder(
        builder: (c, set) => AlertDialog(
          backgroundColor: GoldTheme.surface(c),
          title: Text(gt(c, 'تنبيه عند سعر', 'Price alert'), style: GoldTheme.style(c, size: 16)),
          content: Column(mainAxisSize: MainAxisSize.min, children: [
            DropdownButton<GoldKarat>(
              value: karat,
              isExpanded: true,
              items: [for (final k in GoldKarat.values) DropdownMenuItem(value: k, child: Text('${k.value}K'))],
              onChanged: (k) => set(() => karat = k ?? karat),
            ),
            SegmentedButton<bool>(
              segments: [
                ButtonSegment(value: true, label: Text(gt(c, 'يرتفع إلى', 'Rises to'))),
                ButtonSegment(value: false, label: Text(gt(c, 'ينخفض إلى', 'Falls to'))),
              ],
              selected: {above},
              onSelectionChanged: (x) => set(() => above = x.first),
            ),
            TextField(
              controller: ctl,
              keyboardType: const TextInputType.numberWithOptions(decimal: true),
              decoration: InputDecoration(labelText: gt(c, 'سعر الجرام ($currency)', 'Price per gram ($currency)')),
            ),
          ]),
          actions: [
            TextButton(onPressed: () => Navigator.pop(c, false), child: Text(gt(c, 'إلغاء', 'Cancel'))),
            TextButton(onPressed: () => Navigator.pop(c, true), child: Text(gt(c, 'حفظ', 'Save'))),
          ],
        ),
      ),
    );
    final price = double.tryParse(ctl.text.trim());
    ctl.dispose();
    if (ok == true && price != null && price > 0) {
      await _save(s.copyWith(targets: [...s.targets, GoldTarget(karat: karat, price: price, currency: currency, above: above)]));
    }
  }
}
