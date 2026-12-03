import 'package:flutter/material.dart';

import '../../core/localization/app_localizations.dart';
import '../../core/theme/app_colors.dart';

/// Invoice/receipt design editors (owner, 02-12): every change is saved at
/// once; leaving with changes asks «حفظ وخروج / خروج بدون حفظ / إلغاء» —
/// «بدون حفظ» puts back the design as it was when the editor opened.
///
/// The mounted editor sets [designLeaveGuard]; the bottom navigation of
/// Business and Personal calls it before switching tabs. Returns true when
/// leaving is allowed.
Future<bool> Function(BuildContext context)? designLeaveGuard;

/// 'save' | 'discard' | null (cancel).
Future<String?> showDesignExitDialog(BuildContext context) {
  final l10n = AppLocalizations.of(context);
  return showDialog<String>(
    context: context,
    builder: (ctx) => AlertDialog(
      key: const Key('design-exit-dialog'),
      backgroundColor: AppColors.surface,
      shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(16)),
      title: Text(l10n.translate('invUnsavedTitle'),
          style: const TextStyle(fontFamily: 'Cairo', fontWeight: FontWeight.w800)),
      content: Text(l10n.translate('invUnsavedBody'),
          style: const TextStyle(fontFamily: 'Cairo', height: 1.4)),
      actions: [
        TextButton(
          onPressed: () => Navigator.pop(ctx, 'cancel'),
          child: Text(l10n.translate('cancel'), style: const TextStyle(fontFamily: 'Cairo')),
        ),
        TextButton(
          key: const Key('design-exit-discard'),
          onPressed: () => Navigator.pop(ctx, 'discard'),
          child: Text(l10n.translate('invExitWithoutSave'),
              style: const TextStyle(fontFamily: 'Cairo')),
        ),
        FilledButton(
          key: const Key('design-exit-save'),
          onPressed: () => Navigator.pop(ctx, 'save'),
          child: Text(l10n.translate('invSaveAndExit'),
              style: const TextStyle(fontFamily: 'Cairo')),
        ),
      ],
    ),
  ).then((v) => v == 'cancel' ? null : v);
}
