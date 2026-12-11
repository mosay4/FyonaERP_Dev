import 'dart:math' as math;
import 'dart:async';

import 'package:dio/dio.dart';
import 'package:file_picker/file_picker.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:url_launcher/url_launcher.dart';

import '../../../../core/desktop/desk_glass.dart';
import '../../../../core/desktop/desktop_frame.dart' show DeskColors;
import '../../../../core/localization/app_localizations.dart';
import '../../../../core/network/api_exceptions.dart';
import '../../../../core/network/api_client.dart' show serverBaseUrlProvider;
import '../../../../core/network/dio_provider.dart';
import '../../../../core/theme/app_colors.dart';
import '../../../../shared/providers/platform_controls_provider.dart';
import '../../../../shared/widgets/payment_method_icons.dart';
import '../../../auth/presentation/providers/auth_provider.dart';
import '../../data/payment_methods_config.dart';
import '../providers/subscription_providers.dart';
import '../widgets/desk_card_fields.dart';
import 'desktop_plan_page.dart' show DeskGlassTopBar, deskAmount;

enum _Method { bank, card }

enum _CardStage { idle, opening, paying, waiting, done, failed }

/// «تفعيل الاشتراك» on the computer (owner 11-12): its own page in the
/// liver glass design, two ways to pay like the phones — bank transfer
/// (the admin's accounts, the phone's order and bank logos) and the
/// international card (Stripe, card saved for the yearly renewal).
///
/// Whatever the administration changes in «طرق الدفع» (switches, account
/// names, holders, numbers) shows here too: the same platform controls.
class DesktopSubscribePage extends ConsumerStatefulWidget {
  const DesktopSubscribePage({super.key, required this.plan});
  final Map<String, dynamic> plan;

  @override
  ConsumerState<DesktopSubscribePage> createState() =>
      _DesktopSubscribePageState();
}

class _DesktopSubscribePageState extends ConsumerState<DesktopSubscribePage> {
  _Method? _method;
  late Map<String, dynamic> _plan = widget.plan;
  bool _stripe = false;
  bool _busy = false;
  // Like the phone: every country closed, one method open at a time.
  int? _openCountry;
  String? _openMethod;
  final List<PlatformFile> _proofs = [];

  _CardStage _stage = _CardStage.idle;
  String? _paymentId;
  String? _checkoutUrl;
  Timer? _poll;
  DateTime? _pollUntil;

  // In-app card payment (owner 11-12, round 3: never out to a website).
  final _cardCtl = DeskCardFieldsController();
  String _pk = '';
  String? _clientSecret;
  bool _cardComplete = false;
  String? _cardError;
  // No WebView2 on this PC: Stripe's secure page is the fallback.
  bool _noWebview = !DeskCardFields.supported;

  ApiClient get _api => ref.read(apiClientProvider);

  @override
  void initState() {
    super.initState();
    Future.microtask(() async {
      ref.read(platformControlsProvider.notifier).refresh();
      try {
        final res = await _api.getSafe<Map<String, dynamic>>(
          '/desktop/plan',
          fromJson: (d) => Map<String, dynamic>.from(d as Map),
        );
        final data = res.data ?? const <String, dynamic>{};
        if (!mounted) return;
        setState(() {
          _plan = {..._plan, ...data};
          _stripe = data['stripe'] == true;
          _pk = '${data['stripe_pk'] ?? ''}';
        });
      } catch (_) {
        /* the plan passed in stays */
      }
    });
  }

  @override
  void dispose() {
    _poll?.cancel();
    super.dispose();
  }

  PaymentMethodsConfig get _pm => PaymentMethodsConfig.fromJson(
    ref.watch(platformControlsProvider).valueOrNull?.paymentMethods ?? const {},
  );

  List<_Method> _methods() => [
    if (_pm.bankTransferOpen) _Method.bank,
    if (_stripe) _Method.card,
  ];

  void _snack(String text, {bool error = false}) {
    ScaffoldMessenger.of(context)
      ..hideCurrentSnackBar()
      ..showSnackBar(
        SnackBar(
          behavior: SnackBarBehavior.floating,
          backgroundColor: error ? AppColors.danger : DeskColors.blood,
          content: Text(text, style: const TextStyle(fontFamily: 'Cairo')),
        ),
      );
  }

  String _error(Object e) => e is ApiException
      ? e.message
      : AppLocalizations.of(context).translate('deskPlanFailed');

  // ── Bank transfer ──
  Future<void> _pickProofs() async {
    final picked = await FilePicker.pickFiles(
      allowMultiple: true,
      type: FileType.custom,
      allowedExtensions: const ['png', 'jpg', 'jpeg', 'webp', 'heic'],
      withData: true,
    );
    if (picked == null || !mounted) return;
    setState(() {
      for (final f in picked.files) {
        if (f.bytes != null && _proofs.length < 6) _proofs.add(f);
      }
    });
  }

