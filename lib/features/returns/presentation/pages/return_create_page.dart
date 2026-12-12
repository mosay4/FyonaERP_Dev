import 'dart:async';
import 'dart:ui' show ImageFilter;
import 'package:flutter/material.dart';
import '../../../../core/utils/currency_formatter.dart';
import '../../../employees/presentation/providers/employee_providers.dart';
import 'package:fyona_flutter/core/utils/document_number.dart';
import '../../../core_business/presentation/widgets/business_number_field.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:go_router/go_router.dart';
import 'package:uuid/uuid.dart';

import '../../../../core/localization/app_localizations.dart';
import '../../../../core/responsive/r_api.dart';
import '../../../../core/router/route_names.dart';
import '../../../../core/services/currency/currency_engine.dart';
import '../../../../core/theme/app_colors.dart';
import '../../../core_business/presentation/providers/biz_payment_pref.dart';
import '../../../core_business/data/local_commerce/local_commerce_api.dart';
import '../../../core_business/data/local_directory/directory_database.dart';
import '../../../core_business/data/local_directory/directory_pilot.dart';
import '../../../core_business/data/local_ledger/business_money.dart';
import '../../../core_business/presentation/providers/local_commerce_navigation.dart';
import '../../../core_business/presentation/widgets/business_operation_error.dart';
import '../../../branches/data/branch_scope.dart';
import '../../../dashboard/presentation/providers/business_dashboard_providers.dart';
import '../../../inventory/domain/services/invalidate_inventory_data.dart';
import '../../../inventory/presentation/widgets/business_unit_image.dart';
import '../../../sales/domain/sale_totals.dart' show parseMoney;
import '../../../sales/presentation/widgets/sale_payment_section.dart'
    show openBankCurrencyPicker, AccountCurrencyPick;
import '../providers/returns_providers.dart';
import '../../data/returns_api.dart';
import 'return_success_dialog.dart';
import 'package:fyona_flutter/shared/widgets/fyona_text_field.dart';
import '../../../../core/desktop/desk_barcode.dart';
import '../../../../core/desktop/desktop_edition.dart';
import '../../../../core/desktop/desktop_sessions.dart';
import '../providers/return_draft.dart';
import '../../../invoices/presentation/widgets/invoice_qr_scan.dart';
import '../../../inventory/presentation/providers/inventory_providers.dart';
import '../../../../shared/services/scan_sfx.dart';

/// Merchant-friendly return wizard for ONE invoice (customer or supplier).
///
/// Steps on a single scroll page: pick the original invoice → tick the
/// products + quantities (never more than what is still returnable) → pick
/// the account for the money → review → confirm. All money/stock/report
/// effects commit together in the selected ledger.
class ReturnCreatePage extends ConsumerStatefulWidget {
  final String kind; // 'sale_return' | 'purchase_return'
  final String initialInvoiceId;
  final LocalCommerceTarget? localTarget;
  const ReturnCreatePage(
      {super.key, required this.kind, this.initialInvoiceId = '', this.localTarget});
  @override
  ConsumerState<ReturnCreatePage> createState() => _ReturnCreatePageState();
}

class _ReturnCreatePageState extends ConsumerState<ReturnCreatePage> {
  final _reasonCtrl = TextEditingController();

  Map<String, dynamic>? _invoice;
  List<Map<String, dynamic>> _items = [];
  final Map<String, double> _returned = {}; // invoice_item_id -> qty
  final Map<String, double> _qty = {}; // invoice_item_id -> chosen qty
  final Map<String, bool> _restock = {}; // invoice_item_id -> restock
  // invoice_item_id -> batches named by the scanned labels (computer)
  final Map<String, List<DeskLotCount>> _lots = {};
  AccountCurrencyPick? _account;
  double? _rate; // 1 account currency = _rate invoice currency
  String _rateSource = 'same';
  DateTime? _rateTimestamp;
  bool _loadingInvoice = false;
  bool _saving = false;
  String? _commandId;
  late final ReturnsApi _source;
  late String _kind = widget.kind;

  /// The session of the computer's top bar this page belongs to: what is
  /// entered is kept while another session is on screen. Null on phones.
  String? _sessionId;
  bool get _session => _sessionId != null;
  bool _saved = false;
  late final _draft = ref.read(returnDraftProvider.notifier);

  @override
  void setState(VoidCallback fn) {
    super.setState(fn);
    _keepDraft();
  }

  void _keepDraft() {
    if (!_session || !mounted || _saved) return;
    // Another session is on screen already: its draft is not this page's.
    if (ref.read(desktopSessionsProvider).activeId != _sessionId) return;
    final invoice = _invoice;
    final draft = invoice == null
        ? null
        : ReturnDraft(
            source: _source,
            kind: _kind,
            invoice: invoice,
            items: _items,
            returned: {..._returned},
            qty: {..._qty},
            restock: {..._restock},
            reason: _reasonCtrl.text,
            lots: {..._lots},
            account: _account,
            rate: _rate,
            rateSource: _rateSource,
            rateTimestamp: _rateTimestamp,
            commandId: _commandId,
          );
    _draft.state = draft;
  }

  /// Gives back what was entered, then reads what has been returned from this
  /// invoice meanwhile (another session may have returned part of it).
  Future<void> _restoreDraft(ReturnDraft d) async {
    _reasonCtrl.text = d.reason;
    setState(() {
      _invoice = d.invoice;
      _items = d.items;
      _returned.addAll(d.returned);
      _qty.addAll(d.qty);
      _restock.addAll(d.restock);
      _lots.addAll(d.lots);
      _account = d.account;
      _rate = d.rate;
      _rateSource = d.rateSource;
      _rateTimestamp = d.rateTimestamp;
      _commandId = d.commandId;
    });
    final id = '${d.invoice['id']}';
    try {
      final inv = await _source.getInvoice(id);
      if (!_current) return;
      final prior = await _source.list(invoiceId: id);
      if (!_current || _saving || '${_invoice?['id']}' != id) return;
      setState(() {
        _invoice = inv;
        _items = [
          for (final m in (inv['items'] as List? ?? const []))
            if (m is Map) Map<String, dynamic>.from(m)
        ];
        _returned
          ..clear()
          ..addAll(_returnedOf(prior));
        for (final it in _items) {
          final line = '${it['id']}';
          _qty[line] = (_qty[line] ?? 0).clamp(0, _remaining(it)).toDouble();
        }
      });
    } catch (_) {
      // The books refuse a wrong quantity when the return is saved.
    }
  }

