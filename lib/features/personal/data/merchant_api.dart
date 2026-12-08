import '../../../core/background/background_sync.dart';
import 'dart:async';
import 'dart:io';
import 'package:dio/dio.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import '../../../../core/di/providers.dart' show apiClientProvider;
import '../../../../core/network/api_client.dart';
import '../../../../core/offline/offline_guard.dart';
import '../../../../shared/providers/current_user_provider.dart';
import 'chat_timeline.dart';
import 'chat_upload_manager.dart';
import 'peer_store.dart';
import '../../../../core/media/chat_cloud_media.dart';
import '../../../../core/services/media/chat_media_store.dart';
import '../../../../core/services/currency/currency_engine.dart';

final merchantApiProvider = Provider<MerchantApi>((ref) {
  final user = ref.watch(currentUserProvider)?.id;
  final rates = ref.watch(currencyEngineProvider);
  return MerchantApi(
    ref.watch(apiClientProvider),
    store: user == null ? null : PeerStore.of(user),
    rate: rates.getRate,
  );
});

/// Merchant ↔ Personal accounts API («حساباتي مع التجار»).
class MerchantApi {
  final ApiClient _client;
  /// The device copy (merchant's debts as last delivered, chat history and
  /// unsent chat): screens read it first and work offline.
  final PeerStore? _store;
  final double? Function(String from, String to)? _rate;
  MerchantApi(
    this._client, {
    PeerStore? store,
    double? Function(String from, String to)? rate,
  }) : _store = store,
       _rate = rate {
    // New chat attachments go through Cloudflare R2 (encrypted on this
    // device); older `uploads/chat/…` links still download as before.
    ChatMediaStore.cloud = ChatCloudMedia(DioChatMediaRemote(_client.dio));
  }

  Future<Map<String, dynamic>?> _shared(String linkId) async =>
      await _store?.debtSnapshot(linkId);

  ApiClient get client => _client;

  dynamic _data(response) {
    final d = response.data;
    if (d is Map && d['data'] != null) return d['data'];
    return d;
  }

  Future<List<Map<String, dynamic>>> _list(Future response) async {
    final r = await response;
    final d = _data(r);
    return (d as List? ?? [])
        .whereType<Map>()
        .map((e) => Map<String, dynamic>.from(e))
        .toList();
  }

  // ── personal ──
  Future<String> myCode() async {
    final r = await _client.get('/me/code');
    return '${(_data(r) as Map?)?['code'] ?? ''}';
  }

  /// No route to the server (no network, the offline gate, a gateway with
  /// the server down) — as opposed to a refusal, which still fails.
  static bool _offline(Object e) =>
      e is DioException &&
      e.type != DioExceptionType.cancel &&
      isConnectivityError(e);

  /// Owner 08-12: the server answer is kept on the phone; offline the screen
  /// shows the kept copy — linked merchants never disappear.
  Future<List<Map<String, dynamic>>> _keptList(
    String name,
    Future<Response> Function() fetch,
  ) async {
    try {
      final rows = await _list(fetch());
      await _store?.keepList(name, rows);
      return rows;
    } catch (e) {
      if (!_offline(e)) rethrow;
      final kept = await _store?.keptList(name);
      if (kept == null) rethrow;
      return kept;
    }
  }

  Future<List<Map<String, dynamic>>> myMerchants() =>
      _keptList('merchant_links', () => _client.get('/me/merchant-links'));

  Future<List<Map<String, dynamic>>> myInvites() =>
      _keptList('merchant_invites', () => _client.get('/me/merchant-invites'));

  Future<void> acceptInvite(String linkId) =>
      _client.post('/me/merchant-invites/$linkId/accept');

  Future<void> rejectInvite(String linkId) =>
      _client.post('/me/merchant-invites/$linkId/reject');

  /// Personal side: revoke the binding with this merchant (debts untouched).
  Future<void> unlinkMerchant(String linkId) =>
      _client.post('/me/merchant-links/$linkId/unlink');

