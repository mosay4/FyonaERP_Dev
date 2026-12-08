import '../../../../core/background/background_sync.dart';
import 'dart:async';
import 'dart:convert';

import 'package:flutter/widgets.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:uuid/uuid.dart';

import '../../../../core/security/peer_sealed_box.dart';
import '../../../../core/di/providers.dart' show apiClientProvider;
import 'package:dio/dio.dart';
import '../../../../core/services/connectivity_service.dart';
import '../../../../shared/providers/current_user_provider.dart';

import '../../data/account_type_store.dart';
import '../../data/ledger/personal_relay_config.dart';
import '../../data/chat_upload_manager.dart';
import '../../data/merchant_api.dart';
import '../../data/peer_relay_wake.dart';
import '../../data/peer_store.dart';
import 'personal_providers.dart' show personalFinanceProvider;

/// Bumped when a linked merchant's debts or a conversation changed on this
/// device, so open screens re-read the device copy.
final peerRevisionProvider = StateProvider<int>((ref) => 0);

/// This device's keys for sealed debt copies (tests use an in-memory store).
final peerSealedBoxProvider = Provider<PeerSealedBox>((ref) => PeerSealedBox());

/// Receives what linked merchants/parties sent through the peer relay, keeps
/// it on this device, acknowledges it (the relay then deletes it), and sends
/// chat written offline as soon as the connection is back.
final _peerRelayRuntimeProvider = Provider.autoDispose<void>((ref) {
  final user = ref.watch(currentUserProvider);
  if (user == null) return;
  final network = ref.watch(connectivityServiceProvider);
  final client = ref.watch(apiClientProvider);
  final store = PeerStore.of(user.id);
  final sealedBox = ref.read(peerSealedBoxProvider);
  var running = false, alive = true, registered = false;
  // Owner 08-12: attachments written offline come back on screen at once
  // after a restart (online or not) and leave when the network is back.
  final uploads = ChatUploadManager.instance;
  unawaited(uploads.restore(ref.read(merchantApiProvider)));

  Future<void> cycle() async {
    var device = await PeerStore.deviceId(user.id);
    if (!registered) {
      // Security round 06-12: this device's public key, so merchants can
      // seal debt copies for it (the private key never leaves the phone).
      Future<void> register(String id) async => client.post(
        '/peer-relay/register',
        data: {'device_id': id, 'public_key': await sealedBox.publicKey(id)},
      );
      try {
        await register(device);
      } on DioException catch (e) {
        if (e.response?.statusCode != 403) rethrow;
        // Another account registered this phone's relay id first.
        device = await PeerStore.renewDeviceId(user.id);
        await register(device);
      }
      registered = true;
    }
    await _relayAccountTypes(client, device);
    await uploads.restore(ref.read(merchantApiProvider));
    await ref.read(merchantApiProvider).sendQueuedChat();
    final r = await client.post('/peer-relay/pull', data: {'device_id': device});
    final data = r.data is Map ? (r.data as Map)['data'] : null;
    final items = (data is Map ? data['items'] : null) as List? ?? const [];
    if (items.isEmpty) return;
    final ack = <String>[];
    var typesChanged = false;
    for (final raw in items.whereType<Map>()) {
      try {
        final payload = jsonDecode(utf8.decode(base64Decode('${raw['payload']}')));
        final link = '${raw['link_id']}';
        switch (raw['kind']) {
          case 'debt_snapshot':
            // Only a copy sealed for this device is accepted (a readable or
            // altered one is acknowledged and dropped).
            if (!PeerSealedBox.isSealed(payload)) break;
            final opened = await sealedBox.open(
              payload as Map,
              deviceId: device,
              linkId: link,
              opId: '${raw['id']}',
            );
            final copy = jsonDecode(utf8.decode(opened));
            if (copy is! Map || '${copy['link_id']}' != link) break;
            await store.saveDebtSnapshot(link, Map<String, dynamic>.from(copy));
          case 'chat':
            await store.mergeChat(link, [Map<String, dynamic>.from(payload as Map)]);
          case 'account_types':
            if (await PersonalAccountTypeStore.merge(
                Map<String, dynamic>.from(payload as Map))) {
              typesChanged = true;
            }
          case 'account_types_request':
            // Another of this user's devices (new phone / reinstall) asks.
            // With the Personal device relay the types travel there; the
            // old answer is gone (Stage 6), the request is just consumed.
            if (!PersonalRelayConfig.enabled) {
              await PersonalAccountTypeStore.markPending();
            }
        }
        ack.add('${raw['id']}');
      } catch (_) {
        // Unreadable here: leave it for a newer app version.
      }
    }
    if (ack.isNotEmpty) {
      await client.post('/peer-relay/ack', data: {'device_id': device, 'ids': ack});
      if (alive) ref.read(peerRevisionProvider.notifier).state++;
    }
    if (typesChanged && alive) {
      unawaited(ref.read(personalFinanceProvider.notifier).load());
    }
  }

  var again = false;
  void tick() {
    if (!alive || !network.isOnline ||
        !BackgroundSync.mayRun) {
      return;
    }
    if (running) {
      again = true; // a wake during a pull runs one more pull right after
      return;
    }
    running = true;
    unawaited(cycle().catchError((_) {}).whenComplete(() {
      running = false;
      if (again) {
        again = false;
        tick();
      }
    }));
  }

  final sub = network.onConnectivityChanged.listen((online) {
    if (online) tick();
  });
  final lifecycle = AppLifecycleListener(onResume: tick);
  // Owner 08-12: a background run (app closed or in the background).
  void backgroundWake() => tick();
  BackgroundSync.wake.addListener(backgroundWake);
  final timer = Timer.periodic(const Duration(seconds: 10), (_) => tick());
  PeerRelayWake.signal.addListener(tick);
  scheduleMicrotask(tick);
  ref.onDispose(() {
    BackgroundSync.wake.removeListener(backgroundWake);
    alive = false;
    PeerRelayWake.signal.removeListener(tick);
    sub.cancel();
    lifecycle.dispose();
    timer.cancel();
  });
});

