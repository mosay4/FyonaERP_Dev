import '../../features/personal/data/peer_relay_wake.dart';
import '../../features/core_business/presentation/providers/remote_business_reset.dart';
import '../diagnostics/client_diagnostics.dart';
import '../../features/gold/data/gold_background.dart';
import '../../features/gold/gold_feature.dart';
import 'dart:async';
import 'dart:io';

import 'package:flutter/services.dart';
import 'package:firebase_core/firebase_core.dart';
import 'package:firebase_messaging/firebase_messaging.dart';
import 'package:package_info_plus/package_info_plus.dart';
import 'package:permission_handler/permission_handler.dart';
import 'package:flutter/widgets.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:fyona_flutter/core/di/providers.dart';
import 'package:fyona_flutter/core/localization/app_localizations.dart';
import 'package:fyona_flutter/core/network/api_endpoints.dart';
import 'package:fyona_flutter/core/background/background_sync.dart';
import 'package:fyona_flutter/core/router/route_names.dart';
import 'package:fyona_flutter/core/router/shell_keys.dart';
import 'package:fyona_flutter/shared/services/notification_router.dart';
import 'package:fyona_flutter/core/config/app_config.dart';
import 'package:fyona_flutter/features/auth/di/auth_providers.dart';
import 'package:fyona_flutter/features/notifications/presentation/providers/notifications_providers.dart';
import 'package:fyona_flutter/features/profile/presentation/providers/avatar_provider.dart';
import 'package:fyona_flutter/features/subscription/presentation/providers/subscription_providers.dart';
import 'package:fyona_flutter/shared/services/notification_service.dart';
import '../../features/personal/data/active_chat.dart';
import '../../features/auth/auth2/auth2_strings.dart' show auth2T;
import '../../features/auth/auth2/security/approval_coordinator.dart';

final fcmServiceProvider = Provider<FcmService>((ref) => FcmService(ref));

/// Bridges Firebase Cloud Messaging into the app:
/// - requests notification permission
/// - registers the device token with the backend (`/push/devices`)
/// - displays foreground pushes via the local notification plugin
/// - opens the right screen when a push is tapped
class FcmService {
  final Ref _ref;
  static const _apns = MethodChannel('com.fyona.erp/apns');
  bool _initialized = false;

  FcmService(this._ref);

  /// iPhone push never reached the server (owner 05-12): Firebase starts in
  /// the background with a short time limit, and this used to run before it
  /// was ready, fail silently and never try again. Wait for Firebase (and
  /// start it when the background start gave up), else retry later.
  Future<bool> _firebaseReady() async {
    try {
      if (Firebase.apps.isNotEmpty) return true;
    } catch (_) {}
    // Started here too when main()'s short background start gave up (both
    // iPhone and Android: owner 06-12, Android push).
    try {
      await Firebase.initializeApp().timeout(const Duration(seconds: 20));
      return true;
    } catch (e) {
      // Another start may have won meanwhile.
      try {
        if (Firebase.apps.isNotEmpty) return true;
      } catch (_) {}
      _report('firebase', e.runtimeType.toString());
      return false;
    }
  }

  String _permission = '';

  /// Where the phone's registration stopped, told to the server (no token,
  /// no personal data) so a failure can be seen and fixed. iPhone and
  /// Android (owner 06-12).
  void _report(String stage, [String detail = '']) {
    String platform;
    try {
      platform = Platform.isIOS ? 'ios' : (Platform.isAndroid ? 'android' : '');
    } catch (_) {
      platform = '';
    }
    if (platform.isEmpty) return;
    () async {
      try {
        var version = '';
        try {
          final info = await PackageInfo.fromPlatform();
          version = '${info.version}+${info.buildNumber}';
        } catch (_) {}
        await _ref.read(apiClientProvider).post(
          ApiEndpoints.pushDiagnostics,
          data: {
            'platform': platform,
            'stage': stage,
            'detail': detail.length > 120 ? detail.substring(0, 120) : detail,
            'permission': _permission,
            'app_version': version,
          },
        );
      } catch (_) {}
    }();
  }