  Future<Map<String, dynamic>> partnerDebts(String linkId) async {
    final shared = await _shared(linkId);
    if (shared != null) return {'debts': PeerDebtViews.debtRows(shared)};
    final r = await _client.get('/me/merchant-links/$linkId/debts');
    return Map<String, dynamic>.from(_data(r) as Map? ?? {});
  }

  Future<List<Map<String, dynamic>>> partnerInvoices(String linkId) async {
    final shared = await _shared(linkId);
    if (shared != null) {
      return PeerDebtViews.operations(shared, '${shared['kind'] ?? 'customer'}');
    }
    return _list(_client.get('/me/merchant-links/$linkId/invoices'));
  }

  Future<List<Map<String, dynamic>>> mySettlementRequests(String linkId) =>
      _list(_client.get('/me/merchant-links/$linkId/settlement-requests'));

  Future<Map<String, dynamic>> requestSettlement({
    required String linkId,
    required double amount,
    required String currency,
    String? method,
    String? reference,
    String? receiptUrl,
    String? note,
    required String idempotencyKey,
  }) async {
    final r = await _client.post(
      '/me/merchant-links/settlement-requests',
      data: {
        'link_id': linkId,
        'amount': amount,
        'currency': currency,
        if (method != null) 'method': method,
        if (reference != null) 'reference': reference,
        if (receiptUrl != null) 'receipt_url': receiptUrl,
        if (note != null) 'note': note,
        'idempotency_key': idempotencyKey,
      },
    );
    return Map<String, dynamic>.from(_data(r) as Map? ?? {});
  }

  // ── business ──
  Future<Map<String, dynamic>> lookup({
    String? phone,
    String? code,
    String? country,
  }) async {
    final r = await _client.post(
      '/merchant-links/lookup',
      data: {
        if (phone != null && phone.isNotEmpty) 'phone': phone,
        if (code != null && code.isNotEmpty) 'code': code,
        if (phone != null && phone.isNotEmpty && country != null)
          'country': country,
      },
    );
    return Map<String, dynamic>.from(_data(r) as Map? ?? {});
  }

  Future<Map<String, dynamic>> invite({
    required String partyKind,
    required String partyId,
    String? phone,
    String? code,
    String? country,
  }) async {
    final r = await _client.post(
      '/merchant-links/invite',
      data: {
        'party_kind': partyKind,
        'party_id': partyId,
        if (phone != null && phone.isNotEmpty) 'phone': phone,
        if (code != null && code.isNotEmpty) 'code': code,
        if (phone != null && phone.isNotEmpty && country != null)
          'country': country,
      },
    );
    return Map<String, dynamic>.from(_data(r) as Map? ?? {});
  }

  Future<Map<String, dynamic>> linkStatus({
    required String partyKind,
    required String partyId,
  }) async {
    final r = await _client.get(
      '/merchant-links/status',
      queryParameters: {'party_kind': partyKind, 'party_id': partyId},
    );
    return Map<String, dynamic>.from(_data(r) as Map? ?? {});
  }

  /// Business side: create the opening «رصيد افتتاحي» debt of a new party.
  Future<Map<String, dynamic>> createOpeningDebt({
    required String partyKind,
    required String partyId,
    required double amount,
    required String currency,
  }) async {
    final r = await _client.post(
      '/merchant-links/party/opening-debt',
      data: {
        'party_kind': partyKind,
        'party_id': partyId,
        'amount': amount,
        'currency': currency,
      },
    );
    return Map<String, dynamic>.from(_data(r) as Map? ?? {});
  }

  /// Business side: delete a party. Linked → unlink + notify; otherwise the
  /// party and its debts are removed (backup taken server-side).
  Future<Map<String, dynamic>> deleteParty({
    required String partyKind,
    required String partyId,
  }) async {
    final r = await _client.post(
      '/merchant-links/party/delete',
      data: {'party_kind': partyKind, 'party_id': partyId},
    );
    return Map<String, dynamic>.from(_data(r) as Map? ?? {});
  }

