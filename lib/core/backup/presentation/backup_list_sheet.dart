import 'package:flutter/material.dart';

import '../../localization/app_localizations.dart';
import '../../utils/time_format.dart';
import '../../theme/app_colors.dart';
import '../backup_coordinator.dart';
import '../device_backup_folder.dart';
import 'backup_message.dart';

String _t(String key, [Map<String, dynamic>? p]) => AppLocalizations.t(key, p);
const _font = 'Cairo';

/// When a copy was made, on the phone's own clock (owner, 30-11): «15:05»
/// on a 24-hour phone, «3:05 م» / «3:05 PM» on a 12-hour one — Android,
/// iPhone and Windows alike (each reports its own setting).
String backupWhen(DateTime d, {BuildContext? context}) =>
    formatDateTimeDisplay(d, separator: '  ', context: context);

String backupSize(int b) => b <= 0
    ? ''
    : b < 1024 * 1024
        ? '${(b / 1024).ceil()} KB'
        : b < 1024 * 1024 * 1024
            ? '${(b / 1048576).toStringAsFixed(1)} MB'
            : '${(b / 1073741824).toStringAsFixed(2)} GB';

class BackupListItem {
  BackupListItem(this.name, this.when, this.size, {this.device, this.cloud, this.legacy = false, this.payload});
  final String name;
  final DateTime when;
  final int size;
  final DeviceBackupFile? device;
  final BackupSetInfo? cloud;
  final bool legacy;

  /// Anything the caller needs back (e.g. a server version map).
  final Object? payload;
  int serial = 0;
}

/// Deletes [items]; returns the ones actually deleted.
typedef BackupDelete = Future<List<BackupListItem>> Function(List<BackupListItem> items);

/// The backups of one place, numbered from the oldest (1) to the newest
/// (highest number, on top), with date, time and size. With [onDelete] a
/// trash button switches to selection: pick any backups and delete them.
class BackupListSheet extends StatefulWidget {
  const BackupListSheet(
      {super.key,
      required this.title,
      required this.icon,
      required this.items,
      required this.empty,
      this.onDelete,
      this.header,
      this.reload});
  final String title;

  /// Fetches the list while the sheet is open (the copies known so far are
  /// shown at once). The sheet tells «fetching», «could not reach» (with a
  /// retry, the last known copies kept) and «no copies» apart.
  final BackupListLoad? reload;

  /// Shown above the list (e.g. pausing copies in this place).
  final Widget? header;
  final IconData icon;
  final List<BackupListItem> items;
  final String empty;
  final BackupDelete? onDelete;

  static Future<BackupListItem?> show(BuildContext context,
      {required String title,
      required IconData icon,
      required List<BackupListItem> items,
      required String empty,
      BackupDelete? onDelete,
      Widget? header,
      BackupListLoad? reload}) {
    numberBackupItems(items);
    return showModalBottomSheet<BackupListItem>(
      context: context,
      isScrollControlled: true,
      backgroundColor: AppColors.background,
      shape: const RoundedRectangleBorder(borderRadius: BorderRadius.vertical(top: Radius.circular(24))),
      builder: (_) =>
          BackupListSheet(
              title: title,
              icon: icon,
              items: items.reversed.toList(),
              empty: empty,
              onDelete: onDelete,
              header: header,
              reload: reload),
    );
  }

  @override
  State<BackupListSheet> createState() => _BackupListSheetState();
}

/// What a list fetch gave: the copies, oldest first (numbered here), and
/// the problem when the server could not be reached ([note]: e.g. when the
/// shown copies were last listed).
typedef BackupListResult = ({List<BackupListItem> items, String? error, String? note});
typedef BackupListLoad = Future<BackupListResult> Function();

/// Copies are numbered 1, 2, 3… from the oldest.
void numberBackupItems(List<BackupListItem> items) {
  for (var i = 0; i < items.length; i++) {
    items[i].serial = i + 1;
  }
}

class _BackupListSheetState extends State<BackupListSheet> {
  late List<BackupListItem> _items = List.of(widget.items);
  bool _loading = false;
  String? _error;
  String? _note;

  @override
  void initState() {
    super.initState();
    if (widget.reload != null) _fetch();
  }

  Future<void> _fetch() async {
    final load = widget.reload;
    if (load == null || _loading) return;
    setState(() {
      _loading = true;
      _error = null;
    });
    BackupListResult r;
    try {
      r = await load();
    } catch (e) {
      r = (items: const <BackupListItem>[], error: '$e', note: null);
    }
    if (!mounted) return;
    setState(() {
      _loading = false;
      _error = r.error;
      _note = r.note;
      // A failed fetch with nothing kept leaves the copies shown so far.
      if (r.error == null || r.items.isNotEmpty) {
        final fresh = List.of(r.items);
        numberBackupItems(fresh);
        _items = fresh.reversed.toList();
        _picked.clear();
      }
    });
  }