  Future<void> init() async {
    if (_initialized) return;
    _initialized = true;
    if (!await _firebaseReady()) {
      // Not ready (no network at first start…): try again in a while; the
      // resume / sign-in syncToken() also retries.
      _initialized = false;
      Future.delayed(const Duration(seconds: 30), () {
        if (!_initialized) unawaited(init());
      });
      return;
    }
    try {
      final fcm = FirebaseMessaging.instance;

      try {
        final settings =
            await fcm.requestPermission(alert: true, badge: true, sound: true);
        _permission = settings.authorizationStatus.name;
      } catch (_) {}
      // Android: ask once to be exempt from battery optimisation so Doze /
      // OEM killers cannot delay or drop chat pushes while the app is swiped.
      if (Platform.isAndroid) {
        try {
          await Permission.ignoreBatteryOptimizations.request();
        } catch (_) {}
      }

      // Register the current token (a valid session may or may not exist yet;
      // the API call simply fails silently when there is no access token or
      // when the network is down).
      // The refresh listener comes first: on iPhone the first getToken()
      // can fail (the APNs token is not there yet) and the listener used to
      // be skipped with it, so the phone was never registered (owner 05-12).
      try {
        fcm.onTokenRefresh.listen((t) => _registerToken(t));
      } catch (_) {}
      try {
        final token = await _tokenWhenReady(fcm);
        if (token != null) await _registerToken(token);
      } catch (_) {
        /* offline-safe */
      }

      // Foreground: render the push through the local notification plugin so
      // the user sees it while the app is open.
      _attachMessageListeners();

      // Tapped from a terminated state.
      try {
        final initial = await fcm.getInitialMessage();
        if (initial != null) _navigate(initial.data);
      } catch (_) {
        /* offline-safe */
      }
      // The navigator may not exist yet — flush any queued tap once the
      // first frame is ready.
      try {
        WidgetsBinding.instance.addPostFrameCallback(
          (_) => flushPendingNavigation(),
        );
      } catch (_) {}
    } catch (_) {
      // Firebase not initialized (offline or not configured) - skip FCM entirely.
      // The app works fully offline without push notifications.
    }
  }

  /// Foreground + background-tap listeners with a bounded re-attach.
  ///
  /// Root cause previously fixed here: if Firebase wasn't ready when
  /// [init] ran, `FirebaseMessaging.instance` threw and the listeners were
  /// NEVER attached for the whole session — foreground pushes died
  /// silently ("sometimes arrives, sometimes not"). The guard flag prevents
  /// double subscription; one delayed retry covers late Firebase readiness.
  bool _listenersAttached = false;

  void _attachMessageListeners() {
    if (_listenersAttached) return;
    try {
      // Foreground: render the push through the local notification plugin.
      FirebaseMessaging.onMessage.listen((message) {
        // Delivery receipt (owner, 05-12 e: proof that a push really reached
        // the iPhone). The message id only — never its text.
        _report('received', 'fg ${message.messageId ?? ''}');
        if (message.data['type'] == 'gold_tick') {
          // Gold Wallet parked: a stray market pulse is dropped silently.
          if (kGoldFeatureEnabled) {
            unawaited(GoldBackground.handlePulse(message.data).catchError((_) => 0));
          }
          return;
        }
        // A debt/section/chat from a linked party: fetch the sealed copy
        // now instead of waiting for the next relay tick.
        PeerRelayWake.poke();
        // Every sync runtime looks now (another phone recorded something).
        BackgroundSync.wake.value++;
        _showForeground(message);
      });
      // Tapped while app was in background.
      FirebaseMessaging.onMessageOpenedApp.listen((message) {
        _report('opened', message.messageId ?? '');
        _navigate(message.data);
      });
      _listenersAttached = true;
    } catch (_) {
      try {
        Future.delayed(const Duration(seconds: 10), () {
          try {
            _attachMessageListeners();
          } catch (_) {}
        });
      } catch (_) {}
    }
  }

  /// Re-syncs the FCM token with the backend (e.g. right after login, when a
  /// token may not have been registered yet). Retries once after a short
  /// delay because the API client / session may still be settling.
  Future<void> syncToken() async {
    if (!await _firebaseReady()) return;
    if (!_initialized) {
      // init() gave up earlier (Firebase was not ready): run it now.
      await init();
      return;
    }
    // Late-Firebase safety: a session that started before Firebase was
    // ready gets its message listeners here for sure.
    try {
      _attachMessageListeners();
    } catch (_) {}
    var ok = false;
    try {
      final fcm = FirebaseMessaging.instance;
      final token = await _tokenWhenReady(fcm);
      if (token != null) {
        await _registerToken(token);
        ok = true;
      }
    } catch (_) {}
    if (ok) return;
    try {
      await Future.delayed(const Duration(seconds: 2));
    } catch (_) {}
    try {
      final fcm = FirebaseMessaging.instance;
      final token = await fcm.getToken();
      if (token != null) await _registerToken(token);
    } catch (_) {}
  }