  Future<List<Map<String, dynamic>>> settlementRequests({
    required String partyKind,
    required String partyId,
  }) => _list(
    _client.get(
      '/merchant-links/settlement-requests',
      queryParameters: {'party_kind': partyKind, 'party_id': partyId},
    ),
  );

  Future<void> decideSettlement({
    required String requestId,
    required bool approve,
    String? bankAccountId,
    String? reason,
  }) => _client.post(
    '/merchant-links/settlement-requests/$requestId/decide',
    data: {
      'approve': approve,
      if (bankAccountId != null) 'bank_account_id': bankAccountId,
      if (reason != null) 'reason': reason,
    },
  );

  Future<Map<String, dynamic>> debtOverview(
    String linkId, {
    String? currency,
    String? groupId,
    String? dateFrom,
    String? dateTo,
  }) async {
    final shared = await _shared(linkId);
    if (shared != null) {
      return PeerDebtViews.overview(
        shared,
        linkId,
        displayCurrency: currency,
        dateFrom: dateFrom,
        dateTo: dateTo,
        rate: _rate,
        groupId: groupId,
      );
    }
    final r = await _client.get(
      '/me/merchant-links/$linkId/debt-overview',
      queryParameters: {
        if (currency != null) 'currency': currency,
        if (groupId != null && groupId.isNotEmpty) 'group_id': groupId,
        if (dateFrom != null) 'date_from': dateFrom,
        if (dateTo != null) 'date_to': dateTo,
      },
    );
    return Map<String, dynamic>.from(_data(r) as Map? ?? {});
  }

  /// Persist the merchant's customized A4 design so linked parties see it.
  Future<void> saveInvoiceDesign(
    String templateId,
    Map<String, dynamic> payload,
  ) => _client.put('/invoices/designs/$templateId', data: {'payload': payload});

  Future<Map<String, dynamic>> businessOperationDetail({
    required String partyKind,
    required String partyId,
    required String invoiceId,
  }) async {
    final r = await _client.get(
      '/merchant-links/operation',
      queryParameters: {
        'party_kind': partyKind,
        'party_id': partyId,
        'invoice_id': invoiceId,
      },
    );
    return Map<String, dynamic>.from(_data(r) as Map? ?? {});
  }

  Future<Map<String, dynamic>> businessAdjustInvoice({
    required String partyKind,
    required String partyId,
    required String invoiceId,
    required List<Map<String, dynamic>> items,
  }) async {
    final r = await _client.patch(
      '/merchant-links/operation/$invoiceId',
      data: {'party_kind': partyKind, 'party_id': partyId, 'items': items},
    );
    return Map<String, dynamic>.from(_data(r) as Map? ?? {});
  }

  Future<void> businessDeleteInvoice({
    required String partyKind,
    required String partyId,
    required String invoiceId,
  }) => _client.delete(
    '/merchant-links/operation/$invoiceId',
    queryParameters: {'party_kind': partyKind, 'party_id': partyId},
  );

  Future<Map<String, dynamic>> operationDetail(
    String linkId,
    String invoiceId,
  ) async {
    final shared = await _shared(linkId);
    if (shared != null) {
      final ops = PeerDebtViews.operations(shared, '${shared['kind'] ?? 'customer'}');
      final op = ops.where((o) => o['id'] == invoiceId).firstOrNull;
      // Owner 07-12: the merchant's lines (product, quantity, unit price,
      // total) and payments travel inside the copy; older copies have none.
      if (op != null) {
        return {
          ...op,
          'perspective': '${shared['kind'] ?? 'customer'}',
          'subtotal': op['total'],
          'paid_amount': op['paid'],
          'balance': op['remaining'],
        };
      }
    }
    final r = await _client.get(
      '/me/merchant-links/$linkId/operations/$invoiceId',
    );
    return Map<String, dynamic>.from(_data(r) as Map? ?? {});
  }

  Future<Map<String, dynamic>> debtNotifications({
    String? linkId,
    String? side,
  }) async {
    final r = await _client.get(
      '/debt-notifications',
      queryParameters: {
        if (linkId != null) 'link_id': linkId,
        if (side != null) 'side': side,
      },
    );
    return Map<String, dynamic>.from(_data(r) as Map? ?? {});
  }

