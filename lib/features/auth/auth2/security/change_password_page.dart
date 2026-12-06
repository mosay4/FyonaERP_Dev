import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:go_router/go_router.dart';

import '../../../../core/router/route_names.dart';
import '../../../../core/theme/app_colors.dart';
import '../../presentation/providers/auth_provider.dart';
import '../auth2_api.dart';
import '../auth2_models.dart';
import '../auth2_service.dart';
import '../auth2_strings.dart';
import '../widgets/auth2_widgets.dart';
import '../widgets/otp_view.dart';

/// Change password — its own page (owner 06-12: the old inline form in the
/// profile squeezed its buttons).
///
/// Which way this device uses is decided by the server:
/// * the PRIMARY device: new password twice — no old password, no code (its
///   own device key proves it);
/// * another device: the current password, or — «forgot password» — a code
///   that only the primary device shows (never a paid message);
/// * no way left (primary lost): sign out and reset by the phone number.
class ChangePasswordPage extends ConsumerStatefulWidget {
  const ChangePasswordPage({super.key});

  @override
  ConsumerState<ChangePasswordPage> createState() => _ChangePasswordPageState();
}

enum _Way { current, forgot }

class _ChangePasswordPageState extends ConsumerState<ChangePasswordPage> {
  final _form = GlobalKey<FormState>();
  final _current = TextEditingController();
  final _new = TextEditingController();
  final _confirm = TextEditingController();

  PasswordChangeOptions? _options;
  Object? _loadError;
  _Way _way = _Way.current;
  bool _signOutAll = false;
  bool _busy = false;
  String? _error;
  OtpChallenge? _challenge; // waiting for the primary device's code
  bool _done = false;

  bool get _ar => Localizations.localeOf(context).languageCode != 'en';
  String _t(String ar, String en) => _ar ? ar : en;

  @override
  void initState() {
    super.initState();
    _load();
  }

  @override
  void dispose() {
    _current.dispose();
    _new.dispose();
    _confirm.dispose();
    super.dispose();
  }

  Future<void> _load() async {
    setState(() => _loadError = null);
    try {
      final o = await ref.read(auth2ServiceProvider).passwordChangeOptions();
      if (!mounted) return;
      setState(() {
        _options = o;
        // Nothing to remember on an account without a password.
        if (!o.hasPassword && o.canCode) _way = _Way.forgot;
      });
    } catch (e) {
      if (mounted) setState(() => _loadError = e);
    }
  }

  String get _mode {
    if (_options?.isPrimary == true) return 'primary';
    return _way == _Way.current ? 'current' : 'code';
  }

  String? _validateNew(String? v) {
    final p = v ?? '';
    if (p.length < 8) return _t('8 أحرف على الأقل', 'At least 8 characters');
    if (_mode == 'current' && p == _current.text) {
      return _t('اختر كلمة مرور مختلفة عن الحالية', 'Choose a password different from the current one');
    }
    return null;
  }

  String? _validateConfirm(String? v) =>
      v != _new.text ? _t('كلمتا المرور غير متطابقتين', 'Passwords do not match') : null;

  Future<void> _submit() async {
    if (_busy || !(_form.currentState?.validate() ?? false)) return;
    if (_mode == 'code') return _askPrimary();
    await _change();
  }

  Future<void> _change({String? challengeId, String? code}) async {
    setState(() {
      _busy = true;
      _error = null;
    });
    try {
      final all = await ref.read(auth2ServiceProvider).passwordChange(
            mode: _mode,
            newPassword: _new.text,
            currentPassword: _mode == 'current' ? _current.text : null,
            challengeId: challengeId,
            code: code,
            signOutAll: _signOutAll,
          );
      if (!mounted) return;
      setState(() {
        _busy = false;
        _done = true;
        _challenge = null;
      });
      if (all) {
        // Every device signs in again with the new password, this one too.
        await Future<void>.delayed(const Duration(milliseconds: 1400));
        await ref.read(authProvider.notifier).logout();
      }
    } on Auth2Exception catch (e) {
      if (!mounted) rethrow;
      setState(() {
        _busy = false;
        _error = auth2ErrorTextOf(context, e);
      });
      // The code screen shows its own error for a wrong code.
      if (code != null) rethrow;
    } catch (e) {
      if (!mounted) return;
      setState(() {
        _busy = false;
        _error = auth2ErrorTextOf(context, e);
      });
    }
  }