  /// Drop every cached subscription snapshot so the invoice/plans screens
  /// re-fetch fresh server data (approve / cancel / reject / extend drives).
  void invalidateSubscriptionProviders() {
    try {
      _ref.invalidate(subscriptionStatusProvider);
    } catch (_) {}
    try {
      _ref.invalidate(subscriptionPlansProvider);
    } catch (_) {}
    try {
      _ref.invalidate(subscriptionInvoicesProvider);
    } catch (_) {}
  }

  /// Silent data event sent by the backend after an admin plan change.
  static const String subscriptionChangedEvent = 'subscription_changed';

  /// auth2: a new device asks the trusted device for its sign-in code.
  static const String loginApprovalEvent = 'login_approval';

  static String approvalRoute(String approvalId) =>
      '${RouteNames.securityApprovals}?id=${Uri.encodeQueryComponent(approvalId)}';

  Future<void> _onLoginApproval(Map<String, dynamic> data) async {
    final id = data['approval_id']?.toString() ?? '';
    if (id.isEmpty) return;
    try {
      await _ref.read(notificationServiceProvider).showSecurityNotification(
            title: auth2T(data['kind'] == 'password_change'
                ? 'approvalTitlePw'
                : data['kind'] == 'business_reset' ? 'approvalTitleReset' : 'approvalNotifTitle'),
            body: auth2T('approvalNotifBody'),
            payload: approvalRoute(id),
          );
    } catch (_) {}
    try {
      _ref.invalidate(unreadCountProvider);
      _ref.invalidate(notificationListProvider);
    } catch (_) {}
    try {
      await _ref.read(approvalCoordinatorProvider).onPush(id);
    } catch (_) {}
  }

  /// Pulls the fresh plan everywhere it is shown: status snapshot (profile
  /// card + badges read `plan_name`), plans/invoices, and the cached profile
  /// (`subscriptionPlan` → drawer badge offline fallback). Never throws.
  Future<void> refreshSubscriptionState() async {
    invalidateSubscriptionProviders();
    try {
      await _ref.read(authStateProvider.notifier).refreshProfile();
    } catch (_) {}
  }

  /// iPhone: Firebase can only give its token once Apple delivered the APNs
  /// token, which comes a moment after the permission answer. Wait for it
  /// (up to ~30 s) instead of failing silently on the first try.
  Future<String?> _tokenWhenReady(FirebaseMessaging fcm) async {
    if (Platform.isIOS) {
      // Ask Apple from the app delegate too, and hand the APNs token to
      // Firebase now that it is configured (the plugin alone missed it).
      Map? native;
      try {
        native = await _apns.invokeMethod<Map>('register');
      } catch (_) {}
      String? apns;
      for (var i = 0; i < 15; i++) {
        try {
          apns = await fcm.getAPNSToken();
        } catch (_) {}
        if (apns != null) break;
        if (i % 3 == 2) {
          try {
            native = await _apns.invokeMethod<Map>('register');
          } catch (_) {}
        }
        await Future<void>.delayed(const Duration(seconds: 2));
      }
      if (apns == null) {
        _report('apns', 'no APNs token after 30 s; native token=${native?['token']} '
            'registered=${native?['registered']} error=${native?['error']}');
      }
    }
    try {
      final token = await fcm.getToken();
      if (token == null) _report('fcm_token', 'null');
      return token;
    } catch (e) {
      _report('fcm_token', '${e.runtimeType}: $e');
      rethrow;
    }
  }

  Future<void> _registerToken(String token) async {
    try {
      final api = _ref.read(apiClientProvider);
      // Truthful platform: the backend splits transport on it (Android
      // data-only rich render vs legacy notification{} elsewhere). Never
      // hardcode one platform for all builds.
      String platform;
      try {
        platform = Platform.isAndroid
            ? 'android'
            : (Platform.isIOS ? 'ios' : 'other');
      } catch (_) {
        platform = 'android';
      }
      await api.post(
        ApiEndpoints.pushDevices,
        data: {'token': token, 'platform': platform},
      );
      _report('ok');
      // Delivery receipts recorded while the app was in the background.
      unawaited(ClientDiagnostics.flush(api.dio, ApiEndpoints.pushDiagnostics)
          .catchError((_) {}));
    } catch (e) {
      _report('server', e.runtimeType.toString());
    }
  }