  Future<int> unreadNotifications({String? side}) async {
    final r = await _client.get(
      '/debt-notifications/unread',
      queryParameters: {if (side != null) 'side': side},
    );
    final d = _data(r);
    if (d is Map) {
      return (d['unread'] as num?)?.toInt() ?? 0;
    }
    return 0;
  }

  /// Unread chat messages per link (red dot on the chat icon).
  Future<Map<String, int>> chatUnreadByLink({String? side}) async {
    final r = await _client.get(
      '/debt-notifications/chat-unread',
      queryParameters: {if (side != null) 'side': side},
    );
    final d = _data(r);
    final out = <String, int>{};
    if (d is Map) {
      final byLink = d['by_link'];
      if (byLink is Map) {
        byLink.forEach((k, v) {
          final n = v is num ? v.toInt() : int.tryParse('$v') ?? 0;
          if (n > 0) out['$k'] = n;
        });
      }
    }
    return out;
  }

  Future<void> markDebtNotificationsRead({List<String>? ids}) async {
    await _client.post(
      '/debt-notifications/read',
      data: {if (ids != null && ids.isNotEmpty) 'ids': ids},
    );
  }

  Future<List<Map<String, dynamic>>> debtGroups({
    required String partyKind,
    required String partyId,
  }) => _list(
    _client.get(
      '/merchant-links/debt-groups',
      queryParameters: {'party_kind': partyKind, 'party_id': partyId},
    ),
  );

  Future<Map<String, dynamic>> createDebtGroup({
    required String partyKind,
    required String partyId,
    required String name,
    String kind = 'manual',
    String? period,
  }) async {
    final r = await _client.post(
      '/merchant-links/debt-groups',
      data: {
        'party_kind': partyKind,
        'party_id': partyId,
        'name': name,
        'kind': kind,
        if (period != null) 'period': period,
      },
    );
    return Map<String, dynamic>.from(_data(r) as Map? ?? {});
  }

  // ── business party overview + group administration ──
  Future<Map<String, dynamic>> businessOverview({
    required String partyKind,
    required String partyId,
    String? currency,
    String? groupId,
    String? dateFrom,
    String? dateTo,
  }) async {
    final r = await _client.get(
      '/merchant-links/overview',
      queryParameters: {
        'party_kind': partyKind,
        'party_id': partyId,
        if (currency != null) 'currency': currency,
        if (groupId != null && groupId.isNotEmpty) 'group_id': groupId,
        if (dateFrom != null) 'date_from': dateFrom,
        if (dateTo != null) 'date_to': dateTo,
      },
    );
    return Map<String, dynamic>.from(_data(r) as Map? ?? {});
  }

  Future<void> renameDebtGroup({
    required String groupId,
    required String name,
  }) =>
      _client.put('/merchant-links/debt-groups/$groupId', data: {'name': name});

  Future<void> deleteDebtGroup({required String groupId}) =>
      _client.delete('/merchant-links/debt-groups/$groupId');

  Future<void> assignOperationGroup({
    required String invoiceId,
    required String partyKind,
    required String partyId,
    String? groupId,
  }) => _client.put(
    '/merchant-links/operations/$invoiceId/group',
    data: {
      'party_kind': partyKind,
      'party_id': partyId,
      if (groupId != null) 'group_id': groupId,
    },
  );

  // ── chat (isolated per MerchantLink) ──
  Future<void> touchPresence() => _client.post('/chat/presence');

  Future<void> chatPresence(
    String linkId, {
    bool active = true,
    String? side,
  }) => _client.post(
    '/chat/presence',
    data: {
      'conversation_id': linkId,
      'active': active,
      if (side != null) 'side': side,
    },
  );

