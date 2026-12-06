import 'dart:async';

import 'package:flutter/material.dart';
import 'package:intl/intl.dart' hide TextDirection;

import '../../../../core/backup/backup_providers.dart';
import '../../../../core/router/shell_keys.dart';
import '../../../../core/security/device_identity.dart';
import '../../../../core/theme/app_colors.dart';
import '../../../../core/utils/app_restart.dart';
import '../../../../core/utils/document_number.dart';
import '../../../../shared/providers/current_user_provider.dart';
import '../../../ai/domain/agent/chat_persistence.dart';
import '../../../branches/data/branch_api.dart';
import '../../../branches/data/branch_scope.dart';
import '../../data/local_directory/directory_database.dart';
import '../../data/local_directory/directory_pilot.dart';

/// The whole Business account was reset on another device (owner 06-12):
///
/// «أي جوال فاتح أي فرع ومشغل التطبيق يتم تحديث البيانات مباشره واظهار تنبيه
/// للاجهزه مع زر لإعادة تشغيل التطبيق وعند رجوعهم للتطبيق يفتح لهم التطبيق
/// جديد بدون اي بيانات وبدون اي فروع … ويذكر له تفاصيل الجهاز الآخر».
///
/// Three ways it arrives, one handler:
/// * the relay's «reset» message (this copy already emptied there);
/// * any request with a branch token from before the reset (409
///   `business_reset`, see [BusinessResetInterceptor] in the API client);
/// * the push sent to the account's phones at the moment of the reset.
class BusinessResetNotice {
  const BusinessResetNotice({
    this.resetId = '',
    this.deviceId = '',
    this.deviceName = '',
    this.deviceModel = '',
    this.deviceOs = '',
    this.at,
  });

  final String resetId;
  final String deviceId;
  final String deviceName;
  final String deviceModel;
  final String deviceOs;
  final DateTime? at;

  factory BusinessResetNotice.fromJson(Map? j) {
    String s(Object? v) => v?.toString().trim() ?? '';
    final at = DateTime.tryParse(s(j?['at']));
    return BusinessResetNotice(
      resetId: s(j?['reset_id']),
      deviceId: s(j?['device_id']),
      deviceName: s(j?['device_name']),
      deviceModel: s(j?['device_model']),
      deviceOs: s(j?['device_os']),
      at: at?.toLocal(),
    );
  }

  /// The `detail` of a refused request, if it is a reset.
  static BusinessResetNotice? fromError(Object? data) {
    if (data is! Map) return null;
    final detail = data['detail'];
    if (detail is Map && detail['code'] == 'business_reset') {
      final reset = detail['reset'];
      return BusinessResetNotice.fromJson(reset is Map ? reset : const {});
    }
    return null;
  }
}

class RemoteBusinessReset {
  RemoteBusinessReset._();

  static BackupRead? _read;
  static bool _handling = false;
  static DateTime? _selfUntil;

  @visibleForTesting
  static void resetForTest() {
    _read = null;
    _handling = false;
    _selfUntil = null;
  }

  /// The app root gives its reader once (to empty this device's copy).
  static void bind(BackupRead read) => _read = read;

  /// This device is resetting the account itself: what comes back about that
  /// reset (its own old branch token, the push) is not «another device».
  static void selfResetting() =>
      _selfUntil = DateTime.now().add(const Duration(minutes: 2));

  static bool _isSelf(BusinessResetNotice n) {
    final own = DeviceKeyIdentity.cachedDeviceId;
    if (n.deviceId.isNotEmpty && own != null && n.deviceId == own) return true;
    final until = _selfUntil;
    return until != null && DateTime.now().isBefore(until);
  }

  /// Empties this device's Business copy and branch choice, then tells the
  /// user which device reset and offers the restart.
  static Future<void> handle(BusinessResetNotice notice, {bool alreadyWiped = false}) async {
    if (_isSelf(notice) || _handling) return;
    _handling = true;
    if (!alreadyWiped) await _wipe();
    try {
      await BranchScope.clear();
      await BranchApi.forgetLocalBranches();
    } catch (_) {}
    await onRemoteBusinessReset(notice);
  }

  static Future<void> _wipe() async {
    final read = _read;
    if (read == null) return;
    try {
      final scope = read(businessLocalLedgerScopeProvider);
      if (scope != null) {
        await read(directoryPilotStoreProvider).withSync(scope, (db) => db.syncWipe());
      }
    } catch (_) {}
    try {
      final user = read(currentUserProvider)?.id;
      if (user != null) ChatPersistence.instance.clearMessages('${user}_business');
    } catch (_) {}
    DocumentSerials.put(const {});
  }
}

/// What a device does once its copy is emptied (tests replace it: the real
/// one shows the notice and ends the process on the button).
Future<void> Function(BusinessResetNotice notice) onRemoteBusinessReset =
    showRemoteBusinessResetNotice;

