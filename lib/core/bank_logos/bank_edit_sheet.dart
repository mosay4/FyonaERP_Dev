import 'dart:async';
import 'dart:typed_data';

import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:image_picker/image_picker.dart';

import '../localization/app_localizations.dart';
import '../theme/app_colors.dart';
import 'bank_logo_engine.dart';
import 'bank_logo_widgets.dart';
import 'bank_matcher.dart';

/// Opens «تعديل البنك». [onRename] renames every account of the bank (the
/// caller's own data path); returns the new name, or null when only the
/// picture changed.
Future<String?> showBankEditSheet(
  BuildContext context, {
  required String scope,
  required String bankName,
  required Widget defaultIcon,
  Future<void> Function(String newName)? onRename,
  Iterable<String> currencies = const [],
}) {
  return showModalBottomSheet<String>(
    context: context,
    isScrollControlled: true,
    backgroundColor: AppColors.surface,
    shape: const RoundedRectangleBorder(
        borderRadius: BorderRadius.vertical(top: Radius.circular(24))),
    builder: (_) => BankEditSheet(
      scope: scope,
      bankName: bankName,
      defaultIcon: defaultIcon,
      onRename: onRename,
      currencies: currencies,
    ),
  );
}

class BankEditSheet extends ConsumerStatefulWidget {
  const BankEditSheet({
    super.key,
    required this.scope,
    required this.bankName,
    required this.defaultIcon,
    this.onRename,
    this.currencies = const [],
    this.pickImage,
  });

  final String scope;
  final String bankName;
  final Widget defaultIcon;
  final Future<void> Function(String newName)? onRename;
  final Iterable<String> currencies;

  /// Test seam: returns the picked image bytes.
  final Future<List<int>?> Function()? pickImage;

  @override
  ConsumerState<BankEditSheet> createState() => _BankEditSheetState();
}

class _BankEditSheetState extends ConsumerState<BankEditSheet> {
  late final TextEditingController _name = TextEditingController(text: widget.bankName);
  late final TextEditingController _query = TextEditingController(text: widget.bankName);
  late String _current = widget.bankName;
  bool _busy = false;
  bool _searching = false;
  bool _searchOpen = false;
  List<(BankInstitution, double)>? _results;
  String? _error;

  BankLogoEngine get _engine => ref.read(bankLogoEngineProvider);
  AppLocalizations get _l10n => AppLocalizations.of(context);
  bool get _ar => Localizations.localeOf(context).languageCode == 'ar';

  @override
  void dispose() {
    _name.dispose();
    _query.dispose();
    super.dispose();
  }

