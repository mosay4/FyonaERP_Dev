import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../../../core/theme/app_colors.dart';
import '../auth2_api.dart';
import '../auth2_models.dart';
import '../auth2_service.dart';
import '../auth2_strings.dart';
import '../widgets/auth2_widgets.dart';
import '../widgets/otp_view.dart';

/// Owner 06-12: «التصفير ما يتم عبر أي جهاز فرعي إلا بعد إرسال رمز التحقق
/// للجهاز الرئيسي أو واتساب للرقم المربوط بالحساب، وإذا كان الجهاز الرئيسي
/// يقدر يصفر مباشرة بدون تحقق».
///
/// Returns the grant /branches/reset-all needs, or null (cancelled / error
/// already shown). The primary device gets it at once with its own key.
Future<String?> obtainBusinessResetGrant(BuildContext context, WidgetRef ref) async {
  final service = ref.read(auth2ServiceProvider);
  final ar = Localizations.localeOf(context).languageCode != 'en';
  final messenger = ScaffoldMessenger.maybeOf(context);
  void fail(Object e) => messenger?.showSnackBar(SnackBar(
        backgroundColor: AppColors.danger,
        content: Text(
          e is Auth2Exception ? auth2ErrorTextOf(context, e) : (ar ? 'تعذّر التحقق، حاول مجدداً' : 'Could not verify, try again'),
          style: const TextStyle(fontFamily: 'Cairo'),
        ),
      ));
  final BusinessResetOptions options;
  try {
    options = await service.businessResetOptions();
  } catch (e) {
    if (context.mounted) fail(e);
    return null;
  }
  if (options.isPrimary) {
    try {
      return await service.businessResetAuthorize(mode: 'primary');
    } catch (e) {
      if (context.mounted) fail(e);
      return null;
    }
  }
  if (!context.mounted) return null;
  return Navigator.of(context, rootNavigator: true).push<String>(MaterialPageRoute(
    builder: (_) => BusinessResetVerifyPage(options: options),
  ));
}

class BusinessResetVerifyPage extends ConsumerStatefulWidget {
  const BusinessResetVerifyPage({super.key, required this.options});
  final BusinessResetOptions options;

  @override
  ConsumerState<BusinessResetVerifyPage> createState() => _BusinessResetVerifyPageState();
}

class _BusinessResetVerifyPageState extends ConsumerState<BusinessResetVerifyPage> {
  OtpChallenge? _challenge;
  String? _busyChannel;
  String? _error;

  bool get _ar => Localizations.localeOf(context).languageCode != 'en';
  String _t(String ar, String en) => _ar ? ar : en;

  Future<void> _ask(String channel) async {
    if (_busyChannel != null) return;
    setState(() {
      _busyChannel = channel;
      _error = null;
    });
    try {
      final c = await ref.read(auth2ServiceProvider).businessResetCode(channel);
      if (!mounted) return;
      setState(() {
        _busyChannel = null;
        _challenge = c;
      });
    } catch (e) {
      if (!mounted) return;
      setState(() {
        _busyChannel = null;
        _error = auth2ErrorTextOf(context, e);
      });
    }
  }