  /// Applies a silent `avatar_updated` data event for the signed-in
  /// account: downloads the new picture when newer than the held one and
  /// publishes it (watchers rebuild automatically). Never uploads, never
  /// deletes, never throws; events for other accounts are ignored.
  Future<void> _applyAvatarEvent(Map<String, dynamic> data) async {
    try {
      final avatar = data['avatar']?.toString() ?? '';
      final eventUserId = data['user_id']?.toString() ?? '';
      if (avatar.isEmpty || eventUserId.isEmpty) return;
      String? currentUserId;
      try {
        currentUserId = _ref.read(authStateProvider).user?.id;
      } catch (_) {}
      if (currentUserId == null || currentUserId != eventUserId) return;
      final absoluteUrl = avatar.startsWith('http')
          ? avatar
          : '${AppConfig.apiHostUrl}/'
                '${avatar.startsWith('/') ? avatar.substring(1) : avatar}';
      await syncAvatarFromUrl(
        _ref,
        userId: currentUserId,
        serverRel: avatar,
        absoluteUrl: absoluteUrl,
      );
    } catch (_) {}
  }

  /// In-memory foreground dedup (§11): the same subscription event must
  /// never paint two tray notifications when confirm+webhook race delivers
  /// the same payload twice within seconds.
  final Map<String, DateTime> _recentForegroundPayloads = {};

  Future<void> _showForeground(RemoteMessage message) async {
    if (suppressChatTray(
      message.data['action_payload']?.toString(),
      _ref.read(activeChatViewProvider),
    ))
      return;
    // Silent cross-device avatar events (data-only, no notification):
    // fetch the new picture immediately so it updates without opening
    // the profile page. Version comparison inside prevents stale applies.
    try {
      final data = message.data;
      if ((data['type']?.toString() ?? '') == 'avatar_updated') {
        await _applyAvatarEvent(data);
        return;
      }
      // Admin changed the plan: recolour badge / plan card now (silent).
      if ((data['type']?.toString() ?? '') == subscriptionChangedEvent) {
        await refreshSubscriptionState();
        return;
      }
      // Sign-in attempt from a new device: generic notification (never
      // the code) + the approval popup, which fetches the code itself.
      if ((data['type']?.toString() ?? '') == loginApprovalEvent) {
        await _onLoginApproval(data);
        return;
      }
      // The Business account was reset on another device (owner 06-12):
      // this phone empties its copy now and says which device did it.
      if ((data['type']?.toString() ?? '') == businessResetEvent) {
        unawaited(RemoteBusinessReset.handle(BusinessResetNotice.fromJson(data)));
        return;
      }
    } catch (_) {}
    final notification = message.notification;
    final data = message.data;
    // Transport may be notification{} (OS paints background/terminated) or
    // data-only (local paint). Foreground ALWAYS paints here — the system
    // does not auto-show notification messages while the app is open.
    // A message with neither notification{} nor title/body is silent by
    // design (avatar path above).
    final dataTitle = (data['title']?.toString() ?? '').trim();
    var dataBody = (data['body']?.toString() ?? '').trim();
    final dataBodyEn = (data['body_en']?.toString() ?? '').trim();
    if (dataBody.isEmpty) dataBody = dataBodyEn;
    if (notification == null && dataTitle.isEmpty && dataBody.isEmpty) {
      return;
    }
    try {
      // Section/application maintenance pushes carry a body_en variant when
      // the platform is configured bilingual — pick per app language.
      final actionPayload = (data['action_payload'] ?? 'suggestions')
          .toString();
      // §11: skip a repeat of the same subscription payload shown moments
      // ago (confirm+webhook race). The backend AppNotification row remains
      // the single source of truth; this only guards the tray copy.
      if (actionPayload.startsWith('/subscription')) {
        final now = DateTime.now();
        final last = _recentForegroundPayloads[actionPayload];
        if (last != null && now.difference(last).inSeconds < 90) {
          return;
        }
        _recentForegroundPayloads[actionPayload] = now;
        // Bound the map — old entries are useless.
        if (_recentForegroundPayloads.length > 20) {
          final cutoff = now.subtract(const Duration(minutes: 5));
          _recentForegroundPayloads.removeWhere((_, ts) => ts.isBefore(cutoff));
        }
      }
      final body =
          (AppLocalizations.currentLanguage == 'en' &&
              (data['body_en']?.toString() ?? '').isNotEmpty)
          ? data['body_en'].toString()
          : (notification?.body?.isNotEmpty == true
                ? notification!.body!
                : dataBody);
      final title =
          notification?.title ??
          (dataTitle.isNotEmpty
              ? dataTitle
              : AppLocalizations.t('fcmDefaultTitle'));
      // Event-identity claim FIRST: an exact duplicate (FCM redelivery)
      // must never paint twice. On show failure the claim is released so
      // the server poll still delivers the same row — never lost either.
      final trayKey = NotificationService.trayEventKey(
        actionPayload: actionPayload,
        title: title,
        body: body,
        eventId: data['event_id']?.toString(),
      );
      try {
        if (!await NotificationService.tryClaimTrayKey(trayKey,
            window: NotificationService.pushDedupWindow)) return;
      } catch (_) {}
      try {
        await _ref
            .read(notificationServiceProvider)
            .showFcmNotification(
              title: title,
              body: body,
              payload: actionPayload,
            );
      } catch (_) {
        try {
          await NotificationService.releaseTrayKey(trayKey);
        } catch (_) {}
        return;
      }
      // Painted on the tray while foregrounded — the 60s poll must not
      // buzz the same event a second time (see noteBridged).
      NotificationService.noteBridged(actionPayload);
      // Plan approved / cancelled / renewed: the badge and the plan card
      // follow immediately instead of on the next poll.
      if (actionPayload.startsWith('/subscription')) {
        unawaited(refreshSubscriptionState());
      }
      // Instant in-app refresh: the center + bell show the event NOW,
      // never waiting for the next 60s poll tick.
      try {
        _ref.invalidate(unreadCountProvider);
      } catch (_) {}
      try {
        _ref.invalidate(notificationListProvider);
      } catch (_) {}
    } catch (_) {}
  }