  static Map<String, double> _returnedOf(List<dynamic> prior) {
    final returned = <String, double>{};
    for (final r in prior.whereType<Map>()) {
      for (final it in (r['items'] as List? ?? const [])) {
        if (it is! Map) continue;
        final iid = (it['invoice_item_id'] ?? '').toString();
        if (iid.isEmpty) continue;
        returned[iid] = (returned[iid] ?? 0) + parseMoney(it['quantity']);
      }
    }
    return returned;
  }

  bool get _isSale => _kind == 'sale_return';
  String get _invoiceType => _isSale ? 'sale' : 'purchase';
  bool get _current => mounted &&
      identical(_source, ref.read(returnsApiProvider)) &&
      (widget.localTarget?.allows(ref.read(businessLocalLedgerScopeProvider), RouteNames.returnsAdd) ?? true);

  @override
  void initState() {
    super.initState();
    _source = ref.read(returnsApiProvider);
    if (DesktopEdition.enabled && widget.localTarget == null) {
      final active = ref.read(desktopSessionsProvider).active;
      if (active.kind.isReturn) {
        _sessionId = active.id;
        _kind = active.kind.returnKind;
        _reasonCtrl.addListener(_keepDraft);
      }
    }
    final kept = _session ? ref.read(returnDraftProvider) : null;
    if (kept != null && kept.kind == _kind && identical(kept.source, _source)) {
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (_current) unawaited(_restoreDraft(kept));
      });
      return;
    }
    if (widget.initialInvoiceId.isNotEmpty && _current) {
      WidgetsBinding.instance.addPostFrameCallback(
          (_) => _loadInvoiceById(widget.initialInvoiceId));
    }
  }

  @override
  void dispose() {
    _reasonCtrl.dispose();
    super.dispose();
  }

  double _remaining(Map<String, dynamic> item) {
    final id = (item['id'] ?? '').toString();
    final sold = parseMoney(item['quantity']);
    return (sold - (_returned[id] ?? 0)).clamp(0, double.infinity);
  }

  double _lineTotal(Map<String, dynamic> item, double qty) {
    final sold = parseMoney(item['quantity']);
    final price = parseMoney(item['unit_price']);
    final discount = parseMoney(item['discount']);
    if (_source is LocalReturnsApi && sold > 0) {
      return BusinessMoney.returnLineMinor(
        quantityMicro: (qty * 1000000).round(),
        soldMicro: (sold * 1000000).round(),
        unitMinor: (price * 100).round(),
        discountMinor: (discount * 100).round(),
      ) / 100;
    }
    final ratio = sold > 0 ? qty / sold : 0.0;
    return qty * price - discount * ratio;
  }

  double get _returnTotal {
    var total = 0.0;
    for (final it in _items) {
      final id = (it['id'] ?? '').toString();
      total += _lineTotal(it, _qty[id] ?? 0);
    }
    return total;
  }

  double get _invoiceBalance {
    final b = _invoice?['balance'];
    return b is num ? b.toDouble() : double.tryParse('$b') ?? 0;
  }

  double get _debtReduction {
    final t = _returnTotal;
    final b = _invoiceBalance;
    return t < b ? t : b;
  }

  double get _cashRefund {
    final r = _returnTotal - _debtReduction;
    return r > 0.005 ? r : 0;
  }

  String get _currency =>
      (_invoice?['currency'] ?? '').toString().toUpperCase();

  String get _accountCurrency =>
      (_account?.currency ?? _currency).toUpperCase();

  bool get _isCross =>
      _account != null && _accountCurrency != _currency;

  /// The cash refund expressed in the chosen account currency (converted with
  /// the frozen rate when currencies differ; base value stays in invoice
  /// currency).
  double get _accountRefundAmount {
    if (_account == null || !_isCross) return _cashRefund;
    final r = _rate ?? 0;
    if (_source is LocalReturnsApi && r > 0) {
      try {
        return BusinessRate(_accountCurrency, _currency, r.toStringAsFixed(8))
                .original((_cashRefund * 100).round()) / 100;
      } on FormatException {
        return 0;
      }
    }
    return r > 0 ? _cashRefund / r : 0;
  }

  double get _accountBalance =>
      double.tryParse('${_account?.account['balance'] ?? 0}') ?? 0;

  Future<void> _pickAccount() async {
    if (!_current || _saving) return;
    // Await the accounts provider so the FIRST tap is never empty (it used to
    // show «لا توجد حسابات» until a second tap).
    List<Map<String, String>> all;
    try {
      all = await ref.refresh(returnAccountsProvider.future);
    } catch (e) {
      if (mounted) {
        _msg(businessOperationError(AppLocalizations.of(context), e,
            fallback: 'bankingLoadAccountsFailedNoDetail'));
      }
      return;
    }
    if (!_current || _saving) return;
    if (all.isEmpty) {
      _msg(AppLocalizations.of(context).translate('retNoAccounts'));
      return;
    }
    final picked = await openBankCurrencyPicker(context, all,
        selectedId: _account?.accountId);
    if (picked != null && _current && !_saving) _onAccountPicked(picked);
  }

  void _onAccountPicked(AccountCurrencyPick picked) {
    final acctCur = picked.currency.toUpperCase();
    final invCur = _currency;
    if (acctCur == invCur) {
      setState(() {
        _account = picked;
        _rate = 1;
        _rateSource = 'same';
        _rateTimestamp = null;
      });
      return;
    }
    final r = ref.read(currencyEngineProvider).getRate(acctCur, invCur);
    final rate = (r == null || r <= 0) ? 0.0 : r;
    setState(() {
      _account = picked;
      _rate = rate;
      _rateSource = rate > 0 ? 'auto' : 'manual';
      _rateTimestamp = rate > 0 ? DateTime.now() : null;
    });
  }

  Future<void> _editRate() async {
    if (!_current || _saving) return;
    final l10n = AppLocalizations.of(context);
    final ctrl = TextEditingController(
        text: (_rate ?? 0) > 0 ? _fmt(_rate!) : '');
    final result = await showDialog<double>(
      context: context,
      builder: (ctx) => AlertDialog(
        shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(16)),
        title: Text(l10n.translate('saleEditRate'),
            style: const TextStyle(fontFamily: 'Cairo', fontSize: 16)),
        content: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Text('1 ${currencyLabel(_accountCurrency)} = ? ${currencyLabel(_currency)}',
                style: const TextStyle(fontFamily: 'Cairo', fontSize: 13)),
            const SizedBox(height: 10),
            BusinessNumberField(
              controller: ctrl,
              autofocus: true,
              keyboardType:
                  const TextInputType.numberWithOptions(decimal: true),
              style: const TextStyle(fontFamily: 'Cairo'),
              decoration: InputDecoration(
                hintText: l10n.translate('saleExchangeRate'),
                hintStyle: const TextStyle(fontFamily: 'Cairo'),
                isDense: true,
                border: OutlineInputBorder(
                    borderRadius: BorderRadius.circular(10)),
              ),
            ),
          ],
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(ctx),
            child: Text(l10n.translate('saleClose'),
                style: const TextStyle(fontFamily: 'Cairo')),
          ),
          FilledButton(
            onPressed: () => Navigator.pop(
                ctx, double.tryParse(ctrl.text.trim().replaceAll(',', ''))),
            child: Text(l10n.translate('saleValue'),
                style: const TextStyle(fontFamily: 'Cairo')),
          ),
        ],
      ),
    );
    ctrl.dispose();
    if (result == null || result <= 0 || !_current || _saving) return;
    setState(() {
      _rate = result;
      _rateSource = 'manual';
      _rateTimestamp = DateTime.now();
    });
  }

  /// Same «الدفع بالسالب» guard used by the customer/supplier settlement flow:
  /// same dialog, same temporary/permanent choice, same persistence.
  Future<String?> _confirmConnectedOverdraft(double accountAmount) async {
    // A redacted balance is unknown, not zero. The server still checks funds.
    if (!ref.read(employeeCanProvider('banks.balances'))) return 'normal';
    final l10n = AppLocalizations.of(context);
    final pref = ref.read(bizPaymentPrefProvider);
    if (accountAmount <= _accountBalance + 0.0001 || pref.allowNegative) {
      return 'normal';
    }
    if (ref.read(employeeWorkspaceCompanyProvider) != null) {
      await _showNoFunds();
      return null;
    }
    if (pref.promptShown) {
      ScaffoldMessenger.of(context)
        ..hideCurrentSnackBar()
        ..showSnackBar(SnackBar(
          backgroundColor: AppColors.danger,
          content: Text(l10n.translate('retOverdraftBody'),
              style: const TextStyle(fontFamily: 'Cairo')),
          behavior: SnackBarBehavior.floating,
        ));
      return null;
    }
    final choice = await _askOverdraft();
    if (!_current) return null;
    final prefs = ref.read(bizPaymentPrefProvider.notifier);
    await prefs.markPromptShown();
    if (choice == 'always' && _current) await prefs.setAllowNegative(true);
    return choice == 'always' || choice == 'once' ? choice : null;
  }

  /// Owner 09-12: the employee picked an account that cannot cover the
  /// refund and the merchant has not allowed «الدفع بالسالب».
  Future<void> _showNoFunds() {
    final l10n = AppLocalizations.of(context);
    final dark = Theme.of(context).brightness == Brightness.dark;
    return showDialog<void>(
      context: context,
      barrierColor: Colors.black.withAlpha(dark ? 120 : 70),
      builder: (ctx) => Dialog(
        key: const ValueKey('return-no-funds'),
        backgroundColor: Colors.transparent,
        elevation: 0,
        insetPadding: const EdgeInsets.symmetric(horizontal: 30, vertical: 24),
        child: ClipRRect(
          borderRadius: BorderRadius.circular(26),
          child: BackdropFilter(
            filter: ImageFilter.blur(sigmaX: 22, sigmaY: 22),
            child: Container(
              padding: const EdgeInsets.fromLTRB(22, 24, 22, 18),
              decoration: BoxDecoration(
                color: (dark ? const Color(0xFF1B1D22) : Colors.white)
                    .withAlpha(dark ? 190 : 205),
                borderRadius: BorderRadius.circular(26),
                border: Border.all(
                    color: Colors.white.withAlpha(dark ? 36 : 150), width: 1),
              ),
              child: Column(
                mainAxisSize: MainAxisSize.min,
                children: [
                  Container(
                    width: 66,
                    height: 66,
                    decoration: BoxDecoration(
                      shape: BoxShape.circle,
                      color: AppColors.danger.withAlpha(dark ? 50 : 28),
                      border: Border.all(
                          color: AppColors.danger.withAlpha(90), width: 1),
                    ),
                    child: Icon(Icons.account_balance_wallet_outlined,
                        color: AppColors.danger, size: 32),
                  ),
                  const SizedBox(height: 14),
                  Text(l10n.translate('retNoFundsTitle'),
                      textAlign: TextAlign.center,
                      style: TextStyle(
                          fontFamily: 'Cairo',
                          fontSize: 17,
                          fontWeight: FontWeight.w800,
                          color: AppColors.textPrimary)),
                  const SizedBox(height: 6),
                  Text(l10n.translate('retNoFundsBody'),
                      textAlign: TextAlign.center,
                      style: TextStyle(
                          fontFamily: 'Cairo',
                          fontSize: 13.5,
                          height: 1.6,
                          color: AppColors.textSecondary)),
                  const SizedBox(height: 18),
                  SizedBox(
                    width: double.infinity,
                    height: 48,
                    child: FilledButton(
                      onPressed: () => Navigator.pop(ctx),
                      style: FilledButton.styleFrom(
                        backgroundColor: AppColors.primary,
                        shape: RoundedRectangleBorder(
                            borderRadius: BorderRadius.circular(15)),
                      ),
                      child: Text(l10n.translate('retNoFundsOk'),
                          style: const TextStyle(
                              fontFamily: 'Cairo',
                              fontWeight: FontWeight.w700,
                              color: Colors.white)),
                    ),
                  ),
                ],
              ),
            ),
          ),
        ),
      ),
    );
  }

  Future<String?> _askOverdraft({bool canRemember = true}) {
    final l10n = AppLocalizations.of(context);
    return showDialog<String>(
      context: context,
      builder: (ctx) => AlertDialog(
        shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(16)),
        title: Text(l10n.translate('payNegTitle'),
            style: const TextStyle(fontFamily: 'Cairo')),
        actions: [
          TextButton(
              onPressed: canRemember ? () => Navigator.pop(ctx, 'always') : null,
              child: Text(l10n.translate('payNegAlways'),
                  style: const TextStyle(fontFamily: 'Cairo'))),
          TextButton(
              onPressed: () => Navigator.pop(ctx, 'once'),
              child: Text(l10n.translate('payNegOnce'),
                  style: const TextStyle(fontFamily: 'Cairo'))),
          FilledButton(
              onPressed: () => Navigator.pop(ctx, 'cancel'),
              style: FilledButton.styleFrom(backgroundColor: AppColors.danger),
              child: Text(l10n.translate('payNegCancel'),
                  style: const TextStyle(fontFamily: 'Cairo'))),
        ],
      ),
    );
  }

  /// Computer + barcode scanner (owner 11-12): with an invoice open, the
  /// scanned product's line gets one more returned piece; before that, the
  /// scanned invoice QR (or a product only one invoice has) opens directly.
  Future<void> _onScan(DeskScan scan) async {
    final code = scan.code;
    if (!_current || _saving || _loadingInvoice) return;
    final l10n = AppLocalizations.of(context);
    if (_invoice != null && _items.isNotEmpty) {
      String? pid;
      try {
        final res = await ref.read(inventoryApiProvider).resolveBarcode(code);
        pid = (res['product'] as Map?)?['id']?.toString();
      } catch (_) {}
      if (!_current) return;
      final lines = pid == null
          ? const <Map<String, dynamic>>[]
          : [
              for (final it in _items)
                if ('${it['product_id']}' == pid &&
                    (_qty['${it['id']}'] ?? 0) < _remaining(it))
                  it,
            ];
      final line = await _lineOfLot(lines, deskLotOf(scan.gs1));
      if (!_current || _saving) return;
      if (line == null) {
        unawaited(ScanSfx.error());
        _msg(l10n.translate('returnScanNotInInvoice'));
        return;
      }
      final id = '${line['id']}';
      unawaited(ScanSfx.success());
      setState(() {
        final before = _qty[id] ?? 0;
        final after = (before + 1).clamp(0, _remaining(line)).toDouble();
        _qty[id] = after;
        _lots[id] = deskCountLot(_lots[id] ?? const [], scan.gs1,
            after - before, quantity: before);
        _restock[id] = _restock[id] ?? true;
      });
      return;
    }
    List<Map<String, dynamic>> found = const [];
    try {
      final raw = await _source.searchInvoices(_invoiceType, invoiceNumberFromQr(code));
      found = [for (final m in raw.whereType<Map>()) Map<String, dynamic>.from(m)];
    } catch (_) {}
    if (!_current) return;
    if (found.isEmpty) {
      unawaited(ScanSfx.error());
      _msg(l10n.translate('saleBarcodeNotFound'));
      return;
    }
    if (found.length > 1) {
      await _pickInvoice();
      return;
    }
    unawaited(ScanSfx.success());
    final chosen = found.single;
    final chosenType = (chosen['invoice_type'] ?? '').toString();
    if (chosenType.isNotEmpty && chosenType != _invoiceType) {
      await _showWrongTypeDialog(chosen);
      return;
    }
    await _loadInvoiceById((chosen['id'] ?? '').toString());
  }

  /// The line a scanned piece belongs to: the one that holds the batch its
  /// label names (a product can be on the invoice twice, one line a batch),
  /// otherwise the first line of the product.
  Future<Map<String, dynamic>?> _lineOfLot(
      List<Map<String, dynamic>> lines, (String, String)? lot) async {
    if (lot == null || lines.length < 2) return lines.firstOrNull;
    var held = const <Map<String, dynamic>>[];
    try {
      held = await _source.lineLots('${_invoice!['id']}');
    } catch (_) {}
    Map<String, dynamic>? used;
    for (final line in lines) {
      final id = '${line['id']}';
      var left = 0.0;
      for (final l in held) {
        if ('${l['invoice_item_id']}' == id &&
            deskSameLot(lot, l['lot_number'], l['expiry_date'])) {
          left += (l['quantity'] as num).toDouble();
          used ??= line;
        }
      }
      for (final l in _lots[id] ?? const <DeskLotCount>[]) {
        if (deskSameLot(lot, l.lot, l.expiry)) left -= l.quantity;
      }
      if (left > 0) return line;
    }
    return used ?? lines.firstOrNull;
  }

  Future<void> _pickInvoice() async {
    if (!_current || _saving) return;
    final chosen = await context.push<Map<String, dynamic>>(
        '${RouteNames.returnsPickInvoice}?kind=$_kind');
    if (chosen == null || !_current || _saving) return;
    final chosenType = (chosen['invoice_type'] ?? '').toString();
    if (chosenType.isNotEmpty && chosenType != _invoiceType) {
      // Barcode search matched the OTHER invoice kind: warn and offer to
      // switch to the correct returns section, auto-opening the invoice.
      await _showWrongTypeDialog(chosen);
      return;
    }
    await _loadInvoiceById((chosen['id'] ?? '').toString());
  }

  Future<void> _showWrongTypeDialog(Map<String, dynamic> chosen) async {
    final l10n = AppLocalizations.of(context);
    final isSaleInvoice = (chosen['invoice_type'] ?? '') == 'sale';
    final targetKind = isSaleInvoice ? 'sale_return' : 'purchase_return';
    final targetLabel =
        l10n.translate(isSaleInvoice ? 'retCustomerReturn' : 'retSupplierReturn');
    final go = await showDialog<bool>(
      context: context,
      builder: (ctx) => AlertDialog(
        shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(16)),
        title: Text(l10n.translate('retWrongTypeTitle'),
            style: const TextStyle(
                fontFamily: 'Cairo', fontWeight: FontWeight.w800)),
        content: Text(
            l10n.translate(
                isSaleInvoice ? 'retWrongTypeSupplierMsg' : 'retWrongTypeCustomerMsg'),
            style: const TextStyle(fontFamily: 'Cairo', height: 1.5)),
        actions: [
          TextButton(
              onPressed: () => Navigator.pop(ctx, false),
              child: Text(l10n.translate('cancel'),
                  style: const TextStyle(fontFamily: 'Cairo'))),
          FilledButton(
              onPressed: () => Navigator.pop(ctx, true),
              child: Text(targetLabel,
                  style: const TextStyle(fontFamily: 'Cairo'))),
        ],
      ),
    );
    if (go != true || !_current) return;
    if (_session) {
      // Same session, other side.
      ref.read(desktopSessionsProvider.notifier).changeReturnKind(targetKind);
      setState(() => _kind = targetKind);
      await _loadInvoiceById('${chosen['id']}');
      return;
    }
    openCommerceRecord(context, RouteNames.returnsAdd, '${chosen['id']}', kind: targetKind, replace: true);
  }

  Future<void> _loadInvoiceById(String invoiceId) async {
    if (invoiceId.isEmpty) return;
    if (!_current) return;
    final api = _source;
    setState(() => _loadingInvoice = true);
    try {
      final inv = await api.getInvoice(invoiceId);
      if (!_current) return;
      final prior = await api.list(invoiceId: invoiceId);
      final returned = _returnedOf(prior);
      if (!_current) return;
      setState(() {
        _invoice = inv;
        _items = [
          for (final m in (inv['items'] as List? ?? const []))
            if (m is Map) Map<String, dynamic>.from(m)
        ];
        _returned
          ..clear()
          ..addAll(returned);
        _qty.clear();
        _lots.clear();
        _restock.clear();
        for (final it in _items) {
          final id = (it['id'] ?? '').toString();
          // Nothing returned by default: the stepper shows the FULL invoiced
          // quantity (kept) and the merchant presses − to add it to the return.
          _qty[id] = 0;
          _restock[id] = true;
        }
        _account = null;
        _commandId = null;
        _loadingInvoice = false;
      });
    } catch (e) {
      if (mounted) {
        setState(() => _loadingInvoice = false);
        _msg(businessOperationError(AppLocalizations.of(context), e, fallback: 'errorOccurred'));
      }
    }
  }

  void _selectAll() {
    if (_saving) return;
    setState(() {
      for (final it in _items) {
        final id = (it['id'] ?? '').toString();
        _qty[id] = _remaining(it);
        _restock[id] = true;
      }
    });
  }

  Future<void> _submit() async {
    if (_saving || _loadingInvoice) return;
    final l10n = AppLocalizations.of(context);
    if (BranchScope.readOnly || !_current) {
      _msg(l10n.translate('unauthorized'));
      return;
    }
    final selected = [
      for (final it in _items)
        if ((_qty[(it['id'] ?? '').toString()] ?? 0) > 0) it
    ];
    if (selected.isEmpty) {
      _msg(l10n.translate('retPickAtLeastOne'));
      return;
    }
    if (_cashRefund > 0 && _account == null) {
      _msg(l10n.translate('retNeedAccount'));
      return;
    }
    if (_cashRefund > 0 && _isCross && (_rate ?? 0) <= 0) {
      _msg(l10n.translate('saleErrNeedRate'));
      return;
    }
    final local = _source is LocalReturnsApi ? _source : null;
    final invoiceId = '${_invoice!['id']}';
    final body = <String, dynamic>{
      'command_id': _commandId ??= const Uuid().v4(),
      'reason': _reasonCtrl.text.trim(),
      'lines': [
        for (final it in selected)
          {
            'invoice_item_id': '${it['id']}',
            'quantity': _qty['${it['id']}'],
            'restock': _restock['${it['id']}'] ?? true,
            if ((_lots['${it['id']}'] ?? const []).isNotEmpty)
              'lot_scans': deskLotsBody(_lots['${it['id']}']!),
          },
      ],
      if (local != null) 'expected_refund_minor': (_cashRefund * 100).round(),
      if (_account != null && _cashRefund > 0) ...{
        'refund_account_id': _account!.accountId,
        'refund_currency': _accountCurrency,
        // The local ledger computes the exact amount from the frozen rate
        // and current invoice; a UI estimate cannot drive a bank posting.
        if (local == null) 'refund_amount': _accountRefundAmount,
        'refund_exchange_rate': _rate,
        'refund_exchange_rate_source': _rateSource,
        if (_rateTimestamp != null)
          'refund_exchange_rate_timestamp': _rateTimestamp!.toIso8601String(),
      },
    };
    setState(() => _saving = true);
    try {
      if (local == null && _isSale && _cashRefund > 0) {
        final choice = await _confirmConnectedOverdraft(_accountRefundAmount);
        if (choice == null || !_current) return;
        if (choice == 'once') body['allow_negative'] = true;
      }
      Map<String, dynamic> res;
      try {
        res = await _source.create(invoiceId, body);
      } on BusinessReturnOverdraft {
        if (!_current || local == null) return;
        final choice = await _askOverdraft(canRemember: local.canRememberOverdraft);
        if (!_current || (choice != 'once' && choice != 'always')) return;
        res = await local.create(invoiceId, {
          ...body,
          'allow_negative': true,
          if (choice == 'always') 'remember_allow_negative': true,
        });
        if (choice == 'always' && _current) ref.invalidate(bizPaymentPrefProvider);
      }
      if (!_current) return;
      // Saved: nothing left to keep.
      if (_session) {
        _saved = true;
        _draft.state = null;
      }

      invalidateInventoryData(ref);
      ref.invalidate(returnsListProvider);
      ref.invalidate(businessRecentProvider);
      ref.invalidate(businessAccountsProvider);
      ref.invalidate(returnAccountsProvider);
      final choice = await showDialog<String>(
        context: context,
        barrierDismissible: false,
        builder: (_) => ReturnSuccessDialog(result: res, isSale: _isSale),
      );
      if (choice == 'view' && _current) {
        final ret = Map<String, dynamic>.from((res['return'] as Map?) ?? const {});
        final id = '${ret['id'] ?? ''}';
        if (id.isNotEmpty) {
          await openCommerceRecord(
            context,
            RouteNames.returnsView,
            id,
            kind: '${ret['kind'] ?? (_isSale ? 'sale_return' : 'purchase_return')}',
            replace: true,
          );
        }
      }
    } catch (e) {
      if (!_current) return;
      if (local != null && e is BusinessLedgerError &&
          e.problem == BusinessLedgerProblem.invoiceChanged) {
        await _loadInvoiceById(invoiceId);
        if (_current) _msg(l10n.translate('retReviewUpdatedInvoice'));
        return;
      }
      if (e is BusinessLedgerError &&
          e.problem == BusinessLedgerProblem.insufficientBalance) {
        await _showNoFunds();
        return;
      }
      _msg(businessOperationError(l10n, e, fallback: 'txOperationFailed'));
    } finally {
      if (mounted) setState(() => _saving = false);
    }
  }

  void _back() {
    if (context.canPop()) {
      context.pop();
      return;
    }
    // A session: the page of returns, with this one still in the top bar
    // when something was entered.
    if (_session && _invoice != null) {
      ref
          .read(desktopSessionsProvider.notifier)
          .showWorkspace(RouteNames.returns);
    }
    context.go(RouteNames.returns);
  }

  void _msg(String text) {
    ScaffoldMessenger.of(context)
      ..hideCurrentSnackBar()
      ..showSnackBar(SnackBar(
        content: Text(text, style: const TextStyle(fontFamily: 'Cairo')),
        behavior: SnackBarBehavior.floating,
        duration: const Duration(seconds: 2),
      ));
  }

  @override
  Widget build(BuildContext context) => DeskScanTarget(
        onLabel: _onScan,
        child: _buildBody(context),
      );

  Widget _buildBody(BuildContext context) {
    final l10n = AppLocalizations.of(context);
    if (!identical(_source, ref.watch(returnsApiProvider)) || !_current) {
      return Scaffold(body: Center(child: Text(l10n.translate('unauthorized'))));
    }
    return Scaffold(
      backgroundColor: AppColors.background,
      appBar: AppBar(
        title: Text(
            l10n.translate(_isSale ? 'retCustomerReturn' : 'retSupplierReturn'),
            style: TextStyle(
                fontFamily: 'Cairo',
                fontSize: R.fontSize(context, 18),
                fontWeight: FontWeight.w700,
                color: AppColors.textPrimary)),
        backgroundColor: AppColors.background,
        surfaceTintColor: Colors.transparent,
        centerTitle: true,
        leading: IconButton(
          icon: const Icon(Icons.arrow_back_ios_new, size: 20),
          color: AppColors.textPrimary,
          onPressed: _back,
        ),
      ),
      body: SafeArea(
        child: ListView(
          padding: const EdgeInsets.fromLTRB(16, 8, 16, 16),
          children: [
            _Card(
              title: l10n.translate('retInvoice'),
              child: Column(children: [
                _PickerField(
                  icon: Icons.receipt_long_outlined,
                  text: _invoice == null
                      ? l10n.translate('retChooseInvoice')
                      : '${shortDocumentNumber(_invoice!['invoice_number'])} • '
                          '${fmtNum(parseMoney(_invoice!['total']))} ${currencyLabel(_currency)}',
                  placeholder: _invoice == null,
                  onTap: _pickInvoice,
                ),
                 if (_loadingInvoice && _source is! LocalReturnsApi)
                  const Padding(
                      padding: EdgeInsets.only(top: 12),
                      child: LinearProgressIndicator(minHeight: 2)),
              ]),
            ),
            if (_invoice != null && _items.isNotEmpty) ...[
              const SizedBox(height: 12),
              _Card(
                title: l10n.translate('retItems'),
                trailing: TextButton(
                  onPressed: _selectAll,
                  child: Text(l10n.translate('retSelectAll'),
                      style: const TextStyle(fontFamily: 'Cairo')),
                ),
                child: Column(children: [
                  for (final it in _items) _itemRow(it, l10n),
                ]),
              ),
              const SizedBox(height: 12),
              // A clear summary of what will actually be returned, before the
              // merchant confirms.
              _Card(
                title: l10n.translate('retSummaryTitle'),
                child: _returnedSummary(l10n),
              ),
              const SizedBox(height: 12),
              if (_returnTotal > 0 && _cashRefund == 0)
                Container(
                  key: const ValueKey('return-debt-only'),
                  padding: const EdgeInsets.all(14),
                  decoration: BoxDecoration(
                    color: AppColors.info.withAlpha(22),
                    borderRadius: BorderRadius.circular(14),
                    border: Border.all(color: AppColors.info.withAlpha(70)),
                  ),
                  child: Row(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Icon(Icons.info_outline_rounded,
                          color: AppColors.info, size: 20),
                      const SizedBox(width: 10),
                      Expanded(
                        child: Text(
                          l10n.translate(_isSale
                              ? 'retDebtOnlySale'
                              : 'retDebtOnlyPurchase'),
                          style: TextStyle(
                              fontFamily: 'Cairo',
                              fontSize: R.fontSize(context, 13),
                              height: 1.6,
                              color: AppColors.textPrimary),
                        ),
                      ),
                    ],
                  ),
                )
              else
              _Card(
                title: l10n.translate('retAccount'),
                child: _PickerField(
                  icon: Icons.account_balance_wallet_outlined,
                  text: _account == null
                      ? l10n.translate('retChooseAccount')
                      : '${_account!.bankName} • ${_account!.currency}'
                          '${_account!.accountName.isNotEmpty ? ' • ${_account!.accountName}' : ''}',
                  placeholder: _account == null,
                  onTap: _pickAccount,
                ),
              ),
              const SizedBox(height: 12),
              _Card(
                title: l10n.translate('retSummary'),
                child: Column(children: [
                  _summaryRow(
                      l10n.translate('retInvoice'),
                      '$_currency — ${fmtNum(_returnTotal)}',
                      AppColors.primary),
                  const SizedBox(height: 6),
                  _summaryRow(
                      l10n.translate(
                          _isSale ? 'retReduceDebt' : 'retReducePayable'),
                      '${fmtNum(_debtReduction)} ${currencyLabel(_currency)}',
                      AppColors.textSecondary),
                  const SizedBox(height: 6),
                  if (_cashRefund > 0)
                    _summaryRow(
                        l10n.translate('retReturnLabel'),
                        '${currencyLabel(_accountCurrency)} — ${fmtNum(_accountRefundAmount)}',
                        _isSale ? AppColors.danger : AppColors.success)
                  else
                    _summaryRow(
                        l10n.translate(
                            _isSale ? 'retCashOut' : 'retCashIn'),
                        '—',
                        AppColors.textDisabled),
                  if (_isCross && _cashRefund > 0) ...[
                    const SizedBox(height: 6),
                    Row(children: [
                      Expanded(
                        child: Text(l10n.translate('saleExchangeRate'),
                            style: TextStyle(
                                fontFamily: 'Cairo',
                                fontSize: R.fontSize(context, 13),
                                color: AppColors.textSecondary)),
                      ),
                      Text('1 ${currencyLabel(_accountCurrency)} = ${fmtRate(_rate ?? 0)} ${currencyLabel(_currency)}',
                          style: TextStyle(
                              fontFamily: 'Cairo',
                              fontSize: R.fontSize(context, 13),
                              fontWeight: FontWeight.w700,
                              color: _rateSource == 'manual'
                                  ? AppColors.warning
                                  : AppColors.success)),
                      IconButton(
                        visualDensity: VisualDensity.compact,
                        icon: const Icon(Icons.edit_outlined, size: 18),
                        color: AppColors.primary,
                        onPressed: _editRate,
                      ),
                    ]),
                  ],
                ]),
              ),
              const SizedBox(height: 12),
              _Card(
                title: l10n.translate('retReason'),
                 child: FyonaTextField(
                   controller: _reasonCtrl,
                   readOnly: _saving,
                  textAlign: TextAlign.right,
                  style: const TextStyle(fontFamily: 'Cairo'),
                  decoration: InputDecoration(
                    hintText: l10n.translate('retReasonHint'),
                    hintStyle: const TextStyle(fontFamily: 'Cairo'),
                    filled: true,
                    fillColor: AppColors.surfaceVariant.withAlpha(70),
                    border: OutlineInputBorder(
                        borderRadius: BorderRadius.circular(12),
                        borderSide: BorderSide(color: AppColors.border)),
                    contentPadding: const EdgeInsets.symmetric(
                        horizontal: 14, vertical: 12),
                  ),
                ),
              ),
            ],
            const SizedBox(height: 90),
          ],
        ),
      ),
      bottomNavigationBar: _invoice == null
          ? null
          : Container(
              padding: EdgeInsets.fromLTRB(
                  16, 12, 16, 12 + MediaQuery.of(context).padding.bottom),
              decoration: BoxDecoration(
                color: AppColors.surface,
                border: Border(top: BorderSide(color: AppColors.border)),
              ),
              child: SizedBox(
                height: 54,
                child: FilledButton(
                  onPressed: _saving ? null : _submit,
                  style: FilledButton.styleFrom(
                    backgroundColor: _isSale
                        ? AppColors.success
                        : AppColors.danger,
                    shape: RoundedRectangleBorder(
                        borderRadius: BorderRadius.circular(12)),
                  ),
                   child: _saving && _source is! LocalReturnsApi
                      ? const SizedBox(
                          width: 22,
                          height: 22,
                          child: CircularProgressIndicator(
                              strokeWidth: 2, color: Colors.white))
                      : Text(l10n.translate('retConfirm'),
                          style: TextStyle(
                              fontFamily: 'Cairo',
                              fontSize: R.fontSize(context, 16),
                              fontWeight: FontWeight.w700)),
                ),
              ),
            ),
    );
  }

  Widget _returnedSummary(AppLocalizations l10n) {
    final rows = <(Map<String, dynamic>, double)>[
      for (final it in _items)
        if (((_qty[(it['id'] ?? '').toString()] ?? 0) > 0.0001))
          (it, _qty[(it['id'] ?? '').toString()]!),
    ];
    if (rows.isEmpty) {
      return Text(l10n.translate('retNothingReturned'),
          style: TextStyle(
              fontFamily: 'Cairo',
              fontSize: R.fontSize(context, 12),
              color: AppColors.textSecondary));
    }
    return Column(children: [
      for (final (it, q) in rows)
        Padding(
          padding: const EdgeInsets.symmetric(vertical: 3),
          child: Row(
            children: [
              Expanded(
                child: Text(
                    '${(it['description'] ?? '').toString()} × ${_fmt(q)} ${(it['unit_name'] ?? '').toString()}'
                        .trim(),
                    style: TextStyle(
                        fontFamily: 'Cairo',
                        fontSize: R.fontSize(context, 13),
                        color: AppColors.textPrimary)),
              ),
              Text('${fmtNum(_lineTotal(it, q))} ${currencyLabel(_currency)}',
                  style: TextStyle(
                      fontFamily: 'Cairo',
                      fontSize: R.fontSize(context, 13),
                      fontWeight: FontWeight.w700,
                      color: AppColors.success)),
            ],
          ),
        ),
      const Divider(height: 14),
      Row(
        mainAxisAlignment: MainAxisAlignment.spaceBetween,
        children: [
          Text(l10n.translate('retSummary'),
              style: TextStyle(
                  fontFamily: 'Cairo',
                  fontSize: R.fontSize(context, 13),
                  fontWeight: FontWeight.w700,
                  color: AppColors.textPrimary)),
          Text('${fmtNum(_returnTotal)} ${currencyLabel(_currency)}',
              style: TextStyle(
                  fontFamily: 'Cairo',
                  fontSize: R.fontSize(context, 14),
                  fontWeight: FontWeight.w800,
                  color: AppColors.primary)),
        ],
      ),
    ]);
  }

  Widget _itemRow(Map<String, dynamic> item, AppLocalizations l10n) {
    final id = (item['id'] ?? '').toString();
    final remaining = _remaining(item);
    final qty = _qty[id] ?? 0;
    final isService = (item['is_service'] ?? false) == true;
    final selected = qty > 0;
    return Container(
      margin: const EdgeInsets.only(bottom: 12),
      padding: const EdgeInsets.all(12),
      decoration: BoxDecoration(
        color: AppColors.surfaceVariant.withAlpha(selected ? 90 : 40),
        border: Border.all(
            color: selected ? AppColors.primary.withAlpha(90) : AppColors.border),
        borderRadius: BorderRadius.circular(12),
      ),
      child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
        Row(children: [
          // The returned unit's photo (its own, else the product's).
          if (!isService && item['product_id'] != null) ...[
            BusinessLineUnitImage(
              productId: '${item['product_id']}',
              unitId: item['unit_id']?.toString(),
              unitName: item['unit_name']?.toString(),
            ),
            const SizedBox(width: 8),
          ],
          Expanded(
            child: Text((item['description'] ?? '').toString(),
                maxLines: 2,
                overflow: TextOverflow.ellipsis,
                style: TextStyle(
                    fontFamily: 'Cairo',
                    fontSize: R.fontSize(context, 14),
                    fontWeight: FontWeight.w700,
                    color: AppColors.textPrimary)),
          ),
          Text('${_fmt(parseMoney(item['unit_price']))} ${currencyLabel(_currency)}',
              style: TextStyle(
                  fontFamily: 'Cairo',
                  fontSize: R.fontSize(context, 13),
                  fontWeight: FontWeight.w700,
                  color: AppColors.primary)),
        ]),
        const SizedBox(height: 4),
        Text(
          '${l10n.translate('retAvailable')}: ${_fmt(remaining)} '
          '${(item['unit_name'] ?? '').toString()}'.trim(),
          style: TextStyle(
              fontFamily: 'Cairo',
              fontSize: R.fontSize(context, 11),
              color: AppColors.textSecondary),
        ),
        const SizedBox(height: 8),
        Row(children: [
          // The stepper shows the quantity KEPT (not returned), starting at the
          // full invoiced qty. Pressing − reduces the kept amount, i.e. ADDS
          // that difference to the return; the shown number is what stays.
          _Stepper(
            value: remaining - qty,
            max: remaining,
             onChanged: remaining <= 0 || _saving
                ? null
                : (kept) => setState(() => _qty[id] = remaining - kept),
          ),
          const Spacer(),
          if (selected)
            Text(
                '${l10n.translate('retReturning')}: ${_fmt(qty)} • ${_fmt(_lineTotal(item, qty))} ${currencyLabel(_currency)}',
                style: TextStyle(
                    fontFamily: 'Cairo',
                    fontSize: R.fontSize(context, 12),
                    fontWeight: FontWeight.w800,
                    color: AppColors.success)),
        ]),
        // «رجّع المنتج للمخزون» applies to CUSTOMER returns only.
        if (_isSale && !isService && item['product_id'] != null) ...[
          const SizedBox(height: 4),
          InkWell(
             onTap: _saving ? null
                 : () => setState(() => _restock[id] = !(_restock[id] ?? true)),
            child: Row(children: [
              SizedBox(
                width: 24,
                height: 24,
                child: Checkbox(
                  value: _restock[id] ?? true,
                   onChanged: _saving ? null : (v) =>
                      setState(() => _restock[id] = v ?? true),
                  activeColor: AppColors.primary,
                ),
              ),
              const SizedBox(width: 8),
              Expanded(
                child: Text(l10n.translate('retRestockProduct'),
                    style: TextStyle(
                        fontFamily: 'Cairo',
                        fontSize: R.fontSize(context, 12),
                        color: AppColors.textPrimary)),
              ),
            ]),
          ),
        ],
      ]),
    );
  }

  Widget _summaryRow(String label, String value, Color color) {
    return Row(children: [
      Expanded(
        child: Text(label,
            style: TextStyle(
                fontFamily: 'Cairo',
                fontSize: R.fontSize(context, 13),
                color: AppColors.textSecondary)),
      ),
      Text(value,
          style: TextStyle(
              fontFamily: 'Cairo',
              fontSize: R.fontSize(context, 14),
              fontWeight: FontWeight.w800,
              color: color)),
    ]);
  }
}

