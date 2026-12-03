import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../../shared/providers/current_user_provider.dart';
import '../../../features/personal/domain/services/backup_service.dart';
import '../../../features/personal/di/personal_providers.dart';
import '../../../features/branches/data/branch_epoch.dart';
import '../../../features/branches/data/branch_api.dart';
import '../../../features/ai/domain/agent/chat_persistence.dart';
import '../../../features/core_business/data/local_directory/directory_database.dart';
import '../../../features/core_business/data/local_directory/directory_scope.dart';
import '../../../features/core_business/data/local_directory/directory_pilot.dart';
import '../../../features/core_business/data/local_ledger/business_local_backups.dart';
import '../../../features/core_business/presentation/providers/business_backup_provider.dart';
import '../../../features/core_business/presentation/widgets/business_online_gate.dart';
import '../../../features/profile/presentation/pages/business_backup_file_actions.dart';
import 'package:share_plus/share_plus.dart';
import '../../config/app_config.dart';
import '../../export/personal_export_service.dart';
import '../../export/presentation/accounting_export_page.dart';
import '../../import/presentation/smart_import_page.dart';
import '../../localization/app_localizations.dart';
import '../../storage/free_space.dart';
import '../../theme/app_colors.dart';
import '../backup_bridges.dart';
import '../backup_coordinator.dart';
import '../backup_merge.dart';
import '../backup_providers.dart';
import '../device_backup_folder.dart';
import 'backup_list_sheet.dart';
import 'backup_message.dart';
import 'feature_intro.dart';
import 'operation_motion.dart';

String _t(String key, [Map<String, dynamic>? p]) => AppLocalizations.t(key, p);
const _font = 'Cairo';

/// Business backup, redesigned (owner's brief 27-11): one button to back up
/// (device + FYONA cloud), two ways to restore — both list the backups
/// right here, no code to type, no file manager.
///
/// Personal uses the SAME screen (owner, 02-12): same engine (device folder
/// + encrypted copies straight to the cloud, never through the server),
/// same design and motion — its own data, no smart import, and the export
/// of the whole Personal section.
class BusinessBackupHome extends ConsumerStatefulWidget {
  const BusinessBackupHome({super.key, this.kind = BackupKind.business});

  final BackupKind kind;
  @override
  ConsumerState<BusinessBackupHome> createState() => _BusinessBackupHomeState();
}

class _BusinessBackupHomeState extends ConsumerState<BusinessBackupHome> {
  BackupSpace? _space;
  BackupStatus? _status;
  bool _loading = true;
  bool _busy = false;

  /// Why the running restore was refused (see [backupBusinessDenial]).
  String? _denied;

  /// The app's provider container: it outlives this screen. A backup or a
  /// restore runs for seconds or minutes; when the screen is rebuilt or left
  /// meanwhile (token refresh, branch list update, the app in the
  /// background) the work goes on through it — never through this widget's
  /// `ref`, which is gone with the widget ("ref after the widget was
  /// disposed", owner 29-11).
  late final ProviderContainer _box = ProviderScope.containerOf(context, listen: false);

  BackupCoordinator get _c => _box.read(backupCoordinatorProvider);

  bool get _personal => widget.kind == BackupKind.personal;

  /// The Personal wording where Business says «branch» / «products».
  String _tk(String key) => _personal ? 'p$key' : key;

  @override
  void initState() {
    super.initState();
    _load();
  }

  /// Pictures still going up to / coming down from FYONA SERVER.
  ({int up, int down}) _media = (up: 0, down: 0);

  Future<void> _load() async {
    if (!mounted) return;
    final space = await _box.read(backupSpaceResolverProvider)(widget.kind);
    final status = space == null ? null : await _c.status(space.id);
    final media = space == null ? (up: 0, down: 0) : await _c.mediaPending(space);
    if (!mounted) return;
    setState(() {
      _space = space;
      _status = status;
      _media = media;
      _loading = false;
    });
  }

  void _snack(String text, {bool error = false, BackupMessageKind? kind}) {
    if (!mounted) return;
    showBackupMessage(context, text, kind: kind ?? (error ? BackupMessageKind.error : BackupMessageKind.success));
  }


  String _failure(Object e) {
    if (e is NotEnoughSpace) return _t('bk2NoSpace', {'mb': '${e.missingMb}'});
    if (e is BackupRestoreFailure) return _t('bk2Err_${e.code}');
    if (e is BusinessBackupRejected && e.problem == BusinessBackupProblem.notEmpty) return _t('bk2Err_not_empty');
    if (e is BusinessRestoreMergeRefused) return _t('bk2Merge_${e.problem.name}');
    if (e is BusinessBackupRejected && e.problem == BusinessBackupProblem.nothingToBackUp) return _t('bk2Err_empty_backup');
    if (e is BusinessBackupRejected) return _t('bk2Err_rejected', {'why': e.problem.name});
    // The exact reason the restore was stopped (not one message for all).
    // A refusal names its own reason; one that did not come from the
    // restore's own check is never called «the branch changed».
    if (e is DirectoryAccessDenied) return _t(_denied == null ? 'bk2Denied_other' : 'bk2Denied_$_denied');
    if (e is SocketException) return _t('bkhOffline');
    if (e is FileSystemException) return _t('bk2Err_disk', {'why': e.osError?.message ?? e.message});
    // Never silent: the problem is named exactly (to fix it precisely).
    final text = '$e';
    return _t('bk2ErrGenericWhy', {'why': text.length > 180 ? text.substring(0, 180) : text});
  }

  /// Why the copies list could not be fetched, in words.
  String _cloudListFailure(Object e) {
    final code = BackupCoordinator.httpStatusOf(e);
    if (code == 429) return _t('bklBusy');
    if (code == null) return _t('bklOffline'); // no answer at all
    return _t('bklCantReach');
  }

  Future<bool> _verify(String reason) async =>
      ref.read(businessBackupVerifierProvider)(context, ref, reason, true);

  // ── back up now ─────────────────────────────────────────────────────

  Future<void> _backupNow() async {
    final space = _space;
    if (space == null || _busy) return;
    setState(() => _busy = true);
    try {
      await OperationMotion.run(context, kind: MotionKind.backup, doneText: _t('bkhSaved'), failureText: _failure,
          work: (m) async {
        m.stage(_t('bkhStagePreparing'), 0.05);
        await _c.ensureEnabled(space);
        m.stage(_t('bkhStageSaving'), 0.15);
        final st = await _c.runNow(space, force: true);
        if (st.lastError != null) throw const BackupRestoreFailure('apply_failed');
        m.stage(_t('bkhStageDevice'), 0.6);
        // Updates the latest copy (a new one only with «إنشاء نسخة جديدة»).
        await _c.saveToDevice(space, replaceNewest: true, onProgress: (_, d) => m.progress(0.6 + d * 0.38));
        if (st.cloud && st.cloudError != null) m.stage(_t('bkhCloudLater'), 0.99);
      });
    } catch (_) {
      // shown by the motion
    } finally {
      if (mounted) setState(() => _busy = false);
      await _load();
    }
  }

