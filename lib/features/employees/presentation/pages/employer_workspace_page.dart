import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:go_router/go_router.dart';
import '../../../../core/theme/app_colors.dart';
import '../../../../shared/widgets/premium_switch_transition.dart';
import '../../../../shared/widgets/styled_snack.dart';
import '../../../branches/data/branch_api.dart';
import '../../../branches/data/branch_epoch.dart';
import '../../../branches/data/branch_scope.dart';
import '../../../../core/services/section_scope.dart';
import '../../../../core/services/connectivity_service.dart';
import '../../data/employee_api.dart';
import '../providers/employee_providers.dart';
import '../widgets/employee_avatar.dart';
import '../widgets/employee_unlink_action.dart';
import 'employee_salary_page.dart';
import 'employee_debts_page.dart';

class EmployerWorkspacePage extends ConsumerWidget {
  const EmployerWorkspacePage({super.key, required this.invitation});
  final Map<String, dynamic> invitation;

  Future<void> _enter(BuildContext context) async {
    final org = invitation['organization'] as Map? ?? const {};
    final id = '${org['id'] ?? ''}';
    if (id.isEmpty) return;
    final router = GoRouter.of(context);
    final container = ProviderScope.containerOf(context, listen: false);
    try {
      await PremiumSwitch.run(
        kind: PremiumSwitchKind.branch,
        from: 'الشخصي',
        to: '${org['name'] ?? 'مساحة العمل'}',
        arabic: true,
        arrived: () =>
            router.routerDelegate.currentConfiguration.uri.path.startsWith('/dashboard'),
        action: () async {
          final api = container.read(branchApiProvider);
          final ids = invitation['branch_ids'] as List?;
          {
            final branches = (invitation['branches'] as List? ?? const [])
                .whereType<Map>();
            final branchId =
                branches
                    .map((b) => '${b['id'] ?? ''}')
                    .where((b) => ids == null || ids.any((id) => '$id' == b))
                    .firstOrNull ??
                ids
                    ?.map((id) => '$id')
                    .where((id) => id.isNotEmpty)
                    .firstOrNull;
            if (branchId == null) throw StateError('لا توجد فروع متاحة');
            // Owner 07-12: offline the store opens from the access saved on
            // this phone (the same path as the drawer), never a bare
            // network call that fails with «تعذر تنفيذ العملية».
            await api.selectFromDrawer(
              organizationId: id,
              branchId: branchId,
              all: false,
              connected: container.read(connectivityServiceProvider).isOnline,
            );
          }
          await BranchScope.setHasMembership(true);
          container.read(activeSectionProvider.notifier).state =
              AppSection.business;
          container.read(branchEpochProvider.notifier).state++;
          container.invalidate(branchAccessProvider);
          container.invalidate(branchesProvider);
          router.go('/dashboard');
          await WidgetsBinding.instance.endOfFrame;
        },
      );
    } catch (e) {
      if (context.mounted)
        showFyonaSnack(context, EmployeeApi.message(e), success: false);
    }
  }

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final org = invitation['organization'] as Map? ?? const {};
    final merchant = invitation['merchant'] as Map? ?? const {};
    final emp = invitation['employee'] as Map? ?? const {};
    final employeeId = '${emp['id'] ?? invitation['employee_id'] ?? ''}';
    final name = '${emp['full_name'] ?? ''}';
    final orgName = '${org['name'] ?? ''}';
    final code = '${merchant['public_code'] ?? ''}'.trim();
    final phone = '${merchant['phone'] ?? ''}'.trim();
    final linked = '${invitation['status'] ?? 'accepted'}' == 'accepted';
    final dark = Theme.of(context).brightness == Brightness.dark;
    final card = dark ? const Color(0xFF1C1C1E) : Colors.white;
    final line = dark ? Colors.white.withAlpha(24) : Colors.black.withAlpha(16);
    final ink = dark ? Colors.white : const Color(0xFF111111);
    final soft = dark ? Colors.white70 : Colors.black54;
    // Owner 07-12: store photo, name and merchant number; linked badge;
    // elegant «راتبي / ديوني»; a professional «enter store»; unlink last.
    return Scaffold(
      backgroundColor: AppColors.background,
      appBar: AppBar(
        backgroundColor: AppColors.background,
        title: const Text(
          'مساحة العمل',
          style: TextStyle(fontFamily: 'Cairo', fontWeight: FontWeight.w800),
        ),
      ),
      body: ListView(
        padding: const EdgeInsets.fromLTRB(18, 8, 18, 28),
        children: [
          Container(
            key: const Key('workspace-store-card'),
            padding: const EdgeInsets.fromLTRB(18, 22, 18, 18),
            decoration: BoxDecoration(
              color: card,
              borderRadius: BorderRadius.circular(24),
              border: Border.all(color: line),
              boxShadow: [
                if (!dark)
                  BoxShadow(
                    color: Colors.black.withAlpha(12),
                    blurRadius: 18,
                    offset: const Offset(0, 6),
                  ),
              ],
            ),
            child: Column(
              children: [
                Container(
                  padding: const EdgeInsets.all(3),
                  decoration: BoxDecoration(
                    shape: BoxShape.circle,
                    border: Border.all(color: AppColors.primary.withAlpha(120), width: 2),
                  ),
                  child: EmployeeAvatar(
                    photo: (org['photo_url'] ?? merchant['photo_url']) as String?,
                    size: 84,
                  ),
                ),
                const SizedBox(height: 12),
                Text(
                  orgName,
                  textAlign: TextAlign.center,
                  style: TextStyle(
                    fontFamily: 'Cairo',
                    fontSize: 21,
                    height: 1.4,
                    fontWeight: FontWeight.w800,
                    color: ink,
                  ),
                ),
                if (code.isNotEmpty || phone.isNotEmpty) ...[
                  const SizedBox(height: 6),
                  Row(
                    mainAxisSize: MainAxisSize.min,
                    children: [
                      Icon(
                        code.isNotEmpty ? Icons.tag_rounded : Icons.phone_iphone_rounded,
                        size: 15,
                        color: soft,
                      ),
                      const SizedBox(width: 4),
                      Text(
                        code.isNotEmpty ? 'رقم التاجر' : 'جوال التاجر',
                        style: TextStyle(fontFamily: 'Cairo', fontSize: 12, height: 1.4, color: soft),
                      ),
                      const SizedBox(width: 8),
                      Text(
                        code.isNotEmpty ? code : phone,
                        key: const Key('workspace-merchant-number'),
                        textDirection: TextDirection.ltr,
                        style: TextStyle(
                          fontSize: 13.5,
                          fontWeight: FontWeight.w700,
                          letterSpacing: .6,
                          color: ink,
                        ),
                      ),
                    ],
                  ),
                ],
                const SizedBox(height: 12),
                Container(
                  key: Key(linked ? 'workspace-linked' : 'workspace-unlinked'),
                  padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 4),
                  decoration: BoxDecoration(
                    color: (linked ? AppColors.success : AppColors.danger).withAlpha(dark ? 46 : 22),
                    borderRadius: BorderRadius.circular(30),
                  ),
                  child: Row(
                    mainAxisSize: MainAxisSize.min,
                    children: [
                      Icon(
                        linked ? Icons.verified_rounded : Icons.link_off_rounded,
                        size: 14,
                        color: linked ? AppColors.success : AppColors.danger,
                      ),
                      const SizedBox(width: 5),
                      Text(
                        linked ? 'مرتبط بالمتجر' : 'غير مرتبط',
                        style: TextStyle(
                          fontFamily: 'Cairo',
                          fontSize: 12,
                          height: 1.4,
                          fontWeight: FontWeight.w700,
                          color: linked ? AppColors.success : AppColors.danger,
                        ),
                      ),
                    ],
                  ),
                ),
              ],
            ),
          ),
          const SizedBox(height: 16),
          Row(
            children: [
              Expanded(
                child: _FinanceTile(
                  icon: Icons.payments_rounded,
                  label: 'راتبي',
                  hint: 'الرواتب المصروفة والمتبقية',
                  card: card,
                  line: line,
                  ink: ink,
                  soft: soft,
                  onTap: () => Navigator.of(context).push(
                    MaterialPageRoute(
                      builder: (_) => EmployeeSalaryPage(
                        employeeId: employeeId,
                        employeeName: name,
                        organizationName: orgName,
                        readOnly: true,
                      ),
                    ),
                  ),
                ),
              ),
              const SizedBox(width: 12),
              Expanded(
                child: _FinanceTile(
                  icon: Icons.receipt_long_rounded,
                  label: 'ديوني',
                  hint: 'ديونك لدى المتجر وله',
                  card: card,
                  line: line,
                  ink: ink,
                  soft: soft,
                  onTap: () => Navigator.of(context).push(
                    MaterialPageRoute(
                      builder: (_) => EmployeeDebtsPage(
                        employeeId: employeeId,
                        employeeName: name,
                        organizationName: orgName,
                        readOnly: true,
                      ),
                    ),
                  ),
                ),
              ),
            ],
          ),
          const SizedBox(height: 20),
          SizedBox(
            width: double.infinity,
            child: FilledButton(
              key: const Key('workspace-enter-store'),
              onPressed: () => _enter(context),
              style: FilledButton.styleFrom(
                backgroundColor: dark ? Colors.white : const Color(0xFF111111),
                foregroundColor: dark ? Colors.black : Colors.white,
                minimumSize: const Size.fromHeight(56),
                padding: const EdgeInsets.symmetric(horizontal: 18, vertical: 10),
                shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(16)),
              ),
              child: const Row(
                mainAxisAlignment: MainAxisAlignment.center,
                children: [
                  Icon(Icons.storefront_rounded, size: 22),
                  SizedBox(width: 10),
                  Text(
                    'الدخول إلى المتجر',
                    style: TextStyle(
                      fontFamily: 'Cairo',
                      fontSize: 16,
                      height: 1.5,
                      fontWeight: FontWeight.w800,
                    ),
                  ),
                  SizedBox(width: 8),
                  Icon(Icons.arrow_back_rounded, size: 18),
                ],
              ),
            ),
          ),
          const SizedBox(height: 26),
          Center(
            child: TextButton.icon(
              style: TextButton.styleFrom(
                foregroundColor: AppColors.danger,
                minimumSize: const Size(0, 44),
              ),
              icon: const Icon(Icons.link_off_rounded, size: 18),
              label: const Text(
                'إلغاء الربط',
                style: TextStyle(fontFamily: 'Cairo', fontSize: 13, height: 1.5),
              ),
              onPressed: () async {
                if (await confirmEmployeeUnlink(
                  context,
                  ref,
                  employeeId: employeeId,
                  name: orgName,
                  merchant: false,
                )) {
                  ref.invalidate(
                    employeeInvitationProvider('${invitation['id']}'),
                  );
                  if (context.mounted) Navigator.maybePop(context);
                }
              },
            ),
          ),
        ],
      ),
    );
  }
}

