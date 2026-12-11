import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../../../core/localization/app_localizations.dart';
import '../../../../core/theme/app_colors.dart';
import '../../../../core/utils/document_number.dart';
import '../../../purchases/presentation/pages/barcode_scan_page.dart';
import '../providers/invoice_design_provider.dart';
import '../../../../core/desktop/desk_barcode.dart';

/// Invoice QR (owner, 02-12): the printed QR carries the invoice number.
/// When the merchant turns «رمز QR» on in the invoice design, the QR prints
/// and the QR search shows in invoices, returns and customer/supplier
/// operations; turned off everywhere, the QR search hides too.
final invoiceQrEnabledProvider = invoiceQrPrintedProvider;

/// The invoice number read from a printed QR (plain number, or a link /
/// label ending with it).
String invoiceNumberFromQr(String raw) {
  var v = raw.trim();
  final slash = v.lastIndexOf('/');
  if (v.contains('://') && slash >= 0) v = v.substring(slash + 1);
  final colon = v.lastIndexOf(':');
  if (v.toUpperCase().startsWith('FYONA') && colon >= 0) v = v.substring(colon + 1);
  return v.trim();
}

/// Whether a document [number] is the scanned one (full or short form).
bool sameInvoiceNumber(Object? number, String scanned) {
  final full = '${number ?? ''}'.trim();
  if (full.isEmpty) return false;
  final s = scanned.trim().toUpperCase();
  return full.toUpperCase() == s || shortDocumentNumber(full).toUpperCase() == s;
}

Future<String?> scanInvoiceQr(BuildContext context) async {
  final raw = await Navigator.of(context).push<String>(
    MaterialPageRoute(builder: (_) => const BarcodeScanPage(qr: true)),
  );
  if (raw == null || raw.trim().isEmpty) return null;
  final n = invoiceNumberFromQr(raw);
  return n.isEmpty ? null : n;
}

/// A QR button for invoice searches; nothing when QR is turned off.
class InvoiceQrButton extends ConsumerWidget {
  const InvoiceQrButton({super.key, required this.onNumber});
  final ValueChanged<String> onNumber;

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    if (!ref.watch(invoiceQrEnabledProvider)) return const SizedBox.shrink();
    // Computer: a plugged-in scanner reads the QR by itself (owner 11-12).
    if (deskHidesCameraScan) return const SizedBox.shrink();
    return IconButton(
      key: const Key('invoice-qr-scan'),
      tooltip: AppLocalizations.of(context).translate('invQrScan'),
      icon: const Icon(Icons.qr_code_scanner_rounded, color: AppColors.primary),
      onPressed: () async {
        final n = await scanInvoiceQr(context);
        if (n != null) onNumber(n);
      },
    );
  }
}
