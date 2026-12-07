import '../../../../core/security/peer_sealed_box.dart';
import 'dart:convert';

import 'package:crypto/crypto.dart';
import 'package:dio/dio.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:synchronized/synchronized.dart';
import 'package:uuid/uuid.dart';

import '../../../../core/config/directory_pilot_build.dart';
import '../../../../core/utils/currency_formatter.dart';
import '../local_directory/directory_database.dart';
import '../local_directory/directory_party.dart';
import '../local_directory/directory_pilot.dart';
import '../local_directory/directory_scope.dart';
import '../../../personal/data/peer_store.dart';
import 'business_relay_identity.dart';

/// Only this transport can publish a device party. The opaque party key and
/// operation IDs below are disjoint from the local and legacy identities.
final class BusinessPartySharing {
  BusinessPartySharing(
    this._http,
    this._store,
    this.scope,
    this._selected,
    this._token,
    this._can,
    this._online,
    this._changed,
    this._identity,
  );

  final Dio _http;
  final DirectoryPilotStore _store;
  final DirectoryAccess scope;
  final DirectoryAccess? Function() _selected;
  final String? Function() _token;
  final bool Function(String) _can;
  final bool Function() _online;
  final void Function() _changed;
  final Future<BusinessRelayIdentity?> Function() _identity;
  final _cancel = CancelToken();
  final _sync = Lock();

  void dispose() => _cancel.cancel();

  bool get _current =>
      !_cancel.isCancelled &&
      _selected()?.financialCutover == true &&
      sameDirectoryScope(scope, _selected());

  bool allows(DirectoryPartyReference party, String action) =>
      _current &&
      sameDirectoryScope(scope, party.scope) &&
      _can('${party.kind.name}s.$action');

  Future<T> _db<T>(
    Set<BusinessLedgerAction> actions,
    Future<T> Function(BusinessLedger, BusinessLedgerAccess) f, {
    bool Function()? stillAllowed,
  }) async {
    final access = BusinessLedgerAccess(scope, actions);
    bool allowed() => _current && (stillAllowed?.call() ?? true);
    final result = await _store.withLedger(
      access,
      () => allowed() ? _selected() : null,
      (db) => f(db, access),
    );
    if (!allowed()) throw const DirectoryAccessDenied();
    return result;
  }

  static const _base = '/business/party-sharing';
  static const _access = {BusinessLedgerAction.sharePartyDebt};

  Future<Map<String, dynamic>> _send(
    String method,
    String path, {
    Map<String, dynamic>? body,
    required bool Function() allowed,
  }) async {
    if (!_current ||
        !allowed() ||
        !_online() ||
        scope.workspace.server != DirectoryPilotBuild.baseUrl) {
      throw const DirectoryAccessDenied();
    }
    final auth = await _identity();
    final token = _token();
    if (!_current ||
        !allowed() ||
        !_online() ||
        token == null ||
        auth == null) {
      throw const DirectoryAccessDenied();
    }
    // Immutable credentials for this attempt; no global refresh or branch
    // fallback can replay the request under a different session.
    final response = await _http.request<Map<String, dynamic>>(
      '${scope.workspace.server}$_base$path',
      data: body,
      cancelToken: _cancel,
      options: Options(
        method: method,
        followRedirects: false,
        headers: {
          'Authorization': 'Bearer ${auth.accessToken}',
          'X-Branch-Token': token,
        },
      ),
    );
    if ((await _identity())?.sessionId != auth.sessionId) {
      throw const DirectoryAccessDenied();
    }
    if (!_current || !allowed()) throw const DirectoryAccessDenied();
    final data = response.data?['data'];
    if (data is! Map)
      throw const FormatException('Invalid party share response');
    return Map<String, dynamic>.from(data);
  }

