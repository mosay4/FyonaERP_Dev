import 'dart:typed_data';

import 'package:dio/dio.dart';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../features/auth/auth2/widgets/phone_field.dart' show PhoneNumberParser;
import '../../features/branches/data/branch_scope.dart';
import '../../shared/providers/current_user_provider.dart';
import '../network/api_client.dart' show dioProvider;
import 'bank_appearance_relay.dart';
import 'bank_logo_engine.dart';

/// The server's verified logos and lookup through the app's own client.
class DioBankLogoRemote implements BankLogoRemote {
  DioBankLogoRemote(this._dio);
  final Dio _dio;

  @override
  Future<Uint8List?> logo(String institutionId) async {
    try {
      final r = await _dio.get<List<int>>('/bank-logos/${Uri.encodeComponent(institutionId)}',
          options: Options(responseType: ResponseType.bytes));
      final data = r.data;
      return data == null ? null : Uint8List.fromList(data);
    } on DioException catch (e) {
      if (e.response?.statusCode == 404) return null; // verified: no logo
      rethrow;
    }
  }

  @override
  Future<Map<String, dynamic>> lookup(String query, {String? country, bool discover = true}) async {
    final r = await _dio.get('/bank-logos/lookup', queryParameters: {
      'q': query.length > 80 ? query.substring(0, 80) : query,
      'country': ?country,
      'discover': discover,
    });
    final d = r.data;
    final body = d is Map && d['data'] is Map ? d['data'] : d;
    return body is Map ? Map<String, dynamic>.from(body) : const {};
  }
}

/// Currency → country, for namesake banks («الأهلي» in YE / SA / EG).
const Map<String, String> kCurrencyCountry = {
  'YER': 'YE', 'YER_NEW': 'YE', 'YER_OLD': 'YE', 'SAR': 'SA', 'AED': 'AE', 'KWD': 'KW',
  'QAR': 'QA', 'BHD': 'BH', 'OMR': 'OM', 'EGP': 'EG', 'JOD': 'JO', 'IQD': 'IQ', 'LBP': 'LB',
  'SYP': 'SY', 'SYP_NEW': 'SY', 'SYP_OLD': 'SY', 'MAD': 'MA', 'DZD': 'DZ', 'TND': 'TN',
  'LYD': 'LY', 'SDG': 'SD', 'TRY': 'TR', 'GBP': 'GB', 'CHF': 'CH', 'CNY': 'CN', 'JPY': 'JP',
  'INR': 'IN', 'PKR': 'PK', 'MYR': 'MY', 'CAD': 'CA', 'AUD': 'AU',
};

Set<String> countriesOfCurrencies(Iterable<String> currencies) => {
      for (final c in currencies)
        if (kCurrencyCountry[c.trim().toUpperCase()] != null) kCurrencyCountry[c.trim().toUpperCase()]!,
    };

/// The engine, wired to the server and to the user's country (phone).
final bankLogoEngineProvider = Provider<BankLogoEngine>((ref) {
  final engine = BankLogoEngine.instance;
  engine.remote = DioBankLogoRemote(ref.watch(dioProvider));
  final phone = ref.watch(currentUserProvider)?.phone;
  final c = phone == null ? null : PhoneNumberParser.splitInternational(phone)?.$1.countryCode;
  engine.countryHints = {?c};
  final relay = BankAppearanceRelay(ref.watch(dioProvider), engine);
  engine.onLocalChange = (scope, name, a, picture) {
    if (BankLogoScope.isBusiness(scope)) relay.push(scope, name, a, picture);
  };
  engine.load();
  return engine;
});

/// Business: the branch's other devices' bank looks (called when the banks
/// pages open).
final bankAppearanceRelayProvider = Provider<BankAppearanceRelay>(
    (ref) => BankAppearanceRelay(ref.watch(dioProvider), ref.watch(bankLogoEngineProvider)));

/// Where a bank's look is kept: per user (personal) or per branch (business).
abstract final class BankLogoScope {
  static String personal(String userId) => 'p:$userId';
  static String business() => 'b:${BranchScope.organizationId ?? '-'}:${BranchScope.branchId ?? '-'}';
  static bool isBusiness(String scope) => scope.startsWith('b:');
}

/// The bank's logo inside the app's usual icon frame; the default icon
/// ([fallback]) whenever there is no verified logo or picture.
class BankLogo extends ConsumerStatefulWidget {
  const BankLogo({
    super.key,
    required this.scope,
    required this.bankName,
    required this.size,
    required this.fallback,
    this.radius,
    this.currencies = const [],
    this.auto = true,
    this.border,
  });

  final String scope;
  final String bankName;
  final double size;
  final double? radius;
  final Widget fallback;
  final Iterable<String> currencies;

  /// Look the logo up automatically (off for cash / non-bank places).
  final bool auto;
  final BoxBorder? border;

  @override
  ConsumerState<BankLogo> createState() => _BankLogoState();
}

class _BankLogoState extends ConsumerState<BankLogo> {
  late BankLogoEngine _engine;

  @override
  void initState() {
    super.initState();
    _engine = ref.read(bankLogoEngineProvider);
    _kick();
  }

  @override
  void didUpdateWidget(covariant BankLogo old) {
    super.didUpdateWidget(old);
    if (old.bankName != widget.bankName || old.scope != widget.scope) _kick();
  }

  void _kick() {
    if (!widget.auto) return;
    // After the frame: never delays what the user is doing.
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!mounted) return;
      _engine.ensure(widget.scope, widget.bankName,
          countries: countriesOfCurrencies(widget.currencies));
    });
  }

  @override
  Widget build(BuildContext context) {
    return ListenableBuilder(
      listenable: _engine,
      builder: (context, _) {
        final image = _engine.imageOf(widget.scope, widget.bankName);
        final child = image == null
            ? widget.fallback
            : Container(
                key: ValueKey('bank-logo-${widget.bankName}'),
                width: widget.size,
                height: widget.size,
                decoration: BoxDecoration(
                  color: Colors.white,
                  borderRadius: BorderRadius.circular(widget.radius ?? widget.size * 0.28),
                  border: widget.border ?? Border.all(color: Colors.black.withAlpha(14)),
                ),
                clipBehavior: Clip.antiAlias,
                child: image.file != null
                    ? Image.file(image.file!,
                        fit: BoxFit.cover,
                        gaplessPlayback: true,
                        cacheWidth: (widget.size * MediaQuery.devicePixelRatioOf(context)).round(),
                        errorBuilder: (_, _, _) => widget.fallback)
                    : Image.asset(image.asset!,
                        fit: BoxFit.cover,
                        gaplessPlayback: true,
                        cacheWidth: (widget.size * MediaQuery.devicePixelRatioOf(context)).round(),
                        errorBuilder: (_, _, _) => widget.fallback),
              );
        return AnimatedSwitcher(duration: const Duration(milliseconds: 250), child: child);
      },
    );
  }
}
