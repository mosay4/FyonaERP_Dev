import 'package:flutter/material.dart';

import '../../core/backup/presentation/operation_motion.dart' show playMotionSound;
import '../../core/localization/app_localizations.dart';

class ResetMotionDialog extends StatefulWidget {
  const ResetMotionDialog({
    super.key,
    this.titleKey = 'profileResetWorking',
    this.hintKey = 'profileResetWorkingHint',
  });

  /// The texts (l10n keys): the whole business account by default, or one
  /// branch (owner, 01-12: the same motion and sound for a branch).
  final String titleKey;
  final String hintKey;

  @override
  State<ResetMotionDialog> createState() => _ResetMotionDialogState();
}

/// The reset of the account (owner, 28-11): the account's cards — banks,
/// products, invoices, customers, branches, Sara — are wiped away one by one
/// by a soft light, row after row, until a clean «new account» mark is
/// left. A quiet cue plays once (the phone's silent mode is respected).
class _ResetMotionDialogState extends State<ResetMotionDialog>
    with SingleTickerProviderStateMixin {
  late final AnimationController _ctrl = AnimationController(
    vsync: this,
    duration: const Duration(milliseconds: 2600),
  )..repeat();

  static const _cards = [
    Icons.account_balance_rounded,
    Icons.inventory_2_rounded,
    Icons.receipt_long_rounded,
    Icons.people_alt_rounded,
    Icons.storefront_rounded,
    Icons.chat_bubble_rounded,
  ];

  @override
  void initState() {
    super.initState();
    playMotionSound('audio/motion_section.wav', volume: .35);
  }

  @override
  void dispose() {
    _ctrl.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final l10n = AppLocalizations.of(context);
    return Dialog(
      backgroundColor: Colors.transparent,
      insetPadding: const EdgeInsets.symmetric(horizontal: 28),
      child: Container(
        padding: const EdgeInsets.fromLTRB(18, 22, 18, 20),
        decoration: BoxDecoration(
          borderRadius: BorderRadius.circular(26),
          gradient: const LinearGradient(
            begin: Alignment.topCenter,
            end: Alignment.bottomCenter,
            colors: [Color(0xFF7A1428), Color(0xFF2A0710)],
          ),
        ),
        child: Column(mainAxisSize: MainAxisSize.min, children: [
          SizedBox(
            height: 150,
            child: AnimatedBuilder(
              animation: _ctrl,
              builder: (_, _) {
                final t = _ctrl.value;
                // 0 → .75: the light sweeps the cards away; .75 → 1: the
                // clean mark shows, then it starts again.
                final sweep = (t / .75).clamp(0.0, 1.0);
                final clean = ((t - .7) / .3).clamp(0.0, 1.0);
                return Stack(alignment: Alignment.center, children: [
                  Opacity(
                    opacity: 1 - clean,
                    child: Wrap(spacing: 10, runSpacing: 10, alignment: WrapAlignment.center, children: [
                      for (var i = 0; i < _cards.length; i++)
                        Builder(builder: (_) {
                          final gone = ((sweep * _cards.length) - i).clamp(0.0, 1.0);
                          return Transform.translate(
                            offset: Offset(gone * 26, -gone * 8),
                            child: Opacity(
                              opacity: 1 - gone,
                              child: Container(
                                width: 64,
                                height: 54,
                                decoration: BoxDecoration(
                                  color: Colors.white.withValues(alpha: .10),
                                  borderRadius: BorderRadius.circular(14),
                                  border: Border.all(color: Colors.white.withValues(alpha: .18)),
                                ),
                                child: Icon(_cards[i], color: Colors.white70, size: 24),
                              ),
                            ),
                          );
                        }),
                    ]),
                  ),
                  if (clean > 0)
                    Transform.scale(
                      scale: .7 + .3 * Curves.easeOutBack.transform(clean),
                      child: Opacity(
                        opacity: clean,
                        child: Container(
                          width: 84,
                          height: 84,
                          decoration: BoxDecoration(
                            shape: BoxShape.circle,
                            color: Colors.white,
                            boxShadow: [BoxShadow(color: Colors.white.withValues(alpha: .35), blurRadius: 24)],
                          ),
                          child: const Icon(Icons.restart_alt_rounded, color: Color(0xFF9E1B32), size: 46),
                        ),
                      ),
                    ),
                ]);
              },
            ),
          ),
          const SizedBox(height: 12),
          Text(
            l10n.translate(widget.titleKey),
            textAlign: TextAlign.center,
            style: const TextStyle(fontFamily: 'Cairo', fontSize: 16, fontWeight: FontWeight.w800, color: Colors.white, height: 1.45),
          ),
          const SizedBox(height: 4),
          Text(
            l10n.translate(widget.hintKey),
            textAlign: TextAlign.center,
            style: const TextStyle(fontFamily: 'Cairo', fontSize: 12.5, color: Colors.white70, height: 1.5),
          ),
        ]),
      ),
    );
  }
}

