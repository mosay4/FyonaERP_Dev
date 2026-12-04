import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:go_router/go_router.dart';

import '../../../../core/theme/app_colors.dart';
import '../auth2_api.dart';
import '../auth2_models.dart';
import '../auth2_service.dart';
import '../auth2_strings.dart';
import 'approval_dialog.dart' show formatApprovalTime;

/// Settings → Trusted devices: primary badge, trusted state, last seen,
/// current device; rename, revoke (confirm), make primary (from the primary
/// only) and «I lost my primary device» (48 h pending claim, cancellable).
class DevicesPage extends ConsumerStatefulWidget {
  const DevicesPage({super.key});

  @override
  ConsumerState<DevicesPage> createState() => _DevicesPageState();
}

class _DevicesPageState extends ConsumerState<DevicesPage> {
  List<TrustedDevice>? _devices;
  String? _error;
  bool _busy = false;

  Auth2Api get _api => ref.read(auth2ApiProvider);

  @override
  void initState() {
    super.initState();
    _load();
  }

  Future<void> _load() async {
    try {
      final list = await ref.read(auth2ServiceProvider).devices();
      list.sort((a, b) {
        if (a.isPrimary != b.isPrimary) return a.isPrimary ? -1 : 1;
        if (a.current != b.current) return a.current ? -1 : 1;
        final la = a.lastSeen ?? DateTime(2000);
        final lb = b.lastSeen ?? DateTime(2000);
        return lb.compareTo(la);
      });
      if (!mounted) return;
      setState(() {
        _devices = list;
        _error = null;
      });
    } catch (e) {
      if (!mounted) return;
      setState(() => _error = auth2ErrorTextOf(context, e));
    }
  }

  void _snack(String text, {bool ok = true}) {
    ScaffoldMessenger.of(context).showSnackBar(SnackBar(
      content: Text(text, style: const TextStyle(fontFamily: 'Cairo')),
      backgroundColor: ok ? AppColors.success : AppColors.danger,
    ));
  }

  Future<void> _run(Future<void> Function() action) async {
    if (_busy) return;
    setState(() => _busy = true);
    try {
      await action();
      await _load();
    } catch (e) {
      if (mounted) _snack(auth2ErrorTextOf(context, e), ok: false);
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  Future<bool> _confirm(String title, String body, {bool danger = false}) async {
    final ok = await showDialog<bool>(
      context: context,
      builder: (ctx) => AlertDialog(
        backgroundColor: AppColors.surface,
        title: Text(title,
            style: const TextStyle(fontFamily: 'Cairo', fontWeight: FontWeight.w800)),
        content: Text(body, style: const TextStyle(fontFamily: 'Cairo', height: 1.5)),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(ctx, false),
            child: Text(a2(ctx, 'cancel'), style: const TextStyle(fontFamily: 'Cairo')),
          ),
          FilledButton(
            key: const Key('confirm_ok'),
            style: FilledButton.styleFrom(
                backgroundColor: danger ? AppColors.danger : AppColors.primary),
            onPressed: () => Navigator.pop(ctx, true),
            child: Text(a2(ctx, 'confirm'), style: const TextStyle(fontFamily: 'Cairo')),
          ),
        ],
      ),
    );
    return ok == true;
  }

  String _label(TrustedDevice d) {
    if (d.name.isNotEmpty) return d.name;
    return d.model.isNotEmpty ? d.model : d.os;
  }

  Future<void> _rename(TrustedDevice d) async {
    final name = await showDialog<String>(
      context: context,
      builder: (_) => _RenameDialog(initial: d.name),
    );
    if (name == null || name.isEmpty || name == d.name) return;
    await _run(() => _api.renameDevice(d.deviceId, name));
  }

  Future<void> _revoke(TrustedDevice d) async {
    final ok = await _confirm(
      a2(context, 'deviceRevokeTitle'),
      a2(context, 'deviceRevokeBody', {'device': _label(d)}),
      danger: true,
    );
    if (!ok) return;
    await _run(() => _api.revokeDevice(d.deviceId));
  }