String _fmt(double v) {
  if (v == v.roundToDouble()) return v.toStringAsFixed(0);
  return v.toStringAsFixed(2);
}

class _Card extends StatelessWidget {
  final String title;
  final Widget child;
  final Widget? trailing;
  const _Card({required this.title, required this.child, this.trailing});
  @override
  Widget build(BuildContext context) {
    return Container(
      padding: const EdgeInsets.all(16),
      decoration: BoxDecoration(
        color: AppColors.surface,
        border: Border.all(color: AppColors.border),
        borderRadius: BorderRadius.circular(12),
      ),
      child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
        Row(children: [
          Expanded(
            child: Text(title,
                style: TextStyle(
                    fontFamily: 'Cairo',
                    fontSize: R.fontSize(context, 15),
                    fontWeight: FontWeight.w700,
                    color: AppColors.textPrimary)),
          ),
          if (trailing != null) trailing!,
        ]),
        const SizedBox(height: 12),
        child,
      ]),
    );
  }
}

class _PickerField extends StatelessWidget {
  final IconData icon;
  final String text;
  final bool placeholder;
  final VoidCallback onTap;
  const _PickerField({
    required this.icon,
    required this.text,
    required this.placeholder,
    required this.onTap,
  });
  @override
  Widget build(BuildContext context) {
    return GestureDetector(
      onTap: onTap,
      child: Container(
        padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 14),
        decoration: BoxDecoration(
          color: AppColors.surfaceVariant.withAlpha(70),
          border: Border.all(color: AppColors.border),
          borderRadius: BorderRadius.circular(12),
        ),
        child: Row(children: [
          Icon(icon, size: 20, color: AppColors.primary),
          const SizedBox(width: 12),
          Expanded(
            child: Text(text,
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
                style: TextStyle(
                    fontFamily: 'Cairo',
                    fontWeight: placeholder ? FontWeight.w500 : FontWeight.w700,
                    color: placeholder
                        ? AppColors.textSecondary
                        : AppColors.textPrimary)),
          ),
          Icon(Icons.keyboard_arrow_down_rounded,
              size: 22, color: AppColors.textSecondary),
        ]),
      ),
    );
  }
}

