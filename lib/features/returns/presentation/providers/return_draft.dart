import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../../../core/desktop/desk_scan.dart';
import '../../../sales/presentation/widgets/sale_payment_section.dart'
    show AccountCurrencyPick;
import '../../data/returns_api.dart';

/// What the merchant entered on a return (computer sessions, owner 11-12):
/// kept while another session is on screen, and given back to the page when
/// its session is opened again.
class ReturnDraft {
  const ReturnDraft({
    required this.source,
    required this.kind,
    required this.invoice,
    required this.items,
    required this.returned,
    required this.qty,
    required this.restock,
    required this.reason,
    this.lots = const {},
    this.account,
    this.rate,
    this.rateSource = 'same',
    this.rateTimestamp,
    this.commandId,
  });

  /// The books it was read from: a draft is never shown in another branch.
  final ReturnsApi source;
  final String kind;
  final Map<String, dynamic> invoice;
  final List<Map<String, dynamic>> items;
  final Map<String, double> returned;
  final Map<String, double> qty;
  final Map<String, bool> restock;
  final String reason;

  /// The batches named by the scanned labels, by invoice line.
  final Map<String, List<DeskLotCount>> lots;
  final AccountCurrencyPick? account;
  final double? rate;
  final String rateSource;
  final DateTime? rateTimestamp;

  /// A return being saved keeps its id, so it can never be recorded twice.
  final String? commandId;
}

/// The return on screen (computer edition; null on phones).
final returnDraftProvider = StateProvider<ReturnDraft?>((_) => null);
