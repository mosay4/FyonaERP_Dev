import 'package:flutter/material.dart';

import '../../core/theme/app_colors.dart';

/// A round − / + button for the quantity in this window.
class QuickStepButton extends StatelessWidget {
  const QuickStepButton({super.key, required this.icon, required this.onTap});
  final IconData icon;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) => Material(
        color: AppColors.primary.withValues(alpha: .10),
        shape: const CircleBorder(),
        child: InkWell(
          customBorder: const CircleBorder(),
          onTap: onTap,
          child: SizedBox(
            width: 44,
            height: 44,
            child: Icon(icon, size: 20, color: AppColors.primary),
          ),
        ),
      );
}

/// The «إضافة منتج سريع» window (owner, 02-12: redesigned — tidy, full
/// width, nothing cut). Same arguments as an [AlertDialog] so the sale and
/// purchase screens keep their logic: a header with an icon, the title and
/// ✕; the fields scroll; the two actions sit side by side at the bottom
/// (the first is «إلغاء», the last is the main action).
class QuickProductDialog extends StatelessWidget {
  const QuickProductDialog({
    super.key,
    required this.title,
    required this.content,
    required this.actions,
  });

  final Widget title;
  final Widget content;
  final List<Widget> actions;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final dark = theme.brightness == Brightness.dark;
    final media = MediaQuery.of(context);
    final cancel = actions.length > 1 ? actions.first : null;
    final main = actions.last;
    return Dialog(
      insetPadding: const EdgeInsets.symmetric(horizontal: 16, vertical: 24),
      backgroundColor: AppColors.surface,
      surfaceTintColor: Colors.transparent,
      shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(24)),
      child: ConstrainedBox(
        constraints: BoxConstraints(
          maxWidth: 480,
          maxHeight: media.size.height - media.viewInsets.bottom - 48,
        ),
        child: Theme(
          data: theme.copyWith(
            inputDecorationTheme: theme.inputDecorationTheme.copyWith(
              contentPadding: const EdgeInsets.symmetric(horizontal: 14, vertical: 16),
            ),
            outlinedButtonTheme: OutlinedButtonThemeData(
              style: OutlinedButton.styleFrom(
                minimumSize: const Size(0, 52),
                foregroundColor: AppColors.textPrimary,
                side: BorderSide(color: AppColors.border),
                shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(14)),
              ),
            ),
          ),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              Padding(
                padding: const EdgeInsetsDirectional.fromSTEB(18, 14, 8, 6),
                child: Row(children: [
                  Container(
                    width: 40,
                    height: 40,
                    decoration: BoxDecoration(
                      color: AppColors.primary.withValues(alpha: dark ? .25 : .10),
                      borderRadius: BorderRadius.circular(12),
                    ),
                    child: const Icon(Icons.add_box_outlined, color: AppColors.primary, size: 22),
                  ),
                  const SizedBox(width: 12),
                  Expanded(
                    child: DefaultTextStyle.merge(
                      style: TextStyle(
                        fontFamily: 'Cairo',
                        fontSize: 17,
                        fontWeight: FontWeight.w800,
                        color: AppColors.textPrimary,
                      ),
                      child: title,
                    ),
                  ),
                  IconButton(
                    key: const Key('quick-product-close'),
                    onPressed: () => Navigator.of(context).pop(false),
                    icon: Icon(Icons.close_rounded, color: AppColors.textSecondary),
                  ),
                ]),
              ),
              Divider(height: 1, color: AppColors.border.withValues(alpha: .6)),
              Flexible(
                child: Padding(
                  padding: const EdgeInsets.fromLTRB(18, 16, 18, 4),
                  child: content,
                ),
              ),
              Padding(
                padding: const EdgeInsets.fromLTRB(18, 8, 18, 16),
                child: Row(children: [
                  if (cancel != null) ...[
                    Expanded(
                      child: TextButtonTheme(
                        data: TextButtonThemeData(
                          style: TextButton.styleFrom(
                            minimumSize: const Size(0, 52),
                            foregroundColor: AppColors.textSecondary,
                            backgroundColor: AppColors.surfaceVariant,
                            shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(14)),
                          ),
                        ),
                        child: cancel,
                      ),
                    ),
                    const SizedBox(width: 12),
                  ],
                  Expanded(
                    flex: 2,
                    child: FilledButtonTheme(
                      data: FilledButtonThemeData(
                        style: FilledButton.styleFrom(
                          minimumSize: const Size(0, 52),
                          backgroundColor: AppColors.primary,
                          foregroundColor: Colors.white,
                          textStyle: const TextStyle(fontFamily: 'Cairo', fontWeight: FontWeight.w800, fontSize: 15),
                          shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(14)),
                        ),
                      ),
                      child: main,
                    ),
                  ),
                ]),
              ),
            ],
          ),
        ),
      ),
    );
  }
}