  Future<void> _verify(String code) async {
    final c = _challenge!;
    final grant = await ref
        .read(auth2ServiceProvider)
        .businessResetAuthorize(mode: 'code', challengeId: c.challengeId, code: code);
    if (mounted) Navigator.of(context).pop(grant);
  }

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      backgroundColor: AppColors.background,
      appBar: AppBar(
        title: Text(_t('تأكيد تصفير الحساب', 'Confirm the reset'),
            style: const TextStyle(fontFamily: 'Cairo', fontWeight: FontWeight.w700)),
        leading: BackButton(onPressed: () {
          if (_challenge != null) {
            setState(() => _challenge = null);
          } else {
            Navigator.of(context).pop();
          }
        }),
      ),
      body: SafeArea(
        child: Center(
          child: SingleChildScrollView(
            padding: const EdgeInsets.fromLTRB(20, 12, 20, 28),
            child: ConstrainedBox(
              constraints: const BoxConstraints(maxWidth: 460),
              child: _challenge == null ? _choices() : _code(),
            ),
          ),
        ),
      ),
    );
  }

  Widget _choices() {
    final o = widget.options;
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        Container(
          padding: const EdgeInsets.all(16),
          decoration: BoxDecoration(
            color: AppColors.danger.withAlpha(20),
            borderRadius: BorderRadius.circular(18),
          ),
          child: Row(
            children: [
              const Icon(Icons.shield_outlined, color: AppColors.danger, size: 30),
              const SizedBox(width: 12),
              Expanded(
                child: Text(
                  _t('هذا جهاز فرعي. لتصفير حساب الأعمال أكّد العملية برمز من جهازك الرئيسي أو عبر واتساب.',
                      'This is a secondary device. Confirm the reset with a code from your primary device or by WhatsApp.'),
                  style: TextStyle(fontFamily: 'Cairo', fontSize: 13, height: 1.6, color: AppColors.textPrimary),
                ),
              ),
            ],
          ),
        ),
        const SizedBox(height: 16),
        if (o.canDevice)
          _option(
            key: const Key('reset_code_device'),
            channel: 'device',
            icon: Icons.phonelink_lock_rounded,
            title: _t('رمز على جهازي الرئيسي', 'Code on my primary device'),
            subtitle: o.primaryName == null
                ? _t('مجاني — يظهر في التطبيق', 'Free — shown in the app')
                : _t('يظهر في التطبيق على «${o.primaryName}»', 'Shown in the app on «${o.primaryName}»'),
          ),
        if (o.canWhatsapp)
          _option(
            key: const Key('reset_code_whatsapp'),
            channel: 'whatsapp',
            icon: Icons.chat_rounded,
            title: _t('رمز عبر واتساب', 'Code by WhatsApp'),
            subtitle: o.phoneHint == null
                ? _t('إلى الرقم المربوط بالحساب', 'To the number of the account')
                : _t('إلى الرقم \u2066${o.phoneHint}\u2069', 'To \u2066${o.phoneHint}\u2069'),
          ),
        if (!o.canDevice && !o.canWhatsapp)
          Auth2ErrorBox(_t('لا توجد طريقة تحقق متاحة. صفّر الحساب من جهازك الرئيسي.',
              'No way to verify here. Reset from your primary device.')),
        if (_error != null) Auth2ErrorBox(_error!),
      ],
    );
  }

  Widget _option({
    required Key key,
    required String channel,
    required IconData icon,
    required String title,
    required String subtitle,
  }) {
    final busy = _busyChannel == channel;
    return Padding(
      padding: const EdgeInsets.only(bottom: 10),
      child: Material(
        color: AppColors.surface,
        shape: RoundedRectangleBorder(
          borderRadius: BorderRadius.circular(16),
          side: BorderSide(color: AppColors.border),
        ),
        clipBehavior: Clip.antiAlias,
        child: InkWell(
          key: key,
          onTap: () => _ask(channel),
          child: Padding(
            padding: const EdgeInsets.all(14),
            child: Row(
              children: [
                Container(
                  width: 44,
                  height: 44,
                  decoration: BoxDecoration(
                      color: AppColors.primary.withAlpha(26), borderRadius: BorderRadius.circular(12)),
                  child: Icon(icon, color: AppColors.primary),
                ),
                const SizedBox(width: 12),
                Expanded(
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Text(title,
                          style: TextStyle(
                              fontFamily: 'Cairo',
                              fontSize: 14,
                              fontWeight: FontWeight.w800,
                              color: AppColors.textPrimary)),
                      Text(subtitle,
                          style: TextStyle(fontFamily: 'Cairo', fontSize: 12, color: AppColors.textSecondary)),
                    ],
                  ),
                ),
                busy
                    ? const SizedBox(width: 20, height: 20, child: CircularProgressIndicator(strokeWidth: 2))
                    : Icon(Icons.chevron_right, color: AppColors.textDisabled),
              ],
            ),
          ),
        ),
      ),
    );
  }

  Widget _code() {
    final c = _challenge!;
    final api = ref.read(auth2ApiProvider);
    return OtpView(
      key: ValueKey(c.challengeId),
      challenge: c,
      destination: widget.options.phoneHint ?? '',
      primaryDeviceName: widget.options.primaryName,
      loadStatus: api.otpStatus,
      onVerify: _verify,
    );
  }
}