  Widget _status() {
    if (_loading) {
      return Padding(
        key: const Key('bkl-loading'),
        padding: EdgeInsets.fromLTRB(18, _items.isEmpty ? 26 : 2, 18, _items.isEmpty ? 26 : 6),
        child: Row(mainAxisAlignment: MainAxisAlignment.center, children: [
          const SizedBox(width: 16, height: 16, child: CircularProgressIndicator(strokeWidth: 2)),
          const SizedBox(width: 10),
          Flexible(
            child: Text(_t('bklFetching'),
                style: TextStyle(fontFamily: _font, fontSize: 12.5, color: AppColors.textSecondary)),
          ),
        ]),
      );
    }
    final error = _error;
    if (error == null) return const SizedBox.shrink();
    return Container(
      key: const Key('bkl-error'),
      margin: const EdgeInsets.fromLTRB(14, 0, 14, 8),
      padding: const EdgeInsets.fromLTRB(12, 8, 6, 8),
      decoration: BoxDecoration(
        color: const Color(0xFFFFF4E0),
        borderRadius: BorderRadius.circular(14),
        border: Border.all(color: const Color(0xFFF0C36D)),
      ),
      child: Row(children: [
        const Icon(Icons.cloud_off_rounded, size: 20, color: Color(0xFFB7791F)),
        const SizedBox(width: 8),
        Expanded(
          child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
            Text(error, style: const TextStyle(fontFamily: _font, fontSize: 12.5, fontWeight: FontWeight.w700)),
            if (_note != null)
              Text(_note!, style: TextStyle(fontFamily: _font, fontSize: 11.5, color: AppColors.textSecondary)),
          ]),
        ),
        TextButton(
          key: const Key('bkl-retry'),
          onPressed: _fetch,
          child: Text(_t('bklRetry'), style: const TextStyle(fontFamily: _font, fontWeight: FontWeight.w800)),
        ),
      ]),
    );
  }
  final Set<BackupListItem> _picked = {};
  bool _selecting = false;
  bool _deleting = false;

  Future<void> _delete() async {
    final del = widget.onDelete;
    if (del == null || _picked.isEmpty) return;
    final ok = await showDialog<bool>(
      context: context,
      builder: (ctx) => AlertDialog(
        icon: const Icon(Icons.delete_forever_rounded, color: AppColors.danger, size: 34),
        title: Text(_t('bklDeleteTitle', {'n': '${_picked.length}'}),
            textAlign: TextAlign.center, style: const TextStyle(fontFamily: _font, fontWeight: FontWeight.w800)),
        content: Text(_t('bklDeleteBody'), textAlign: TextAlign.center, style: const TextStyle(fontFamily: _font, fontSize: 13)),
        actions: [
          TextButton(onPressed: () => Navigator.pop(ctx, false), child: Text(_t('cancel'))),
          FilledButton(
            key: const Key('bkl-delete-confirm'),
            style: FilledButton.styleFrom(backgroundColor: AppColors.danger),
            onPressed: () => Navigator.pop(ctx, true),
            child: Text(_t('bklDelete')),
          ),
        ],
      ),
    );
    if (ok != true || !mounted) return;
    setState(() => _deleting = true);
    List<BackupListItem> gone = const [];
    try {
      gone = await del(_picked.toList());
    } catch (_) {}
    if (!mounted) return;
    setState(() {
      _deleting = false;
      _items.removeWhere(gone.contains);
      final failed = _picked.length - gone.length;
      _picked.clear();
      _selecting = false;
      if (failed > 0) {
        showBackupMessage(context, _t('bklDeleteFailed', {'n': '$failed'}), kind: BackupMessageKind.error);
      }
    });
  }

  @override
  Widget build(BuildContext context) {
    final items = _items;
    final canDelete = widget.onDelete != null && items.isNotEmpty;
    return SafeArea(
      child: ConstrainedBox(
        constraints: BoxConstraints(maxHeight: MediaQuery.of(context).size.height * .78),
        child: Column(mainAxisSize: MainAxisSize.min, children: [
          const SizedBox(height: 10),
          Container(width: 42, height: 4, decoration: BoxDecoration(color: AppColors.border, borderRadius: BorderRadius.circular(2))),
          Padding(
            padding: const EdgeInsets.fromLTRB(18, 10, 10, 6),
            child: Row(children: [
              Icon(widget.icon, color: AppColors.primary),
              const SizedBox(width: 8),
              Expanded(
                child: Text(_selecting ? _t('bklPickToDelete') : widget.title,
                    style: const TextStyle(fontFamily: _font, fontSize: 16, fontWeight: FontWeight.w800)),
              ),
              if (canDelete)
                _selecting
                    ? TextButton(
                        key: const Key('bkl-cancel-select'),
                        onPressed: _deleting ? null : () => setState(() {
                          _selecting = false;
                          _picked.clear();
                        }),
                        child: Text(_t('cancel'), style: const TextStyle(fontFamily: _font)),
                      )
                    : IconButton(
                        key: const Key('bkl-select'),
                        tooltip: _t('bklDelete'),
                        onPressed: () => setState(() => _selecting = true),
                        icon: const Icon(Icons.delete_outline_rounded, color: AppColors.danger),
                      ),
            ]),
          ),
          if (widget.header != null && !_selecting)
            Padding(padding: const EdgeInsets.fromLTRB(14, 0, 14, 6), child: widget.header!),
          _status(),
          if (items.isEmpty && (_loading || _error != null))
            const SizedBox.shrink()
          else if (items.isEmpty)
            Padding(
              padding: const EdgeInsets.all(28),
              child: Text(widget.empty, textAlign: TextAlign.center, style: TextStyle(fontFamily: _font, color: AppColors.textSecondary)),
            )
          else
            Flexible(
              child: ListView.separated(
                key: const Key('bkh-list'),
                shrinkWrap: true,
                padding: const EdgeInsets.fromLTRB(14, 4, 14, 16),
                itemCount: items.length,
                separatorBuilder: (_, _) => const SizedBox(height: 8),
                itemBuilder: (context, i) {
                  final it = items[i];
                  final newest = i == 0;
                  final picked = _picked.contains(it);
                  return Material(
                    color: picked ? AppColors.danger.withValues(alpha: .06) : AppColors.surface,
                    borderRadius: BorderRadius.circular(16),
                    child: InkWell(
                      key: Key('bkh-item-${it.serial}'),
                      borderRadius: BorderRadius.circular(16),
                      onTap: _deleting
                          ? null
                          : _selecting
                              ? () => setState(() => picked ? _picked.remove(it) : _picked.add(it))
                              : () => Navigator.pop(context, it),
                      child: AnimatedContainer(
                        duration: const Duration(milliseconds: 180),
                        padding: const EdgeInsets.all(12),
                        decoration: BoxDecoration(
                          borderRadius: BorderRadius.circular(16),
                          border: Border.all(
                              color: picked ? AppColors.danger : newest ? AppColors.primary : AppColors.border,
                              width: picked || newest ? 1.5 : 1),
                        ),
                        child: Row(children: [
                          Container(
                            width: 44,
                            height: 44,
                            alignment: Alignment.center,
                            decoration: BoxDecoration(
                              color: newest ? AppColors.primary : AppColors.primary.withValues(alpha: .10),
                              borderRadius: BorderRadius.circular(12),
                            ),
                            child: Text('${it.serial}',
                                style: TextStyle(
                                    fontFamily: _font,
                                    fontSize: 17,
                                    fontWeight: FontWeight.w800,
                                    color: newest ? Colors.white : AppColors.primary)),
                          ),
                          const SizedBox(width: 12),
                          Expanded(
                            child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
                              Text(_t('bkhItemName', {'n': '${it.serial}'}) + (newest ? ' · ${_t('bkhNewest')}' : ''),
                                  style: const TextStyle(fontFamily: _font, fontSize: 14, fontWeight: FontWeight.w800)),
                              Text([backupWhen(it.when, context: context), backupSize(it.size)].where((e) => e.isNotEmpty).join('  ·  '),
                                  style: TextStyle(fontFamily: _font, fontSize: 12, color: AppColors.textSecondary)),
                            ]),
                          ),
                          if (_selecting)
                            Icon(picked ? Icons.check_circle_rounded : Icons.radio_button_unchecked_rounded,
                                key: Key('bkl-check-${it.serial}'), color: picked ? AppColors.danger : AppColors.border)
                          else
                            Icon(Icons.settings_backup_restore_rounded, color: AppColors.primary),
                        ]),
                      ),
                    ),
                  );
                },
              ),
            ),
          if (_selecting)
            Padding(
              padding: const EdgeInsets.fromLTRB(16, 0, 16, 14),
              child: SizedBox(
                width: double.infinity,
                height: 50,
                child: FilledButton.icon(
                  key: const Key('bkl-delete'),
                  style: FilledButton.styleFrom(
                      backgroundColor: AppColors.danger,
                      shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(14))),
                  onPressed: _picked.isEmpty || _deleting ? null : _delete,
                  icon: _deleting
                      ? const SizedBox(width: 18, height: 18, child: CircularProgressIndicator(strokeWidth: 2, color: Colors.white))
                      : const Icon(Icons.delete_rounded),
                  label: Text(_t('bklDeleteN', {'n': '${_picked.length}'}),
                      style: const TextStyle(fontFamily: _font, fontWeight: FontWeight.w800)),
                ),
              ),
            ),
        ]),
      ),
    );
  }
}
