import 'dart:typed_data';
import 'dart:ui' as ui;
import 'package:flutter/material.dart';
import 'package:flutter/rendering.dart';
import 'package:gal/gal.dart';
import 'package:pdf/pdf.dart';
import 'package:pdf/widgets.dart' as pw;
import 'package:printing/printing.dart';
import 'package:share_plus/share_plus.dart';
import 'package:fyona_flutter/core/localization/app_localizations.dart';
import '../../../core/theme/app_colors.dart';
import '../../../features/personal/presentation/providers/receipt_design_models.dart';
import 'receipt_card.dart';
import 'receipt_data.dart';

class ReceiptModal extends StatefulWidget {
  final ReceiptData data;
  final ReceiptDesignPreset? preset;

  const ReceiptModal({super.key, required this.data, this.preset});

  static void show(BuildContext context, ReceiptData data, {
    ReceiptDesignPreset? preset,
    Widget Function(Widget receipt)? protect,
  }) {
    showGeneralDialog(
      context: context,
      barrierDismissible: true,
      barrierLabel: '',
      barrierColor: Colors.black.withAlpha(200),
      // Quick in, quicker out: closing never lingers (owner 05-12).
      transitionDuration: const Duration(milliseconds: 220),
      pageBuilder: (ctx, anim1, anim2) {
        final receipt = ReceiptModal(data: data, preset: preset);
        return protect?.call(receipt) ?? receipt;
      },
      transitionBuilder: (ctx, anim, secondaryAnim, child) {
        final curved = CurvedAnimation(
          parent: anim,
          curve: Curves.easeOutCubic,
          reverseCurve: Curves.easeInCubic,
        );
        return FadeTransition(
          opacity: curved,
          child: ScaleTransition(
            scale: Tween<double>(begin: 0.94, end: 1.0).animate(curved),
            child: child,
          ),
        );
      },
    );
  }

  @override
  State<ReceiptModal> createState() => _ReceiptModalState();
}

class _ReceiptModalState extends State<ReceiptModal> {
  final GlobalKey _boundaryKey = GlobalKey();
  bool _isSaving = false;
  bool _isSharing = false;
  bool _isExportingPdf = false;

  Future<Uint8List?> _capture() async {
    final boundary = _boundaryKey.currentContext?.findRenderObject() as RenderRepaintBoundary?;
    if (boundary == null) return null;
    final image = await boundary.toImage(pixelRatio: 3.0);
    final byteData = await image.toByteData(format: ui.ImageByteFormat.png);
    image.dispose();
    return byteData?.buffer.asUint8List();
  }

  Future<void> _exportPdf() async {
    setState(() => _isExportingPdf = true);
    try {
      final bytes = await _capture();
      if (bytes == null || !mounted) return;
      final doc = pw.Document();
      doc.addPage(
        pw.Page(
          pageFormat: PdfPageFormat.a4,
          build: (_) => pw.Center(
            child: pw.Image(pw.MemoryImage(bytes), fit: pw.BoxFit.contain),
          ),
        ),
      );
      final pdfBytes = await doc.save();
      if (!mounted) return;
      await Printing.sharePdf(
        bytes: Uint8List.fromList(pdfBytes),
        filename: 'receipt.pdf',
      );
    } catch (_) {
      if (!mounted) return;
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(
          content: Text(AppLocalizations.of(context).translate('sharedPdfCreateFailed'), style: TextStyle(fontFamily: 'Cairo')),
          backgroundColor: AppColors.danger,
          behavior: SnackBarBehavior.floating,
          shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(10)),
          duration: const Duration(seconds: 2),
        ),
      );
    }
    if (mounted) setState(() => _isExportingPdf = false);
  }

  Future<void> _share() async {
    setState(() => _isSharing = true);
    try {
      final bytes = await _capture();
      if (bytes == null || !mounted) return;
      await Share.shareXFiles([XFile.fromData(bytes, mimeType: 'image/png', name: 'receipt.png')]);
    } catch (_) {}
    if (mounted) setState(() => _isSharing = false);
  }

  Future<void> _save() async {
    setState(() => _isSaving = true);
    try {
      final bytes = await _capture();
      if (bytes == null || !mounted) return;
      await Gal.putImageBytes(bytes, name: 'receipt', album: 'FYONA');
      if (!mounted) return;
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(
          content: Text(AppLocalizations.of(context).translate('sharedImageSavedOk'), style: TextStyle(fontFamily: 'Cairo')),
          backgroundColor: AppColors.success,
          behavior: SnackBarBehavior.floating,
          shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(10)),
          duration: const Duration(seconds: 2),
        ),
      );
    } catch (_) {
      if (!mounted) return;
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(
          content: Text(AppLocalizations.of(context).translate('sharedImageSaveFailed'), style: TextStyle(fontFamily: 'Cairo')),
          backgroundColor: AppColors.danger,
          behavior: SnackBarBehavior.floating,
          shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(10)),
          duration: const Duration(seconds: 2),
        ),
      );
    }
    if (mounted) setState(() => _isSaving = false);
  }

  /// The whole receipt and its actions fit on one screen: no scrolling to
  /// reach Save / Share / PDF (owner 05-12). One glass bar sits right on top
  /// of the receipt with Close and the three actions.
  @override
  Widget build(BuildContext context) {
    final l10n = AppLocalizations.of(context);
    return Scaffold(
      backgroundColor: Colors.transparent,
      body: SafeArea(
        child: Padding(
          padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 12),
          child: LayoutBuilder(
            builder: (context, box) => Center(
              child: ConstrainedBox(
                constraints: BoxConstraints(maxHeight: box.maxHeight),
                child: Column(
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    _GlassBar(
                      onClose: () => Navigator.of(context).pop(),
                      actions: [
                        _GlassAction(
                          icon: Icons.save_alt_rounded,
                          label: l10n.translate('save'),
                          busy: _isSaving,
                          onTap: _save,
                        ),
                        _GlassAction(
                          icon: Icons.ios_share_rounded,
                          label: l10n.translate('share'),
                          busy: _isSharing,
                          onTap: _share,
                        ),
                        _GlassAction(
                          icon: Icons.picture_as_pdf_rounded,
                          label: 'PDF',
                          busy: _isExportingPdf,
                          onTap: _exportPdf,
                        ),
                      ],
                    ),
                    const SizedBox(height: 10),
                    Flexible(
                      child: FittedBox(
                        fit: BoxFit.scaleDown,
                        alignment: Alignment.topCenter,
                        child: RepaintBoundary(
                          key: _boundaryKey,
                          child: ReceiptCard(data: widget.data, preset: widget.preset),
                        ),
                      ),
                    ),
                  ],
                ),
              ),
            ),
          ),
        ),
      ),
    );
  }
}

