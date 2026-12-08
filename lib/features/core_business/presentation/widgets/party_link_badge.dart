import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../../../core/theme/app_colors.dart';
import '../../data/local_directory/directory_party.dart';
import '../../data/local_directory/directory_scope.dart' show DirectoryPartyKind;
import '../providers/business_party_sharing_provider.dart';
import '../providers/business_sync_provider.dart';

enum PartyLinkState { none, pending, rejected, linked }

PartyLinkState partyLinkState(String? status) => switch (status) {
  'pending' => PartyLinkState.pending,
  'rejected' => PartyLinkState.rejected,
  'accepted' => PartyLinkState.linked,
  _ => PartyLinkState.none,
};

/// A small elegant pill. [onWhite] is false on the red identity card.
class PartyLinkChip extends StatelessWidget {
  const PartyLinkChip(this.state, {super.key, this.arabic = true, this.onDark = false, this.showNone = false, this.activeLabel = false});

  final PartyLinkState state;
  final bool arabic;
  final bool onDark;
  final bool showNone;
  /// Lists say «نشط» for a linked party (owner 07-12).
  final bool activeLabel;

  @override
  Widget build(BuildContext context) {
    final (IconData icon, String ar, String en, Color color) = switch (state) {
      PartyLinkState.linked => (
          Icons.link_rounded,
          activeLabel ? 'نشط' : 'مرتبط',
          activeLabel ? 'Active' : 'Linked',
          const Color(0xFF1B9E5A),
        ),
      PartyLinkState.pending => (Icons.schedule_rounded, 'قيد الانتظار', 'Pending', const Color(0xFFE08A00)),
      PartyLinkState.rejected => (Icons.block_rounded, 'مرفوضة', 'Declined', AppColors.danger),
      PartyLinkState.none => (Icons.link_off_rounded, 'غير مرتبط', 'Not linked', Colors.blueGrey),
    };
    if (state == PartyLinkState.none && !showNone) return const SizedBox.shrink();
    // Owner 07-12h: «مرتبط» is green everywhere, on the red card too.
    final green = state == PartyLinkState.linked;
    final fg = onDark ? Colors.white : color;
    return Container(
      key: Key('party-link-${state.name}'),
      padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 2),
      decoration: BoxDecoration(
        color: onDark
            ? (green ? color : Colors.white.withAlpha(36))
            : color.withAlpha(24),
        borderRadius: BorderRadius.circular(20),
        border: Border.all(
          color: onDark
              ? (green ? Colors.white.withAlpha(150) : Colors.white54)
              : color.withAlpha(70),
        ),
      ),
      child: Row(
        mainAxisSize: MainAxisSize.min,
        children: [
          Icon(icon, size: 12, color: fg),
          const SizedBox(width: 4),
          Text(
            arabic ? ar : en,
            style: TextStyle(fontFamily: 'Cairo', fontSize: 10, height: 1.4, fontWeight: FontWeight.w700, color: fg),
          ),
        ],
      ),
    );
  }
}

/// List badge for a device-ledger party; nothing for other parties. Reads
/// the locally cached state and re-reads it whenever the sharing service
/// records a new status.
///
/// Owner 07-12: in the lists ONE tag tells the state — «قيد الانتظار»
/// (nothing to press: the request already waits for an answer), «نشط», or,
/// when not linked, a «دعوة العميل/المورد» tag that opens the invitation
/// ([onInvite], null without the edit permission).
class PartyLinkBadge extends ConsumerStatefulWidget {
  const PartyLinkBadge(this.party, {super.key, this.onInvite});

  final DirectoryPartyReference? party;
  final VoidCallback? onInvite;

  @override
  ConsumerState<PartyLinkBadge> createState() => _PartyLinkBadgeState();
}

class _PartyLinkBadgeState extends ConsumerState<PartyLinkBadge> {
  String? _status;
  String? _key;
  int? _revision;

  Future<void> _read(DirectoryPartyReference party, String key) async {
    final sharing = ref.read(localBusinessPartySharingProvider);
    String status = 'none';
    if (sharing != null) {
      try {
        status = '${(await sharing.cachedStatus(party))['status'] ?? 'none'}';
      } catch (_) {}
    }
    if (mounted && _key == key && status != _status) setState(() => _status = status);
  }

  @override
  Widget build(BuildContext context) {
    final p = widget.party;
    if (p == null) return const SizedBox.shrink();
    // A link state that arrives by sync (the owner linked it on his phone)
    // shows at once on the employee's device too.
    final int revision = ref.watch(businessPartyShareRevisionProvider) * 100003 +
        ref.watch(businessSyncRevisionProvider);
    final key = '${p.kind.name}/${p.id}';
    if (key != _key || revision != _revision) {
      if (key != _key) _status = null;
      _key = key;
      _revision = revision;
      Future.microtask(() => _read(p, key));
    }
    final arabic = Localizations.localeOf(context).languageCode == 'ar';
    final state = partyLinkState(_status);
    if (widget.onInvite == null) {
      return PartyLinkChip(state, arabic: arabic);
    }
    if (_status == null) return const SizedBox.shrink();
    if (state == PartyLinkState.none || state == PartyLinkState.rejected) {
      return PartyInviteChip(
        supplier: p.kind == DirectoryPartyKind.supplier,
        arabic: arabic,
        onTap: widget.onInvite!,
      );
    }
    return PartyLinkChip(state, arabic: arabic, activeLabel: true);
  }
}

/// «دعوة العميل» / «دعوة المورد»: the same pill as the state tags, tappable.
class PartyInviteChip extends StatelessWidget {
  const PartyInviteChip({
    super.key,
    required this.supplier,
    required this.arabic,
    required this.onTap,
  });

  final bool supplier;
  final bool arabic;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    const color = AppColors.primary;
    final label = arabic
        ? (supplier ? 'دعوة المورد' : 'دعوة العميل')
        : (supplier ? 'Invite supplier' : 'Invite customer');
    return Material(
      color: Colors.transparent,
      child: InkWell(
        key: const Key('party-link-invite'),
        onTap: onTap,
        borderRadius: BorderRadius.circular(20),
        child: Container(
          padding: const EdgeInsets.symmetric(horizontal: 9, vertical: 3),
          decoration: BoxDecoration(
            color: color.withAlpha(20),
            borderRadius: BorderRadius.circular(20),
            border: Border.all(color: color.withAlpha(80)),
          ),
          child: Row(
            mainAxisSize: MainAxisSize.min,
            children: [
              const Icon(Icons.person_add_alt_1_rounded, size: 13, color: color),
              const SizedBox(width: 4),
              Text(
                label,
                style: const TextStyle(
                  fontFamily: 'Cairo',
                  fontSize: 10.5,
                  height: 1.4,
                  fontWeight: FontWeight.w700,
                  color: color,
                ),
              ),
            ],
          ),
        ),
      ),
    );
  }
}
