import 'dart:async';
import '../../../branches/data/branch_api.dart' show branchApiProvider;
import '../../../branches/data/branch_scope.dart';
import '../../../branches/data/branch_epoch.dart';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:go_router/go_router.dart';
import '../../../../core/localization/app_localizations.dart';
import '../../../../core/router/route_names.dart';
import '../../../../shared/services/notification_router.dart';
import '../../../../core/services/section_scope.dart';
import '../../../../core/services/connectivity_service.dart';
import '../../../auth/presentation/providers/auth_provider.dart';
import '../../domain/personal_offline_access.dart';
import '../../domain/section_access.dart';
import '../providers/subscription_providers.dart';
import '../../../core_business/data/local_directory/directory_pilot.dart';
import '../../../employees/presentation/providers/employee_device_finance_provider.dart';
import '../../../splash/presentation/brand_entry_view.dart';
import '../../../splash/presentation/brand_handoff_page.dart';

/// Resolves account access only after authentication and phone collection.
class AccountEntryPage extends ConsumerStatefulWidget {
  const AccountEntryPage({super.key});
  @override
  ConsumerState<AccountEntryPage> createState() => _AccountEntryPageState();
}

class _AccountEntryPageState extends ConsumerState<AccountEntryPage> {
  bool _failed = false;

  @override
  void initState() {
    super.initState();
    Future.microtask(_enter);
  }

  Timer? _watchdog;

  @override
  void dispose() {
    _watchdog?.cancel();
    super.dispose();
  }

  /// Never a logo forever (owner 05-12): when the next screen redirects
  /// back here, go_router keeps this already-open page (no new initState),
  /// so nothing would run again. If this page is still here shortly after
  /// leaving it, resolve once more, then offer «retry».
  int _bounces = 0;
  void _armWatchdog() {
    _watchdog?.cancel();
    _watchdog = Timer(const Duration(seconds: 4), () {
      if (!mounted) return;
      if (_bounces++ == 0) {
        _enter();
      } else {
        setState(() => _failed = true);
      }
    });
  }

  /// The next screen crossfades in over the branded entry (no jump).
  void _go(String location) {
    BrandEntryHandoff.arm();
    _armWatchdog();
    context.go(location);
    // A notification tap waited while account entry decided the home
    // screen: deliver it now, over that home screen.
    WidgetsBinding.instance.addPostFrameCallback((_) {
      try {
        NotificationRouter.flushPending();
      } catch (_) {}
    });
  }