  Future<void> _sendTransfer() async {
    if (_busy) return;
    if (_proofs.isEmpty) {
      _snack(
        AppLocalizations.of(context).translate('subPayNeedProof'),
        error: true,
      );
      return;
    }
    setState(() => _busy = true);
    try {
      final form = FormData();
      for (final f in _proofs) {
        form.files.add(
          MapEntry(
            'proof_images',
            MultipartFile.fromBytes(f.bytes!, filename: f.name),
          ),
        );
      }
      await _api.postSafe<Map<String, dynamic>>(
        '/desktop/subscribe',
        data: form,
        options: Options(
          contentType: 'multipart/form-data',
          sendTimeout: const Duration(seconds: 60),
          receiveTimeout: const Duration(seconds: 60),
        ),
      );
      ref.invalidate(subscriptionStatusProvider);
      if (!mounted) return;
      _snack(AppLocalizations.of(context).translate('subPaySubmittedOk'));
      Navigator.of(context).pop(false);
    } catch (e) {
      if (mounted) _snack(_error(e), error: true);
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  // ── Card (Stripe), inside the app ──
  Future<void> _payInApp() async {
    if (_stage != _CardStage.idle && _stage != _CardStage.failed) return;
    setState(() {
      _stage = _CardStage.opening;
      _cardError = null;
    });
    try {
      // One PaymentIntent per visit: a declined card retries on the same one.
      if (_clientSecret == null) {
        final res = await _api.postSafe<Map<String, dynamic>>(
          '/desktop/stripe/intent',
          data: const {},
          fromJson: (d) => Map<String, dynamic>.from(d as Map),
        );
        final data = res.data ?? const <String, dynamic>{};
        _paymentId = '${data['payment_id']}';
        _clientSecret = '${data['client_secret']}';
      }
      if (!mounted) return;
      setState(() => _stage = _CardStage.paying);
      await _cardCtl.pay(_clientSecret!);
    } catch (e) {
      if (!mounted) return;
      setState(() {
        _stage = _CardStage.idle;
        _cardError = _error(e);
      });
    }
  }

  void _onCardResult(bool ok, String message) {
    if (!mounted) return;
    if (!ok) {
      setState(() {
        _stage = _CardStage.idle;
        _cardError = message.isEmpty ? AppLocalizations.of(context).translate('deskCardFailed') : message;
      });
      return;
    }
    // Stripe took the payment: the server confirms it with Stripe and
    // activates (the webhook may come first — one activation either way).
    setState(() => _stage = _CardStage.waiting);
    _pollUntil = DateTime.now().add(const Duration(minutes: 10));
    _poll?.cancel();
    _poll = Timer.periodic(const Duration(seconds: 2), (_) => _check());
    unawaited(_check());
  }

  // Fallback (no WebView2): Stripe's secure page.
  Future<void> _payByCard() async {
    if (_stage == _CardStage.opening) return;
    setState(() => _stage = _CardStage.opening);
    try {
      final res = await _api.postSafe<Map<String, dynamic>>(
        '/desktop/stripe/checkout',
        data: const {},
        fromJson: (d) => Map<String, dynamic>.from(d as Map),
      );
      final data = res.data ?? const <String, dynamic>{};
      _paymentId = '${data['payment_id']}';
      _checkoutUrl = '${data['checkout_url']}';
      await _openCheckout();
      if (!mounted) return;
      setState(() => _stage = _CardStage.waiting);
      _pollUntil = DateTime.now().add(const Duration(minutes: 30));
      _poll?.cancel();
      _poll = Timer.periodic(const Duration(seconds: 3), (_) => _check());
    } catch (e) {
      if (!mounted) return;
      setState(() => _stage = _CardStage.idle);
      _snack(_error(e), error: true);
    }
  }

  Future<void> _openCheckout() async {
    final url = _checkoutUrl;
    if (url == null || url.isEmpty) return;
    await launchUrl(Uri.parse(url), mode: LaunchMode.externalApplication);
  }

  bool _checking = false;
  Future<void> _check() async {
    if (_checking || _paymentId == null) return;
    if (_pollUntil != null && DateTime.now().isAfter(_pollUntil!)) {
      _poll?.cancel();
      if (mounted) setState(() => _stage = _CardStage.failed);
      return;
    }
    _checking = true;
    try {
      final res = await _api.getSafe<Map<String, dynamic>>(
        '/desktop/stripe/payments/$_paymentId',
        fromJson: (d) => Map<String, dynamic>.from(d as Map),
      );
      final data = res.data ?? const <String, dynamic>{};
      if (!mounted) return;
      if (data['status'] == 'paid' && data['activated'] == true) {
        _poll?.cancel();
        ref.invalidate(subscriptionStatusProvider);
        setState(() => _stage = _CardStage.done);
        HapticFeedback.mediumImpact();
      } else if (data['status'] == 'failed' || data['status'] == 'canceled') {
        _poll?.cancel();
        setState(() => _stage = _CardStage.failed);
      }
    } catch (_) {
      // Network blips: keep watching.
    } finally {
      _checking = false;
    }
  }

  @override
  Widget build(BuildContext context) {
    final l10n = AppLocalizations.of(context);
    final ar = l10n.locale.languageCode == 'ar';
    final methods = _methods();
    final method = methods.contains(_method)
        ? _method
        : (methods.isEmpty ? null : methods.first);
    final user = ref.watch(authProvider).user;

    return Scaffold(
      backgroundColor: DeskColors.ink,
      body: DeskGlassBackground(
        child: SafeArea(
          child: Column(
            children: [
              DeskGlassTopBar(
                name: user?.fullName ?? '',
                leading: _BackButton(
                  onTap: () =>
                      Navigator.of(context).pop(_stage == _CardStage.done),
                ),
              ),
              Expanded(
                child: SingleChildScrollView(
                  padding: const EdgeInsets.fromLTRB(36, 6, 36, 36),
                  child: Center(
                    child: ConstrainedBox(
                      constraints: const BoxConstraints(maxWidth: 1180),
                      child: LayoutBuilder(
                        builder: (context, box) {
                          final wide = box.maxWidth >= 960;
                          final summary = _Summary(plan: _plan, ar: ar);
                          final body = Column(
                            crossAxisAlignment: CrossAxisAlignment.stretch,
                            children: [
                              Text(
                                l10n.translate('deskSubTitle'),
                                style: DeskGlass.text(
                                  26,
                                  weight: FontWeight.w900,
                                ),
                              ),
                              const SizedBox(height: 4),
                              Text(
                                l10n.translate('deskSubChoose'),
                                style: DeskGlass.text(14, alpha: 0.75),
                              ),
                              const SizedBox(height: 18),
                              if (methods.isEmpty)
                                GlassChip(
                                  icon: Icons.info_outline_rounded,
                                  text: l10n.translate('deskNoMethods'),
                                )
                              else ...[
                                Row(
                                  children: [
                                    for (
                                      var i = 0;
                                      i < methods.length;
                                      i++
                                    ) ...[
                                      if (i > 0) const SizedBox(width: 14),
                                      Expanded(
                                        child: _MethodTile(
                                          icon: methods[i] == _Method.bank
                                              ? Icons.account_balance_rounded
                                              : Icons.credit_card_rounded,
                                          title: l10n.translate(
                                            methods[i] == _Method.bank
                                                ? 'subPayBankTransfer'
                                                : 'intlPayTitle',
                                          ),
                                          subtitle: l10n.translate(
                                            methods[i] == _Method.bank
                                                ? 'deskBankTileHint'
                                                : 'deskCardTileHint',
                                          ),
                                          selected: method == methods[i],
                                          onTap: _stage == _CardStage.waiting
                                              ? null
                                              : () => setState(
                                                  () => _method = methods[i],
                                                ),
                                        ),
                                      ),
                                    ],
                                  ],
                                ),
                                const SizedBox(height: 20),
                                AnimatedSwitcher(
                                  duration: const Duration(milliseconds: 260),
                                  child: method == _Method.bank
                                      ? KeyedSubtree(
                                          key: const ValueKey('bank'),
                                          child: _bankSection(l10n),
                                        )
                                      : KeyedSubtree(
                                          key: const ValueKey('card'),
                                          child: _cardSection(l10n),
                                        ),
                                ),
                              ],
                            ],
                          );
                          return wide
                              ? Row(
                                  crossAxisAlignment: CrossAxisAlignment.start,
                                  children: [
                                    SizedBox(width: 340, child: summary),
                                    const SizedBox(width: 28),
                                    Expanded(child: body),
                                  ],
                                )
                              : Column(
                                  children: [
                                    summary,
                                    const SizedBox(height: 22),
                                    body,
                                  ],
                                );
                        },
                      ),
                    ),
                  ),
                ),
              ),
            ],
          ),
        ),
      ),
    );
  }

  // ── Bank transfer section: the phone's countries, order and logos ──
  String _shown(TransferAccount a, String field, String localized) {
    final builtIn = PaymentMethodsConfig.builtIn(a.id);
    final (now, before) = switch (field) {
      'title' => (a.title, builtIn.title),
      'holder' => (a.holder, builtIn.holder),
      _ => (a.number, builtIn.number),
    };
    return now == before ? localized : now;
  }

  Widget _bankSection(AppLocalizations l10n) {
    final pm = _pm;
    final ye = <Widget>[];
    final q = pm.account('qutaibi');
    if (q != null) {
      ye.add(
        _AccountCard(
          id: 'qutaibi',
          logos: const ['assets/images/banks/qutaibi.jpg'],
          title: _shown(q, 'title', l10n.translate('subPayProviderAlQatibi')),
          holder: q.holder,
          number: q.number,
          currency: 'YER/USD/SAR',
        ),
      );
    }
    final k = pm.account('kuraimi');
    if (k != null) {
      ye.add(
        _AccountCard(
          id: 'kuraimi',
          logos: const ['assets/images/banks/kuraimi.jpg'],
          title: k.title,
          label: 'نقطة حاسب',
          holder: k.holder,
          number: k.number,
        ),
      );
    }
    final j = pm.account('jeeb');
    if (j != null) {
      ye.add(
        _AccountCard(
          id: 'jeeb',
          logos: const ['assets/images/banks/jeep.jpg'],
          title: j.title,
          label: 'نقطة مشتريات',
          holder: j.holder,
          number: j.number,
        ),
      );
    }
    final n = pm.account('network');
    if (n != null) {
      ye.add(
        _AccountCard(
          id: 'network',
          logos: const [
            'assets/images/transfers/net_1.jpg',
            'assets/images/transfers/net_2.jpg',
            'assets/images/transfers/net_3.jpg',
            'assets/images/transfers/net_5.jpg',
            'assets/images/transfers/net_6.jpg',
            'assets/images/transfers/net_7.jpg',
          ],
          title: _shown(
            n,
            'title',
            l10n.translate('subPayLocalNetworkTransfer'),
          ),
          holder: n.holder,
          number: n.number,
        ),
      );
    }
    final sy = <Widget>[];
    final s = pm.account('shamcash');
    if (s != null) {
      sy.add(
        _AccountCard(
          id: 'shamcash',
          logos: const ['assets/images/banks/shamcash.jpg'],
          title: _shown(s, 'title', l10n.translate('subPayProviderShamCash')),
          holder: s.holder,
          number: s.number,
        ),
      );
    }
    final global = <Widget>[];
    final wu = pm.account('western_union');
    if (wu != null) {
      global.add(
        _AccountCard(
          id: 'western_union',
          logos: const [
            'assets/images/international/westernunion.jpg',
            'assets/images/international/moneygram.jpg',
          ],
          title: _shown(wu, 'title', l10n.translate('subPayWU_MG')),
          holder: _shown(
            wu,
            'holder',
            l10n.translate('subPayGlobalRecipientName'),
          ),
          number: _shown(
            wu,
            'number',
            l10n.translate('subPayGlobalRecipientNumber'),
          ),
        ),
      );
    }
    final countries = <(String, String, List<Widget>)>[
      if (pm.groupOpen('ye'))
        (
          'ye',
          l10n.translate('subPayMethodsIn', params: {'country': 'اليمن'}),
          ye,
        ),
      if (pm.groupOpen('sy'))
        (
          'sy',
          l10n.translate('subPayMethodsIn', params: {'country': 'سوريا'}),
          sy,
        ),
      if (pm.groupOpen('global'))
        ('', l10n.translate('subPayIntlTransfer'), global),
    ];

    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        GlassChip(
          icon: Icons.swap_horiz_rounded,
          text: l10n.translate('deskBankSteps'),
        ),
        const SizedBox(height: 14),
        for (var i = 0; i < countries.length; i++) ...[
          if (i > 0) const SizedBox(height: 12),
          _CountrySection(
            flag: countries[i].$1,
            title: countries[i].$2,
            open: _openCountry == i,
            onToggle: () => setState(() {
              _openCountry = _openCountry == i ? null : i;
              _openMethod = null;
            }),
            children: [
              for (final c in countries[i].$3)
                if (c is _AccountCard)
                  _AccountCard.withState(
                    c,
                    open: _openMethod == c.id,
                    // Opening one method closes the one open before it.
                    onToggle: () => setState(
                      () => _openMethod = _openMethod == c.id ? null : c.id,
                    ),
                  ),
            ],
          ),
        ],
        const SizedBox(height: 18),
        _ProofDrop(
          proofs: _proofs,
          busy: _busy,
          onPick: _pickProofs,
          onRemove: (f) => setState(() => _proofs.remove(f)),
        ),
        const SizedBox(height: 18),
        Align(
          alignment: AlignmentDirectional.centerStart,
          child: GlassButton(
            filled: true,
            height: 52,
            minWidth: 240,
            busy: _busy,
            icon: Icons.send_rounded,
            label: l10n.translate('deskPaySend'),
            onTap: _sendTransfer,
          ),
        ),
      ],
    );
  }