/// Carries this device's account types (جاري/توفير) to the user's other
/// devices through the relay, which deletes them once delivered.
///
/// With the Personal device relay on, account types ride it instead and
/// nothing is pushed here any more (Stage 6); incoming `account_types` from
/// older builds are still merged above for one more release.
Future<void> _relayAccountTypes(dynamic client, String device) async {
  if (PersonalRelayConfig.enabled) return;
  if (await PersonalAccountTypeStore.takeFirstRequest()) {
    // First run on this install: share what is here and ask the others.
    await PersonalAccountTypeStore.markPending();
    try {
      await client.post('/peer-relay/self-push', data: {
        'device_id': device, 'id': const Uuid().v4(),
        'kind': 'account_types_request', 'payload': <String, dynamic>{},
      });
    } catch (_) {
      await PersonalAccountTypeStore.clearRequested(); // retry next cycle
    }
  }
  if (!await PersonalAccountTypeStore.takePending()) return;
  final snap = await PersonalAccountTypeStore.snapshot();
  if ((snap['types'] as Map).isEmpty) return;
  try {
    await client.post('/peer-relay/self-push', data: {
      'device_id': device, 'id': const Uuid().v4(),
      'kind': 'account_types', 'payload': snap,
    });
  } catch (_) {
    await PersonalAccountTypeStore.markPending();
  }
}

class PeerRelayRuntime extends ConsumerWidget {
  const PeerRelayRuntime({super.key, required this.child});
  final Widget child;

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    ref.watch(_peerRelayRuntimeProvider);
    return child;
  }
}

/// The same runtime, kept alive by the background sync while the app is
/// closed (owner 08-12).
final peerRelayBackgroundRuntime = _peerRelayRuntimeProvider;