Future<void> showRemoteBusinessResetNotice(BusinessResetNotice n) async {
  // The screen may be rebuilding (branch cleared): wait for a frame.
  for (var i = 0; i < 20 && rootNavigatorKey.currentContext == null; i++) {
    await Future<void>.delayed(const Duration(milliseconds: 150));
  }
  final context = rootNavigatorKey.currentContext;
  // No screen (app in the background): the copy and branch choice are
  // already gone, so the next start is a fresh one anyway.
  if (context == null || !context.mounted) return;
  await showDialog<void>(
    context: context,
    useRootNavigator: true,
    barrierDismissible: false,
    builder: (_) => PopScope(canPop: false, child: BusinessResetDialog(notice: n)),
  );
}

class BusinessResetDialog extends StatelessWidget {
  const BusinessResetDialog({super.key, required this.notice});
  final BusinessResetNotice notice;

  @override
  Widget build(BuildContext context) {
    final ar = Localizations.maybeLocaleOf(context)?.languageCode != 'en';
    String t(String a, String e) => ar ? a : e;
    final n = notice;
    final device = n.deviceName.isNotEmpty ? n.deviceName : n.deviceModel;
    final rows = <(IconData, String, String)>[
      if (device.isNotEmpty) (Icons.smartphone_rounded, t('الجهاز', 'Device'), device),
      if (n.deviceModel.isNotEmpty && n.deviceModel != device)
        (Icons.memory_rounded, t('الطراز', 'Model'), n.deviceModel),
      if (n.deviceOs.isNotEmpty) (Icons.phone_android_rounded, t('النظام', 'System'), n.deviceOs),
      if (n.at != null)
        (Icons.schedule_rounded, t('الوقت', 'Time'), DateFormat('yyyy/MM/dd  HH:mm').format(n.at!)),
    ];
    const style = TextStyle(fontFamily: 'Cairo');
    return Dialog(
      key: const Key('business_reset_dialog'),
      backgroundColor: AppColors.surface,
      insetPadding: const EdgeInsets.symmetric(horizontal: 22, vertical: 24),
      shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(22)),
      child: SingleChildScrollView(
        padding: const EdgeInsets.fromLTRB(20, 22, 20, 16),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            Center(
              child: Container(
                width: 60,
                height: 60,
                decoration: BoxDecoration(color: AppColors.danger.withAlpha(26), shape: BoxShape.circle),
                child: const Icon(Icons.restart_alt_rounded, color: AppColors.danger, size: 32),
              ),
            ),
            const SizedBox(height: 12),
            Text(t('تم تصفير حساب الأعمال', 'The Business account was reset'),
                textAlign: TextAlign.center,
                style: style.copyWith(fontSize: 17, fontWeight: FontWeight.w800, color: AppColors.textPrimary)),
            const SizedBox(height: 4),
            Text(
                t('صُفّرت بيانات حساب الأعمال من جهاز آخر، وحُذفت بياناته وفروعه من هذا الجهاز.',
                    'The Business account data was reset on another device; its data and branches were removed from this device.'),
                textAlign: TextAlign.center,
                style: style.copyWith(fontSize: 12.5, height: 1.6, color: AppColors.textSecondary)),
            if (rows.isNotEmpty) ...[
              const SizedBox(height: 14),
              Container(
                padding: const EdgeInsets.all(12),
                decoration: BoxDecoration(
                    color: AppColors.surfaceVariant, borderRadius: BorderRadius.circular(14)),
                child: Column(children: [
                  for (final r in rows)
                    Padding(
                      padding: const EdgeInsets.symmetric(vertical: 4),
                      child: Row(children: [
                        Icon(r.$1, size: 17, color: AppColors.textSecondary),
                        const SizedBox(width: 8),
                        Text('${r.$2}: ',
                            style: style.copyWith(fontSize: 12.5, color: AppColors.textSecondary)),
                        Expanded(
                          child: Text(r.$3,
                              textDirection: TextDirection.ltr,
                              textAlign: ar ? TextAlign.right : TextAlign.left,
                              overflow: TextOverflow.ellipsis,
                              style: style.copyWith(
                                  fontSize: 12.5, fontWeight: FontWeight.w700, color: AppColors.textPrimary)),
                        ),
                      ]),
                    ),
                ]),
              ),
            ],
            const SizedBox(height: 16),
            SizedBox(
              height: 48,
              child: FilledButton.icon(
                key: const Key('business_reset_restart'),
                style: FilledButton.styleFrom(
                    shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(14))),
                onPressed: restartFyonaApp,
                icon: const Icon(Icons.restart_alt_rounded),
                label: Text(t('إعادة تشغيل التطبيق', 'Restart the app'),
                    style: style.copyWith(fontSize: 14, fontWeight: FontWeight.w800)),
              ),
            ),
          ],
        ),
      ),
    );
  }
}