  Future<Map<String, dynamic>> lookup(
    DirectoryPartyReference party,
    Map<String, dynamic> contact,
  ) => _send(
    'POST',
    '/lookup',
    body: {...contact, 'kind': party.kind.name},
    allowed: () => allows(party, 'edit'),
  );

  Future<void> invite(
    DirectoryPartyReference party,
    Map<String, dynamic> contact,
  ) => _sync.synchronized(() async {
    bool allowed() => allows(party, 'edit') && _can('debts.details');
    final key = await _db(
      _access,
      (db, grant) => db.trackShare(grant, party),
      stillAllowed: allowed,
    );
    final status = await _send(
      'POST',
      '/${party.kind.name}/$key/invite',
      body: contact,
      allowed: allowed,
    );
    await _cache(key, status, null, allowed);
  });

  Future<Map<String, dynamic>> cachedStatus(
    DirectoryPartyReference party,
  ) async {
    if (!allows(party, 'details')) return const {};
    try {
      final rows = await _db(
        _access,
        (db, grant) => db.trackedShares(grant, party: party),
        stillAllowed: () => allows(party, 'details'),
      );
      final own = _cached(rows.singleOrNull?['status_json']);
      if (own.isNotEmpty) return own;
    } on DirectoryAccessDenied {
      // An employee without the sharing grant: the synced state below.
    }
    // Owner 07-12: every device of the business shows the same link state
    // (an employee saw «غير مرتبط» for a customer the owner had linked).
    final state = await _db(
      const {},
      (db, grant) => db.partyLinkState(grant, party),
      stillAllowed: () => allows(party, 'details'),
    );
    return state == null ? const {} : {'status': state};
  }

  static Map<String, dynamic> _cached(Object? json) =>
      json is String ? Map<String, dynamic>.from(jsonDecode(json) as Map) : {};

  Future<void> _cache(
    String key,
    Map<String, dynamic> status,
    String? hash,
    bool Function() allowed,
  ) async {
    if (await _db(
      _access,
      (db, grant) => db.saveShareStatus(grant, key, status, hash),
      stillAllowed: allowed,
    )) {
      if (_current) _changed();
    }
  }

  /// Best effort, outside every local save. Pending invitations never publish
  /// finances. An offline deletion is durable as a tombstone and revokes the
  /// sharing grant as soon as this Business scope reconnects.
  Future<void> refresh() async {
    if (!_current || !_online()) return;
    if (_sync.locked) {
      // Owner 07-12: a debt saved while a publish is running used to wait
      // for the next 30 s tick; it now goes right after the current run.
      _again = true;
      return;
    }
    await _sync.synchronized(() async {
      do {
        _again = false;
        if (!_current || !_online()) return;
        final targets = await _db(
          _access,
          (db, grant) => db.trackedShares(grant, forTransport: true),
        );
        for (final target in targets) {
          if (!_current || !_online()) return;
          try {
            await _refreshTarget(target);
          } on DioException {
            // Retain the tracked key; an acknowledgement can be lost after
            // commit. A later run reads status and the latest projection.
          } on DirectoryAccessDenied {
            continue;
          } on DirectoryPartyNotFound {
            continue;
          }
        }
      } while (_again);
    });
  }

  var _again = false;