  Future<Map<String, dynamic>> chatInfo(String linkId, {String? side}) async {
    try {
      final r = await _client.get(
        '/chat/$linkId',
        queryParameters: {if (side != null) 'side': side},
      );
      final info = Map<String, dynamic>.from(_data(r) as Map? ?? {});
      unawaited(_store?.saveChatInfo(linkId, side, info));
      return info;
    } on DioException catch (e) {
      // Owner 07-12h/08-12: offline, the conversation ALWAYS opens like
      // WhatsApp — its header from the device copy. A chat never opened
      // online on this phone still opens (name from the kept merchant list;
      // the merchant screen adds its local party name).
      final store = _store;
      if (store == null || !_offline(e)) rethrow;
      final kept = await store.chatInfo(linkId, side);
      if (kept != null) return {...kept, 'offline': true};
      final links = await store.keptList('merchant_links') ?? const [];
      final link = links.firstWhere(
        (m) => '${m['link_id']}' == linkId,
        orElse: () => const {},
      );
      return {
        if (side != 'merchant' && link.isNotEmpty) ...{
          'other_name': link['merchant_name'],
          'other_avatar': link['merchant_avatar'],
          'party_kind': link['kind'],
        },
        'offline': true,
      };
    }
  }

  Future<List<Map<String, dynamic>>> chatMessages(
    String linkId, {
    String? after,
    String? before,
    String? around,
    String? side,
    int limit = 40,
    bool waitForChanges = false,
    CancelToken? cancelToken,
  }) async {
    if (!waitForChanges) {
      try {
        final fresh = await _chatMessagesOnline(
          linkId, after: after, before: before, around: around, side: side,
          limit: limit, cancelToken: cancelToken,
        );
        final store = _store;
        if (store == null) return fresh;
        // The server forgets read messages; the device keeps the whole
        // conversation, so pages come from the merged device copy.
        final merged = await store.mergeChat(linkId, fresh);
        ChatMediaStore.keep(_client.dio, fresh);
        final pending = [
          for (final m in await store.chatOutbox())
            if (m['link_id'] == linkId) _queuedRow(m),
        ];
        return _chatWindow([...merged, ...pending]..sort(ChatTimeline.compare),
            after: after, before: before, around: around, limit: limit);
      } on DioException catch (e) {
        // A server error also shows the device copy (reading only).
        if (_store == null ||
            !(_offline(e) || (e.response?.statusCode ?? 0) >= 500)) {
          rethrow;
        }
        // Offline: the conversation as kept on this device, with what is
        // still on its way shown as sending.
        final history = await _store.chatHistory(linkId);
        final pending = [
          for (final m in await _store.chatOutbox())
            if (m['link_id'] == linkId) _queuedRow(m),
        ];
        // The same window as online (the cursor is a message id).
        return _chatWindow([...history, ...pending]..sort(ChatTimeline.compare),
            after: after, before: before, around: around, limit: limit);
      }
    }
    final updates = await _chatMessagesOnline(
      linkId, after: after, before: before, around: around, side: side,
      limit: limit, waitForChanges: true, cancelToken: cancelToken,
    );
    if (updates.isNotEmpty) await _store?.mergeChat(linkId, updates);
        ChatMediaStore.keep(_client.dio, updates);
    return updates;
  }

  /// A message still waiting on this phone, as the conversation shows it:
  /// ours (right side), «sending», known by its client id (owner 08-12: after
  /// a restart it came back without `mine` — on the wrong side, and doubled
  /// once delivered).
  static Map<String, dynamic> _queuedRow(Map<String, dynamic> m) => {
    ...m,
    'id': m['client_id'],
    'client_message_id': m['client_id'],
    'mine': true,
    'status': 'sending',
  };

  static List<Map<String, dynamic>> _chatWindow(
    List<Map<String, dynamic>> all, {
    String? after,
    String? before,
    String? around,
    required int limit,
  }) {
    int indexOf(String? id) => id == null
        ? -1
        : all.indexWhere((m) => '${m['id']}' == id || '${m['client_id']}' == id);
    if (after != null) {
      final i = indexOf(after);
      return i < 0 ? all : all.sublist(i + 1);
    }
    var end = all.length;
    if (before != null) {
      final i = indexOf(before);
      if (i >= 0) end = i;
    } else if (around != null) {
      final i = indexOf(around);
      if (i >= 0) end = (i + limit ~/ 2 + 1).clamp(0, all.length);
    }
    final start = (end - limit).clamp(0, end);
    return all.sublist(start, end);
  }

