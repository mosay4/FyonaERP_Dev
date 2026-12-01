import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:go_router/go_router.dart';

import '../../../core/theme/app_colors.dart';
import '../domain/workspace_features.dart';
import 'workspace_customize_page.dart';
import 'workspace_providers.dart';
import 'workspace_strings.dart';

/// Profile → «تخصيص الأعمال»: how many features show, and the way in.
class WorkspaceProfileTile extends ConsumerWidget {
  const WorkspaceProfileTile({super.key});

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final p = ref.watch(workspaceProfileProvider);
    final total = WorkspaceFeature.values.length;
    final shown = p.enabled.length;
    return Material(
      color: Colors.transparent,
      child: InkWell(
        key: const Key('ws-profile-tile'),
        borderRadius: BorderRadius.circular(18),
        onTap: () => context.push(WorkspaceCustomizePage.route),
        child: Ink(
          padding: const EdgeInsets.all(14),
          decoration: BoxDecoration(
            borderRadius: BorderRadius.circular(18),
            gradient: LinearGradient(
              colors: [AppColors.primary.withAlpha(30), AppColors.surface],
              begin: AlignmentDirectional.centerStart,
              end: AlignmentDirectional.centerEnd,
            ),
            border: Border.all(color: AppColors.primary.withAlpha(60)),
          ),
          child: Row(
            children: [
              Container(
                width: 46,
                height: 46,
                decoration: BoxDecoration(
                  gradient: const LinearGradient(
                      colors: [Color(0xFFC01838), AppColors.primary],
                      begin: Alignment.topRight,
                      end: Alignment.bottomLeft),
                  borderRadius: BorderRadius.circular(14),
                ),
                child: const Icon(Icons.dashboard_customize_rounded, color: Colors.white),
              ),
              const SizedBox(width: 12),
              Expanded(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Text(ws(context, 'tileTitle'),
                        style: TextStyle(
                            fontFamily: 'Cairo',
                            fontSize: 14.5,
                            fontWeight: FontWeight.w800,
                            color: AppColors.textPrimary)),
                    Text(ws(context, 'tileSub'),
                        style: TextStyle(fontFamily: 'Cairo', fontSize: 11.5, color: AppColors.textTertiary)),
                    const SizedBox(height: 6),
                    ClipRRect(
                      borderRadius: BorderRadius.circular(3),
                      child: LinearProgressIndicator(
                        value: shown / total,
                        minHeight: 4,
                        backgroundColor: AppColors.border.withAlpha(120),
                        valueColor: const AlwaysStoppedAnimation(AppColors.primary),
                      ),
                    ),
                  ],
                ),
              ),
              const SizedBox(width: 10),
              Text('$shown/$total',
                  style: const TextStyle(
                      fontFamily: 'Cairo', fontWeight: FontWeight.w900, color: AppColors.primary)),
              Icon(Icons.arrow_forward_ios_rounded, size: 15, color: AppColors.textTertiary),
            ],
          ),
        ),
      ),
    );
  }
}