/// Frosted glass bar for both themes: Close on one side, the actions on the
/// other.
class _GlassBar extends StatelessWidget {
  const _GlassBar({required this.onClose, required this.actions});
  final VoidCallback onClose;
  final List<Widget> actions;

  @override
  Widget build(BuildContext context) {
    final dark = Theme.of(context).brightness == Brightness.dark;
    final width = MediaQuery.of(context).size.width > 420
        ? 360.0
        : MediaQuery.of(context).size.width * 0.86;
    return ClipRRect(
      borderRadius: BorderRadius.circular(22),
      child: BackdropFilter(
        filter: ui.ImageFilter.blur(sigmaX: 18, sigmaY: 18),
        child: Container(
          width: width,
          padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 6),
          decoration: BoxDecoration(
            color: dark ? Colors.white.withAlpha(22) : Colors.white.withAlpha(46),
            borderRadius: BorderRadius.circular(22),
            border: Border.all(color: Colors.white.withAlpha(dark ? 34 : 70), width: 1),
          ),
          child: Row(
            children: [
              _GlassAction(icon: Icons.close_rounded, onTap: onClose),
              const SizedBox(width: 6),
              Expanded(
                child: FittedBox(
                  fit: BoxFit.scaleDown,
                  alignment: AlignmentDirectional.centerEnd,
                  child: Row(mainAxisSize: MainAxisSize.min, children: actions),
                ),
              ),
            ],
          ),
        ),
      ),
    );
  }
}

class _GlassAction extends StatelessWidget {
  const _GlassAction({
    required this.icon,
    required this.onTap,
    this.label,
    this.busy = false,
  });
  final IconData icon;
  final String? label;
  final bool busy;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    return Material(
      type: MaterialType.transparency,
      child: InkWell(
        borderRadius: BorderRadius.circular(16),
        onTap: busy ? null : onTap,
        child: Padding(
          padding: EdgeInsets.symmetric(horizontal: label == null ? 10 : 9, vertical: 8),
          child: Row(
            mainAxisSize: MainAxisSize.min,
            children: [
              busy
                  ? const SizedBox(
                      width: 18,
                      height: 18,
                      child: CircularProgressIndicator(color: Colors.white, strokeWidth: 2),
                    )
                  : Icon(icon, color: Colors.white, size: 20),
              if (label != null) ...[
                const SizedBox(width: 5),
                Text(
                  label!,
                  style: const TextStyle(
                    fontFamily: 'Cairo',
                    fontSize: 12.5,
                    fontWeight: FontWeight.w700,
                    color: Colors.white,
                  ),
                ),
              ],
            ],
          ),
        ),
      ),
    );
  }
}