  Future<List<Map<String, dynamic>>> _chatMessagesOnline(
    String linkId, {
    String? after,
    String? before,
    String? around,
    String? side,
    int limit = 40,
    bool waitForChanges = false,
    CancelToken? cancelToken,
  }) async {
    // Edits/deletions since the last live answer (owner 07-12h).
    final since = waitForChanges
        ? (_liveSince[linkId] ??=
            DateTime.now().toUtc().subtract(const Duration(minutes: 2)).toIso8601String())
        : null;
    final r = await _client.get(
      '/chat/$linkId/${waitForChanges ? 'updates' : 'messages'}',
      queryParameters: {
        if (after != null) 'after': after,
        if (before != null) 'before': before,
        if (around != null) 'around': around,
        'limit': limit,
        if (side != null) 'side': side,
        if (since != null) 'since': since,
      },
      cancelToken: cancelToken,
      options: waitForChanges
          ? Options(receiveTimeout: const Duration(seconds: 25))
          : null,
    );
    final d = _data(r);
    if (waitForChanges) realtimeAvailable = d is! Map || d['realtime'] != false;
    if (d is Map && d.containsKey('blocked')) {
      // Live block state (owner 07-12): the open chat follows a block or an
      // unblock by either side at once.
      liveBlock[linkId] = {
        'blocked': d['blocked'] == true,
        'blocked_by_me': d['blocked_by_me'] == true,
      };
    }
    if (waitForChanges && d is Map) {
      final now = d['now'];
      if (now is String && now.isNotEmpty) _liveSince[linkId] = now;
      final changed = [
        for (final m in (d['changed'] as List? ?? const []).whereType<Map>())
          Map<String, dynamic>.from(m),
      ];
      if (changed.isNotEmpty) {
        await _store?.mergeChat(linkId, changed);
        (_liveChanged[linkId] ??= []).addAll(changed);
      }
    }
    // The endpoint returns {messages: [...]}, not a bare list.
    final raw = (d is Map) ? d['messages'] : d;
    return (raw as List? ?? [])
        .whereType<Map>()
        .map((e) => Map<String, dynamic>.from(e))
        .toList();
  }

  bool realtimeAvailable = true;

  final Map<String, String> _liveSince = {};
  final Map<String, List<Map<String, dynamic>>> _liveChanged = {};

  /// Edited/deleted messages the live channel brought for [linkId] (once).
  List<Map<String, dynamic>> takeChatChanges(String linkId) =>
      _liveChanged.remove(linkId) ?? const [];

  /// Latest block state per conversation, from the live channel.
  final Map<String, Map<String, bool>> liveBlock = {};

  Future<Map<String, dynamic>> sendChat(
    String linkId, {
    required String kind,
    String? side,
    String? text,
    String? mediaPath,
    String? fileName,
    String? invoiceId,
    String? replyToId,
    int? durationMs,
    List<Map<String, dynamic>>? media,
    String? clientId,
  }) async {
    final request = {
      'link_id': linkId,
      'kind': kind,
      if (side != null) 'side': side,
      if (text != null) 'text': text,
      if (mediaPath != null) 'media_path': mediaPath,
      if (fileName != null) 'file_name': fileName,
      if (replyToId != null) 'reply_to_id': replyToId,
      if (durationMs != null) 'duration_ms': durationMs,
      if (media != null) 'media': media,
      if (invoiceId != null) 'invoice_id': invoiceId,
      // The bubble of an invoice waiting offline shows its number after a
      // restart too (owner 08-12: it came back empty).
      if (kind == 'invoice' && fileName != null) 'invoice_number': fileName,
      if (clientId != null) 'client_id': clientId,
      'created_at': DateTime.now().toUtc().toIso8601String(),
    };
    try {
      final result = await _sendChatOnline(linkId, request);
      if (clientId != null) await _store?.sentChat(clientId);
      if (result['message'] is Map) {
        await _store?.mergeChat(linkId, [Map<String, dynamic>.from(result['message'])]);
      }
      return result;
    } on DioException catch (e) {
      if (!_offline(e) || clientId == null || _store == null) rethrow;
      // Saved on the device and shown as sending; it leaves the moment the
      // connection is back (see sendQueuedChat).
      // WhatsApp order: written now = below everything already shown, even
      // when the phone's clock is behind the server's.
      request['created_at'] = await _queueStamp(_store, linkId);
      await _store.queueChat(request);
      // Leaves by itself once a network is back, app open or closed.
      unawaited(BackgroundSync.request());
      return {
        'message': {...request, 'id': clientId, 'status': 'sending', 'mine': true},
        'queued': true,
      };
    }
  }