  Future<void> _refreshTarget(Map<String, Object?> target) async {
    final kind = DirectoryPartyKind.values.byName(target['kind'] as String);
    final party = DirectoryPartyReference(
      scope: scope,
      kind: kind,
      id: target['party_id'] as String,
    );
    final key = target['party_key'] as String;
    final path = '/${kind.name}/$key';
    final cached = _cached(target['status_json']);
    if (target['deleted_us'] != null) {
      if (cached['status'] == 'revoked') return;
      bool mayRevoke() => allows(party, 'delete');
      final status = await _send('DELETE', path, allowed: mayRevoke);
      await _cache(key, status, null, mayRevoke);
      return;
    }
    bool canRead() => allows(party, 'details');
    bool canPublish() =>
        canRead() && allows(party, 'edit') && _can('debts.details');
    final status = await _send('GET', path, allowed: canRead);
    if (status['status'] != 'accepted' || !canPublish()) {
      await _cache(key, status, null, canRead);
      return;
    }
    final rows = await _db(
      {BusinessLedgerAction.readDebt},
      (db, grant) => db.debts(grant, party),
      stillAllowed: canPublish,
    );
    final shown = rows.take(200).toList();
    final details = await _db(
      {BusinessLedgerAction.readDebt},
      (db, grant) => db.sharedDetails(
        grant,
        party,
        [for (final r in shown) r['id'] as String],
      ),
      stillAllowed: canPublish,
    );
    final lines = details['lines'] as Map;
    final paidParts = details['payments'] as Map;
    // Local ids never leave the phone: the customer sees stable opaque ids.
    String opaqueGroup(Object? id) =>
        const Uuid().v5(key, 'fyona.shared-group.v1:$id');
    final totals = <String, (int, int)>{};
    for (final r in rows) {
      final currency = r['currency'] as String;
      final old = totals[currency] ?? (0, 0);
      totals[currency] = (
        old.$1 + (r['remaining_minor'] as int),
        old.$2 + (r['paid_minor'] as int),
      );
    }
    final snapshot = {
      'debts': [
        for (final e in totals.entries)
          {
            'currency': e.key,
            'remaining_minor': e.value.$1,
            'paid_minor': e.value.$2,
          },
      ],
      'operations': [
        for (final r in shown)
          {
            'id': const Uuid().v5(key, 'fyona.shared-operation.v1:${r['id']}'),
            'number': r['number'],
            'date': r['invoice_date'],
            for (final field in [
              'currency',
              'total_minor',
              'remaining_minor',
              'paid_minor',
            ])
              field: r[field],
            if (r['group_id'] != null) 'group_id': opaqueGroup(r['group_id']),
            'items': lines[r['id']] ?? const [],
            'payments': paidParts[r['id']] ?? const [],
          },
      ],
      'groups': [
        for (final g in (details['groups'] as List).cast<Map>())
          {'id': opaqueGroup(g['id']), 'name': g['name']},
      ],
    };
    final hash = sha256.convert(utf8.encode(jsonEncode(snapshot))).toString();
    if (cached['generation'] == status['generation'] &&
        target['snapshot_hash'] == hash)
      return;
    // The customer's devices receive the copy through the peer relay, which
    // deletes it once delivered; the server keeps nothing.
    final now = DateTime.now().toUtc();
    final linkId = '${status['id']}';
    final delivered = await _peerPush(
      linkId: linkId,
      opId: const Uuid().v5(linkId, 'fyona.debt-copy.v1:$hash'),
      payload: {
        ...snapshot,
        'kind': kind.name,
        'link_id': linkId,
        'published_at': now.toIso8601String(),
        'published_us': now.microsecondsSinceEpoch,
      },
      notify: _debtNotice(cached['shared_totals'], totals, linkId, hash),
      allowed: canPublish,
    );
    // No device of the customer can open a sealed copy yet (older build):
    // nothing was sent, so the next run tries again.
    if (!delivered) return;
    await _cache(
      key,
      {
        ...status,
        'shared_totals': {
          for (final e in totals.entries) e.key: [e.value.$1, e.value.$2],
        },
      },
      hash,
      canPublish,
    );
  }

