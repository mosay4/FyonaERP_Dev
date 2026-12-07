import 'dart:ui' show ImageFilter;

import 'package:flutter/material.dart';

import '../../../../core/theme/app_colors.dart';

/// Owner 07-12: moving an employee to other branches is told in a calm,
/// tidy glass card — on the merchant's phone (to which branches he went) and
/// on the employee's phone (stopped here, choose the new branch).
Future<T?> _glassDialog<T>(
  BuildContext context,
  Widget Function(BuildContext) builder, {
  bool dismissible = true,
}) =>
    showGeneralDialog<T>(
      context: context,
      barrierDismissible: dismissible,
      barrierLabel: MaterialLocalizations.of(context).modalBarrierDismissLabel,
      barrierColor: Colors.black.withAlpha(80),
      transitionDuration: const Duration(milliseconds: 360),
      pageBuilder: (ctx, _, __) => builder(ctx),
      transitionBuilder: (ctx, a, _, child) {
        final c = CurvedAnimation(parent: a, curve: Curves.easeOutBack);
        return BackdropFilter(
          filter: ImageFilter.blur(sigmaX: 10 * a.value, sigmaY: 10 * a.value),
          child: FadeTransition(
            opacity: CurvedAnimation(parent: a, curve: Curves.easeOut),
            child: ScaleTransition(
              scale: Tween<double>(begin: .9, end: 1).animate(c),
              child: child,
            ),
          ),
        );
      },
    );

class _GlassCard extends StatelessWidget {
  const _GlassCard({required this.children});
  final List<Widget> children;

  @override
  Widget build(BuildContext context) {
    final dark = Theme.of(context).brightness == Brightness.dark;
    return Center(
      child: Padding(
        padding: const EdgeInsets.symmetric(horizontal: 26),
        child: ConstrainedBox(
          constraints: const BoxConstraints(maxWidth: 420),
          child: ClipRRect(
            borderRadius: BorderRadius.circular(28),
            child: BackdropFilter(
              filter: ImageFilter.blur(sigmaX: 24, sigmaY: 24),
              child: Material(
                type: MaterialType.transparency,
                child: Container(
                  padding: const EdgeInsets.fromLTRB(20, 22, 20, 18),
                  decoration: BoxDecoration(
                    borderRadius: BorderRadius.circular(28),
                    color: dark
                        ? Colors.white.withAlpha(26)
                        : Colors.white.withAlpha(215),
                    border: Border.all(
                      color: dark
                          ? Colors.white.withAlpha(46)
                          : Colors.white.withAlpha(230),
                    ),
                  ),
                  child: Column(
                    mainAxisSize: MainAxisSize.min,
                    children: children,
                  ),
                ),
              ),
            ),
          ),
        ),
      ),
    );
  }
}

Widget _badge() => Container(
      width: 64,
      height: 64,
      decoration: BoxDecoration(
        shape: BoxShape.circle,
        gradient: LinearGradient(
          colors: [AppColors.primary, AppColors.primary.withAlpha(170)],
        ),
        boxShadow: [
          BoxShadow(
            color: AppColors.primary.withAlpha(70),
            blurRadius: 22,
            offset: const Offset(0, 8),
          ),
        ],
      ),
      child: const Icon(Icons.swap_horiz_rounded, color: Colors.white, size: 32),
    );

TextStyle _title(BuildContext c) => TextStyle(
      fontFamily: 'Cairo',
      fontSize: 17,
      fontWeight: FontWeight.w800,
      color: Theme.of(c).brightness == Brightness.dark
          ? Colors.white
          : const Color(0xFF1C1C1E),
    );

TextStyle _body(BuildContext c) => TextStyle(
      fontFamily: 'Cairo',
      fontSize: 13,
      height: 1.6,
      color: Theme.of(c).brightness == Brightness.dark
          ? Colors.white70
          : const Color(0xFF55555C),
    );

Widget _branchChip(BuildContext c, String name, {VoidCallback? onTap, Key? key}) {
  final dark = Theme.of(c).brightness == Brightness.dark;
  return Material(
    color: dark ? Colors.white.withAlpha(16) : Colors.white,
    borderRadius: BorderRadius.circular(16),
    child: InkWell(
      key: key,
      onTap: onTap,
      borderRadius: BorderRadius.circular(16),
      child: Container(
        padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 12),
        decoration: BoxDecoration(
          borderRadius: BorderRadius.circular(16),
          border: Border.all(color: AppColors.primary.withAlpha(70)),
        ),
        child: Row(children: [
          const Icon(Icons.storefront_rounded, color: AppColors.primary, size: 20),
          const SizedBox(width: 10),
          Expanded(
            child: Text(
              name,
              style: TextStyle(
                fontFamily: 'Cairo',
                fontSize: 14,
                fontWeight: FontWeight.w700,
                color: dark ? Colors.white : const Color(0xFF1C1C1E),
              ),
            ),
          ),
          if (onTap != null)
            const Icon(Icons.arrow_back_ios_new_rounded,
                size: 15, color: AppColors.primary, textDirection: TextDirection.ltr),
        ]),
      ),
    ),
  );
}