  static Future<String> _queueStamp(PeerStore store, String linkId) async {
    var latest = 0;
    for (final m in [
      ...await store.chatHistory(linkId),
      ...[for (final q in await store.chatOutbox()) if (q['link_id'] == linkId) q],
    ]) {
      final t = ChatTimeline.at(m);
      if (t != ChatTimeline.at(const {}) && t > latest) latest = t;
    }
    final now = DateTime.now().toUtc();
    final after = DateTime.fromMicrosecondsSinceEpoch(latest + 1000, isUtc: true);
    return (after.isAfter(now) ? after : now).toIso8601String();
  }

  /// Sends what was written offline, oldest first. Called on reconnect.
  /// Owner 08-12 «بالترتيب»: a message written after a picture / video /
  /// voice note / file of the same chat that is still uploading waits for it,
  /// so the other side receives everything in the order it was written.
  Future<int> sendQueuedChat() async {
    final store = _store;
    if (store == null) return 0;
    var sent = 0;
    final held = <String>{};
    for (final request in await store.chatOutbox()) {
      final link = '${request['link_id']}';
      if (held.contains(link) ||
          ChatUploadManager.instance.uploadingBefore(link, ChatTimeline.at(request))) {
        held.add(link);
        continue;
      }
      try {
        final result = await _sendChatOnline('${request['link_id']}', request);
        await store.sentChat('${request['client_id']}');
        if (result['message'] is Map) {
          await store.mergeChat('${request['link_id']}', [Map<String, dynamic>.from(result['message'])]);
        }
        sent++;
      } on DioException catch (e) {
        if (_offline(e)) break; // still offline
        if (e.response!.statusCode! < 500) await store.sentChat('${request['client_id']}');
      }
    }
    return sent;
  }

  Future<Map<String, dynamic>> _sendChatOnline(
    String linkId,
    Map<String, dynamic> request,
  ) async {
    final clientId = request['client_id'] as String?;
    final kind = request['kind'], side = request['side'], text = request['text'];
    final mediaPath = request['media_path'], fileName = request['file_name'];
    final replyToId = request['reply_to_id'], durationMs = request['duration_ms'];
    final media = request['media'], invoiceId = request['invoice_id'];
    final r = await _client.post(
      '/chat/$linkId/messages',
      data: {
        'kind': kind,
        if (side != null) 'side': side,
        if (text != null) 'text': text,
        if (mediaPath != null) 'media_path': mediaPath,
        if (fileName != null) 'file_name': fileName,
        if (replyToId != null) 'reply_to_id': replyToId,
        if (durationMs != null) 'duration_ms': durationMs,
        if (media != null) 'media': media,
        if (invoiceId != null) 'invoice_id': invoiceId,
        if (clientId != null) 'client_id': clientId,
        if (clientId != null) 'client_message_id': clientId,
        if (clientId != null) 'idempotency_key': clientId,
      },
    );
    final result = Map<String, dynamic>.from(_data(r) as Map? ?? {});
    // Bind the response to THIS request even when an older server omits the
    // echo. History can then reconcile by server id without losing the key.
    if (clientId != null && result['message'] is Map) {
      result['message'] = {
        ...Map<String, dynamic>.from(result['message']),
        'client_id': clientId,
        'client_message_id': clientId,
      };
    }
    return result;
  }