  /// «إنشاء نسخة جديدة»: on FYONA SERVER or on this device; a new numbered
  /// copy of the whole account, and later updates go into it.
  Future<void> _newCopy() async {
    final space = _space;
    if (space == null || _busy) return;
    final server = await showModalBottomSheet<bool>(
      context: context,
      backgroundColor: AppColors.background,
      shape: const RoundedRectangleBorder(borderRadius: BorderRadius.vertical(top: Radius.circular(24))),
      builder: (ctx) => SafeArea(
        child: Padding(
          padding: const EdgeInsets.fromLTRB(16, 12, 16, 16),
          child: Column(mainAxisSize: MainAxisSize.min, crossAxisAlignment: CrossAxisAlignment.stretch, children: [
            Text(_t('bkhNewCopyWhere'), style: const TextStyle(fontFamily: _font, fontSize: 16, fontWeight: FontWeight.w800)),
            const SizedBox(height: 4),
            Text(_t(_tk('bkhNewCopyHint')), style: TextStyle(fontFamily: _font, fontSize: 12.5, color: AppColors.textSecondary)),
            const SizedBox(height: 14),
            Row(children: [
              Expanded(
                child: _Square(
                    key: const Key('bkh-new-server'),
                    icon: Icons.dns_rounded,
                    title: _t('bkhNewOnServer'),
                    color: const Color(0xFF1E5AA8),
                    onTap: () => Navigator.pop(ctx, true)),
              ),
              const SizedBox(width: 12),
              Expanded(
                child: _Square(
                    key: const Key('bkh-new-device'),
                    icon: Icons.phone_android_rounded,
                    title: _t('bkhNewOnDevice'),
                    color: const Color(0xFF9E1B32),
                    onTap: () => Navigator.pop(ctx, false)),
              ),
            ]),
          ]),
        ),
      ),
    );
    if (server == null || !mounted) return;
    // A copy on FYONA SERVER needs the internet; one on this device never does.
    if (server && (!await ensureBusinessOnline(context) || !mounted)) return;
    setState(() => _busy = true);
    try {
      await OperationMotion.run(context, kind: MotionKind.backup, doneText: _t('bkhNewCopyDone'), failureText: _failure,
          work: (m) async {
        m.stage(_t('bkhStagePreparing'), 0.05);
        await _c.ensureEnabled(space);
        if (server) {
          m.stage(_t('bkhStageSaving'), 0.2);
          final st = await _c.newServerCopy(space);
          if (st.lastError != null) throw const BackupRestoreFailure('apply_failed');
          if (st.cloudError != null) throw const BackupRestoreFailure('cloud_unavailable');
        } else {
          m.stage(_t('bkhStageDevice'), 0.2);
          await _c.newDeviceCopy(space, onProgress: (_, d) => m.progress(0.2 + d * 0.78));
        }
      });
    } catch (_) {
      // shown by the motion
    } finally {
      if (mounted) setState(() => _busy = false);
      await _load();
    }
  }

  /// The switch moves at once; the work follows (turning on needs the
  /// account key once, online — if that fails it moves back and says why).
  bool? _autoShown;

  Future<void> _toggleAuto(bool on) async {
    final space = _space;
    if (space == null) return;
    setState(() => _autoShown = on);
    try {
      await _c.setUserOff(space.id, !on);
      if (on) {
        await _c.ensureEnabled(space);
      } else {
        await _c.configure(space.id, enabled: false);
      }
      _snack(on ? _t('bkhAutoOn') : _t('bkhAutoOff'), kind: on ? BackupMessageKind.success : BackupMessageKind.info);
    } catch (e) {
      if (mounted) setState(() => _autoShown = !on);
      _snack(_failure(e), error: true);
    }
    await _load();
    if (mounted) setState(() => _autoShown = null);
  }


  // ── restore ─────────────────────────────────────────────────────────

  Future<void> _restoreFromDevice() async {
    final space = _space;
    if (space == null) return;
    List<DeviceBackupFile> packs = const [], legacy = const [];
    try {
      packs = await _c.deviceFiles(space);
      if (!_personal) legacy = await DeviceBackupFolder.list([businessBackupExtension]);
    } catch (_) {}
    if (!mounted) return;
    final items = [
      for (final f in packs) BackupListItem(f.name, f.modified, f.size, device: f),
      for (final f in legacy) BackupListItem(f.name, f.modified, f.size, device: f, legacy: true),
    ]..sort((a, b) => a.when.compareTo(b.when));
    // The folder button only when access may really be missing (Android,
    // folder not granted, just reinstalled or nothing listed).
    final askAccess = await DeviceBackupFolder.needsOldCopiesAccess(listedAny: items.isNotEmpty);
    if (!mounted) return;
    final pick = await BackupListSheet.show(context,
        title: _t('bkhFromDevice'),
        icon: Icons.phone_android_rounded,
        items: items,
        empty: _t('bkhNoDevice'),
        header: Column(mainAxisSize: MainAxisSize.min, crossAxisAlignment: CrossAxisAlignment.stretch, children: [
          _PlaceSwitch(
            key: const Key('bkh-pause-device'),
            title: _t('bkhKeepOnDevice'),
            value: _status?.device ?? true,
            onChanged: (v) async {
              await _c.setPlace(space.id, device: v);
              await _load();
            },
          ),
          // After reinstalling the app, Android shows the files of the old
          // install only once the FYONA ERP folder is granted (one time).
          if (askAccess)
            Align(
              alignment: AlignmentDirectional.centerStart,
              child: TextButton.icon(
                key: const Key('bkh-find-old'),
                style: TextButton.styleFrom(
                  visualDensity: VisualDensity.compact,
                  padding: const EdgeInsets.symmetric(horizontal: 8),
                  tapTargetSize: MaterialTapTargetSize.shrinkWrap,
                ),
                onPressed: () async {
                  Navigator.of(context).pop();
                  if (await BackupService.selectBackupFolder() != null) await _restoreFromDevice();
                },
                icon: const Icon(Icons.folder_open_rounded, size: 17),
                label: Text(_t('bkhFindOld'),
                    style: const TextStyle(fontFamily: _font, fontSize: 12.5, fontWeight: FontWeight.w700)),
              ),
            ),
        ]),
        onDelete: (picked) async => [
              for (final it in picked)
                if (await _tryDelete(() => DeviceBackupFolder.delete(it.device!))) it,
            ]);
    await _load();
    if (pick == null || !mounted) return;
    await _restore(MotionKind.deviceRestore, pick);
  }

