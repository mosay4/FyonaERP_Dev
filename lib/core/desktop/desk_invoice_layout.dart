import 'package:flutter/material.dart';

import '../theme/app_colors.dart';

/// Sale / purchase invoice on the computer (owner 11-12): the phone's
/// sections, nothing removed, in two columns — the party and the products
/// across the wide side, and a summary panel (payment, options, total and the
/// issue button) always in view on the other.
class DeskInvoiceBody extends StatelessWidget {
  const DeskInvoiceBody({
    super.key,
    required this.fresh,
    required this.controller,
    required this.main,
    required this.side,
    required this.issue,
  });

  final Animation<double> fresh;
  final ScrollController controller;
  final List<Widget> main;
  final List<Widget> side;
  final Widget issue;

  static const double sideWidth = 400;

  @override
  Widget build(BuildContext context) {
    return FadeTransition(
      opacity: fresh,
      child: SlideTransition(
        position: Tween(
          begin: const Offset(0, .02),
          end: Offset.zero,
        ).animate(fresh),
        child: Row(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            Expanded(
              child: ListView(
                controller: controller,
                padding: const EdgeInsets.fromLTRB(20, 8, 20, 24),
                children: main,
              ),
            ),
            Container(
              width: sideWidth,
              margin: const EdgeInsetsDirectional.fromSTEB(0, 8, 20, 16),
              decoration: BoxDecoration(
                color: AppColors.surface,
                borderRadius: BorderRadius.circular(18),
                border: Border.all(color: AppColors.border),
                boxShadow: [
                  BoxShadow(
                    color: Colors.black.withAlpha(14),
                    blurRadius: 24,
                    offset: const Offset(0, 8),
                  ),
                ],
              ),
              clipBehavior: Clip.antiAlias,
              child: Column(
                children: [
                  Expanded(
                    child: ListView(
                      padding: const EdgeInsets.all(12),
                      children: side,
                    ),
                  ),
                  issue,
                ],
              ),
            ),
          ],
        ),
      ),
    );
  }
}