/// Merchant side: «تم نقل الموظف … إلى الفرع/الفروع …».
Future<void> showEmployeeMovedDialog(
  BuildContext context, {
  required String name,
  required List<String> branches,
}) =>
    _glassDialog<void>(
      context,
      (c) => _GlassCard(children: [
        _badge(),
        const SizedBox(height: 14),
        Text('تم نقل الموظف', style: _title(c), textAlign: TextAlign.center),
        const SizedBox(height: 6),
        Text(
          branches.length == 1
              ? 'نُقل ${name.isEmpty ? 'الموظف' : '«$name»'} إلى الفرع التالي، ولم يعد يعمل في هذا الفرع:'
              : 'نُقل ${name.isEmpty ? 'الموظف' : '«$name»'} إلى الفروع التالية، ولم يعد يعمل في هذا الفرع:',
          style: _body(c),
          textAlign: TextAlign.center,
        ),
        const SizedBox(height: 14),
        for (final b in branches) ...[
          _branchChip(c, b),
          const SizedBox(height: 8),
        ],
        const SizedBox(height: 6),
        SizedBox(
          width: double.infinity,
          child: FilledButton(
            key: const Key('employee-moved-ok'),
            onPressed: () => Navigator.of(c).pop(),
            style: FilledButton.styleFrom(
              backgroundColor: AppColors.primary,
              minimumSize: const Size.fromHeight(48),
              shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(16)),
            ),
            child: const Text('العودة إلى الموظفين',
                style: TextStyle(fontFamily: 'Cairo', fontWeight: FontWeight.w800)),
          ),
        ),
      ]),
    );

/// Employee side: stopped in this branch; returns the branch id to move to
/// (one branch: one «انتقل إلى فرعك الجديد» button), or null for «لاحقًا».
Future<String?> showBranchRevokedDialog(
  BuildContext context, {
  required String oldBranch,
  required List<(String id, String name)> branches,
}) =>
    _glassDialog<String>(
      context,
      dismissible: false,
      (c) => _GlassCard(children: [
        _badge(),
        const SizedBox(height: 14),
        Text('تم نقلك إلى فرع آخر', style: _title(c), textAlign: TextAlign.center),
        const SizedBox(height: 6),
        Text(
          branches.isEmpty
              ? 'أوقفك صاحب العمل عن العمل في «$oldBranch».'
              : branches.length == 1
                  ? 'أوقفك صاحب العمل عن العمل في «$oldBranch» ونقلك إلى فرعك الجديد.'
                  : 'أوقفك صاحب العمل عن العمل في «$oldBranch». اختر الفرع الذي تنتقل إليه:',
          style: _body(c),
          textAlign: TextAlign.center,
        ),
        const SizedBox(height: 14),
        if (branches.length > 1)
          for (final b in branches) ...[
            _branchChip(c, b.$2,
                key: Key('branch-moved-${b.$1}'),
                onTap: () => Navigator.of(c).pop(b.$1)),
            const SizedBox(height: 8),
          ],
        if (branches.length == 1) ...[
          _branchChip(c, branches.single.$2),
          const SizedBox(height: 12),
          SizedBox(
            width: double.infinity,
            child: FilledButton.icon(
              key: const Key('branch-moved-go'),
              onPressed: () => Navigator.of(c).pop(branches.single.$1),
              style: FilledButton.styleFrom(
                backgroundColor: AppColors.primary,
                minimumSize: const Size.fromHeight(48),
                shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(16)),
              ),
              icon: const Icon(Icons.storefront_rounded, size: 19),
              label: const Text('الانتقال إلى فرعك الجديد',
                  style: TextStyle(fontFamily: 'Cairo', fontWeight: FontWeight.w800)),
            ),
          ),
        ],
        if (branches.isEmpty)
          SizedBox(
            width: double.infinity,
            child: FilledButton(
              key: const Key('branch-moved-ok'),
              onPressed: () => Navigator.of(c).pop(),
              style: FilledButton.styleFrom(
                backgroundColor: AppColors.primary,
                minimumSize: const Size.fromHeight(48),
                shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(16)),
              ),
              child: const Text('حسنًا',
                  style: TextStyle(fontFamily: 'Cairo', fontWeight: FontWeight.w800)),
            ),
          ),
      ]),
    );