  Future<void> _restoreFromCloud() async {
    final space = _space;
    if (space == null) return;
    // FYONA SERVER needs the internet: the app's own «no internet» notice
    // (owner, 30-11), never an empty list.
    if (!await ensureBusinessOnline(context) || !mounted) return;
    final c = _c;
    List<BackupListItem> itemsOf(List<BackupSetInfo> sets) => [
          for (final s in sets)
            if (s.cloud) BackupListItem(s.id, s.updated ?? s.startedAt?.toLocal() ?? DateTime.now(), s.bytes, cloud: s)
        ]..sort((a, b) => a.when.compareTo(b.when));
    // The copies listed last time show at once; the sheet then asks FYONA
    // SERVER (owner, 29-11: «fetching», «could not reach» and «no copies»
    // are three different things, never one empty list).
    List<BackupListItem> first = const [];
    try {
      first = itemsOf((await c.listSetsChecked(space, cachedOnly: true)).sets);
    } catch (_) {}
    if (!mounted) return;
    Future<BackupListResult> fetch() async {
      final r = await c.listSetsChecked(space);
      final at = r.cachedAt;
      return (
        items: itemsOf(r.sets),
        error: r.cloudFailed ? _cloudListFailure(r.cloudError!) : null,
        note: r.cloudFailed && at != null ? _t('bklLastKnown', {'when': backupWhen(at, context: context)}) : null,
      );
    }

    final pick = await BackupListSheet.show(context,
        title: _t('bkhFromCloud'),
        icon: Icons.cloud_rounded,
        items: first,
        empty: _t('bkhNoCloud'),
        reload: fetch,
        header: _PlaceSwitch(
          key: const Key('bkh-pause-server'),
          title: _t('bkhKeepOnServer'),
          value: _status?.cloud ?? true,
          onChanged: (v) async {
            await _c.setPlace(space.id, server: v);
            await _load();
          },
        ),
        onDelete: (picked) async => [
              for (final it in picked)
                if (await _tryDelete(() => _c.deleteCloudSet(space, it.cloud!.id))) it,
            ]);
    await _load();
    if (pick == null || !mounted) return;
    await _restore(MotionKind.cloudRestore, pick);
  }

  Future<bool> _tryDelete(Future<void> Function() run) async {
    try {
      await run();
      return true;
    } catch (_) {
      return false;
    }
  }

  Future<void> _restore(MotionKind kind, BackupListItem item) async {
    final space = _space;
    final scope = _personal ? null : backupBusinessScope(_box.read);
    if (space == null || (scope == null && !_personal)) return;
    final ok = await showDialog<bool>(
      context: context,
      builder: (ctx) => AlertDialog(
        title: Text(_t('bkhRestoreTitle', {'n': '${item.serial}'}), style: const TextStyle(fontFamily: _font)),
        content: Text(_t(_tk('bkhRestoreBody')), style: const TextStyle(fontFamily: _font, fontSize: 13)),
        actions: [
          TextButton(onPressed: () => Navigator.pop(ctx, false), child: Text(_t('cancel'))),
          FilledButton(key: const Key('bkh-restore-confirm'), onPressed: () => Navigator.pop(ctx, true), child: Text(_t('bk2Restore'))),
        ],
      ),
    );
    if (ok != true || !mounted) return;
    if (!await _verify(_t('bkhVerifyReason'))) return;
    if (!mounted) return;
    final actor = _box.read(currentUserProvider)?.id;
    _denied = null;
    setState(() => _busy = true);
    var skipped = const <String, String>{};
    var offerMerge = false;
    try {
      await OperationMotion.run(context, kind: kind, doneText: _t('bk2Restored'), failureText: _failure, work: (m) async {
        void stage(String s, double d) {
          final base = {'download': 0.0, 'reading': 0.0, 'media': 0.25, 'records': 0.45, 'preparing': 0.75, 'applying': 0.8}[s] ?? 0.0;
          final span = {'download': 0.25, 'reading': 0.25, 'media': 0.2, 'records': 0.3, 'preparing': 0.05, 'applying': 0.19}[s] ?? 0.0;
          m.stage(_t('bk2Stage_$s'), base + span * d);
        }

        if (item.legacy) {
          await _restoreLegacyFile(item.device!, (s, d) => m.stage(_t('bkStage_${s.name}'), d));
          return;
        }
        final copy = item.device != null
            ? await _c.restoreDeviceFile(space, item.device!, onProgress: stage)
            : await _c.rebuild(space, item.cloud!, onProgress: stage);
        if (_personal) {
          // Personal: the verified copy goes through the Personal restore
          // (validation, merge by stable ids, then to the user's devices).
          try {
            final res = await BackupBridges.applyPersonal(_box.read(backupServiceProvider), copy.path, space.dbKeyHex,
                copy.extras, appVersion: AppConfig.appVersion, onProgress: (_, f) => stage('applying', f));
            if (!res.success) throw BackupRestoreFailure('apply_failed', res.message);
          } finally {
            final f = File(copy.path);
            if (f.existsSync()) f.deleteSync();
          }
          return;
        }
        scope!;
        // The account's branches come back first (after a reset only the
        // first one is left), then every branch's records, then Sara.
        final branches = [
          for (final b in (copy.extras?['branches'] as List?) ?? const [])
            if (b is Map) Map<String, dynamic>.from(b),
        ];
        if (branches.isNotEmpty) {
          try {
            await _box.read(branchApiProvider).restoreDeviceBranches(branches);
          } catch (_) {
            // Offline: the records still come back; the branch list follows.
          }
        }
        final r = await BackupBridges.applyBusiness(
          copyPath: copy.path,
          dbKeyHex: space.dbKeyHex,
          access: scope,
          live: _box.read(directoryPilotStoreProvider),
          // The whole account: not bound to the branch open on the screen.
          allowed: () {
            _denied = backupAccountDenial(_box.read, scope, actor: actor);
            return _denied == null;
          },
          onProgress: stage,
        );
        await _restoreSara(copy.extras?['sara_business']);
        skipped = Map.of(BackupBridges.lastRestoreSkipped);
        _box.invalidate(branchesProvider);
        _box.read(branchEpochProvider.notifier).state++;
        if (r.alreadyRestored) m.doneAs(_t('bk2AlreadyRestored'));
      });
      // From FYONA SERVER: the data is in use already; the pictures come
      // down in the background and show in the products as they arrive.
      if (item.cloud != null) {
        final pending = await _c.mediaPending(space);
        if (pending.down > 0) {
          _snack(_t(_tk('bkhMediaComing'), {'n': '${pending.down}'}), kind: BackupMessageKind.info);
          unawaited(_c.downloadMedia(space).then((_) => _load()));
        }
      }
      if (skipped.isNotEmpty && mounted && !_personal) {
        final names = {for (final b in await _box.read(branchApiProvider).list().catchError((_) => <Map<String, dynamic>>[])) '${b['id']}': '${b['name']}'};
        if (!mounted) return;
        _snack(
            _t('bk2BranchesSkipped', {
              'list': [
                for (final e in skipped.entries)
                  '${names[e.key] ?? e.key}: ${e.value.startsWith('merge:') ? _t('bk2Merge_${e.value.substring(6)}') : e.value}',
              ].join('\n'),
            }),
            kind: BackupMessageKind.warning);
      }
    } catch (e) {
      // Shown by the motion. A branch that already has records is never
      // overwritten; what the backup has and this account lacks can be
      // looked at instead (and the missing customers/suppliers added).
      if (!_personal && e is BusinessBackupRejected && e.problem == BusinessBackupProblem.notEmpty) offerMerge = true;
    } finally {
      if (mounted) setState(() => _busy = false);
      await _load();
    }
    if (offerMerge && mounted) await _offerMerge(item);
  }

