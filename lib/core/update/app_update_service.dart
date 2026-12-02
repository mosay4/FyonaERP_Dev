import 'dart:async';
import 'dart:io';
import 'dart:math';

import 'package:crypto/crypto.dart';
import 'package:dio/dio.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:shared_preferences/shared_preferences.dart';

import '../network/api_client.dart';

/// FYONA update management (owner, 02-12 — round 2).
///
/// The app asks the FYONA server whether a newer release exists for its
/// platform and build (optional or forced, staged rollout; halted versions
/// are never offered). The check is best-effort: offline, a timeout or any
/// error simply means «no update now» — it never blocks the app and never
/// touches local data (databases, sessions, pending sync stay as they are).
class AppUpdateInfo {
  final String id;
  final String version;
  final int build;
  final bool forced;
  final List<String> notesAr;
  final List<String> notesEn;
  final String? storeUrl;
  final String? downloadPath;
  final String? sha256;
  final int? size;
  final String? fileExt;

  const AppUpdateInfo({
    required this.id,
    required this.version,
    required this.build,
    required this.forced,
    this.notesAr = const [],
    this.notesEn = const [],
    this.storeUrl,
    this.downloadPath,
    this.sha256,
    this.size,
    this.fileExt,
  });

  static List<String> list(Object? v) => v is List
      ? [for (final x in v) if ('$x'.trim().isNotEmpty) '$x'.trim()]
      : const [];

  static AppUpdateInfo? fromJson(Object? j) {
    if (j is! Map) return null;
    final build = int.tryParse('${j['build']}');
    final version = '${j['version'] ?? ''}';
    if (build == null || version.isEmpty) return null;
    final store = j['store_url'];
    return AppUpdateInfo(
      id: '${j['id'] ?? ''}',
      version: version,
      build: build,
      forced: j['kind'] == 'forced',
      notesAr: list(j['notes_ar']),
      notesEn: list(j['notes_en']),
      // Only the two official stores are ever opened.
      storeUrl: store is String &&
              RegExp(r'^https://(play\.google\.com|apps\.apple\.com)/').hasMatch(store)
          ? store
          : null,
      downloadPath: j['download_path'] as String?,
      sha256: (j['sha256'] as String?)?.toLowerCase(),
      size: int.tryParse('${j['size']}'),
      fileExt: j['file_ext'] as String?,
    );
  }

  List<String> notes(bool arabic) => arabic
      ? (notesAr.isNotEmpty ? notesAr : notesEn)
      : (notesEn.isNotEmpty ? notesEn : notesAr);
}

class WhatsNewInfo {
  final String version;
  final int build;
  final List<String> notesAr;
  final List<String> notesEn;
  const WhatsNewInfo(this.version, this.build, this.notesAr, this.notesEn);

  static WhatsNewInfo? fromJson(Object? j) {
    if (j is! Map) return null;
    final build = int.tryParse('${j['build']}');
    if (build == null) return null;
    return WhatsNewInfo('${j['version'] ?? ''}', build,
        AppUpdateInfo.list(j['notes_ar']), AppUpdateInfo.list(j['notes_en']));
  }

  bool get isEmpty => notesAr.isEmpty && notesEn.isEmpty;

  List<String> notes(bool arabic) => arabic
      ? (notesAr.isNotEmpty ? notesAr : notesEn)
      : (notesEn.isNotEmpty ? notesEn : notesAr);
}

class UpdateCheck {
  final AppUpdateInfo? update;
  final WhatsNewInfo? whatsNew;
  const UpdateCheck(this.update, this.whatsNew);
}

typedef UpdateFetcher = Future<Map<String, dynamic>> Function(
    String platform, int build, String installId);

class AppUpdateService {
  AppUpdateService({
    required this.fetch,
    DateTime Function()? clock,
    this.timeout = const Duration(seconds: 8),
  }) : _clock = clock ?? DateTime.now;

  final UpdateFetcher fetch;
  final DateTime Function() _clock;
  final Duration timeout;

  static const kInstallId = 'fyona_update_install_id_v1';
  static const kLastRunBuild = 'fyona_update_last_run_build_v1';
  static const kWhatsNewPending = 'fyona_update_whats_new_pending_v1';
  static const kSnooze = 'fyona_update_snooze_v1';

  /// A random id for this install, used only to place it in a rollout stage
  /// (not a user id, not linked to the account).
  Future<String> installId() async {
    final sp = await SharedPreferences.getInstance();
    var id = sp.getString(kInstallId);
    if (id == null || id.length < 16) {
      final r = Random.secure();
      id = List.generate(16, (_) => r.nextInt(256).toRadixString(16).padLeft(2, '0')).join();
      await sp.setString(kInstallId, id);
    }
    return id;
  }

  /// Records this launch. Moving to a higher build queues the «what's new»
  /// window for it (shown once, as soon as its notes can be read — even if
  /// the first launches after the update are offline). A fresh install
  /// shows nothing.
  Future<void> recordLaunch(int build) async {
    final sp = await SharedPreferences.getInstance();
    final prev = sp.getInt(kLastRunBuild);
    if (prev != null && prev < build) await sp.setInt(kWhatsNewPending, build);
    if (prev != build) await sp.setInt(kLastRunBuild, build);
  }

  Future<bool> whatsNewDue(int build) async =>
      (await SharedPreferences.getInstance()).getInt(kWhatsNewPending) == build;

  Future<void> markWhatsNewShown() async =>
      (await SharedPreferences.getInstance()).remove(kWhatsNewPending);

