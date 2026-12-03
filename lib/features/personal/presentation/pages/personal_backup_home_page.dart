import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:shared_preferences/shared_preferences.dart';

import '../../../../core/backup/backup_providers.dart';
import '../../../../core/backup/presentation/business_backup_home.dart';
import '../../../../core/localization/app_localizations.dart';
import '../../../../core/theme/app_colors.dart';
import '../../di/personal_providers.dart';
import '../../domain/services/backup_service.dart';
import 'personal_backup_page.dart';

/// Personal backup (owner, 02-12): the Business backup screen and engine
/// for the Personal data — this device's FYONA folder and encrypted copies
/// that go straight to the cloud (the server only signs the upload, it
/// never holds the data). Copies made before stay reachable from «النسخ
/// السابقة».
class PersonalBackupHomePage extends ConsumerStatefulWidget {
  const PersonalBackupHomePage({super.key});

  @override
  ConsumerState<PersonalBackupHomePage> createState() => _PersonalBackupHomePageState();
}

class _PersonalBackupHomePageState extends ConsumerState<PersonalBackupHomePage> {
  static const _movedKey = 'personal_backup_v2_moved';

  @override
  void initState() {
    super.initState();
    _moveAutoBackup();
  }

  /// Once: the old automatic upload stops; if it was on, the new automatic
  /// backup takes over (same choice, new engine).
  Future<void> _moveAutoBackup() async {
    final prefs = await SharedPreferences.getInstance();
    if (prefs.getBool(_movedKey) == true) return;
    final wasOn = await BackupService.getAutoSyncEnabled();
    try {
      ref.read(backupServiceProvider).stopAutoSyncTimer();
    } catch (_) {}
    await BackupService.setAutoSyncEnabled(false);
    if (wasOn) {
      try {
        final space = await ref.read(backupSpaceResolverProvider)(BackupKind.personal);
        if (space != null) await ref.read(backupCoordinatorProvider).ensureEnabled(space);
      } catch (_) {
        return; // offline: tried again next time
      }
    }
    await prefs.setBool(_movedKey, true);
  }

  @override
  Widget build(BuildContext context) {
    final l10n = AppLocalizations.of(context);
    return Scaffold(
      backgroundColor: AppColors.background,
      appBar: AppBar(
        backgroundColor: AppColors.background,
        surfaceTintColor: Colors.transparent,
        centerTitle: true,
        title: Text(l10n.translate('pbkTitle'),
            style: const TextStyle(fontFamily: 'Cairo', fontWeight: FontWeight.w800)),
        actions: [
          IconButton(
            key: const Key('pbk-older'),
            tooltip: l10n.translate('pbkOlder'),
            icon: const Icon(Icons.history_rounded),
            onPressed: () => Navigator.of(context).push(
              MaterialPageRoute<void>(builder: (_) => const BackupPage()),
            ),
          ),
        ],
      ),
      body: const BusinessBackupHome(kind: BackupKind.personal),
    );
  }
}