  // ── add only what is missing (merge) ────────────────────────────────

  Future<void> _offerMerge(BackupListItem item) async {
    final space = _space;
    final scope = backupBusinessScope(_box.read);
    if (space == null || scope == null || item.legacy) return;
    final look = await showDialog<bool>(
      context: context,
      builder: (ctx) => AlertDialog(
        icon: const Icon(Icons.compare_arrows_rounded, color: AppColors.primary, size: 32),
        title: Text(_t('bkmOfferTitle'), textAlign: TextAlign.center, style: const TextStyle(fontFamily: _font, fontWeight: FontWeight.w800)),
        content: Text(_t('bkmOfferBody'), style: const TextStyle(fontFamily: _font, fontSize: 13, height: 1.6)),
        actions: [
          TextButton(onPressed: () => Navigator.pop(ctx, false), child: Text(_t('cancel'))),
          FilledButton(key: const Key('bkm-preview'), onPressed: () => Navigator.pop(ctx, true), child: Text(_t('bkmPreview'))),
        ],
      ),
    );
    if (look != true || !mounted) return;
    final c = _c;
    final live = _box.read(directoryPilotStoreProvider);
    final scopes = BackupMerge.scopesLike(scope);
    MergePlan? plan;
    setState(() => _busy = true);
    try {
      plan = await OperationMotion.run(context,
          kind: item.cloud != null ? MotionKind.cloudRestore : MotionKind.deviceRestore,
          doneText: _t('bkmReady'),
          failureText: _failure, work: (m) async {
        m.stage(_t('bkmComparing'), 0.05);
        final copy = item.device != null
            ? await c.restoreDeviceFile(space, item.device!, onProgress: (_, d) => m.progress(0.05 + d * 0.6))
            : await c.rebuild(space, item.cloud!, onProgress: (_, d) => m.progress(0.05 + d * 0.6));
        m.stage(_t('bkmComparing'), 0.7);
        return withBusinessCopy(
          copyPath: copy.path,
          dbKeyHex: space.dbKeyHex,
          access: scope,
          run: (copyStore, branches) =>
              BackupMerge.preview(copy: copyStore, live: live, scopeOf: scopes, branches: branches),
        );
      });
    } catch (_) {
      // shown by the motion
    } finally {
      if (mounted) setState(() => _busy = false);
    }
    if (plan == null || !mounted) return;
    final add = await showModalBottomSheet<bool>(
      context: context,
      isScrollControlled: true,
      backgroundColor: AppColors.background,
      shape: const RoundedRectangleBorder(borderRadius: BorderRadius.vertical(top: Radius.circular(24))),
      builder: (_) => _MergeSheet(plan: plan!),
    );
    if (add != true || !mounted) return;
    final actor = _box.read(currentUserProvider)?.id;
    _denied = null;
    setState(() => _busy = true);
    try {
      final n = await OperationMotion.run(context, kind: MotionKind.deviceRestore, doneText: _t('bkmAdded'), failureText: _failure,
          work: (m) async {
        m.stage(_t('bkmAdding'), 0.2);
        return BackupMerge.applyParties(
          plan: plan!,
          live: live,
          scopeOf: scopes,
          allowed: () {
            _denied = backupAccountDenial(_box.read, scope, actor: actor);
            return _denied == null;
          },
        );
      });
      _box.read(branchEpochProvider.notifier).state++;
      _snack(_t('bkmAddedN', {'n': '$n'}));
    } catch (_) {
      // shown by the motion
    } finally {
      if (mounted) setState(() => _busy = false);
      await _load();
    }
  }

  /// The Business Sara conversation from the backup: messages not here yet
  /// are added (never twice), in their order.
  Future<void> _restoreSara(Object? saved) async {
    final user = _box.read(currentUserProvider)?.id;
    if (user == null || saved is! List || saved.isEmpty) return;
    try {
      final key = '${user}_business';
      final now = await ChatPersistence.instance.loadMessages(key);
      final seen = {for (final m in now) jsonEncode(m.toJson())};
      final back = [
        for (final raw in saved)
          if (raw is Map && !seen.contains(jsonEncode(raw))) ChatPersistMessage.fromJson(Map<String, dynamic>.from(raw)),
      ];
      if (back.isEmpty) return;
      await ChatPersistence.instance.saveMessages(key, [...back, ...now]);
    } catch (_) {}
  }

  /// An older branch file (.fyonabiz): the business's own key first; a file
  /// made with a written recovery code asks for it once.
  Future<void> _restoreLegacyFile(DeviceBackupFile f, BusinessBackupProgress onProgress) async {
    final local = _box.read(localBusinessBackupsProvider);
    final scope = backupBusinessScope(_box.read);
    if (local == null || scope == null) throw const BackupRestoreFailure('apply_failed');
    final account = await _box.read(accountBackupKeysProvider).business(scope.workspace.organizationId);
    final tmp = File('${Directory.systemTemp.path}/fyona-legacy-${DateTime.now().microsecondsSinceEpoch}');
    try {
      await DeviceBackupFolder.copyTo(f, tmp);
      Future<void> attempt(BusinessBackupCode code) =>
          local.restoreStream(tmp.openRead(), code, size: f.size, onProgress: onProgress);
      try {
        if (account == null) throw const BusinessBackupRejected(BusinessBackupProblem.invalidArchive);
        await attempt(BusinessBackupCode.forAccount(await account.extractBytes()));
      } on BusinessBackupRejected catch (e) {
        if (e.problem != BusinessBackupProblem.invalidArchive || !mounted) rethrow;
        final code = await showDialog<BusinessBackupCode>(context: context, builder: (_) => const _LegacyCodeDialog());
        if (code == null) throw const BackupRestoreFailure('key_needed');
        await attempt(code);
      }
    } finally {
      if (await tmp.exists()) await tmp.delete();
    }
  }

  bool get _owner {
    if (_personal) return true;
    final scope = ref.watch(businessLocalLedgerScopeProvider);
    return scope != null && !scope.member;
  }