  Future<void> _run(Future<void> Function() action, {String? done}) async {
    if (_busy) return;
    setState(() {
      _busy = true;
      _error = null;
    });
    try {
      await action();
      if (done != null && mounted) {
        ScaffoldMessenger.maybeOf(context)?.showSnackBar(SnackBar(
          content: Text(done, style: const TextStyle(fontFamily: 'Cairo')),
          backgroundColor: AppColors.success,
          duration: const Duration(seconds: 2),
        ));
      }
    } catch (_) {
      if (mounted) setState(() => _error = _l10n.translate('bankEditFailed'));
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  Future<void> _saveName() async {
    final name = _name.text.trim();
    if (name.isEmpty || name == _current || widget.onRename == null) return;
    await _run(() async {
      await widget.onRename!(name);
      await _engine.rename(widget.scope, _current, name);
      _current = name;
    }, done: _l10n.translate('bankEditNameSaved'));
  }

  Future<void> _pick() async {
    final bytes = widget.pickImage != null
        ? await widget.pickImage!()
        : await (await ImagePicker().pickImage(
                source: ImageSource.gallery, maxWidth: 1024, maxHeight: 1024))
            ?.readAsBytes();
    if (bytes == null || bytes.isEmpty) return;
    await _run(() => _engine.setPicture(widget.scope, _current, Uint8List.fromList(bytes)),
        done: _l10n.translate('bankEditPictureSaved'));
  }

  Future<void> _search() async {
    setState(() {
      _searchOpen = true;
      _searching = true;
      _results = null;
    });
    final list = await _engine.search(_query.text,
        countries: countriesOfCurrencies(widget.currencies));
    if (!mounted) return;
    setState(() {
      _searching = false;
      _results = list;
    });
  }

  /// Says «applied» only when the logo really is (owner, 01-12).
  Future<void> _choose(BankInstitution inst) async {
    var applied = false;
    await _run(() async {
      applied = await _engine.setInstitution(widget.scope, _current, inst);
    });
    if (!mounted) return;
    ScaffoldMessenger.maybeOf(context)?.showSnackBar(SnackBar(
      content: Text(_l10n.translate(applied ? 'bankEditLogoSaved' : 'bankEditLogoUnavailable'),
          style: const TextStyle(fontFamily: 'Cairo')),
      backgroundColor: applied ? AppColors.success : AppColors.warning,
      duration: const Duration(seconds: 3),
    ));
    if (applied) setState(() => _searchOpen = false);
  }

  Future<void> _remove() async {
    await _run(() => _engine.removePicture(widget.scope, _current),
        done: _l10n.translate('bankEditPictureRemoved'));
  }

  String _sourceLabel(BankAppearance? a, bool hasImage) {
    if (!hasImage) return _l10n.translate('bankEditSourceDefault');
    if (a?.isCustom ?? false) return _l10n.translate('bankEditSourceCustom');
    return _l10n.translate('bankEditSourceOfficial');
  }

  @override
  Widget build(BuildContext context) {
    final bottom = MediaQuery.viewInsetsOf(context).bottom;
    return ListenableBuilder(
      listenable: _engine,
      builder: (context, _) {
        final a = _engine.appearanceOf(widget.scope, _current);
        final hasImage = _engine.imageOf(widget.scope, _current) != null;
        return Padding(
          padding: EdgeInsets.fromLTRB(18, 10, 18, 18 + bottom),
          child: SingleChildScrollView(
            child: Column(
              mainAxisSize: MainAxisSize.min,
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                Center(
                  child: Container(
                    width: 40,
                    height: 4,
                    decoration: BoxDecoration(
                        color: AppColors.border, borderRadius: BorderRadius.circular(2)),
                  ),
                ),
                const SizedBox(height: 14),
                Text(_l10n.translate('bankEditTitle'),
                    textAlign: TextAlign.center,
                    style: TextStyle(
                        fontFamily: 'Cairo',
                        fontSize: 17,
                        fontWeight: FontWeight.w800,
                        color: AppColors.textPrimary)),
                const SizedBox(height: 16),
                Center(
                  child: Container(
                    width: 92,
                    height: 92,
                    decoration: BoxDecoration(
                      color: Colors.white,
                      borderRadius: BorderRadius.circular(26),
                      boxShadow: [
                        BoxShadow(
                            color: Colors.black.withAlpha(28),
                            blurRadius: 14,
                            offset: const Offset(0, 6)),
                      ],
                    ),
                    clipBehavior: Clip.antiAlias,
                    alignment: Alignment.center,
                    child: BankLogo(
                      key: const Key('bank-edit-preview'),
                      scope: widget.scope,
                      bankName: _current,
                      size: 92,
                      radius: 26,
                      auto: false,
                      fallback: Transform.scale(scale: 1.5, child: widget.defaultIcon),
                    ),
                  ),
                ),
                const SizedBox(height: 8),
                Center(
                  child: Container(
                    key: const Key('bank-edit-source'),
                    padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 2),
                    decoration: BoxDecoration(
                      color: (hasImage ? AppColors.success : AppColors.textSecondary).withAlpha(24),
                      borderRadius: BorderRadius.circular(20),
                    ),
                    child: Text(_sourceLabel(a, hasImage),
                        style: TextStyle(
                            fontFamily: 'Cairo',
                            fontSize: 11.5,
                            fontWeight: FontWeight.w700,
                            color: hasImage ? AppColors.success : AppColors.textSecondary)),
                  ),
                ),
                const SizedBox(height: 18),
                if (widget.onRename != null) ...[
                  TextField(
                    key: const Key('bank-edit-name'),
                    controller: _name,
                    enabled: !_busy,
                    textInputAction: TextInputAction.done,
                    onSubmitted: (_) => _saveName(),
                    onChanged: (_) => setState(() {}),
                    style: const TextStyle(fontFamily: 'Cairo', fontWeight: FontWeight.w700),
                    decoration: InputDecoration(
                      labelText: _l10n.translate('bankEditName'),
                      prefixIcon: const Icon(Icons.account_balance_outlined),
                      suffixIcon: _name.text.trim().isNotEmpty && _name.text.trim() != _current
                          ? IconButton(
                              key: const Key('bank-edit-name-save'),
                              icon: const Icon(Icons.check_circle_rounded, color: AppColors.primary),
                              onPressed: _busy ? null : _saveName,
                            )
                          : null,
                      border: OutlineInputBorder(borderRadius: BorderRadius.circular(14)),
                    ),
                  ),
                  const SizedBox(height: 14),
                ],
                _tile(
                  key: const Key('bank-edit-pick'),
                  icon: Icons.photo_library_outlined,
                  title: _l10n.translate('bankEditPick'),
                  subtitle: _l10n.translate('bankEditPickHint'),
                  onTap: _pick,
                ),
                _tile(
                  key: const Key('bank-edit-search'),
                  icon: Icons.manage_search_rounded,
                  title: _l10n.translate('bankEditSearch'),
                  subtitle: _l10n.translate('bankEditSearchHint'),
                  onTap: _search,
                ),
                AnimatedSize(
                  duration: const Duration(milliseconds: 220),
                  child: _searchOpen ? _searchPanel() : const SizedBox(width: double.infinity),
                ),
                if (hasImage)
                  _tile(
                    key: const Key('bank-edit-remove'),
                    icon: Icons.delete_outline_rounded,
                    title: _l10n.translate('bankEditRemove'),
                    subtitle: _l10n.translate('bankEditRemoveHint'),
                    color: AppColors.danger,
                    onTap: _remove,
                  ),
                if (_busy)
                  const Padding(
                    padding: EdgeInsets.only(top: 10),
                    child: LinearProgressIndicator(minHeight: 3),
                  ),
                if (_error != null)
                  Padding(
                    padding: const EdgeInsets.only(top: 10),
                    child: Text(_error!,
                        textAlign: TextAlign.center,
                        style: const TextStyle(fontFamily: 'Cairo', color: AppColors.danger)),
                  ),
              ],
            ),
          ),
        );
      },
    );
  }