class _Stepper extends StatelessWidget {
  final double value;
  final double max;
  final ValueChanged<double>? onChanged;
  const _Stepper({required this.value, required this.max, this.onChanged});
  @override
  Widget build(BuildContext context) {
    final can = onChanged != null;
    return Row(children: [
      _btn(Icons.remove, can && value > 0
          ? () => onChanged!((value - 1).clamp(0, max))
          : null),
      SizedBox(
        width: 44,
        child: Text(value == value.roundToDouble()
                ? value.toStringAsFixed(0)
                : value.toStringAsFixed(2),
            textAlign: TextAlign.center,
            style: TextStyle(
                fontFamily: 'Cairo',
                fontSize: R.fontSize(context, 15),
                fontWeight: FontWeight.w800,
                color: AppColors.textPrimary)),
      ),
      _btn(Icons.add, can && value < max ? () => onChanged!(value + 1) : null),
    ]);
  }

  Widget _btn(IconData icon, VoidCallback? onTap) {
    return GestureDetector(
      onTap: onTap,
      child: Container(
        width: 34,
        height: 34,
        decoration: BoxDecoration(
          color: onTap == null
              ? AppColors.surface
              : AppColors.primary.withAlpha(24),
          border: Border.all(
              color: onTap == null
                  ? AppColors.border
                  : AppColors.primary.withAlpha(90)),
          borderRadius: BorderRadius.circular(10),
        ),
        child: Icon(icon,
            size: 18,
            color: onTap == null ? AppColors.textDisabled : AppColors.primary),
      ),
    );
  }
}