  void _openExport() => _personal ? _openPersonalExport() : showFeatureIntro(
        context,
        title: _t('axTitle'),
        icon: Icons.ios_share_rounded,
        colors: _brand,
        scenes: [
          IntroScene(const [Icons.event_rounded], _t('axIntro1')),
          IntroScene(const [Icons.account_balance_wallet_rounded, Icons.all_inbox_rounded, Icons.checklist_rounded], _t('axIntro2')),
          IntroScene(const [Icons.table_view_rounded, Icons.ios_share_rounded], _t('axIntro3')),
        ],
        points: [
          (Icons.account_balance_wallet_rounded, _t('axPoint1')),
          (Icons.checklist_rounded, _t('axPoint2')),
          (Icons.table_view_rounded, _t('axPoint3')),
        ],
        start: _t('axStart'),
        onStart: () => Navigator.of(context).push(MaterialPageRoute<void>(builder: (_) => const AccountingExportPage())),
      );

  /// The whole Personal section in one Excel file, then the share sheet.
  void _openPersonalExport() => showFeatureIntro(
        context,
        title: _t('pxTitle'),
        icon: Icons.ios_share_rounded,
        colors: _brand,
        scenes: [
          IntroScene(const [Icons.account_balance_rounded, Icons.receipt_long_rounded], _t('pxIntro1')),
          IntroScene(const [Icons.table_view_rounded, Icons.ios_share_rounded], _t('pxIntro2')),
        ],
        points: [
          (Icons.all_inbox_rounded, _t('pxPoint1')),
          (Icons.table_view_rounded, _t('axPoint3')),
        ],
        start: _t('axStart'),
        onStart: _runPersonalExport,
      );

  Future<void> _runPersonalExport() async {
    if (_busy) return;
    setState(() => _busy = true);
    File? out;
    try {
      await OperationMotion.run(context, kind: MotionKind.backup, doneText: _t('pxDone'), failureText: (e) =>
          e is PersonalExportEmpty ? _t('pxEmpty') : _failure(e), work: (m) async {
        m.stage(_t('pxStage'), 0.2);
        final tmp = await Directory.systemTemp.createTemp('fyona-px');
        final now = DateTime.now();
        final name = 'FYONA-Personal-${now.year}-${now.month.toString().padLeft(2, '0')}-${now.day.toString().padLeft(2, '0')}.xlsx';
        final r = await exportPersonalData(
          arabic: Localizations.localeOf(context).languageCode == 'ar',
          work: Directory('${tmp.path}/work'),
          into: File('${tmp.path}/$name'),
          appVersion: AppConfig.appVersion,
        );
        out = r.file;
        m.progress(1);
      });
      final f = out;
      if (f != null && mounted) {
        await Share.shareXFiles([XFile(f.path, mimeType: 'application/vnd.openxmlformats-officedocument.spreadsheetml.sheet')]);
      }
    } catch (_) {
      // shown by the motion
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  void _openImport() => showFeatureIntro(
        context,
        title: _t('siTitle'),
        icon: Icons.move_to_inbox_rounded,
        colors: _brand,
        scenes: [
          IntroScene(const [Icons.upload_file_rounded, Icons.storefront_rounded], _t('si3Intro1')),
          IntroScene(const [Icons.table_chart_rounded, Icons.face_rounded], _t('si3Intro2'), saraAt: 1),
          IntroScene(const [Icons.edit_note_rounded, Icons.fact_check_rounded], _t('si3Intro3')),
          IntroScene(const [Icons.fingerprint_rounded, Icons.verified_rounded], _t('siIntro4')),
        ],
        points: [
          (Icons.inventory_2_rounded, _t('si3Point1')),
          (Icons.shield_rounded, _t('si3Point2')),
        ],
        start: _t('siStart'),
        onStart: () => openSmartImport(context),
      );

  String _when(int? ms) {
    if (ms == null) return _t('bkhNever');
    final d = DateTime.fromMillisecondsSinceEpoch(ms).toLocal();
    return backupWhen(d, context: context);
  }

  @override
  Widget build(BuildContext context) {
    if (_loading) return const Center(child: CircularProgressIndicator());
    final s = _status;
    final on = _autoShown ?? s?.enabled == true;
    return RefreshIndicator(
      onRefresh: _load,
      child: ListView(padding: const EdgeInsets.fromLTRB(16, 14, 16, 32), children: [
        _Hero(
          lastDevice: _when(s?.lastOkAt),
          lastCloud: s?.cloud == true ? _when(s?.cloudOkAt) : null,
          problem: s?.lastError != null || (s?.cloud == true && s?.cloudError != null),
        ),
        if (_media.up > 0 || _media.down > 0)
          Padding(
            padding: const EdgeInsets.only(top: 10),
            child: Container(
              key: const Key('bkh-media-status'),
              padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 9),
              decoration: BoxDecoration(
                  color: const Color(0xFF1E5AA8).withValues(alpha: .08), borderRadius: BorderRadius.circular(14)),
              child: Row(children: [
                const Icon(Icons.photo_library_rounded, size: 19, color: Color(0xFF1E5AA8)),
                const SizedBox(width: 8),
                Expanded(
                  child: Text(
                      _media.down > 0 ? _t('bkhMediaDown', {'n': '${_media.down}'}) : _t('bkhMediaUp', {'n': '${_media.up}'}),
                      style: const TextStyle(fontFamily: _font, fontSize: 12.5, fontWeight: FontWeight.w700, color: Color(0xFF1E5AA8), height: 1.45)),
                ),
              ]),
            ),
          ),
        const SizedBox(height: 14),
        SizedBox(
          height: 56,
          child: FilledButton.icon(
            key: const Key('bkh-now'),
            style: FilledButton.styleFrom(shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(18))),
            onPressed: _busy || _space == null ? null : _backupNow,
            icon: const Icon(Icons.shield_moon_outlined),
            label: Text(_t('bkhNow'), style: const TextStyle(fontFamily: _font, fontSize: 16, fontWeight: FontWeight.w800)),
          ),
        ),
        const SizedBox(height: 10),
        SizedBox(
          height: 54,
          child: OutlinedButton.icon(
            key: const Key('bkh-new-copy'),
            // Cairo's letters are tall: room above and below the label.
            style: OutlinedButton.styleFrom(
              foregroundColor: AppColors.primary,
              side: const BorderSide(color: AppColors.primary),
              padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 4),
              tapTargetSize: MaterialTapTargetSize.shrinkWrap,
              shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(16)),
            ),
            onPressed: _busy || _space == null ? null : _newCopy,
            icon: const Icon(Icons.add_circle_outline_rounded),
            label: Text(_t('bkhNewCopy'),
                maxLines: 1, style: const TextStyle(fontFamily: _font, fontSize: 14.5, fontWeight: FontWeight.w800, height: 1.35)),
          ),
        ),
        const SizedBox(height: 14),
        // The two ways to restore, side by side as squares, each in its
        // own colour (as the screen was before; owner, 28-11).
        Row(children: [
          Expanded(
            child: _Square(
              key: const Key('bkh-device'),
              icon: Icons.phone_android_rounded,
              title: _t('bkhFromDevice'),
              color: const Color(0xFF9E1B32),
              onTap: _busy ? null : _restoreFromDevice,
            ),
          ),
          const SizedBox(width: 12),
          Expanded(
            child: _Square(
              key: const Key('bkh-cloud'),
              icon: Icons.cloud_download_rounded,
              title: _t('bkhFromCloud'),
              color: const Color(0xFF1E5AA8),
              onTap: _busy ? null : _restoreFromCloud,
            ),
          ),
        ]),
        const SizedBox(height: 12),
        Material(
          // The switch paints its ink on this Material (a coloured box
          // around it hid the tap feedback).
          color: AppColors.surface,
          clipBehavior: Clip.antiAlias,
          shape: RoundedRectangleBorder(
            borderRadius: BorderRadius.circular(16),
            side: BorderSide(color: AppColors.border),
          ),
          child: SwitchListTile.adaptive(
            key: const Key('bkh-auto'),
            value: on,
            onChanged: _space == null ? null : _toggleAuto,
            title: Text(_t('bkhAuto'), style: const TextStyle(fontFamily: _font, fontWeight: FontWeight.w700)),
            subtitle: Text(_t('bkhAutoHint'), style: const TextStyle(fontFamily: _font, fontSize: 12)),
          ),
        ),
        if (_owner) ...[
          const SizedBox(height: 18),
          Padding(
            padding: const EdgeInsetsDirectional.only(start: 4, bottom: 8),
            child: Text(_t('bkhMoveData'),
                style: TextStyle(fontFamily: _font, fontSize: 13, fontWeight: FontWeight.w800, color: AppColors.textSecondary)),
          ),
          // Small squares, each with a moving icon that says what it does.
          Row(children: [
            Expanded(
              child: _MoveSquare(
                key: const Key('bkh-export'),
                title: _t('bkhExportBtn'),
                color: const Color(0xFF0F766E),
                export: true,
                onTap: _busy ? null : _openExport,
              ),
            ),
            if (!_personal) ...[
            const SizedBox(width: 12),
            Expanded(
              child: _MoveSquare(
                key: const Key('bkh-import'),
                title: _t('siTitle'),
                color: const Color(0xFF9E1B32),
                export: false,
                onTap: _busy ? null : _openImport,
              ),
            ),
            ],
          ]),
        ],
      ]),
    );
  }
}