  Future<void> _enter() async {
    _watchdog?.cancel();
    if (mounted) setState(() => _failed = false);
    try {
      final user = ref.read(authProvider).user;
      final connectivity = ref.read(connectivityServiceProvider);
      try {
        await connectivity.init();
      } catch (_) {
        // Try the live request when the platform cannot report connectivity.
      }
      if (!mounted) return;
      // Owner 08-12: an employee who was working in the employer's branch
      // (or all its branches) reopened in Personal — the entry only asked
      // whether the employee's OWN account has Business. The last place
      // wins: the same branch / all branches, the same section.
      if (user != null &&
          BranchScope.organizationId != null &&
          BranchScope.organizationId != user.organizationId &&
          await SectionHistory.restore(user.id, business: true, personal: true) ==
              'business' &&
          mounted &&
          await ref.read(branchApiProvider).savedSelectionUsable() &&
          mounted &&
          ref.read(authProvider).user?.id == user.id) {
        await BranchScope.setHasMembership(true);
        if (!mounted) return;
        ref.read(activeSectionProvider.notifier).state = AppSection.business;
        ref.read(branchEpochProvider.notifier).state++;
        _go(RouteNames.dashboard);
        return;
      }
      final employee = ref.read(employeeDeviceSelectionProvider);
      if (employee != null &&
          await SectionHistory.restore(employee.account, business: true, personal: true) == 'business' &&
          mounted) {
        // The existing employment card links to My Salary and My Debts.
        // Do not force the employee to buy their own merchant subscription.
        final keep = ref.listenManual(employeeDeviceCopyProvider, (_, _) {});
        try {
          final copy = await ref.read(employeeDeviceCopyProvider.future);
          if (!mounted) return;
          if (copy != null && ref.read(employeeDeviceSelectionProvider) == employee) {
            ref.read(activeSectionProvider.notifier).state = AppSection.business;
            _go('/job-requests');
            return;
          }
        } catch (_) {
          // A device copy error must not block the usual personal entry.
        } finally {
          keep.close();
        }
        if (!mounted) return;
      }
      final pilot = ref.read(directoryPilotAccessProvider);
      if (pilot != null && user != null && user.preferredUsageMode == 'business') {
        final store = ref.read(directoryPilotStoreProvider);
        final saved = await store.entry(pilot);
        if (!mounted) return;
        if (!sameDirectoryScope(pilot, ref.read(directoryPilotAccessProvider))) {
          // The store changed meanwhile: resolve again for the new one.
          _armWatchdog();
          return;
        }
        final preferBusiness = await SectionHistory.restore(
          user.id, business: true, personal: true,
        ) == 'business';
        if (!mounted) return;
        if (saved != null && preferBusiness &&
            sameDirectoryScope(pilot, ref.read(directoryPilotAccessProvider))) {
          _go(RouteNames.dashboard);
          return;
        }
      }
      final status = await resolvePersonalEntry(
        connected: connectivity.isOnline,
        live: () => ref.refresh(subscriptionStatusProvider.future),
        local: () async => user == null
            ? null
            : ref.read(personalOfflineAccessProvider).read(user),
      );
      if (!mounted) return;
      if (ref.read(authProvider).user?.id != user?.id) {
        // Another account signed in meanwhile: resolve for that one.
        _armWatchdog();
        return;
      }
      if (status == null) {
        setState(() => _failed = true);
        return;
      }
      var business = hasSectionAccess(status, 'business');
      if (!business && !connectivity.isOnline) {
        // Offline start: the Personal copy does not know Business; the saved
        // Business status does (a live denial online still wins).
        try {
          final saved = await ref
              .read(savedBusinessStatusProvider.future)
              .timeout(const Duration(seconds: 2));
          business = saved != null && hasSectionAccess(saved, 'business');
        } catch (_) {}
        if (!mounted) return;
      }
      final personal = hasSectionAccess(status, 'personal');
      if (!business && !personal) {
        _go(
          status['status'] == 'pending'
              ? RouteNames.subscriptionPending
              : RouteNames.subscription,
        );
        return;
      }
      final mode = await SectionHistory.restore(
        ref.read(authProvider).user?.id ?? '',
        business: business,
        personal: personal,
      );
      if (!mounted) return;
      if (mode == 'business' && await ref.read(branchApiProvider).ensureSelected()) {
        if (!mounted) return;
        ref.read(branchEpochProvider.notifier).state++;
      }
      if (!mounted) return;
      await ref.read(authProvider.notifier).setUsageMode(mode);
      if (!mounted) return;
      // Every plan with Business — the free one too (owner, 02-12) — answers
      // the customization questions once before the Business home.
      if (mode == 'business' && status['business_setup_completed'] != true) {
        _go('/business-setup');
      } else {
        _go(
          mode == 'business'
              ? RouteNames.dashboard
              : RouteNames.personalDashboard,
        );
      }
    } catch (_) {
      if (mounted) setState(() => _failed = true);
    }
  }

  // Calm branded entry while access resolves — never a bare spinner.
  @override
  Widget build(BuildContext context) => Scaffold(
    backgroundColor: BrandEntryView.background,
    body: BrandEntryView(
      footer: _failed
          ? FilledButton(
              onPressed: () {
                _bounces = 0;
                _enter();
              },
              child: Text(AppLocalizations.of(context).translate('retry')),
            )
          : null,
    ),
  );
}
