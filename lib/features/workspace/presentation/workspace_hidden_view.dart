import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:go_router/go_router.dart';

import '../../../core/theme/app_colors.dart';
import '../domain/workspace_features.dart';
import 'workspace_customize_page.dart';
import 'workspace_providers.dart';
import 'workspace_strings.dart';

/// Records stay readable when their feature is hidden: an invoice opened
/// from the transactions log or a report is a record, not the feature.
bool workspaceRecordRoute(String route) =>
    route.endsWith('/view') ||
    route == '/invoices/view' ||
    route.startsWith('/business/transactions') ||
    route.startsWith('/reconciliation/detail') ||
    route.startsWith('/reconciliation/archive');

/// A page whose feature the merchant hid: says so, and offers to turn it on
/// (owner) or to open the customization with that switch highlighted.
class WorkspaceHiddenView extends ConsumerWidget {
  const WorkspaceHiddenView({super.key, required this.feature});
  final WorkspaceFeature feature;

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final can = ref.watch(canCustomizeWorkspaceProvider);
    final name = wsFeatureName(feature, arabic: wsArabic(context));
    return Center(
      key: const Key('ws-hidden'),
      child: Padding(
        padding: const EdgeInsets.all(24),
        child: Container(
          padding: const EdgeInsets.fromLTRB(20, 24, 20, 18),
          decoration: BoxDecoration(color: AppColors.surface, borderRadius: BorderRadius.circular(20)),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              Container(
                width: 64,
                height: 64,
                decoration: BoxDecoration(
                    color: AppColors.primary.withAlpha(22), shape: BoxShape.circle),
                child: Icon(wsFeatureIcon(feature), color: AppColors.primary, size: 30),
              ),
              const SizedBox(height: 14),
              Text(ws(context, 'hiddenTitle'),
                  style: TextStyle(
                      fontFamily: 'Cairo', fontSize: 16, fontWeight: FontWeight.w800, color: AppColors.textPrimary)),
              const SizedBox(height: 6),
              Text(ws(context, 'hiddenBody', {'feature': name}),
                  textAlign: TextAlign.center,
                  style: TextStyle(fontFamily: 'Cairo', fontSize: 13, height: 1.6, color: AppColors.textSecondary)),
              const SizedBox(height: 18),
              if (can)
                FilledButton.icon(
                  key: const Key('ws-enable'),
                  style: FilledButton.styleFrom(
                      backgroundColor: AppColors.primary,
                      minimumSize: const Size(200, 46),
                      shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(12))),
                  onPressed: () async {
                    final n = ref.read(workspaceProfileProvider.notifier);
                    final p = ref.read(workspaceProfileProvider);
                    await n.save(WorkspaceProfile(
                        features: WorkspaceRules.toggle(p.enabled, feature, true),
                        activity: p.activity,
                        answers: p.answers));
                    if (context.mounted) {
                      ScaffoldMessenger.maybeOf(context)?.showSnackBar(SnackBar(
                        content: Text(ws(context, 'enabledNow', {'feature': name}),
                            style: const TextStyle(fontFamily: 'Cairo')),
                        backgroundColor: AppColors.success,
                      ));
                    }
                  },
                  icon: const Icon(Icons.visibility_rounded, size: 18),
                  label: Text(ws(context, 'enableIt'),
                      style: const TextStyle(fontFamily: 'Cairo', fontWeight: FontWeight.w800)),
                ),
              TextButton(
                key: const Key('ws-open-customize'),
                onPressed: () => context.push('${WorkspaceCustomizePage.route}?focus=${feature.name}'),
                child: Text(ws(context, 'openCustomize'), style: const TextStyle(fontFamily: 'Cairo')),
              ),
            ],
          ),
        ),
      ),
    );
  }
}