  Future<void> _makePrimary(TrustedDevice d) async {
    final ok = await _confirm(
      a2(context, 'deviceMakePrimaryTitle'),
      a2(context, 'deviceMakePrimaryBody', {'device': _label(d)}),
    );
    if (!ok) return;
    await _run(() => ref.read(auth2ServiceProvider).makePrimary(d.deviceId));
  }

  Future<void> _claim() async {
    final ok = await _confirm(a2(context, 'lostPrimaryTitle'), a2(context, 'lostPrimaryBody'));
    if (!ok) return;
    await _run(() async {
      await _api.claimPrimary();
    });
  }

  @override
  Widget build(BuildContext context) {
    final devices = _devices;
    final me = devices?.where((d) => d.current).firstOrNull;
    final iAmPrimary = me?.isPrimary ?? false;
    final claimer = devices?.where((d) => d.primaryClaimUntil != null && !d.isPrimary).firstOrNull;

    return Scaffold(
      backgroundColor: AppColors.background,
      appBar: AppBar(
        title: Text(a2(context, 'devicesTitle'),
            style: const TextStyle(fontFamily: 'Cairo', fontWeight: FontWeight.w700)),
        leading: BackButton(onPressed: () => context.canPop() ? context.pop() : null),
      ),
      body: AnimatedSwitcher(
        duration: const Duration(milliseconds: 220),
        child: devices == null
            ? (_error != null ? _errorState() : const Center(child: CircularProgressIndicator()))
            : RefreshIndicator(
                key: const Key('devices_list'),
                onRefresh: _load,
                child: ListView(
                  padding: const EdgeInsets.fromLTRB(16, 12, 16, 24),
                  children: [
                    _summary(devices, me),
                    const SizedBox(height: 14),
                    if (claimer != null)
                      _claimBanner(claimer, mine: claimer.current, iAmPrimary: iAmPrimary),
                    if (devices.isEmpty)
                      Padding(
                        padding: const EdgeInsets.all(24),
                        child: Center(child: Text(a2(context, 'devicesEmpty'))),
                      ),
                    for (final d in devices) _card(d, iAmPrimary: iAmPrimary),
                    if (me != null && !me.isPrimary && claimer == null) ...[
                      const SizedBox(height: 4),
                      OutlinedButton.icon(
                        key: const Key('lost_primary'),
                        onPressed: _busy ? null : _claim,
                        style: OutlinedButton.styleFrom(
                          minimumSize: const Size.fromHeight(46),
                          side: BorderSide(color: AppColors.border),
                          shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(12)),
                        ),
                        icon: const Icon(Icons.phonelink_erase_rounded),
                        label: Text(a2(context, 'lostPrimary'),
                            style: const TextStyle(fontFamily: 'Cairo', fontWeight: FontWeight.w700)),
                      ),
                    ],
                  ],
                ),
              ),
      ),
    );
  }

  /// A clear failure card: what happened, why, and one button to try again.
  Widget _errorState() {
    return Center(
      key: const Key('devices_error'),
      child: Padding(
        padding: const EdgeInsets.all(24),
        child: Container(
          padding: const EdgeInsets.fromLTRB(20, 24, 20, 18),
          decoration: BoxDecoration(
            color: AppColors.surface,
            borderRadius: BorderRadius.circular(18),
          ),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              Container(
                width: 64,
                height: 64,
                decoration: BoxDecoration(
                  color: AppColors.warning.withAlpha(28),
                  shape: BoxShape.circle,
                ),
                child: const Icon(Icons.shield_outlined, color: AppColors.warning, size: 32),
              ),
              const SizedBox(height: 14),
              Text(a2(context, 'devicesLoadTitle'),
                  textAlign: TextAlign.center,
                  style: TextStyle(
                      fontFamily: 'Cairo',
                      fontSize: 16,
                      fontWeight: FontWeight.w800,
                      color: AppColors.textPrimary)),
              const SizedBox(height: 6),
              Text(_error!,
                  textAlign: TextAlign.center,
                  style: TextStyle(
                      fontFamily: 'Cairo', fontSize: 13, height: 1.5, color: AppColors.textSecondary)),
              const SizedBox(height: 18),
              FilledButton.icon(
                key: const Key('devices_retry'),
                onPressed: () {
                  setState(() => _error = null);
                  _load();
                },
                style: FilledButton.styleFrom(
                  backgroundColor: AppColors.primary,
                  minimumSize: const Size(180, 46),
                  shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(12)),
                ),
                icon: const Icon(Icons.refresh_rounded, size: 18),
                label: Text(a2(context, 'retry'),
                    style: const TextStyle(fontFamily: 'Cairo', fontWeight: FontWeight.w700)),
              ),
            ],
          ),
        ),
      ),
    );
  }

  Widget _summary(List<TrustedDevice> devices, TrustedDevice? me) {
    final trusted = devices.where((d) => d.trusted).length;
    final waiting = me != null && !me.trusted;
    return Container(
      key: const Key('devices_summary'),
      padding: const EdgeInsets.all(14),
      decoration: BoxDecoration(
        color: AppColors.surface,
        borderRadius: BorderRadius.circular(16),
      ),
      child: Row(
        children: [
          Container(
            width: 44,
            height: 44,
            decoration: BoxDecoration(
              color: (waiting ? AppColors.warning : AppColors.primary).withAlpha(25),
              borderRadius: BorderRadius.circular(12),
            ),
            child: Icon(waiting ? Icons.hourglass_top_rounded : Icons.verified_user_rounded,
                color: waiting ? AppColors.warning : AppColors.primary, size: 22),
          ),
          const SizedBox(width: 12),
          Expanded(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Text(
                    trusted == 1
                        ? a2(context, 'devicesCountOne')
                        : a2(context, 'devicesCount', {'n': trusted}),
                    style: TextStyle(
                        fontFamily: 'Cairo',
                        fontSize: 14.5,
                        fontWeight: FontWeight.w800,
                        color: AppColors.textPrimary)),
                const SizedBox(height: 2),
                Text(a2(context, waiting ? 'devicesWaitingNote' : 'devicesNote'),
                    style: TextStyle(
                        fontFamily: 'Cairo',
                        fontSize: 11.5,
                        height: 1.45,
                        color: waiting ? AppColors.warning : AppColors.textTertiary)),
              ],
            ),
          ),
        ],
      ),
    );
  }

  Widget _claimBanner(TrustedDevice claimer, {required bool mine, required bool iAmPrimary}) {
    final until = claimer.primaryClaimUntil!;
    final text = mine
        ? a2(context, 'claimPending', {'t': formatApprovalTime(until)})
        : a2(context, 'claimOther', {'device': _label(claimer)});
    return Container(
      key: const Key('claim_banner'),
      margin: const EdgeInsets.only(bottom: 12),
      padding: const EdgeInsets.all(12),
      decoration: BoxDecoration(
        color: AppColors.warning.withAlpha(24),
        borderRadius: BorderRadius.circular(12),
      ),
      child: Row(
        children: [
          const Icon(Icons.hourglass_top_rounded, color: AppColors.warning, size: 20),
          const SizedBox(width: 8),
          Expanded(
            child: Text(text,
                style: const TextStyle(
                    fontFamily: 'Cairo', fontSize: 12.5, fontWeight: FontWeight.w700, color: AppColors.warning)),
          ),
          if (mine || iAmPrimary)
            TextButton(
              key: const Key('claim_cancel'),
              onPressed: _busy ? null : () => _run(_api.cancelClaimPrimary),
              child: Text(a2(context, 'claimCancel'), style: const TextStyle(fontFamily: 'Cairo')),
            ),
        ],
      ),
    );
  }

  Widget _badge(String text, Color color, {Key? key}) => Container(
        key: key,
        padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 1),
        decoration: BoxDecoration(
          color: color.withAlpha(28),
          borderRadius: BorderRadius.circular(20),
        ),
        child: Text(text,
            style: TextStyle(
                fontFamily: 'Cairo', fontSize: 10.5, fontWeight: FontWeight.w800, color: color)),
      );

  Widget _detail(IconData icon, String label, String value) => Padding(
        padding: const EdgeInsets.symmetric(vertical: 3),
        child: Row(
          children: [
            Icon(icon, size: 14, color: AppColors.textTertiary),
            const SizedBox(width: 6),
            Text(label,
                style: TextStyle(fontFamily: 'Cairo', fontSize: 11.5, color: AppColors.textTertiary)),
            const SizedBox(width: 8),
            Expanded(
              child: Text(value,
                  textAlign: TextAlign.end,
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: TextStyle(
                      fontFamily: 'Cairo',
                      fontSize: 12,
                      fontWeight: FontWeight.w600,
                      color: AppColors.textSecondary)),
            ),
          ],
        ),
      );

  Widget _action({
    required Key key,
    required IconData icon,
    required String label,
    required VoidCallback? onTap,
    Color? color,
  }) {
    final c = color ?? AppColors.textPrimary;
    return OutlinedButton.icon(
      key: key,
      onPressed: _busy ? null : onTap,
      icon: Icon(icon, size: 16),
      // The whole label always shows on one line: it shrinks, never cuts (owner, 04-12).
      label: FittedBox(
        fit: BoxFit.scaleDown,
        child: Text(label,
            maxLines: 1,
            softWrap: false,
            style: const TextStyle(fontFamily: 'Cairo', fontSize: 12, fontWeight: FontWeight.w700)),
      ),
      style: OutlinedButton.styleFrom(
        foregroundColor: c,
        minimumSize: const Size.fromHeight(40),
        padding: const EdgeInsets.symmetric(horizontal: 8),
        side: BorderSide(color: color == null ? AppColors.border : c.withAlpha(110)),
        shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(10)),
      ),
    );
  }

  Widget _card(TrustedDevice d, {required bool iAmPrimary}) {
    final system = [d.os, d.osVersion].where((s) => s.isNotEmpty).join(' ');
    final canMakePrimary = iAmPrimary && !d.isPrimary && d.trusted;
    final accent = d.isPrimary ? AppColors.primary : (d.trusted ? AppColors.success : AppColors.warning);
    final ios = d.os.toLowerCase().contains('ios');
    final actions = <Widget>[
      _action(
        key: Key('device_rename_${d.deviceId}'),
        icon: Icons.edit_outlined,
        label: a2(context, 'deviceRename'),
        onTap: () => _rename(d),
      ),
      if (canMakePrimary)
        _action(
          key: Key('device_primary_${d.deviceId}'),
          icon: Icons.star_outline_rounded,
          label: a2(context, 'deviceMakePrimary'),
          onTap: () => _makePrimary(d),
        ),
      if (!d.current && !d.isPrimary)
        _action(
          key: Key('device_revoke_${d.deviceId}'),
          icon: Icons.logout_rounded,
          label: a2(context, 'deviceRevoke'),
          color: AppColors.danger,
          onTap: () => _revoke(d),
        ),
    ];
    return Container(
      key: Key('device_${d.deviceId}'),
      margin: const EdgeInsets.only(bottom: 12),
      padding: const EdgeInsets.all(14),
      decoration: BoxDecoration(
        color: AppColors.surface,
        borderRadius: BorderRadius.circular(16),
        border: Border.all(
            color: d.current ? AppColors.primary.withAlpha(160) : AppColors.border.withAlpha(90),
            width: d.current ? 1.4 : 1),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Row(
            children: [
              Container(
                width: 46,
                height: 46,
                decoration: BoxDecoration(
                  color: accent.withAlpha(25),
                  borderRadius: BorderRadius.circular(13),
                ),
                child: Icon(ios ? Icons.phone_iphone_rounded : Icons.phone_android_rounded,
                    color: accent, size: 24),
              ),
              const SizedBox(width: 12),
              Expanded(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Text(_label(d),
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: TextStyle(
                            fontFamily: 'Cairo',
                            fontSize: 14.5,
                            fontWeight: FontWeight.w800,
                            color: AppColors.textPrimary)),
                    const SizedBox(height: 4),
                    Wrap(
                      spacing: 6,
                      runSpacing: 4,
                      children: [
                        if (d.isPrimary)
                          _badge(a2(context, 'devicePrimary'), AppColors.primary,
                              key: Key('badge_primary_${d.deviceId}')),
                        if (d.current)
                          _badge(a2(context, 'deviceCurrent'), AppColors.info,
                              key: Key('badge_current_${d.deviceId}')),
                        _badge(
                          a2(context, d.trusted ? 'deviceTrusted' : 'deviceUntrusted'),
                          d.trusted ? AppColors.success : AppColors.warning,
                        ),
                      ],
                    ),
                  ],
                ),
              ),
            ],
          ),
          const SizedBox(height: 12),
          Container(
            padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 6),
            decoration: BoxDecoration(
              color: AppColors.surfaceVariant.withAlpha(110),
              borderRadius: BorderRadius.circular(10),
            ),
            child: Column(
              children: [
                if (d.model.isNotEmpty)
                  _detail(Icons.smartphone_rounded, a2(context, 'deviceDetailModel'), d.model),
                if (system.isNotEmpty)
                  _detail(Icons.settings_suggest_outlined, a2(context, 'deviceDetailSystem'), system),
                if (d.appVersion.isNotEmpty)
                  _detail(Icons.apps_rounded, a2(context, 'deviceDetailApp'), d.appVersion),
                if (d.lastSeen != null)
                  _detail(Icons.access_time_rounded, a2(context, 'deviceDetailLastSeen'),
                      formatApprovalTime(d.lastSeen!)),
                if (d.trusted && d.createdAt != null)
                  _detail(Icons.verified_outlined, a2(context, 'deviceDetailSince'),
                      formatApprovalTime(d.createdAt!)),
              ],
            ),
          ),
          const SizedBox(height: 10),
          // Three actions do not fit one row on a phone: rename and make
          // primary share the first row, removal takes the full row below.
          if (actions.length > 2) ...[
            Row(
              children: [
                Expanded(child: actions[0]),
                const SizedBox(width: 8),
                Expanded(child: actions[1]),
              ],
            ),
            const SizedBox(height: 8),
          ],
          Row(
            children: [
              for (var i = actions.length > 2 ? 2 : 0; i < actions.length; i++) ...[
                if (i > (actions.length > 2 ? 2 : 0)) const SizedBox(width: 8),
                Expanded(child: actions[i]),
              ],
              if (d.isPrimary) ...[
                const SizedBox(width: 8),
                Expanded(
                  child: Container(
                    key: Key('device_protected_${d.deviceId}'),
                    height: 40,
                    alignment: Alignment.center,
                    decoration: BoxDecoration(
                      color: AppColors.primary.withAlpha(15),
                      borderRadius: BorderRadius.circular(10),
                    ),
                    child: Row(
                      mainAxisAlignment: MainAxisAlignment.center,
                      children: [
                        const Icon(Icons.verified_user_outlined, size: 15, color: AppColors.primary),
                        const SizedBox(width: 4),
                        Flexible(
                          child: Text(a2(context, 'deviceProtected'),
                              maxLines: 1,
                              overflow: TextOverflow.ellipsis,
                              style: const TextStyle(
                                  fontFamily: 'Cairo',
                                  fontSize: 12,
                                  fontWeight: FontWeight.w700,
                                  color: AppColors.primary)),
                        ),
                      ],
                    ),
                  ),
                ),
              ],
            ],
          ),
        ],
      ),
    );
  }
}