/// FYONA's brand red (the explainers of export and import).
const _brand = [Color(0xFF9E1B32), Color(0xFF6B0E22)];

class _Hero extends StatelessWidget {
  const _Hero({required this.lastDevice, required this.problem, this.lastCloud});
  final String lastDevice;
  final String? lastCloud;
  final bool problem;
  @override
  Widget build(BuildContext context) => Container(
        padding: const EdgeInsets.all(18),
        decoration: BoxDecoration(
          borderRadius: BorderRadius.circular(22),
          gradient: const LinearGradient(colors: [Color(0xFF9E1B32), Color(0xFF6B0E22)]),
          boxShadow: [BoxShadow(color: const Color(0xFF9E1B32).withValues(alpha: .18), blurRadius: 14, offset: const Offset(0, 6))],
        ),
        child: Row(children: [
          Container(
            width: 54,
            height: 54,
            decoration: BoxDecoration(color: Colors.white.withValues(alpha: .14), borderRadius: BorderRadius.circular(16)),
            child: Icon(problem ? Icons.gpp_maybe_rounded : Icons.verified_user_rounded, color: Colors.white, size: 30),
          ),
          const SizedBox(width: 14),
          Expanded(
            child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
              Text(_t('bkhLast'), style: TextStyle(fontFamily: _font, fontSize: 12, color: Colors.white.withValues(alpha: .8))),
              const SizedBox(height: 2),
              Row(children: [
                const Icon(Icons.phone_android_rounded, size: 15, color: Colors.white),
                const SizedBox(width: 6),
                Flexible(child: Text(lastDevice, maxLines: 1, overflow: TextOverflow.ellipsis, style: const TextStyle(fontFamily: _font, fontSize: 14, fontWeight: FontWeight.w800, color: Colors.white))),
              ]),
              if (lastCloud != null)
                Row(children: [
                  const Icon(Icons.cloud_done_rounded, size: 15, color: Colors.white),
                  const SizedBox(width: 6),
                  Flexible(child: Text(lastCloud!, maxLines: 1, overflow: TextOverflow.ellipsis, style: const TextStyle(fontFamily: _font, fontSize: 14, fontWeight: FontWeight.w800, color: Colors.white))),
                ]),
            ]),
          ),
        ]),
      );
}

/// Keep copies in this place, or pause them (the other place goes on).
class _PlaceSwitch extends StatefulWidget {
  const _PlaceSwitch({super.key, required this.title, required this.value, required this.onChanged});
  final String title;
  final bool value;
  final Future<void> Function(bool) onChanged;
  @override
  State<_PlaceSwitch> createState() => _PlaceSwitchState();
}

class _PlaceSwitchState extends State<_PlaceSwitch> {
  late bool _on = widget.value;
  @override
  Widget build(BuildContext context) => Material(
        color: AppColors.surface,
        clipBehavior: Clip.antiAlias,
        shape: RoundedRectangleBorder(
          borderRadius: BorderRadius.circular(14),
          side: BorderSide(color: AppColors.border),
        ),
        child: SwitchListTile.adaptive(
          dense: true,
          value: _on,
          title: Text(widget.title, style: const TextStyle(fontFamily: _font, fontWeight: FontWeight.w700, fontSize: 13.5)),
          subtitle: Text(_on ? _t('bkhPlaceOn') : _t('bkhPlacePaused'),
              style: TextStyle(fontFamily: _font, fontSize: 12, color: _on ? const Color(0xFF2E7D32) : const Color(0xFFB45309))),
          onChanged: (v) async {
            setState(() => _on = v);
            await widget.onChanged(v);
          },
        ),
      );
}

/// A way to restore: a square in its own colour.
class _Square extends StatelessWidget {
  const _Square({super.key, required this.icon, required this.title, required this.color, this.onTap});
  final IconData icon;
  final String title;
  final Color color;
  final VoidCallback? onTap;
  @override
  Widget build(BuildContext context) => Opacity(
        opacity: onTap == null ? .55 : 1,
        child: Material(
          color: color.withValues(alpha: .07),
          borderRadius: BorderRadius.circular(20),
          child: InkWell(
            borderRadius: BorderRadius.circular(20),
            onTap: onTap,
            child: Container(
              height: 122,
              padding: const EdgeInsets.all(12),
              decoration: BoxDecoration(
                borderRadius: BorderRadius.circular(20),
                border: Border.all(color: color.withValues(alpha: .28)),
              ),
              child: Column(mainAxisAlignment: MainAxisAlignment.center, children: [
                Container(
                  width: 50,
                  height: 50,
                  decoration: BoxDecoration(
                    gradient: LinearGradient(colors: [color, Color.lerp(color, Colors.black, .25)!]),
                    shape: BoxShape.circle,
                    boxShadow: [BoxShadow(color: color.withValues(alpha: .3), blurRadius: 12, offset: const Offset(0, 5))],
                  ),
                  child: Icon(icon, color: Colors.white, size: 25),
                ),
                const SizedBox(height: 10),
                Text(title,
                    textAlign: TextAlign.center,
                    maxLines: 2,
                    style: TextStyle(fontFamily: _font, fontSize: 13.5, fontWeight: FontWeight.w800, color: color, height: 1.3)),
              ]),
            ),
          ),
        ),
      );
}

