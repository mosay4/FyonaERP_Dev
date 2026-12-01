import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../../core/theme/app_colors.dart';
import '../../auth/presentation/widgets/app_pin_sheet.dart';
import '../domain/workspace_features.dart';
import '../domain/workspace_sara.dart';
import 'workspace_providers.dart';
import 'workspace_strings.dart';

/// Sara's «تأكيد التغييرات»: fingerprint when it is on, otherwise the
/// protection code (created first when there is none) — then applied.
Future<bool> applyWorkspaceFromSara(
    BuildContext context, WidgetRef ref, Map<String, dynamic> params) async {
  final arabic = wsArabic(context);
  if (!ref.read(canCustomizeWorkspaceProvider)) {
    _snack(context, wsText('saraOwnerOnly', arabic: arabic), ok: false);
    return false;
  }
  final ok = await verifySensitiveAction(context, ref, reason: wsText('saraVerifyReason', arabic: arabic));
  if (!context.mounted) return false;
  if (!ok) {
    _snack(context, wsText('saraCancelled', arabic: arabic), ok: false);
    return false;
  }
  final change = WorkspaceChange.fromParams(params);
  final current = ref.read(workspaceProfileProvider);
  await ref.read(workspaceProfileProvider.notifier).save(WorkspaceProfile(
        features: change.features,
        activity: change.activity ?? current.activity,
        answers: current.answers,
      ));
  if (context.mounted) _snack(context, wsText('saraApplied', arabic: arabic), ok: true);
  return true;
}

void _snack(BuildContext context, String text, {required bool ok}) {
  ScaffoldMessenger.maybeOf(context)?.showSnackBar(SnackBar(
    content: Text(text, style: const TextStyle(fontFamily: 'Cairo')),
    backgroundColor: ok ? AppColors.success : AppColors.textSecondary,
  ));
}