  // ── Card section ──
  Widget _cardSection(AppLocalizations l10n) {
    final ar = l10n.locale.languageCode == 'ar';
    final plan = _plan;
    final name = '${plan[ar ? 'name_ar' : 'name_en'] ?? l10n.translate('deskPlanName')}';
    final amount = '${deskAmount(plan['price'])} ${plan['currency'] ?? 'USD'}';
    final busy = _stage == _CardStage.opening || _stage == _CardStage.paying;

    Widget line(IconData icon, String text) => Row(
          children: [
            Icon(icon, size: 18, color: DeskGlass.rose),
            const SizedBox(width: 8),
            Expanded(child: Text(text, style: DeskGlass.text(12.5, alpha: 0.8, height: 1.5))),
          ],
        );

    // 1) The plan header (the phone's), 2) the card details with Stripe's
    // own fields, 3) pay — all in the liver glass.
    final header = Container(
      padding: const EdgeInsets.all(16),
      decoration: BoxDecoration(
        borderRadius: BorderRadius.circular(18),
        gradient: LinearGradient(
          colors: [Colors.white.withAlpha(40), Colors.white.withAlpha(12)],
          begin: AlignmentDirectional.topStart,
          end: AlignmentDirectional.bottomEnd,
        ),
        border: Border.all(color: Colors.white.withAlpha(80), width: 1.2),
      ),
      child: Row(
        children: [
          Container(
            width: 46,
            height: 46,
            decoration: BoxDecoration(color: Colors.white, borderRadius: BorderRadius.circular(14)),
            child: const Icon(Icons.workspace_premium_rounded, color: DeskColors.blood, size: 24),
          ),
          const SizedBox(width: 14),
          Expanded(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Text(name, style: DeskGlass.text(16, weight: FontWeight.w900)),
                Text(l10n.translate('subPayYearly'), style: DeskGlass.text(12.5, alpha: .75)),
              ],
            ),
          ),
          Directionality(
            textDirection: TextDirection.ltr,
            child: Text(amount, style: DeskGlass.text(19, weight: FontWeight.w900)),
          ),
        ],
      ),
    );

    final details = Container(
      padding: const EdgeInsets.fromLTRB(18, 16, 18, 14),
      decoration: BoxDecoration(
        borderRadius: BorderRadius.circular(18),
        color: Colors.white.withAlpha(14),
        border: Border.all(color: Colors.white.withAlpha(70), width: 1.2),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Row(
            children: [
              const Icon(Icons.credit_card_rounded, color: Colors.white, size: 20),
              const SizedBox(width: 8),
              Expanded(
                child: Text(l10n.translate('subPayCardDetails'), style: DeskGlass.text(14.5, weight: FontWeight.w900)),
              ),
              Container(
                padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 5),
                decoration: BoxDecoration(color: Colors.white, borderRadius: BorderRadius.circular(10)),
                child: PaymentMethodIcons.officialCardRow(height: 20),
              ),
            ],
          ),
          const SizedBox(height: 16),
          if (_noWebview && DeskCardFields.supported)
            Text(l10n.translate('deskCardNoWebview'), style: DeskGlass.text(13.5, height: 1.6))
          else
            IgnorePointer(
              ignoring: busy,
              child: DeskCardFields(
                controller: _cardCtl,
                frameUrl: '${ref.read(serverBaseUrlProvider)}/desktop/stripe/card-frame',
                publishableKey: _pk,
                lang: ar ? 'ar' : 'en',
                labels: {
                  'number': l10n.translate('deskCardNumber'),
                  'exp': l10n.translate('deskCardExpiry'),
                  'cvc': l10n.translate('deskCardCvc'),
                },
                // The test machine (not Windows) draws the same fields.
                preview: !DeskCardFields.supported,
                onComplete: (v) => setState(() => _cardComplete = v),
                onResult: _onCardResult,
                onUnavailable: () => setState(() => _noWebview = true),
              ),
            ),
          if (_cardError != null) ...[
            const SizedBox(height: 4),
            Row(
              children: [
                const Icon(Icons.error_outline_rounded, size: 18, color: Color(0xFFFFC2CB)),
                const SizedBox(width: 8),
                Expanded(
                  child: Text(_cardError!, style: DeskGlass.text(13, weight: FontWeight.w700).copyWith(color: const Color(0xFFFFC2CB))),
                ),
              ],
            ),
          ],
        ],
      ),
    );

    final fallback = _noWebview && DeskCardFields.supported;
    final payButton = SizedBox(
      width: double.infinity,
      child: GlassButton(
        filled: true,
        height: 54,
        busy: busy,
        icon: Icons.lock_rounded,
        label: fallback ? l10n.translate('deskCardPay') : '${l10n.translate('subPayNow')} • $amount',
        onTap: fallback
            ? _payByCard
            : (_cardComplete && !busy ? _payInApp : null),
      ),
    );

    final Widget body = switch (_stage) {
      _CardStage.done => Column(
          key: const ValueKey('done'),
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Row(
              children: [
                TweenAnimationBuilder<double>(
                  tween: Tween(begin: 0.4, end: 1),
                  duration: const Duration(milliseconds: 500),
                  curve: Curves.elasticOut,
                  builder: (_, v, child) => Transform.scale(scale: v, child: child),
                  child: Container(
                    width: 54,
                    height: 54,
                    decoration: BoxDecoration(shape: BoxShape.circle, color: DeskGlass.ok.withAlpha(60)),
                    child: const Icon(Icons.check_rounded, color: Colors.white, size: 34),
                  ),
                ),
                const SizedBox(width: 14),
                Expanded(
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Text(l10n.translate('deskCardDone'), style: DeskGlass.text(19, weight: FontWeight.w900)),
                      Text(l10n.translate('deskCardDoneBody'), style: DeskGlass.text(13, alpha: 0.8)),
                    ],
                  ),
                ),
              ],
            ),
            const SizedBox(height: 18),
            GlassButton(
              filled: true,
              height: 52,
              minWidth: 220,
              icon: Icons.login_rounded,
              label: l10n.translate('deskPlanEnter'),
              onTap: () => Navigator.of(context).pop(true),
            ),
          ],
        ),
      _CardStage.waiting => Column(
          key: const ValueKey('waiting'),
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Row(
              children: [
                const SizedBox(
                  width: 26,
                  height: 26,
                  child: CircularProgressIndicator(strokeWidth: 2.6, color: Colors.white),
                ),
                const SizedBox(width: 14),
                Expanded(
                  child: Text(
                    l10n.translate(fallback ? 'deskCardWaiting' : 'deskCardConfirming'),
                    style: DeskGlass.text(14.5, height: 1.6),
                  ),
                ),
              ],
            ),
            if (fallback) ...[
              const SizedBox(height: 16),
              Wrap(
                spacing: 12,
                runSpacing: 12,
                children: [
                  GlassButton(
                    icon: Icons.open_in_new_rounded,
                    label: l10n.translate('deskCardReopen'),
                    onTap: _openCheckout,
                  ),
                  GlassButton(
                    icon: Icons.close_rounded,
                    label: l10n.translate('cancel'),
                    onTap: () {
                      _poll?.cancel();
                      setState(() => _stage = _CardStage.idle);
                    },
                  ),
                ],
              ),
            ],
          ],
        ),
      _ => Column(
          key: const ValueKey('form'),
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            header,
            const SizedBox(height: 16),
            details,
            const SizedBox(height: 14),
            line(Icons.autorenew_rounded, l10n.translate('deskCardRenewSaved')),
            const SizedBox(height: 18),
            if (_stage == _CardStage.failed && fallback) ...[
              GlassChip(
                icon: Icons.error_outline_rounded,
                text: l10n.translate('deskCardFailed'),
                color: const Color(0xFFFFA3AF),
              ),
              const SizedBox(height: 14),
            ],
            payButton,
            const SizedBox(height: 12),
            Row(
              mainAxisAlignment: MainAxisAlignment.center,
              children: [
                Icon(Icons.lock_outline_rounded, size: 14, color: Colors.white.withAlpha(170)),
                const SizedBox(width: 6),
                Text(l10n.translate('subPaySecuredByStripe'), style: DeskGlass.text(12, alpha: .7)),
              ],
            ),
          ],
        ),
    };

    return GlassPanel(
      padding: const EdgeInsets.all(24),
      child: AnimatedSize(
        duration: const Duration(milliseconds: 260),
        alignment: AlignmentDirectional.topStart,
        child: body,
      ),
    );
  }
}