/// Export / smart import: a small square whose icon moves — a sheet of
/// data leaving its box (export), rows of data dropping into the tray
/// (import). No Sara here: she has her own place inside the import.
class _MoveSquare extends StatefulWidget {
  const _MoveSquare({super.key, required this.title, required this.color, required this.export, this.onTap});
  final String title;
  final Color color;
  final bool export;
  final VoidCallback? onTap;
  @override
  State<_MoveSquare> createState() => _MoveSquareState();
}

class _MoveSquareState extends State<_MoveSquare> with SingleTickerProviderStateMixin {
  late final _c = AnimationController(vsync: this, duration: const Duration(milliseconds: 2200));

  @override
  void initState() {
    super.initState();
    // Widget tests wait for the screen to settle: the icon moves in the
    // app only.
    if (!_inTest) _c.repeat();
  }

  static bool get _inTest => WidgetsBinding.instance.runtimeType.toString().contains('TestWidgetsFlutterBinding');

  @override
  void dispose() {
    _c.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final c = widget.color;
    return Opacity(
      opacity: widget.onTap == null ? .55 : 1,
      child: Material(
        color: AppColors.surface,
        borderRadius: BorderRadius.circular(18),
        child: InkWell(
          borderRadius: BorderRadius.circular(18),
          onTap: widget.onTap,
          child: Container(
            height: 104,
            padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 10),
            decoration: BoxDecoration(
              borderRadius: BorderRadius.circular(18),
              border: Border.all(color: c.withValues(alpha: .25)),
            ),
            child: Column(mainAxisAlignment: MainAxisAlignment.center, children: [
              SizedBox(
                width: 54,
                height: 46,
                child: AnimatedBuilder(
                  animation: _c,
                  builder: (_, _) => CustomPaint(painter: _MovePainter(t: _c.value, color: c, export: widget.export)),
                ),
              ),
              const SizedBox(height: 8),
              Text(widget.title,
                  textAlign: TextAlign.center,
                  maxLines: 2,
                  overflow: TextOverflow.ellipsis,
                  style: TextStyle(fontFamily: _font, fontSize: 12.5, fontWeight: FontWeight.w800, color: c, height: 1.25)),
            ]),
          ),
        ),
      ),
    );
  }
}

/// Export: a data sheet rises out of an open box and flies off with an
/// arrow. Import: three rows of data drop one after another into a tray.
class _MovePainter extends CustomPainter {
  _MovePainter({required this.t, required this.color, required this.export});
  final double t;
  final Color color;
  final bool export;

  @override
  void paint(Canvas canvas, Size size) {
    final w = size.width, h = size.height;
    final stroke = Paint()
      ..color = color
      ..style = PaintingStyle.stroke
      ..strokeWidth = 2.6
      ..strokeCap = StrokeCap.round
      ..strokeJoin = StrokeJoin.round;
    final soft = Paint()..color = color.withValues(alpha: .14);
    // The tray / box at the bottom.
    final tray = Path()
      ..moveTo(w * .12, h * .58)
      ..lineTo(w * .12, h * .92)
      ..lineTo(w * .88, h * .92)
      ..lineTo(w * .88, h * .58);
    canvas.drawRRect(RRect.fromLTRBR(w * .12, h * .58, w * .88, h * .92, const Radius.circular(4)), soft);
    canvas.drawPath(tray, stroke);
    if (export) {
      // The sheet rises, then lifts away with the arrow, then a new one.
      final p = Curves.easeInOut.transform((t * 1.25).clamp(0.0, 1.0));
      final y = h * .62 - p * h * .55;
      final x = w * .5 + (p > .6 ? (p - .6) * w * .5 : 0);
      final fade = p > .75 ? 1 - (p - .75) / .25 : 1.0;
      final sheet = RRect.fromLTRBR(x - w * .17, y - h * .2, x + w * .17, y + h * .22, const Radius.circular(3));
      canvas.save();
      canvas.clipRect(Rect.fromLTRB(0, 0, w, h * .9));
      canvas.drawRRect(sheet, Paint()..color = Colors.white.withValues(alpha: fade));
      canvas.drawRRect(sheet, Paint()
        ..color = color.withValues(alpha: fade)
        ..style = PaintingStyle.stroke
        ..strokeWidth = 2);
      for (var i = 0; i < 3; i++) {
        final ly = y - h * .1 + i * h * .1;
        canvas.drawLine(Offset(x - w * .1, ly), Offset(x + w * (i == 2 ? .03 : .1), ly),
            Paint()
              ..color = color.withValues(alpha: .6 * fade)
              ..strokeWidth = 1.8
              ..strokeCap = StrokeCap.round);
      }
      canvas.restore();
      // The arrow: up and out.
      final a = Curves.easeOut.transform(((t - .35) * 2).clamp(0.0, 1.0));
      if (a > 0 && a < 1) {
        final o = Offset(w * .78, h * .42 - a * h * .3);
        final arrow = Paint()
          ..color = color.withValues(alpha: 1 - a * .8)
          ..style = PaintingStyle.stroke
          ..strokeWidth = 2.6
          ..strokeCap = StrokeCap.round;
        canvas.drawLine(o.translate(0, h * .2), o, arrow);
        canvas.drawLine(o, o.translate(-w * .07, h * .08), arrow);
        canvas.drawLine(o, o.translate(w * .07, h * .08), arrow);
      }
    } else {
      // Rows of data fall into the tray, one after another.
      for (var i = 0; i < 3; i++) {
        final k = ((t - i * .18) * 1.6).clamp(0.0, 1.0);
        if (k <= 0) continue;
        final p = Curves.easeIn.transform(k);
        final target = h * (.84 - i * .09);
        final y = -h * .1 + p * (target + h * .1);
        final fade = t > .9 ? (1 - (t - .9) / .1) : 1.0;
        final rw = w * (.5 - i * .06);
        canvas.drawRRect(
            RRect.fromLTRBR(w * .5 - rw / 2, y - h * .035, w * .5 + rw / 2, y + h * .035, const Radius.circular(3)),
            Paint()..color = color.withValues(alpha: (.55 + i * .15) * fade));
      }
      // The arrow pointing in.
      final bob = (t * 2 % 1) < .5 ? (t * 2 % 1) * 2 : 2 - (t * 2 % 1) * 2;
      final lip = h * .58 + bob * h * .02;
      final arrow = Paint()
        ..color = color
        ..style = PaintingStyle.stroke
        ..strokeWidth = 2.6
        ..strokeCap = StrokeCap.round;
      canvas.drawLine(Offset(w * .12, lip), Offset(w * .3, lip), arrow);
      canvas.drawLine(Offset(w * .7, lip), Offset(w * .88, lip), arrow);
    }
  }