  Widget _tile({
    required Key key,
    required IconData icon,
    required String title,
    required String subtitle,
    required VoidCallback onTap,
    Color? color,
  }) {
    final c = color ?? AppColors.primary;
    return Padding(
      padding: const EdgeInsets.only(bottom: 8),
      child: Material(
        color: AppColors.surfaceVariant.withAlpha(120),
        borderRadius: BorderRadius.circular(14),
        child: InkWell(
          key: key,
          borderRadius: BorderRadius.circular(14),
          onTap: _busy ? null : onTap,
          child: Padding(
            padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 10),
            child: Row(
              children: [
                Container(
                  width: 38,
                  height: 38,
                  decoration: BoxDecoration(
                      color: c.withAlpha(24), borderRadius: BorderRadius.circular(11)),
                  child: Icon(icon, color: c, size: 20),
                ),
                const SizedBox(width: 12),
                Expanded(
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Text(title,
                          style: TextStyle(
                              fontFamily: 'Cairo',
                              fontSize: 13.5,
                              fontWeight: FontWeight.w800,
                              color: color ?? AppColors.textPrimary)),
                      Text(subtitle,
                          style: TextStyle(
                              fontFamily: 'Cairo', fontSize: 11.5, color: AppColors.textTertiary)),
                    ],
                  ),
                ),
              ],
            ),
          ),
        ),
      ),
    );
  }

  Widget _searchPanel() {
    final results = _results;
    return Container(
      key: const Key('bank-edit-search-panel'),
      margin: const EdgeInsets.only(bottom: 8),
      padding: const EdgeInsets.all(10),
      decoration: BoxDecoration(
        border: Border.all(color: AppColors.border),
        borderRadius: BorderRadius.circular(14),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          TextField(
            key: const Key('bank-edit-query'),
            controller: _query,
            textInputAction: TextInputAction.search,
            onSubmitted: (_) => _search(),
            style: const TextStyle(fontFamily: 'Cairo'),
            decoration: InputDecoration(
              isDense: true,
              hintText: _l10n.translate('bankEditSearchField'),
              prefixIcon: const Icon(Icons.search_rounded),
              border: OutlineInputBorder(borderRadius: BorderRadius.circular(12)),
            ),
          ),
          const SizedBox(height: 8),
          if (_searching)
            const Padding(
              padding: EdgeInsets.all(14),
              child: Center(child: CircularProgressIndicator(strokeWidth: 2)),
            )
          else if (results != null && results.isEmpty)
            Padding(
              key: const Key('bank-edit-no-results'),
              padding: const EdgeInsets.all(12),
              child: Text(_l10n.translate('bankEditNoResults'),
                  textAlign: TextAlign.center,
                  style: TextStyle(fontFamily: 'Cairo', color: AppColors.textSecondary)),
            )
          else if (results != null)
            for (final (inst, score) in results) _resultRow(inst, score),
        ],
      ),
    );
  }

  Widget _resultRow(BankInstitution inst, double score) {
    final pct = (score.clamp(0, 1) * 100).round();
    return InkWell(
      key: Key('bank-edit-result-${inst.id}'),
      borderRadius: BorderRadius.circular(12),
      onTap: _busy ? null : () => _choose(inst),
      child: Padding(
        padding: const EdgeInsets.symmetric(vertical: 6, horizontal: 4),
        child: Row(
          children: [
            _CandidateLogo(inst: inst, engine: _engine, fallback: widget.defaultIcon),
            const SizedBox(width: 10),
            Expanded(
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Text(inst.displayName(_ar),
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: TextStyle(
                          fontFamily: 'Cairo',
                          fontWeight: FontWeight.w700,
                          color: AppColors.textPrimary)),
                  Text(
                      [
                        if (inst.country != '*') inst.country,
                        _l10n.translate('bankType_${inst.type}'),
                      ].join(' · '),
                      style: TextStyle(
                          fontFamily: 'Cairo', fontSize: 11, color: AppColors.textTertiary)),
                ],
              ),
            ),
            Text('$pct%',
                style: TextStyle(
                    fontFamily: 'Cairo',
                    fontSize: 11.5,
                    fontWeight: FontWeight.w700,
                    color: pct >= 86 ? AppColors.success : AppColors.textSecondary)),
          ],
        ),
      ),
    );
  }
}

