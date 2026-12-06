import 'dart:async';
import 'dart:io';

import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:shared_preferences/shared_preferences.dart';

import '../../../core/di/providers.dart';
import '../../../core/services/connectivity_service.dart';
import '../../../shared/providers/current_user_provider.dart';
import '../data/gold_api.dart';
import '../data/gold_store.dart';
import '../domain/gold_local_engine.dart';
import '../domain/gold_models.dart';

/// Where the user is, from the phone number's country code (no lookup, no
/// network): the default currency and the making-charge market.
({String country, String currency}) goldHomeMarket(String? phone) {
  const table = <String, (String, String)>{
    '966': ('SA', 'SAR'), '967': ('YE', 'YER'), '971': ('AE', 'AED'),
    '965': ('KW', 'KWD'), '974': ('QA', 'QAR'), '973': ('BH', 'BHD'),
    '968': ('OM', 'OMR'), '20': ('EG', 'EGP'), '962': ('JO', 'JOD'),
    '964': ('IQ', 'IQD'), '963': ('SY', 'SYP'), '212': ('MA', 'MAD'),
    '90': ('TR', 'TRY'), '44': ('GB', 'GBP'), '91': ('IN', 'INR'),
    '1': ('US', 'USD'),
  };
  final digits = (phone ?? '').replaceAll(RegExp(r'[^0-9]'), '').replaceFirst(RegExp(r'^00'), '');
  for (final len in [3, 2, 1]) {
    if (digits.length > len && table.containsKey(digits.substring(0, len))) {
      final (c, cur) = table[digits.substring(0, len)]!;
      return (country: c, currency: cur);
    }
  }
  return (country: 'DEFAULT', currency: 'USD');
}

/// Off by default (owner): the user turns the Gold Wallet on and off.
class GoldEnabledNotifier extends StateNotifier<bool> {
  GoldEnabledNotifier(this._user) : super(false) {
    _load();
  }
  final String _user;
  String get _key => 'gold_wallet_enabled_v1_$_user';

  Future<void> _load() async {
    final sp = await SharedPreferences.getInstance();
    if (mounted) state = sp.getBool(_key) ?? false;
  }

  Future<void> set(bool on) async {
    state = on;
    await (await SharedPreferences.getInstance()).setBool(_key, on);
  }
}

final goldEnabledProvider = StateNotifierProvider<GoldEnabledNotifier, bool>(
    (ref) => GoldEnabledNotifier(ref.watch(currentUserIdProvider)));

final goldApiProvider = Provider<GoldApi>((ref) => GoldApi(ref.watch(apiClientProvider)));

/// Test seam: where the wallet file lives and its key vault.
final goldStoreRootProvider = Provider<Future<Directory> Function()>((ref) => goldWalletRoot);
final goldKeysProvider = Provider<GoldKeyStore>((ref) => const SecureGoldKeys());

final goldStoreProvider = FutureProvider<GoldStore>((ref) async {
  final user = ref.watch(currentUserIdProvider);
  final store = await GoldStore.open(
    root: await ref.watch(goldStoreRootProvider)(),
    owner: user,
    keys: ref.watch(goldKeysProvider),
  );
  ref.onDispose(store.close);
  return store;
});

/// Bumped after every change so the screens re-read the device file.
final goldRevisionProvider = StateProvider<int>((ref) => 0);

final goldPortfolioProvider = FutureProvider<GoldPortfolio>((ref) async {
  ref.watch(goldRevisionProvider);
  final store = await ref.watch(goldStoreProvider.future);
  return store.portfolio();
});

/// Display currency (changeable at any time; stored on the device).
class GoldCurrencyNotifier extends StateNotifier<String> {
  GoldCurrencyNotifier(this._ref, String initial) : super(initial) {
    _load();
  }
  final Ref _ref;

  Future<void> _load() async {
    final store = await _ref.read(goldStoreProvider.future);
    final saved = await store.getValue('currency');
    if (saved != null && mounted) state = saved;
  }