class _BackButton extends StatelessWidget {
  const _BackButton({required this.onTap});
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) => Tooltip(
    message: AppLocalizations.of(context).translate('back'),
    child: GlassButton(
      label: '',
      minWidth: 44,
      height: 44,
      icon: Directionality.of(context) == TextDirection.rtl
          ? Icons.arrow_forward_rounded
          : Icons.arrow_back_rounded,
      onTap: onTap,
    ),
  );
}

class _Summary extends StatelessWidget {
  const _Summary({required this.plan, required this.ar});
  final Map<String, dynamic> plan;
  final bool ar;

  @override
  Widget build(BuildContext context) {
    final l10n = AppLocalizations.of(context);
    final name =
        '${plan[ar ? 'name_ar' : 'name_en'] ?? l10n.translate('deskPlanName')}';
    Widget row(String k, String v) => Padding(
      padding: const EdgeInsets.symmetric(vertical: 7),
      child: Row(
        children: [
          Expanded(child: Text(k, style: DeskGlass.text(13, alpha: 0.72))),
          Text(v, style: DeskGlass.text(14, weight: FontWeight.w800)),
        ],
      ),
    );
    return GlassPanel(
      strong: true,
      radius: 26,
      padding: const EdgeInsets.all(26),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Text(
            l10n.translate('deskSubSummary'),
            style: DeskGlass.text(13, weight: FontWeight.w800, alpha: 0.75),
          ),
          const SizedBox(height: 10),
          Row(
            children: [
              Container(
                width: 46,
                height: 46,
                decoration: BoxDecoration(
                  borderRadius: BorderRadius.circular(14),
                  color: Colors.white.withAlpha(28),
                  border: Border.all(color: Colors.white.withAlpha(70)),
                ),
                child: const Icon(
                  Icons.desktop_windows_rounded,
                  color: Colors.white,
                ),
              ),
              const SizedBox(width: 12),
              Expanded(
                child: Text(
                  name,
                  style: DeskGlass.text(20, weight: FontWeight.w900),
                ),
              ),
            ],
          ),
          const SizedBox(height: 18),
          Directionality(
            textDirection: TextDirection.ltr,
            child: Row(
              mainAxisAlignment: ar
                  ? MainAxisAlignment.end
                  : MainAxisAlignment.start,
              crossAxisAlignment: CrossAxisAlignment.end,
              children: [
                Text(
                  deskAmount(plan['price']),
                  style: DeskGlass.text(44, weight: FontWeight.w900, height: 1),
                ),
                const SizedBox(width: 6),
                Padding(
                  padding: const EdgeInsets.only(bottom: 6),
                  child: Text(
                    '${plan['currency'] ?? 'USD'}',
                    style: DeskGlass.text(
                      16,
                      weight: FontWeight.w800,
                    ).copyWith(color: DeskGlass.rose),
                  ),
                ),
              ],
            ),
          ),
          const SizedBox(height: 14),
          Container(height: 1, color: Colors.white.withAlpha(36)),
          const SizedBox(height: 8),
          row(
            l10n.translate('deskSubPeriod'),
            l10n.translate(
              'deskPlanPeriod',
              params: {'days': '${plan['duration_days'] ?? 365}'},
            ),
          ),
          row(
            l10n.translate('deskSubDevice'),
            l10n.translate('deskEditionLabel'),
          ),
          row(
            l10n.translate('deskSubSection'),
            l10n.translate('deskSubSectionValue'),
          ),
        ],
      ),
    );
  }
}