  /// The same texts the app sends for connected debts: a new debt, or a
  /// payment. Nothing when only the operations' order/details changed.
  Map<String, String>? _debtNotice(
    Object? before,
    Map<String, (int, int)> after,
    String linkId,
    String hash,
  ) {
    final previous = before is Map ? before : const {};
    for (final MapEntry(key: currency, value: (remaining, paid)) in after.entries) {
      final old = previous[currency] is List ? previous[currency] as List : const [0, 0];
      final addedDebt = (remaining + paid) - ((old[0] as num).toInt() + (old[1] as num).toInt());
      final addedPaid = paid - (old[1] as num).toInt();
      final route = '/personal/merchants?link=$linkId';
      // Owner 07-12: «450.00 YER_OLD» → «450 ريال يمني قديم»: the currency's
      // name in the app language and the user's own amount format
      // (thousands separators / decimals), never the raw code in Arabic.
      final ar = appLocale == 'ar';
      String money(int minor) => formatAmountProse(minor / 100, currency);
      if (addedDebt > 0) {
        return {
          'title': ar ? 'دين جديد' : 'New debt',
          'message': ar
              ? 'سُجّل دين جديد بقيمة ${money(addedDebt)}'
              : 'A new debt of ${money(addedDebt)} was recorded',
          'route': route,
          'event_id': 'debt-copy:$hash',
        };
      }
      if (addedPaid > 0) {
        return {
          'title': ar ? 'تحديث السداد' : 'Payment update',
          'message': ar ? 'دفعة ${money(addedPaid)}' : 'Payment ${money(addedPaid)}',
          'route': route,
          'event_id': 'debt-copy:$hash',
        };
      }
    }
    return null;
  }

  /// Returns whether the copy was handed to the relay.
  Future<bool> _peerPush({
    required String linkId,
    required String opId,
    required Map<String, Object?> payload,
    required Map<String, String>? notify,
    required bool Function() allowed,
  }) async {
    if (!_current || !allowed() || !_online()) throw const DirectoryAccessDenied();
    final auth = await _identity();
    if (auth == null) throw const DirectoryAccessDenied();
    final device = await _peerDevice();
    Future<void> post(String path, Map<String, Object?> body) =>
        _http.post<Map<String, dynamic>>(
          '${scope.workspace.server}/peer-relay$path',
          data: body,
          cancelToken: _cancel,
          options: Options(
            followRedirects: false,
            headers: {'Authorization': 'Bearer ${auth.accessToken}'},
          ),
        );
    // The merchant keeps the copy it shares too (chat invoice picker,
    // offline views use the same ids on both sides).
    try {
      await PeerStore.of(scope.workspace.accountId).saveDebtSnapshot(
        linkId,
        Map<String, dynamic>.from(payload),
      );
    } catch (_) {
      // A convenience copy only; sharing never depends on it.
    }
    await post('/register', {'device_id': device});
    // Security round 06-12: sealed on this phone for the customer's own
    // devices; the relay carries ciphertext only.
    final keys = await _http.post<Map<String, dynamic>>(
      '${scope.workspace.server}/peer-relay/keys',
      data: {'device_id': device, 'link_id': linkId},
      cancelToken: _cancel,
      options: Options(
        followRedirects: false,
        headers: {'Authorization': 'Bearer ${auth.accessToken}'},
      ),
    );
    final data = keys.data?['data'];
    final recipients = <String, String>{
      for (final d in ((data is Map ? data['devices'] : null) as List? ?? const [])
          .whereType<Map>())
        '${d['device_id']}': '${d['public_key']}',
    };
    if (recipients.isEmpty) return false;
    if (!_current || !allowed()) throw const DirectoryAccessDenied();
    final sealed = await PeerSealedBox.seal(
      utf8.encode(jsonEncode(payload)),
      recipients: recipients,
      linkId: linkId,
      opId: opId,
    );
    await post('/push', {
      'device_id': device,
      'id': opId,
      'link_id': linkId,
      'kind': 'debt_snapshot',
      'payload': sealed,
      'notify': ?notify,
    });
    return true;
  }

  static Future<String> _peerDevice() async {
    final prefs = await SharedPreferences.getInstance();
    var id = prefs.getString('peer_device_id_v1');
    if (id == null) {
      id = const Uuid().v4();
      await prefs.setString('peer_device_id_v1', id);
    }
    return id;
  }
}