  /// Push taps that arrive before the navigator exists (cold start) are
  /// queued and flushed once the app is ready.
  final List<String> _pendingPayloads = [];

  void flushPendingNavigation() {
    final ctx = rootNavigatorKey.currentContext;
    if (ctx == null || _pendingPayloads.isEmpty) return;
    final queued = List<String>.from(_pendingPayloads);
    _pendingPayloads.clear();
    for (final payload in queued) {
      _goPayload(ctx, payload);
    }
  }

  static const String businessResetEvent = 'business_reset';

  void _navigate(Map<String, dynamic> data) {
    if (data['type']?.toString() == businessResetEvent) {
      unawaited(RemoteBusinessReset.handle(BusinessResetNotice.fromJson(data)));
      return;
    }
    final approvalId = data['approval_id']?.toString() ?? '';
    final payload = (data['type']?.toString() == loginApprovalEvent &&
            approvalId.isNotEmpty &&
            (data['action_payload']?.toString() ?? '').isEmpty)
        ? approvalRoute(approvalId)
        : (data['action_payload'] ?? 'suggestions').toString();
    final ctx = rootNavigatorKey.currentContext;
    if (ctx == null) {
      if (!_pendingPayloads.contains(payload)) _pendingPayloads.add(payload);
      return;
    }
    _goPayload(ctx, payload);
  }

  void _goPayload(dynamic ctx, String payload) {
    debugPrint('[FCM_GO] payload=$payload');
    // Every tap delegates to the central NotificationRouter (query params
    // preserved — 'notifications?id=X' keeps its id; slash-less payloads
    // repaired). Subscription events still drop cached snapshots so the
    // screen opens with FRESH server data the instant the push is tapped.
    try {
      NotificationRouter.navigate(
        ctx as BuildContext,
        payload,
        homeRoute: RouteNames.personalDashboard,
        onSubscriptionRoute: (_) {
          try {
            invalidateSubscriptionProviders();
          } catch (_) {}
        },
      );
    } catch (_) {}
  }

  /// Best-effort unregistration of this device token on logout
  /// (`DELETE /push/devices/{token}`). Never throws, never blocks logout.
  Future<void> unregisterToken() async {
    try {
      final token = await FirebaseMessaging.instance.getToken();
      if (token == null || token.isEmpty) return;
      final api = _ref.read(apiClientProvider);
      await api.delete(ApiEndpoints.pushDevice(token));
    } catch (_) {}
  }
}