class _FinanceTile extends StatelessWidget {
  const _FinanceTile({
    required this.icon,
    required this.label,
    required this.hint,
    required this.card,
    required this.line,
    required this.ink,
    required this.soft,
    required this.onTap,
  });

  final IconData icon;
  final String label;
  final String hint;
  final Color card;
  final Color line;
  final Color ink;
  final Color soft;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) => Material(
    color: card,
    borderRadius: BorderRadius.circular(20),
    child: InkWell(
      borderRadius: BorderRadius.circular(20),
      onTap: onTap,
      child: Container(
        padding: const EdgeInsets.all(14),
        decoration: BoxDecoration(
          borderRadius: BorderRadius.circular(20),
          border: Border.all(color: line),
        ),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Container(
              width: 40,
              height: 40,
              decoration: BoxDecoration(
                color: AppColors.primary.withAlpha(26),
                borderRadius: BorderRadius.circular(12),
              ),
              child: Icon(icon, color: AppColors.primary, size: 22),
            ),
            const SizedBox(height: 10),
            Text(
              label,
              style: TextStyle(
                fontFamily: 'Cairo',
                fontSize: 16,
                height: 1.4,
                fontWeight: FontWeight.w800,
                color: ink,
              ),
            ),
            Text(
              hint,
              maxLines: 2,
              style: TextStyle(fontFamily: 'Cairo', fontSize: 11, height: 1.4, color: soft),
            ),
          ],
        ),
      ),
    ),
  );
}