  Future<void> _askPrimary() async {
    setState(() {
      _busy = true;
      _error = null;
    });
    try {
      final c = await ref.read(auth2ServiceProvider).passwordChangeCode();
      if (!mounted) return;
      setState(() {
        _busy = false;
        _challenge = c;
      });
    } catch (e) {
      if (!mounted) return;
      setState(() {
        _busy = false;
        _error = auth2ErrorTextOf(context, e);
      });
    }
  }

  Future<void> _resetByPhone() async {
    final ok = await showDialog<bool>(
      context: context,
      builder: (ctx) => AlertDialog(
        title: Text(_t('استعادة عبر رقم الهاتف', 'Reset with your phone number'),
            style: const TextStyle(fontFamily: 'Cairo', fontWeight: FontWeight.w800)),
        content: Text(
          _t('سيتم تسجيل خروجك من هذا الجهاز، ثم يصلك رمز على رقمك لتعيين كلمة مرور جديدة. '
                  'بعدها تسجّل الدخول من جديد على أجهزتك.',
              'You will be signed out here, then a code is sent to your number to set a new password. '
                  'Your devices sign in again afterwards.'),
          style: const TextStyle(fontFamily: 'Cairo', height: 1.6),
        ),
        actions: [
          TextButton(
              onPressed: () => Navigator.pop(ctx, false),
              child: Text(_t('إلغاء', 'Cancel'), style: const TextStyle(fontFamily: 'Cairo'))),
          FilledButton(
              onPressed: () => Navigator.pop(ctx, true),
              child: Text(_t('متابعة', 'Continue'), style: const TextStyle(fontFamily: 'Cairo'))),
        ],
      ),
    );
    if (ok != true || !mounted) return;
    final router = GoRouter.of(context);
    await ref.read(authProvider.notifier).logout();
    router.go(RouteNames.forgotPassword);
  }

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      backgroundColor: AppColors.background,
      appBar: AppBar(
        title: Text(_t('تغيير كلمة المرور', 'Change password'),
            style: const TextStyle(fontFamily: 'Cairo', fontWeight: FontWeight.w700)),
        leading: BackButton(onPressed: () {
          if (_challenge != null && !_done) {
            setState(() => _challenge = null);
          } else if (context.canPop()) {
            context.pop();
          }
        }),
      ),
      body: SafeArea(
        child: Center(
          child: SingleChildScrollView(
            padding: const EdgeInsets.fromLTRB(20, 12, 20, 28),
            child: ConstrainedBox(
              constraints: const BoxConstraints(maxWidth: 460),
              child: AnimatedSwitcher(
                duration: const Duration(milliseconds: 220),
                child: _body(context),
              ),
            ),
          ),
        ),
      ),
    );
  }

  Widget _body(BuildContext context) {
    if (_done) return _doneView();
    if (_options == null) {
      return _loadError == null
          ? const Padding(
              key: ValueKey('loading'),
              padding: EdgeInsets.only(top: 80),
              child: Center(child: CircularProgressIndicator()))
          : Column(
              key: const ValueKey('load_error'),
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                const SizedBox(height: 40),
                Auth2ErrorBox(auth2ErrorTextOf(context, _loadError!)),
                const SizedBox(height: 16),
                Auth2PrimaryButton(label: _t('إعادة المحاولة', 'Retry'), onPressed: _load),
              ],
            );
    }
    if (_challenge != null) return _codeView();
    return _formView(_options!);
  }

  // ── Header ──
  Widget _hero(PasswordChangeOptions o) {
    final (IconData icon, String title, String sub) = o.isPrimary
        ? (
            Icons.verified_user_rounded,
            _t('هذا جهازك الرئيسي', 'This is your primary device'),
            _t('اكتب كلمة المرور الجديدة مرتين — لا حاجة لكلمة المرور القديمة ولا لرمز تحقق.',
                'Type the new password twice — no old password and no code needed.'),
          )
        : (
            Icons.lock_reset_rounded,
            _t('تغيير كلمة المرور بأمان', 'Change your password safely'),
            o.canCode
                ? _t('أدخل كلمة المرور الحالية، أو إن نسيتها نرسل رمزاً إلى جهازك الرئيسي «${o.primaryName ?? ''}».',
                    'Enter the current password, or if you forgot it we send a code to your primary device «${o.primaryName ?? ''}».')
                : _t('أدخل كلمة المرور الحالية ثم الجديدة.', 'Enter the current password, then the new one.'),
          );
    return Container(
      padding: const EdgeInsets.all(18),
      decoration: BoxDecoration(
        gradient: LinearGradient(
          begin: AlignmentDirectional.topStart,
          end: AlignmentDirectional.bottomEnd,
          colors: [AppColors.primary, Color.lerp(AppColors.primary, Colors.black, 0.35)!],
        ),
        borderRadius: BorderRadius.circular(22),
        boxShadow: [
          BoxShadow(color: AppColors.primary.withAlpha(60), blurRadius: 18, offset: const Offset(0, 8)),
        ],
      ),
      child: Row(
        children: [
          Container(
            width: 52,
            height: 52,
            decoration: BoxDecoration(
              color: Colors.white.withAlpha(36),
              borderRadius: BorderRadius.circular(16),
            ),
            child: Icon(icon, color: Colors.white, size: 28),
          ),
          const SizedBox(width: 14),
          Expanded(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Text(title,
                    style: const TextStyle(
                        fontFamily: 'Cairo', fontSize: 16, fontWeight: FontWeight.w800, color: Colors.white)),
                const SizedBox(height: 2),
                Text(sub,
                    style: TextStyle(
                        fontFamily: 'Cairo', fontSize: 12.5, height: 1.5, color: Colors.white.withAlpha(225))),
              ],
            ),
          ),
        ],
      ),
    );
  }

  Widget _wayPicker(PasswordChangeOptions o) {
    Widget tab(_Way w, IconData icon, String label, Key key) {
      final on = _way == w;
      return Expanded(
        child: InkWell(
          key: key,
          borderRadius: BorderRadius.circular(12),
          onTap: () => setState(() {
            _way = w;
            _error = null;
          }),
          child: AnimatedContainer(
            duration: const Duration(milliseconds: 180),
            padding: const EdgeInsets.symmetric(vertical: 11, horizontal: 8),
            decoration: BoxDecoration(
              color: on ? AppColors.surface : Colors.transparent,
              borderRadius: BorderRadius.circular(12),
              boxShadow: on
                  ? [BoxShadow(color: Colors.black.withAlpha(18), blurRadius: 8, offset: const Offset(0, 2))]
                  : null,
            ),
            child: Row(
              mainAxisAlignment: MainAxisAlignment.center,
              children: [
                Icon(icon, size: 17, color: on ? AppColors.primary : AppColors.textSecondary),
                const SizedBox(width: 6),
                Flexible(
                  child: Text(label,
                      overflow: TextOverflow.ellipsis,
                      style: TextStyle(
                          fontFamily: 'Cairo',
                          fontSize: 12.5,
                          fontWeight: on ? FontWeight.w800 : FontWeight.w600,
                          color: on ? AppColors.textPrimary : AppColors.textSecondary)),
                ),
              ],
            ),
          ),
        ),
      );
    }

    return Container(
      padding: const EdgeInsets.all(4),
      decoration: BoxDecoration(
        color: AppColors.surfaceVariant,
        borderRadius: BorderRadius.circular(15),
      ),
      child: Row(
        children: [
          if (o.hasPassword)
            tab(_Way.current, Icons.password_rounded, _t('أتذكر كلمة المرور', 'I remember it'),
                const Key('pw_way_current')),
          tab(_Way.forgot, Icons.phonelink_lock_rounded, _t('نسيت كلمة المرور', 'Forgot password'),
              const Key('pw_way_forgot')),
        ],
      ),
    );
  }

  // A Material surface (not a coloured box): the switch row paints its ink on it.
  Widget _card({required List<Widget> children}) => Material(
        color: AppColors.surface,
        shape: RoundedRectangleBorder(
          borderRadius: BorderRadius.circular(18),
          side: BorderSide(color: AppColors.border),
        ),
        clipBehavior: Clip.antiAlias,
        child: Padding(
          padding: const EdgeInsets.all(16),
          child: Column(crossAxisAlignment: CrossAxisAlignment.stretch, children: children),
        ),
      );

  Widget _label(String text) => Padding(
        padding: const EdgeInsets.only(bottom: 6, top: 4),
        child: Text(text,
            style: TextStyle(
                fontFamily: 'Cairo', fontSize: 12.5, fontWeight: FontWeight.w700, color: AppColors.textSecondary)),
      );

  Widget _formView(PasswordChangeOptions o) {
    final secondary = !o.isPrimary;
    final forgot = secondary && _way == _Way.forgot;
    return Form(
      key: _form,
      child: Column(
        key: ValueKey('form_${o.isPrimary}_$_way'),
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          _hero(o),
          const SizedBox(height: 16),
          if (secondary && o.canCode) ...[
            _wayPicker(o),
            const SizedBox(height: 14),
          ],
          _card(children: [
            if (secondary && !forgot) ...[
              _label(_t('كلمة المرور الحالية', 'Current password')),
              Auth2PasswordField(
                fieldKey: const Key('pw_current'),
                controller: _current,
                hint: _t('كلمة المرور الحالية', 'Current password'),
                validator: (v) => (v ?? '').isEmpty ? _t('مطلوبة', 'Required') : null,
              ),
              const SizedBox(height: 10),
            ],
            _label(_t('كلمة المرور الجديدة', 'New password')),
            Auth2PasswordField(
              fieldKey: const Key('pw_new'),
              controller: _new,
              hint: _t('كلمة المرور الجديدة', 'New password'),
              validator: _validateNew,
              onChanged: (_) => setState(() {}),
            ),
            PasswordStrengthBar(password: _new.text),
            const SizedBox(height: 10),
            _label(_t('تأكيد كلمة المرور', 'Confirm password')),
            Auth2PasswordField(
              fieldKey: const Key('pw_confirm'),
              controller: _confirm,
              hint: _t('أعد كتابة كلمة المرور الجديدة', 'Type the new password again'),
              validator: _validateConfirm,
              textInputAction: TextInputAction.done,
              onSubmitted: _submit,
            ),
          ]),
          const SizedBox(height: 12),
          _card(children: [
            SwitchListTile.adaptive(
              key: const Key('pw_sign_out_all'),
              contentPadding: EdgeInsets.zero,
              value: _signOutAll,
              onChanged: (v) => setState(() => _signOutAll = v),
              title: Text(_t('تسجيل الخروج من جميع الأجهزة', 'Sign out of all devices'),
                  style: TextStyle(
                      fontFamily: 'Cairo', fontSize: 13.5, fontWeight: FontWeight.w700, color: AppColors.textPrimary)),
              subtitle: Text(
                  _signOutAll
                      ? _t('كل الأجهزة — وهذا الجهاز أيضاً — تسجّل الدخول بكلمة المرور الجديدة.',
                          'Every device — this one too — signs in again with the new password.')
                      : _t('يبقى هذا الجهاز والجهاز الرئيسي مسجّلين، وتخرج بقية الأجهزة.',
                          'This device and the primary stay signed in; the other devices are signed out.'),
                  style: TextStyle(fontFamily: 'Cairo', fontSize: 11.5, height: 1.5, color: AppColors.textSecondary)),
            ),
          ]),
          if (_error != null) Auth2ErrorBox(_error!),
          const SizedBox(height: 18),
          Auth2PrimaryButton(
            key: const Key('pw_submit'),
            label: forgot
                ? _t('إرسال رمز إلى جهازي الرئيسي', 'Send a code to my primary device')
                : _t('حفظ كلمة المرور الجديدة', 'Save the new password'),
            loading: _busy,
            onPressed: _submit,
          ),
          if (secondary) ...[
            const SizedBox(height: 10),
            TextButton.icon(
              key: const Key('pw_reset_by_phone'),
              onPressed: _resetByPhone,
              icon: const Icon(Icons.sms_outlined, size: 18),
              label: Text(
                  o.canCode
                      ? _t('لا أستطيع الوصول إلى جهازي الرئيسي', "I can't reach my primary device")
                      : _t('نسيت كلمة المرور؟ استعادة عبر رقم الهاتف', 'Forgot it? Reset with your phone number'),
                  style: const TextStyle(fontFamily: 'Cairo', fontSize: 12.5, fontWeight: FontWeight.w700)),
            ),
          ],
        ],
      ),
    );
  }

  Widget _codeView() {
    final c = _challenge!;
    final api = ref.read(auth2ApiProvider);
    return Column(
      key: const ValueKey('code'),
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        Container(
          padding: const EdgeInsets.all(14),
          decoration: BoxDecoration(
            color: AppColors.info.withAlpha(22),
            borderRadius: BorderRadius.circular(16),
          ),
          child: Text(
            _t('افتح التطبيق على جهازك الرئيسي «${_options?.primaryName ?? ''}» — سيظهر لك رمز تغيير كلمة المرور. اكتبه هنا.',
                'Open the app on your primary device «${_options?.primaryName ?? ''}» — it shows the code. Type it here.'),
            textAlign: TextAlign.center,
            style: TextStyle(fontFamily: 'Cairo', fontSize: 12.5, height: 1.6, color: AppColors.textPrimary),
          ),
        ),
        const SizedBox(height: 12),
        OtpView(
          key: ValueKey(c.challengeId),
          challenge: c,
          destination: '',
          primaryDeviceName: _options?.primaryName,
          loadStatus: api.otpStatus,
          onVerify: (code) => _change(challengeId: c.challengeId, code: code),
        ),
      ],
    );
  }

  Widget _doneView() => Column(
        key: const ValueKey('done'),
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          const SizedBox(height: 40),
          Center(
            child: Container(
              width: 84,
              height: 84,
              decoration: BoxDecoration(color: AppColors.success.withAlpha(30), shape: BoxShape.circle),
              child: const Icon(Icons.check_rounded, color: AppColors.success, size: 48),
            ),
          ),
          const SizedBox(height: 16),
          Text(
            _t('تم تغيير كلمة المرور', 'Password changed'),
            key: const Key('pw_done'),
            textAlign: TextAlign.center,
            style: TextStyle(fontFamily: 'Cairo', fontSize: 18, fontWeight: FontWeight.w800, color: AppColors.textPrimary),
          ),
          const SizedBox(height: 6),
          Text(
            _signOutAll
                ? _t('سيتم تسجيل خروجك الآن — ادخل بكلمة المرور الجديدة.', 'Signing you out — sign in with the new password.')
                : _t('أُبلغت أجهزتك بالتغيير.', 'Your devices were told about the change.'),
            textAlign: TextAlign.center,
            style: TextStyle(fontFamily: 'Cairo', fontSize: 13, color: AppColors.textSecondary),
          ),
          const SizedBox(height: 24),
          if (!_signOutAll)
            Auth2PrimaryButton(
              label: a2(context, 'done'),
              onPressed: () {
                if (context.canPop()) context.pop();
              },
            ),
        ],
      );
}