  Future<void> set(String code) async {
    state = code;
    final store = await _ref.read(goldStoreProvider.future);
    await store.setValue('currency', code);
  }
}

final goldMarketProvider = Provider((ref) => goldHomeMarket(ref.watch(currentUserProvider)?.phone));

final goldCurrencyProvider = StateNotifierProvider<GoldCurrencyNotifier, String>(
    (ref) => GoldCurrencyNotifier(ref, ref.watch(goldMarketProvider).currency));

/// The price shown: the device's saved copy at once (marked «saved» with its
/// time), replaced by the server's answer when it arrives; refreshed every
/// 10 s while a Gold screen watches it and the device is online.
class GoldQuoteNotifier extends StateNotifier<GoldQuote?> {
  GoldQuoteNotifier(this._ref, this._currency) : super(null) {
    _start();
  }
  final Ref _ref;
  final String _currency;
  Timer? _timer;
  bool _busy = false;

  static const refreshEvery = Duration(seconds: 10);

  String get _key => 'last_quote_$_currency';

  Future<void> _start() async {
    try {
      final store = await _ref.read(goldStoreProvider.future);
      final saved = GoldQuote.fromJson(await store.getJson(_key));
      if (saved != null && mounted && state == null) state = saved.asSaved();
    } catch (_) {}
    await refresh();
    // The screen may have closed while the first price was loading.
    if (!mounted) return;
    _timer = Timer.periodic(refreshEvery, (_) => refresh());
  }

  Future<void> refresh() async {
    if (_busy || !mounted) return;
    if (!_ref.read(connectivityServiceProvider).isOnline) {
      if (state != null && state!.status != 'saved') state = state!.asSaved();
      return;
    }
    _busy = true;
    try {
      final q = await _ref.read(goldApiProvider).price(_currency);
      if (q == null || !mounted) return;
      state = q;
      final store = await _ref.read(goldStoreProvider.future);
      await store.setJson(_key, q.toJson());
    } catch (_) {
      // Offline / server busy: keep what is shown, never pretend it is live.
      if (mounted && state != null && state!.isLive) state = state!.asSaved();
    } finally {
      _busy = false;
    }
  }

  @override
  void dispose() {
    _timer?.cancel();
    super.dispose();
  }
}

final goldQuoteProvider = StateNotifierProvider.autoDispose<GoldQuoteNotifier, GoldQuote?>(
    (ref) => GoldQuoteNotifier(ref, ref.watch(goldCurrencyProvider)));

/// A server document (history, analysis) with an offline copy on the device.
Future<Map<String, Object?>?> goldCached(
  Ref ref,
  String key,
  Future<Map<String, Object?>> Function(GoldApi api) load,
) async {
  final store = await ref.read(goldStoreProvider.future);
  if (ref.read(connectivityServiceProvider).isOnline) {
    try {
      final fresh = await load(ref.read(goldApiProvider));
      if (fresh.isNotEmpty) {
        await store.setJson(key, {...fresh, '_saved_at': DateTime.now().toUtc().toIso8601String()});
        return fresh;
      }
    } catch (_) {}
  }
  final saved = await store.getJson(key);
  return saved == null ? null : {...saved, '_offline': true};
}

final goldHistoryProvider = FutureProvider.autoDispose
    .family<Map<String, Object?>?, String>((ref, range) {
  ref.watch(goldSyncRevisionProvider);
  final currency = ref.watch(goldCurrencyProvider);
  return goldCached(ref, 'history_${range}_$currency', (api) => api.history(range, currency));
});

/// Daily USD closes kept on the device for the offline study (5 years).
const goldEngineHistoryKey = 'history_engine_5y_USD';