class _MethodTile extends StatefulWidget {
  const _MethodTile({
    required this.icon,
    required this.title,
    required this.subtitle,
    required this.selected,
    required this.onTap,
  });
  final IconData icon;
  final String title;
  final String subtitle;
  final bool selected;
  final VoidCallback? onTap;

  @override
  State<_MethodTile> createState() => _MethodTileState();
}

class _MethodTileState extends State<_MethodTile> {
  bool _hover = false;

  @override
  Widget build(BuildContext context) {
    final sel = widget.selected;
    return MouseRegion(
      cursor: SystemMouseCursors.click,
      onEnter: (_) => setState(() => _hover = true),
      onExit: (_) => setState(() => _hover = false),
      child: GestureDetector(
        onTap: widget.onTap,
        child: AnimatedContainer(
          duration: const Duration(milliseconds: 200),
          padding: const EdgeInsets.all(18),
          decoration: BoxDecoration(
            borderRadius: BorderRadius.circular(20),
            gradient: LinearGradient(
              begin: Alignment.topLeft,
              end: Alignment.bottomRight,
              colors: sel
                  ? [Colors.white.withAlpha(70), Colors.white.withAlpha(26)]
                  : [
                      Colors.white.withAlpha(_hover ? 34 : 18),
                      Colors.white.withAlpha(_hover ? 12 : 5),
                    ],
            ),
            border: Border.all(
              color: sel
                  ? Colors.white.withAlpha(200)
                  : Colors.white.withAlpha(_hover ? 80 : 36),
              width: sel ? 1.5 : 1,
            ),
            boxShadow: sel
                ? [
                    BoxShadow(
                      color: Colors.black.withAlpha(60),
                      blurRadius: 20,
                      offset: const Offset(0, 8),
                    ),
                  ]
                : const [],
          ),
          child: Row(
            children: [
              AnimatedScale(
                duration: const Duration(milliseconds: 180),
                scale: _hover || sel ? 1.1 : 1,
                child: Container(
                  width: 48,
                  height: 48,
                  decoration: BoxDecoration(
                    borderRadius: BorderRadius.circular(14),
                    color: sel ? Colors.white : Colors.white.withAlpha(26),
                  ),
                  child: Icon(
                    widget.icon,
                    color: sel ? DeskColors.blood : Colors.white,
                    size: 24,
                  ),
                ),
              ),
              const SizedBox(width: 14),
              Expanded(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Text(
                      widget.title,
                      style: DeskGlass.text(16, weight: FontWeight.w900),
                    ),
                    Text(
                      widget.subtitle,
                      style: DeskGlass.text(12, alpha: 0.72),
                    ),
                  ],
                ),
              ),
              AnimatedOpacity(
                duration: const Duration(milliseconds: 200),
                opacity: sel ? 1 : 0,
                child: const Icon(
                  Icons.check_circle_rounded,
                  color: Colors.white,
                ),
              ),
            ],
          ),
        ),
      ),
    );
  }
}