class _CandidateLogo extends StatefulWidget {
  const _CandidateLogo({required this.inst, required this.engine, required this.fallback});
  final BankInstitution inst;
  final BankLogoEngine engine;
  final Widget fallback;

  @override
  State<_CandidateLogo> createState() => _CandidateLogoState();
}

class _CandidateLogoState extends State<_CandidateLogo> {
  BankLogoImage? _image;
  bool _done = false;

  @override
  void initState() {
    super.initState();
    unawaited(widget.engine.logoOf(widget.inst).then((i) {
      if (mounted) {
        setState(() {
          _image = i;
          _done = true;
        });
      }
    }));
  }

  @override
  Widget build(BuildContext context) {
    final i = _image;
    return Container(
      width: 40,
      height: 40,
      decoration: BoxDecoration(
        color: Colors.white,
        borderRadius: BorderRadius.circular(11),
        border: Border.all(color: Colors.black.withAlpha(14)),
      ),
      clipBehavior: Clip.antiAlias,
      alignment: Alignment.center,
      child: i == null
          ? (_done
              ? Icon(Icons.image_not_supported_outlined, size: 18, color: AppColors.textTertiary)
              : const SizedBox(width: 16, height: 16, child: CircularProgressIndicator(strokeWidth: 2)))
          : (i.file != null
              ? Image.file(i.file!, fit: BoxFit.cover)
              : Image.asset(i.asset!, fit: BoxFit.cover)),
    );
  }
}