/// Builds the device's own study from what it saved (offline, or when the
/// server has no analysis): last daily closes + last quote + the server's
/// last measured model verdicts.
Future<Map<String, Object?>?> goldLocalAnalysis(GoldStore store) async {
  final hist = await store.getJson(goldEngineHistoryKey);
  final daily = goldDailyPoints(hist);
  final server = await store.getJson('analysis');
  GoldQuote? last;
  for (final key in await store.keysLike('last_quote_')) {
    final q = GoldQuote.fromJson(await store.getJson(key));
    if (q != null && (last == null || q.updatedAt.isAfter(last.updatedAt))) last = q;
  }
  return GoldLocalEngine.analyse(
    daily,
    last: last == null ? null : (last.updatedAt, last.spotUsdPerOunce),
    server: server,
  );
}

/// History document → (time, value) oldest first.
List<(DateTime, double)> goldDailyPoints(Map<String, Object?>? doc) {
  final raw = doc?['points'];
  final out = <(DateTime, double)>[];
  if (raw is! List) return out;
  for (final p in raw) {
    if (p is List && p.length >= 2 && p[0] is num && p[1] is num && (p[1] as num) > 0) {
      out.add((DateTime.fromMillisecondsSinceEpoch((p[0] as num).toInt(), isUtc: true), (p[1] as num).toDouble()));
    }
  }
  out.sort((a, b) => a.$1.compareTo(b.$1));
  return out;
}

/// Server analysis when reachable; otherwise the device's own study on the
/// last saved data (never an empty screen offline).
final goldAnalysisProvider = FutureProvider.autoDispose<Map<String, Object?>?>((ref) async {
  ref.watch(goldSyncRevisionProvider);
  final store = await ref.read(goldStoreProvider.future);
  final online = ref.read(connectivityServiceProvider).isOnline;
  if (online) {
    try {
      final fresh = await ref.read(goldApiProvider).analysis();
      if (fresh.isNotEmpty && fresh['available'] != false) {
        await store.setJson('analysis', {...fresh, '_saved_at': DateTime.now().toUtc().toIso8601String()});
        return fresh;
      }
    } catch (_) {}
  }
  final local = await goldLocalAnalysis(store);
  if (local != null) return {...local, if (!online) '_offline': true};
  final saved = await store.getJson('analysis');
  return saved == null ? null : {...saved, '_offline': true};
});

/// Bumped after a full refresh so open Gold screens re-read.
final goldSyncRevisionProvider = StateProvider<int>((ref) => 0);

/// Refreshes everything the wallet keeps for offline use, in order: price,
/// the chart ranges, the 5-year daily series for the device study, the
/// analysis. Called on reconnect, on app start and periodically.
abstract final class GoldSync {
  static bool _running = false;
  static DateTime? lastRun;

  static Future<bool> refreshAll(T Function<T>(ProviderListenable<T>) read, {bool force = false}) async {
    if (_running || !read(goldEnabledProvider) || !read(connectivityServiceProvider).isOnline) return false;
    if (!force && lastRun != null && DateTime.now().difference(lastRun!) < const Duration(minutes: 5)) return false;
    _running = true;
    try {
      final api = read(goldApiProvider);
      final store = await read(goldStoreProvider.future);
      final currency = read(goldCurrencyProvider);
      final stamp = DateTime.now().toUtc().toIso8601String();
      Future<void> keep(String key, Future<Map<String, Object?>> Function() load) async {
        try {
          final d = await load();
          if (d.isNotEmpty) await store.setJson(key, {...d, '_saved_at': stamp});
        } catch (_) {}
      }

      try {
        final q = await api.price(currency);
        if (q != null) await store.setJson('last_quote_$currency', q.toJson());
        if (currency != 'USD') {
          final u = await api.price('USD');
          if (u != null) await store.setJson('last_quote_USD', u.toJson());
        }
      } catch (_) {}
      for (final r in const ['1d', '1w', '1m', '1y', '5y']) {
        await keep('history_${r}_$currency', () => api.history(r, currency));
      }
      await keep(goldEngineHistoryKey, () => api.history('5y', 'USD'));
      await keep('analysis', () => api.analysis());
      lastRun = DateTime.now();
      read(goldSyncRevisionProvider.notifier).state++;
      return true;
    } catch (_) {
      return false;
    } finally {
      _running = false;
    }
  }
}
