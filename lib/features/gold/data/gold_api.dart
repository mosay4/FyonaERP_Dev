import 'package:dio/dio.dart';

import '../../../core/network/api_client.dart';
import '../domain/gold_models.dart';

/// FYONA GOLD API (the server's /gold routes). Prices, history, the
/// analysis engine and the making-charge estimate come from the server; the
/// user's wallet never leaves the device (the advice request carries only
/// the numbers needed for that one answer, and the server keeps nothing).
class GoldApi {
  GoldApi(this._client);
  final ApiClient _client;

  static const _quick = Duration(seconds: 6);

  Map<String, Object?> _data(Response r) {
    final d = r.data;
    if (d is Map && d['data'] is Map) return Map<String, Object?>.from(d['data'] as Map);
    if (d is Map) return Map<String, Object?>.from(d);
    return const {};
  }

  Options get _opts => Options(receiveTimeout: _quick, sendTimeout: _quick);

  Future<GoldQuote?> price(String currency) async {
    final r = await _client.get('/gold/price', queryParameters: {'currency': currency}, options: _opts);
    return GoldQuote.fromJson(_data(r));
  }

  Future<Map<String, Object?>> history(String range, String currency) async =>
      _data(await _client.get('/gold/history',
          queryParameters: {'range': range, 'currency': currency}, options: _opts));

  Future<Map<String, Object?>> analysis() async =>
      _data(await _client.get('/gold/analysis', options: _opts));

  Future<Map<String, Object?>> advice(Map<String, Object?> body) async =>
      _data(await _client.post('/gold/advice', data: body, options: _opts));

  Future<Map<String, Object?>> makingCharge({
    required String country,
    required int karat,
    required double grams,
    required String type,
    required String currency,
  }) async =>
      _data(await _client.get('/gold/making-charge', queryParameters: {
        'country': country,
        'karat': '${karat}K',
        'grams': grams,
        'type': switch (type) { 'coin' => 'coins', 'bar' => 'bars', _ => 'jewelry' },
        'currency': currency,
      }, options: _opts));

  Future<Map<String, Object?>> events({String? since}) async => _data(await _client.get(
      '/gold/events', queryParameters: {if (since != null && since.isNotEmpty) 'since': since, 'limit': 50}, options: _opts));

  Future<List<String>> currencies() async {
    final d = _data(await _client.get('/gold/currencies', options: _opts));
    final list = d['currencies'];
    return [if (list is List) for (final c in list) c is Map ? '${c['code']}' : '$c'];
  }
}
