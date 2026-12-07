import 'package:flutter/material.dart';

import '../../core/theme/app_colors.dart';

/// The account found when a merchant searches to link a customer, a
/// supplier or an employee (owner 07-12): no photo — the account's name and
/// the exact number the merchant searched by (special number or phone),
/// in one tidy card that follows the light and dark themes.
class LinkLookupResult extends StatelessWidget {
  const LinkLookupResult({
    super.key,
    required this.name,
    required this.number,
    required this.byPhone,
    this.arabic = true,
  });

  final String name;
  final String number;
  final bool byPhone;
  final bool arabic;

  @override
  Widget build(BuildContext context) {
    final dark = Theme.of(context).brightness == Brightness.dark;
    final line = dark ? Colors.white.withAlpha(28) : Colors.black.withAlpha(18);
    final label = byPhone
        ? (arabic ? 'رقم الجوال' : 'Phone number')
        : (arabic ? 'الرقم المميز' : 'Special number');
    return Container(
      key: const Key('link-lookup-result'),
      padding: const EdgeInsets.fromLTRB(16, 16, 16, 14),
      decoration: BoxDecoration(
        color: dark ? Colors.white.withAlpha(10) : Colors.black.withAlpha(6),
        borderRadius: BorderRadius.circular(18),
        border: Border.all(color: line),
      ),
      child: Column(
        mainAxisSize: MainAxisSize.min,
        children: [
          Row(
            mainAxisAlignment: MainAxisAlignment.center,
            children: [
              const Icon(
                Icons.verified_user_rounded,
                size: 18,
                color: AppColors.success,
              ),
              const SizedBox(width: 6),
              Flexible(
                child: Text(
                  name,
                  textAlign: TextAlign.center,
                  maxLines: 2,
                  overflow: TextOverflow.ellipsis,
                  style: const TextStyle(
                    fontFamily: 'Cairo',
                    fontSize: 18,
                    height: 1.4,
                    fontWeight: FontWeight.w800,
                  ),
                ),
              ),
            ],
          ),
          const SizedBox(height: 12),
          Divider(height: 1, color: line),
          const SizedBox(height: 12),
          Row(
            children: [
              Icon(
                byPhone ? Icons.phone_iphone_rounded : Icons.tag_rounded,
                size: 16,
                color: AppColors.textSecondary,
              ),
              const SizedBox(width: 6),
              Text(
                label,
                style: TextStyle(
                  fontFamily: 'Cairo',
                  fontSize: 12,
                  height: 1.4,
                  color: AppColors.textSecondary,
                ),
              ),
              const SizedBox(width: 10),
              Expanded(
                child: Align(
                  alignment: AlignmentDirectional.centerEnd,
                  child: FittedBox(
                    fit: BoxFit.scaleDown,
                    child: Container(
                      padding: const EdgeInsets.symmetric(
                        horizontal: 10,
                        vertical: 4,
                      ),
                      decoration: BoxDecoration(
                        color: Theme.of(context).colorScheme.surface,
                        borderRadius: BorderRadius.circular(10),
                        border: Border.all(color: line),
                      ),
                      child: Text(
                        number,
                        key: const Key('link-lookup-number'),
                        textDirection: TextDirection.ltr,
                        style: const TextStyle(
                          fontSize: 14,
                          fontWeight: FontWeight.w700,
                          letterSpacing: 0.6,
                        ),
                      ),
                    ),
                  ),
                ),
              ),
            ],
          ),
        ],
      ),
    );
  }
}
