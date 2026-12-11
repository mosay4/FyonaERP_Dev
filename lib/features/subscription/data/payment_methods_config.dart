/// Owner 11-12: the admin switches payment methods on/off and edits the
/// bank-transfer accounts (title, holder name, number). The server sends
/// them in the platform controls under `payment_methods`; until they arrive
/// the app uses these built-in values, which are exactly what it showed
/// before (international number changed to 780141191 the same day).
class TransferAccount {
  const TransferAccount({
    required this.id,
    required this.group,
    required this.title,
    required this.holder,
    required this.number,
    this.enabled = true,
  });

  final String id;
  final String group; // ye | sy | global
  final String title;
  final String holder;
  final String number;
  final bool enabled;
}

class PaymentMethodsConfig {
  const PaymentMethodsConfig({
    this.bankTransfer = true,
    this.apple = true,
    this.accounts = defaults,
  });

  final bool bankTransfer;
  final bool apple;
  final List<TransferAccount> accounts;

  static const defaults = <TransferAccount>[
    TransferAccount(id: 'qutaibi', group: 'ye', title: 'بنك القطيبي',
        holder: 'عبدالرحمن عادل القرشي', number: '487876714'),
    TransferAccount(id: 'kuraimi', group: 'ye', title: 'بنك الكريمي ( حاسب )',
        holder: 'فيونا | FYONA', number: '1312423'),
    TransferAccount(id: 'jeeb', group: 'ye', title: 'جيب ( مشتريات )',
        holder: 'فيونا | FYONA', number: '945576'),
    TransferAccount(id: 'network', group: 'ye', title: 'حوالة عبر شبكة محلية',
        holder: 'عبدالرحمن عادل عبده مجاهد القرشي', number: '٧٨٥٧١٧٥٦٠'),
    TransferAccount(id: 'shamcash', group: 'sy', title: 'شام كاش',
        holder: 'زكريا حميد ايوب', number: '563f7e6f1dd63d917a43bb03b813ea5b'),
    TransferAccount(id: 'western_union', group: 'global', title: 'وسترن يونيون / موني جرام',
        holder: 'عبدالرحمن عادل عبده مجاهد القرشي', number: '780141191'),
  ];

  static TransferAccount builtIn(String id) => defaults.firstWhere((a) => a.id == id);

  factory PaymentMethodsConfig.fromJson(Map<String, dynamic> json) {
    if (json.isEmpty) return const PaymentMethodsConfig();
    final saved = <String, Map>{
      for (final a in (json['accounts'] as List? ?? const []))
        if (a is Map && a['id'] is String) a['id'] as String: a,
    };
    String text(Map? m, String key, String fallback) {
      final v = m?[key];
      return v is String && v.trim().isNotEmpty ? v.trim() : fallback;
    }

    return PaymentMethodsConfig(
      bankTransfer: json['bank_transfer'] != false,
      apple: json['apple'] != false,
      accounts: [
        for (final d in defaults)
          TransferAccount(
            id: d.id,
            group: d.group,
            title: text(saved[d.id], 'title', d.title),
            holder: text(saved[d.id], 'holder', d.holder),
            number: text(saved[d.id], 'number', d.number),
            enabled: saved[d.id]?['enabled'] != false,
          ),
      ],
    );
  }

  /// The account if the admin left it on, else null (hidden).
  TransferAccount? account(String id) {
    for (final a in accounts) {
      if (a.id == id) return a.enabled ? a : null;
    }
    return null;
  }

  bool groupOpen(String group) => accounts.any((a) => a.group == group && a.enabled);

  /// Bank transfer is offered: switched on and at least one account on.
  bool get bankTransferOpen => bankTransfer && accounts.any((a) => a.enabled);
}