  /// «لاحقاً» on an optional update: not asked again for that release today.
  Future<void> snooze(AppUpdateInfo u) async =>
      (await SharedPreferences.getInstance()).setString(kSnooze, '${u.id}|${_day()}');

  Future<bool> snoozed(AppUpdateInfo u) async {
    if (u.forced) return false;
    return (await SharedPreferences.getInstance()).getString(kSnooze) == '${u.id}|${_day()}';
  }

  String _day() {
    final d = _clock();
    return '${d.year}-${d.month}-${d.day}';
  }

  /// Never throws; null when the server cannot be asked (offline, timeout,
  /// error). The app then continues exactly as before.
  Future<UpdateCheck?> check({required String platform, required int build}) async {
    try {
      final raw = await fetch(platform, build, await installId()).timeout(timeout);
      final data = raw['data'] is Map ? raw['data'] as Map : raw;
      final update = AppUpdateInfo.fromJson(data['update']);
      return UpdateCheck(
        update != null && update.build > build ? update : null,
        WhatsNewInfo.fromJson(data['whats_new']),
      );
    } catch (_) {
      return null;
    }
  }

  /// A downloaded package is used only when its size and SHA-256 match what
  /// the FYONA server published.
  static Future<bool> verifyPackage(File file, {required String sha256Hex, required int size}) async {
    try {
      if (!await file.exists() || await file.length() != size) return false;
      final digest = await sha256.bind(file.openRead()).first;
      return digest.toString() == sha256Hex.toLowerCase();
    } catch (_) {
      return false;
    }
  }
}

/// The platform key the server knows, or null where updates are not managed.
String? updatePlatform() {
  if (kIsWeb) return null;
  if (Platform.isAndroid) return 'android';
  if (Platform.isIOS) return 'ios';
  if (Platform.isWindows) return 'windows';
  return null;
}

final appUpdateServiceProvider = Provider<AppUpdateService>((ref) {
  return AppUpdateService(fetch: (platform, build, installId) async {
    final r = await ref.read(dioProvider).get(
          '/app/update',
          queryParameters: {'platform': platform, 'build': build, 'install_id': installId},
          options: Options(
            sendTimeout: const Duration(seconds: 6),
            receiveTimeout: const Duration(seconds: 6),
            extra: const {'silent': true},
          ),
        );
    final d = r.data;
    return d is Map<String, dynamic> ? d : <String, dynamic>{};
  });
});

/// Google Play In-App Updates (Android). Every call fails soft: an install
/// that did not come from Play simply reports «not available».
///
/// The native side (AppUpdateChannel.kt + com.google.android.play:app-update)
/// is in commit 5607b89 and is off for now: it adds ~48 KB and the APK size
/// guard (36,000,000 bytes) is the owner's decision. Without it every call
/// returns «not available» and Android uses the store link instead.
class PlayInAppUpdate {
  static const channel = MethodChannel('fyona/app_update');

  static Future<({bool available, bool immediate, bool flexible, bool inProgress})?> info() async {
    try {
      final m = await channel.invokeMapMethod<String, dynamic>('info');
      if (m == null) return null;
      return (
        available: m['available'] == true,
        immediate: m['immediateAllowed'] == true,
        flexible: m['flexibleAllowed'] == true,
        inProgress: m['inProgress'] == true,
      );
    } catch (_) {
      return null;
    }
  }

  static Future<bool> start({required bool immediate}) async {
    try {
      return await channel.invokeMethod<bool>('start', {'immediate': immediate}) ?? false;
    } catch (_) {
      return false;
    }
  }

  static Future<void> complete() async {
    try {
      await channel.invokeMethod<void>('complete');
    } catch (_) {}
  }
}

const _windowsKinds = {'.exe', '.msix'};

/// Downloads the Windows package from the FYONA server into [dir] and
/// returns it only after its size and SHA-256 were verified; a bad or
/// partial file is removed.
Future<File?> downloadWindowsPackage(Dio dio, AppUpdateInfo u, Directory dir,
    {void Function(double)? onProgress}) async {
  final path = u.downloadPath, sha = u.sha256, size = u.size, ext = u.fileExt;
  if (path == null || sha == null || size == null || !_windowsKinds.contains(ext)) return null;
  final file = File('${dir.path}${Platform.pathSeparator}FYONA-${u.build}-setup$ext');
  try {
    if (await file.exists()) await file.delete();
    await dio.download(path, file.path,
        options: Options(receiveTimeout: const Duration(minutes: 10)),
        onReceiveProgress: (got, _) {
      if (onProgress != null && size > 0) onProgress((got / size).clamp(0, 1).toDouble());
    });
    if (await AppUpdateService.verifyPackage(file, sha256Hex: sha, size: size)) return file;
  } catch (_) {}
  try {
    if (await file.exists()) await file.delete();
  } catch (_) {}
  return null;
}

/// Runs a verified Windows package. A signed package whose Authenticode
/// signature is broken (tampered) is refused.
Future<bool> launchWindowsPackage(File file) async {
  try {
    final quoted = file.path.replaceAll("'", "''");
    final r = await Process.run('powershell', [
      '-NoProfile', '-NonInteractive', '-Command',
      "(Get-AuthenticodeSignature -LiteralPath '$quoted').Status",
    ]);
    final status = '${r.stdout}'.trim();
    if (status != 'Valid' && status != 'NotSigned') return false;
    if (file.path.toLowerCase().endsWith('.msix')) {
      await Process.start('explorer.exe', [file.path], mode: ProcessStartMode.detached);
    } else {
      await Process.start(file.path, const [], mode: ProcessStartMode.detached);
    }
    return true;
  } catch (_) {
    return false;
  }
}