  Future<void> markChatRead(String linkId) =>
      _client.post('/chat/$linkId/read');

  Future<void> editChat(String linkId, String messageId, String text) =>
      _client.patch('/chat/$linkId/messages/$messageId', data: {'text': text});

  Future<void> deleteChat(String linkId, String messageId) =>
      _client.delete('/chat/$linkId/messages/$messageId');

  /// Block / unblock the other side (App Store 1.2). Returns the new state.
  Future<Map<String, dynamic>> blockChat(String linkId, bool blocked) async {
    final r = await _client.post('/chat/$linkId/block', data: {'blocked': blocked});
    final d = r.data is Map ? (r.data['data'] ?? r.data) : null;
    return d is Map ? Map<String, dynamic>.from(d) : {'blocked': blocked, 'blocked_by_me': blocked};
  }

  /// Report objectionable content to the platform admins.
  Future<Map<String, dynamic>> reportChat(String linkId,
      {required String reason, String? messageId, String? excerpt, bool block = false}) async {
    final r = await _client.post('/chat/$linkId/report', data: {
      'reason': reason,
      if (messageId != null) 'message_id': messageId,
      if (excerpt != null && excerpt.isNotEmpty) 'excerpt': excerpt,
      'block': block,
    });
    final d = r.data is Map ? (r.data['data'] ?? r.data) : null;
    return d is Map ? Map<String, dynamic>.from(d) : const {};
  }

  /// The linked merchant turned the invoice QR on (it travels in the debt
  /// copy): the customer's chat invoice picker offers QR search too.
  Future<bool> merchantQrSearch(String linkId) async {
    final shared = await _shared(linkId);
    final f = shared?['features'];
    return f is Map && f['qr'] == true;
  }

  Future<List<Map<String, dynamic>>> chatInvoices(String linkId, {String? q}) async {
    // Device-ledger merchant: the invoices both sides hold in the shared debt
    // copy (works offline; ids match on both devices).
    final shared = await _shared(linkId);
    if (shared != null) {
      final query = (q ?? '').trim();
      return [
        for (final op in PeerDebtViews.operations(shared, '${shared['kind'] ?? 'customer'}'))
          if (query.isEmpty || '${op['number']}'.contains(query) ||
              '${op['full_number']}'.contains(query)) op,
      ];
    }
    return _list(_client.get('/chat/$linkId/invoices', queryParameters: {
      if (q != null && q.isNotEmpty) 'q': q,
    }));
  }

  Future<Map<String, String>> uploadChatMedia(
    String linkId,
    List<int> bytes,
    String filename,
    String mime, {
    String? path,
    void Function(int sent, int total)? onProgress,
    CancelToken? cancelToken,
  }) async {
    // Encrypted on this device and sent straight to the chat's private
    // cloud space: the FYONA server only signs the transfer (no bytes).
    File? temp;
    var source = (path != null && path.isNotEmpty) ? File(path) : null;
    if (source == null) {
      temp = File('${Directory.systemTemp.path}/fyona-chat-${DateTime.now().microsecondsSinceEpoch}');
      await temp.writeAsBytes(bytes, flush: true);
      source = temp;
    }
    try {
      final ref = await (ChatMediaStore.cloud ?? ChatCloudMedia(DioChatMediaRemote(_client.dio))).upload(
        linkId,
        source,
        filename,
        mime,
        onProgress: onProgress,
        cancelled: () => cancelToken?.isCancelled == true,
      );
      // The sender keeps its own copy (never downloads its own file again).
      try {
        await source.copy(await ChatMediaStore.pathFor(ref));
      } catch (_) {}
      return {'url': ref, 'thumbnail': ''};
    } on ChatUploadCancelled {
      throw DioException.requestCancelled(
        requestOptions: RequestOptions(path: '/storage/upload-url'),
        reason: 'cancelled',
      );
    } finally {
      if (temp != null && await temp.exists()) await temp.delete();
    }
  }
}