  @override
  bool shouldRepaint(_MovePainter o) => o.t != t || o.color != color;
}

class _LegacyCodeDialog extends StatefulWidget {
  const _LegacyCodeDialog();
  @override
  State<_LegacyCodeDialog> createState() => _LegacyCodeDialogState();
}

class _LegacyCodeDialogState extends State<_LegacyCodeDialog> {
  final _c = TextEditingController();
  bool _bad = false;
  @override
  void dispose() {
    _c.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) => AlertDialog(
        title: Text(_t('bkhLegacyTitle'), style: const TextStyle(fontFamily: _font)),
        content: TextField(
          controller: _c,
          textDirection: TextDirection.ltr,
          decoration: InputDecoration(labelText: _t('bkhLegacyLabel'), errorText: _bad ? _t('bk2Err_wrong_code') : null),
        ),
        actions: [
          TextButton(onPressed: () => Navigator.pop(context), child: Text(_t('cancel'))),
          FilledButton(
            onPressed: () {
              try {
                Navigator.pop(context, BusinessBackupCode.parse(_c.text));
              } on BusinessBackupRejected {
                setState(() => _bad = true);
              }
            },
            child: Text(_t('bk2Continue')),
          ),
        ],
      );
}

/// What the backup has against this account, kind by kind; only the
/// missing customers and suppliers can be added (nothing else is written).
class _MergeSheet extends StatelessWidget {
  const _MergeSheet({required this.plan});
  final MergePlan plan;

  @override
  Widget build(BuildContext context) {
    final rows = [
      for (final c in BackupMerge.categories)
        if (plan.total(c.key).total > 0) (c, plan.total(c.key)),
    ];
    return SafeArea(
      child: ConstrainedBox(
        constraints: BoxConstraints(maxHeight: MediaQuery.of(context).size.height * .85),
        child: Column(mainAxisSize: MainAxisSize.min, crossAxisAlignment: CrossAxisAlignment.stretch, children: [
          const SizedBox(height: 10),
          Center(
            child: Container(
                width: 42, height: 4, decoration: BoxDecoration(color: AppColors.border, borderRadius: BorderRadius.circular(2))),
          ),
          Padding(
            padding: const EdgeInsets.fromLTRB(18, 12, 18, 4),
            child: Text(_t('bkmTitle'), style: const TextStyle(fontFamily: _font, fontSize: 16, fontWeight: FontWeight.w800)),
          ),
          Padding(
            padding: const EdgeInsets.fromLTRB(18, 0, 18, 8),
            child: Text(_t('bkmLegend'), style: TextStyle(fontFamily: _font, fontSize: 12, color: AppColors.textSecondary, height: 1.5)),
          ),
          Flexible(
            child: ListView(shrinkWrap: true, padding: const EdgeInsets.fromLTRB(14, 0, 14, 8), children: [
              if (rows.isEmpty)
                Padding(
                  padding: const EdgeInsets.all(20),
                  child: Text(_t('bkmNothing'), textAlign: TextAlign.center, style: const TextStyle(fontFamily: _font)),
                ),
              for (final (c, n) in rows)
                Container(
                  key: Key('bkm-row-${c.key}'),
                  margin: const EdgeInsets.only(bottom: 8),
                  padding: const EdgeInsets.fromLTRB(12, 10, 12, 10),
                  decoration: BoxDecoration(
                    color: AppColors.surface,
                    borderRadius: BorderRadius.circular(14),
                    border: Border.all(color: c.writable && n.missing > 0 ? AppColors.primary : AppColors.border),
                  ),
                  child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
                    Text(_t('bkmCat_${c.key}'), style: const TextStyle(fontFamily: _font, fontSize: 14, fontWeight: FontWeight.w800)),
                    const SizedBox(height: 4),
                    Wrap(spacing: 6, runSpacing: 4, children: [
                      if (n.missing > 0)
                        _MergeChip(
                            c.writable ? _t('bkmWillAdd', {'n': '${n.missing}'}) : _t('bkmMissingKept', {'n': '${n.missing}'}),
                            c.writable ? const Color(0xFF2E7D32) : const Color(0xFFB7791F)),
                      if (n.present > 0) _MergeChip(_t('bkmPresent', {'n': '${n.present}'}), const Color(0xFF546E7A)),
                      if (n.review > 0) _MergeChip(_t('bkmReview', {'n': '${n.review}'}), const Color(0xFFC62828)),
                      if (n.deletedHere > 0) _MergeChip(_t('bkmDeletedHere', {'n': '${n.deletedHere}'}), const Color(0xFF546E7A)),
                    ]),
                  ]),
                ),
              if (plan.financialMissing > 0)
                Container(
                  key: const Key('bkm-financial-note'),
                  padding: const EdgeInsets.all(12),
                  decoration: BoxDecoration(
                    color: const Color(0xFFFFF4E0),
                    borderRadius: BorderRadius.circular(14),
                    border: Border.all(color: const Color(0xFFF0C36D)),
                  ),
                  child: Text(_t('bkmFinancialNote'), style: const TextStyle(fontFamily: _font, fontSize: 12.5, height: 1.6)),
                ),
            ]),
          ),
          Padding(
            padding: const EdgeInsets.fromLTRB(16, 4, 16, 14),
            child: SizedBox(
              height: 52,
              child: FilledButton.icon(
                key: const Key('bkm-add'),
                onPressed: plan.addable > 0 ? () => Navigator.pop(context, true) : null,
                icon: const Icon(Icons.person_add_alt_1_rounded),
                label: Text(
                  plan.addable > 0 ? _t('bkmAddParties', {'n': '${plan.addable}'}) : _t('bkmNothingToAdd'),
                  style: const TextStyle(fontFamily: _font, fontWeight: FontWeight.w800),
                ),
              ),
            ),
          ),
        ]),
      ),
    );
  }
}

class _MergeChip extends StatelessWidget {
  const _MergeChip(this.text, this.color);
  final String text;
  final Color color;
  @override
  Widget build(BuildContext context) => Container(
        padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 3),
        decoration: BoxDecoration(color: color.withValues(alpha: .10), borderRadius: BorderRadius.circular(20)),
        child: Text(text, style: TextStyle(fontFamily: _font, fontSize: 11.5, fontWeight: FontWeight.w700, color: color)),
      );
}