class _CountrySection extends StatelessWidget {
  const _CountrySection({
    required this.flag,
    required this.title,
    required this.open,
    required this.onToggle,
    required this.children,
  });
  final String flag;
  final String title;
  final bool open;
  final VoidCallback onToggle;
  final List<Widget> children;

  @override
  Widget build(BuildContext context) {
    return GlassPanel(
      padding: EdgeInsets.zero,
      radius: 20,
      child: Column(
        children: [
          InkWell(
            onTap: onToggle,
            borderRadius: BorderRadius.circular(20),
            child: Padding(
              padding: const EdgeInsets.symmetric(horizontal: 18, vertical: 14),
              child: Row(
                children: [
                  // A light badge keeps the marker readable on the liver glass
                  // (owner 11-12: the red globe vanished on the red).
                  Container(
                    width: 38,
                    height: 38,
                    alignment: Alignment.center,
                    decoration: BoxDecoration(
                      color: Colors.white.withAlpha(235),
                      shape: BoxShape.circle,
                      boxShadow: [
                        BoxShadow(
                          color: Colors.black.withAlpha(40),
                          blurRadius: 8,
                        ),
                      ],
                    ),
                    child: flag.isEmpty
                        ? const Icon(
                            Icons.public_rounded,
                            size: 24,
                            color: Color(0xFF1565C0),
                          )
                        // Drawn, not emoji: Windows shows emoji flags as letters.
                        : ClipOval(
                            child: SizedBox(
                              width: 28,
                              height: 28,
                              child: CustomPaint(painter: _Flag(flag)),
                            ),
                          ),
                  ),
                  const SizedBox(width: 12),
                  Expanded(
                    child: Text(
                      title,
                      style: DeskGlass.text(15, weight: FontWeight.w800),
                    ),
                  ),
                  AnimatedRotation(
                    turns: open ? 0.5 : 0,
                    duration: const Duration(milliseconds: 200),
                    child: const Icon(
                      Icons.keyboard_arrow_down_rounded,
                      color: Colors.white,
                    ),
                  ),
                ],
              ),
            ),
          ),
          AnimatedSize(
            duration: const Duration(milliseconds: 250),
            curve: Curves.easeInOut,
            alignment: Alignment.topCenter,
            child: open
                ? Padding(
                    padding: const EdgeInsets.fromLTRB(14, 0, 14, 14),
                    child: LayoutBuilder(
                      builder: (context, box) {
                        final cols = box.maxWidth >= 640 ? 2 : 1;
                        final w = (box.maxWidth - (cols - 1) * 12) / cols;
                        return Wrap(
                          spacing: 12,
                          runSpacing: 12,
                          children: [
                            for (final c in children)
                              SizedBox(width: w, child: c),
                          ],
                        );
                      },
                    ),
                  )
                : const SizedBox(width: double.infinity),
          ),
        ],
      ),
    );
  }
}

