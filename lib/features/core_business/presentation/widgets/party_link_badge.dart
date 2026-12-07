import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../../../core/theme/app_colors.dart';
import '../../data/local_directory/directory_party.dart';
import '../providers/business_party_sharing_provider.dart';

enum PartyLinkState { none, pending, rejected, linked }

PartyLinkState partyLinkState(String? status) => switch (status) {
  'pending' => PartyLinkState.pending,
  'rejected' => PartyLinkState.rejected,
  'accepted' => PartyLinkState.linked,
  _ => PartyLinkState.none,
};

/// A small elegant pill. [onWhite] is false on the red identity card.
class PartyLinkChip extends StatelessWidget {
  const PartyLinkChip(this.state, {super.key, this.arabic = true, this.onDark = false, this.showNone = false});

  final PartyLinkState state;
  final bool arabic;
  final bool onDark;
  final bool showNone;

  @override
  Widget build(BuildContext context) {
    final (IconData icon, String ar, String en, Color color) = switch (state) {
      PartyLinkState.linked => (Icons.link_rounded, 'مرتبط', 'Linked', const Color(0xFF1B9E5A)),
      PartyLinkState.pending => (Icons.schedule_rounded, 'قيد الانتظار', 'Pending', const Color(0xFFE08A00)),
      PartyLinkState.rejected => (Icons.block_rounded, 'مرفوضة', 'Declined', AppColors.danger),
      PartyLinkState.none => (Icons.link_off_rounded, 'غير مرتبط', 'Not linked', Colors.blueGrey),
    };
    if (state == PartyLinkState.none && !showNone) return const SizedBox.shrink();
    final fg = onDark ? Colors.white : color;
    return Container(
      key: Key('party-link-${state.name}'),
      padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 2),
      decoration: BoxDecoration(
        color: onDark ? Colors.white.withAlpha(36) : color.withAlpha(24),
        borderRadius: BorderRadius.circular(20),
        border: Border.all(color: onDark ? Colors.white54 : color.withAlpha(70)),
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
class PartyLinkBadge extends ConsumerStatefulWidget {
  const PartyLinkBadge(this.party, {super.key});

  final DirectoryPartyReference? party;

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
    final revision = ref.watch(businessPartyShareRevisionProvider);
    final key = '${p.kind.name}/${p.id}';
    if (key != _key || revision != _revision) {
      if (key != _key) _status = null;
      _key = key;
      _revision = revision;
      Future.microtask(() => _read(p, key));
    }
    return PartyLinkChip(
      partyLinkState(_status),
      arabic: Localizations.localeOf(context).languageCode == 'ar',
    );
  }
}