class _RenameDialog extends StatefulWidget {
  const _RenameDialog({required this.initial});
  final String initial;

  @override
  State<_RenameDialog> createState() => _RenameDialogState();
}

class _RenameDialogState extends State<_RenameDialog> {
  late final TextEditingController _ctrl = TextEditingController(text: widget.initial);

  @override
  void dispose() {
    _ctrl.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    return AlertDialog(
      backgroundColor: AppColors.surface,
      title: Text(a2(context, 'deviceRename'),
          style: const TextStyle(fontFamily: 'Cairo', fontWeight: FontWeight.w800)),
      content: TextField(
        key: const Key('rename_input'),
        controller: _ctrl,
        autofocus: true,
        maxLength: 40,
        decoration: InputDecoration(hintText: a2(context, 'deviceNameHint')),
      ),
      actions: [
        TextButton(
          onPressed: () => Navigator.pop(context),
          child: Text(a2(context, 'cancel'), style: const TextStyle(fontFamily: 'Cairo')),
        ),
        FilledButton(
          key: const Key('rename_save'),
          onPressed: () => Navigator.pop(context, _ctrl.text.trim()),
          child: Text(a2(context, 'save'), style: const TextStyle(fontFamily: 'Cairo')),
        ),
      ],
    );
  }
}