class _AccountCard extends StatelessWidget {
  const _AccountCard({
    required this.id,
    required this.logos,
    required this.title,
    required this.holder,
    required this.number,
    this.label,
    this.currency,
  }) : open = false,
       onToggle = null;

  _AccountCard.withState(
    _AccountCard c, {
    required this.open,
    required this.onToggle,
  }) : id = c.id,
       logos = c.logos,
       title = c.title,
       holder = c.holder,
       number = c.number,
       label = c.label,
       currency = c.currency;

  final String id;
  final bool open;
  final VoidCallback? onToggle;
  final List<String> logos;
  final String title;
  final String holder;
  final String number;
  final String? label;
  final String? currency;

  Widget _logo(String asset, double size) => Container(
    width: size,
    height: size,
    decoration: BoxDecoration(
      color: Colors.white,
      borderRadius: BorderRadius.circular(12),
      border: Border.all(color: Colors.white.withAlpha(120)),
    ),
    child: ClipRRect(
      borderRadius: BorderRadius.circular(11),
      child: Image.asset(asset, width: size, height: size, fit: BoxFit.cover),
    ),
  );

  @override
  Widget build(BuildContext context) {
    final l10n = AppLocalizations.of(context);
    final many = logos.length > 2;
    return AnimatedContainer(
      duration: const Duration(milliseconds: 200),
      decoration: BoxDecoration(
        color: open ? Colors.white.withAlpha(22) : Colors.black.withAlpha(40),
        borderRadius: BorderRadius.circular(18),
        border: Border.all(
          color: Colors.white.withAlpha(open ? 120 : 34),
          width: open ? 1.4 : 1,
        ),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          InkWell(
            onTap: onToggle,
            borderRadius: BorderRadius.circular(18),
            child: Padding(
              padding: const EdgeInsets.all(14),
              child: Row(
                children: [
                  if (!many) ...[
                    for (final l in logos) ...[
                      _logo(l, 44),
                      const SizedBox(width: 8),
                    ],
                  ] else
                    Container(
                      width: 44,
                      height: 44,
                      decoration: BoxDecoration(
                        borderRadius: BorderRadius.circular(12),
                        color: Colors.white.withAlpha(28),
                      ),
                      child: const Icon(
                        Icons.swap_horiz_rounded,
                        color: Colors.white,
                      ),
                    ),
                  const SizedBox(width: 4),
                  Expanded(
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        Text(
                          title,
                          style: DeskGlass.text(15, weight: FontWeight.w900),
                        ),
                        if (label != null)
                          Text(label!, style: DeskGlass.text(12, alpha: 0.7)),
                      ],
                    ),
                  ),
                  if (currency != null)
                    Container(
                      padding: const EdgeInsets.symmetric(
                        horizontal: 8,
                        vertical: 3,
                      ),
                      decoration: BoxDecoration(
                        color: Colors.white.withAlpha(26),
                        borderRadius: BorderRadius.circular(8),
                      ),
                      child: Text(
                        currency!,
                        style: DeskGlass.text(11, weight: FontWeight.w700),
                      ),
                    ),
                  const SizedBox(width: 6),
                  AnimatedRotation(
                    turns: open ? 0.5 : 0,
                    duration: const Duration(milliseconds: 200),
                    child: const Icon(
                      Icons.keyboard_arrow_down_rounded,
                      color: Colors.white,
                    ),
                  ),
                ],
              ),
            ),
          ),
          AnimatedSize(
            duration: const Duration(milliseconds: 250),
            curve: Curves.easeInOut,
            alignment: Alignment.topCenter,
            child: !open
                ? const SizedBox(width: double.infinity)
                : Padding(
                    padding: const EdgeInsets.fromLTRB(14, 0, 14, 14),
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        if (many) ...[
                          const SizedBox(height: 10),
                          Wrap(
                            spacing: 8,
                            runSpacing: 8,
                            children: [for (final l in logos) _logo(l, 40)],
                          ),
                        ],
                        const SizedBox(height: 12),
                        Row(
                          children: [
                            Icon(
                              Icons.person_rounded,
                              size: 16,
                              color: DeskGlass.rose,
                            ),
                            const SizedBox(width: 6),
                            Expanded(
                              child: Text(
                                l10n.translate(
                                  'deskHolder',
                                  params: {'name': holder},
                                ),
                                style: DeskGlass.text(12.5, alpha: 0.85),
                              ),
                            ),
                          ],
                        ),
                        const SizedBox(height: 8),
                        Container(
                          padding: const EdgeInsetsDirectional.fromSTEB(
                            14,
                            6,
                            6,
                            6,
                          ),
                          decoration: BoxDecoration(
                            color: Colors.white.withAlpha(20),
                            borderRadius: BorderRadius.circular(12),
                          ),
                          child: Row(
                            children: [
                              Expanded(
                                child: SelectableText(
                                  number,
                                  style: DeskGlass.text(
                                    16,
                                    weight: FontWeight.w900,
                                  ).copyWith(letterSpacing: 0.6),
                                ),
                              ),
                              IconButton(
                                tooltip: l10n.translate('copy'),
                                icon: const Icon(
                                  Icons.copy_rounded,
                                  size: 18,
                                  color: Colors.white,
                                ),
                                onPressed: () {
                                  Clipboard.setData(
                                    ClipboardData(text: number),
                                  );
                                  ScaffoldMessenger.of(context).showSnackBar(
                                    SnackBar(
                                      behavior: SnackBarBehavior.floating,
                                      backgroundColor: DeskColors.blood,
                                      duration: const Duration(seconds: 1),
                                      content: Text(
                                        l10n.translate('copied'),
                                        style: const TextStyle(
                                          fontFamily: 'Cairo',
                                        ),
                                      ),
                                    ),
                                  );
                                },
                              ),
                            ],
                          ),
                        ),
                      ],
                    ),
                  ),
          ),
        ],
      ),
    );
  }
}

