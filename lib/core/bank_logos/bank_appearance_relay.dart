import 'dart:convert';
import 'dart:typed_data';

import 'package:crypto/crypto.dart';
import 'package:dio/dio.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'bank_logo_engine.dart';
import 'bank_matcher.dart';

/// Carries a business bank's look (picture / institution / none) to the
/// branch's other devices through the existing media relay: the server only
/// carries it and deletes it once every device stored it (Local-First).
/// Offline changes wait in a small queue on this device.
class BankAppearanceRelay {
  BankAppearanceRelay(this._dio, this._engine);

  final Dio _dio;
  final BankLogoEngine _engine;
  static const _kQueue = 'bank_appearance_outbox_v1';
  bool _busy = false;

  /// Scope `b:<org>:<branch>` → the branch id, or null for personal scopes.
  static String? branchOf(String scope) {
    final p = scope.split(':');
    return p.length == 3 && p[0] == 'b' && p[2] != '-' ? p[2] : null;
  }

  static String targetOf(String scope, String bankName) =>
      sha1.convert(utf8.encode(BankLogoEngine.keyOf(scope, bankName))).toString().substring(0, 40);

  /// Queues this device's change and sends it when possible.
  Future<void> push(String scope, String bankName, BankAppearance a, Uint8List? picture) async {
    final branch = branchOf(scope);
    if (branch == null) return; // personal: stays on the device
    final inst = _engine.institution(a.institutionId);
    final body = {
      'scope': scope,
      'name': bankName,
      'a': a.toJson(),
      if (inst != null) 'inst': inst.toJson(),
      if (picture != null) 'pic': base64Encode(picture),
    };
    final sp = await SharedPreferences.getInstance();
    final queue = _queue(sp);
    queue[targetOf(scope, bankName)] = {'branch': branch, 'body': body};
    await sp.setString(_kQueue, jsonEncode(queue));
    await sync();
  }

  Map<String, dynamic> _queue(SharedPreferences sp) {
    try {
      return Map<String, dynamic>.from(jsonDecode(sp.getString(_kQueue) ?? '{}') as Map);
    } catch (_) {
      return {};
    }
  }

  /// Sends what waits, then stores what the other devices sent.
  Future<void> sync() async {
    if (_busy) return;
    _busy = true;
    try {
      final sp = await SharedPreferences.getInstance();
      final queue = _queue(sp);
      for (final e in queue.entries.toList()) {
        final row = Map<String, dynamic>.from(e.value as Map);
        try {
          await _dio.post('/business/media-transit', data: {
            'branch_id': row['branch'],
            'kind': 'bank_appearance',
            'target_id': e.key,
            'payload': base64Encode(utf8.encode(jsonEncode(row['body']))),
          });
          queue.remove(e.key);
        } on DioException catch (err) {
          final code = err.response?.statusCode;
          if (code == 403 || code == 422) queue.remove(e.key); // never deliverable
        } catch (_) {}
      }
      await sp.setString(_kQueue, jsonEncode(queue));
      await _receive();
    } finally {
      _busy = false;
    }
  }

  Future<void> _receive() async {
    final Response r;
    try {
      r = await _dio.get('/business/media-transit', queryParameters: {'kind': 'bank_appearance'});
    } catch (_) {
      return;
    }
    final d = r.data;
    final data = d is Map && d['data'] is Map ? d['data'] as Map : d;
    final items = (data is Map ? data['items'] : null) as List? ?? const [];
    for (final item in items.whereType<Map>()) {
      try {
        final body = jsonDecode(utf8.decode(base64Decode('${item['payload']}'))) as Map;
        final a = BankAppearance.fromJson(body['a']);
        final scope = '${body['scope'] ?? ''}';
        final name = '${body['name'] ?? ''}';
        if (a != null && branchOf(scope) != null && BankMatcher.norm(name).isNotEmpty) {
          final pic = body['pic'] is String ? base64Decode(body['pic'] as String) : null;
          final inst = body['inst'] is Map
              ? BankInstitution.fromJson(Map<String, dynamic>.from(body['inst'] as Map))
              : null;
          await _engine.applyRemote(scope, name, a, picture: pic, inst: inst);
        }
      } catch (_) {
        // A broken payload is acknowledged too: it would never get better.
      }
      try {
        await _dio.post('/business/media-transit/ack', data: {'id': item['id']});
      } catch (_) {}
    }
  }
}