class _ProofDrop extends StatelessWidget {
  const _ProofDrop({
    required this.proofs,
    required this.busy,
    required this.onPick,
    required this.onRemove,
  });
  final List<PlatformFile> proofs;
  final bool busy;
  final VoidCallback onPick;
  final ValueChanged<PlatformFile> onRemove;

  @override
  Widget build(BuildContext context) {
    final l10n = AppLocalizations.of(context);
    return GlassPanel(
      padding: const EdgeInsets.all(18),
      radius: 20,
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          InkWell(
            borderRadius: BorderRadius.circular(16),
            onTap: busy ? null : onPick,
            child: Container(
              height: 96,
              decoration: BoxDecoration(
                borderRadius: BorderRadius.circular(16),
                border: Border.all(
                  color: Colors.white.withAlpha(90),
                  width: 1.4,
                ),
                color: Colors.white.withAlpha(10),
              ),
              child: Row(
                mainAxisAlignment: MainAxisAlignment.center,
                children: [
                  const Icon(
                    Icons.cloud_upload_rounded,
                    color: Colors.white,
                    size: 30,
                  ),
                  const SizedBox(width: 12),
                  Text(
                    l10n.translate('deskProofDrop'),
                    style: DeskGlass.text(14, weight: FontWeight.w700),
                  ),
                ],
              ),
            ),
          ),
          if (proofs.isNotEmpty) ...[
            const SizedBox(height: 12),
            Wrap(
              spacing: 10,
              runSpacing: 10,
              children: [
                for (final f in proofs)
                  Stack(
                    clipBehavior: Clip.none,
                    children: [
                      ClipRRect(
                        borderRadius: BorderRadius.circular(12),
                        child: Image.memory(
                          f.bytes!,
                          width: 84,
                          height: 84,
                          fit: BoxFit.cover,
                          errorBuilder: (_, _, _) => Container(
                            width: 84,
                            height: 84,
                            color: Colors.white.withAlpha(30),
                            child: const Icon(
                              Icons.image_rounded,
                              color: Colors.white,
                            ),
                          ),
                        ),
                      ),
                      PositionedDirectional(
                        top: -6,
                        end: -6,
                        child: InkWell(
                          onTap: () => onRemove(f),
                          child: Container(
                            padding: const EdgeInsets.all(3),
                            decoration: const BoxDecoration(
                              color: Colors.white,
                              shape: BoxShape.circle,
                            ),
                            child: const Icon(
                              Icons.close_rounded,
                              size: 14,
                              color: DeskColors.blood,
                            ),
                          ),
                        ),
                      ),
                    ],
                  ),
              ],
            ),
          ],
        ],
      ),
    );
  }
}


/// Yemen and Syria flags, drawn (Windows has no emoji flags).
class _Flag extends CustomPainter {
  _Flag(this.code);
  final String code;

  @override
  void paint(Canvas canvas, Size size) {
    final colors = code == 'sy'
        ? const [Color(0xFF007A3D), Colors.white, Colors.black]
        : const [Color(0xFFCE1126), Colors.white, Colors.black];
    final h = size.height / 3;
    for (var i = 0; i < 3; i++) {
      canvas.drawRect(Rect.fromLTWH(0, h * i, size.width, h + .5), Paint()..color = colors[i]);
    }
    if (code == 'sy') {
      final star = Paint()..color = const Color(0xFFCE1126);
      for (final x in [.3, .5, .7]) {
        canvas.drawPath(_star(Offset(size.width * x, size.height / 2), h * .42), star);
      }
    }
  }

  Path _star(Offset c, double r) {
    final path = Path();
    for (var i = 0; i < 10; i++) {
      final rr = i.isEven ? r : r * .45;
      final a = -math.pi / 2 + i * math.pi / 5;
      final p = Offset(c.dx + rr * math.cos(a), c.dy + rr * math.sin(a));
      if (i == 0) {
        path.moveTo(p.dx, p.dy);
      } else {
        path.lineTo(p.dx, p.dy);
      }
    }
    return path..close();
  }

  @override
  bool shouldRepaint(_Flag old) => old.code != code;
}
