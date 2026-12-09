import 'package:flutter/material.dart';

/// The three link states an employee shows to the store (owner 09-12):
/// linked (green), waiting for the employee's answer (yellow), not linked
/// (red). A refused request is only a notification — the employee goes back
/// to «غير مرتبط» and can be linked again.
enum EmployeeLinkState { linked, pending, unlinked }

EmployeeLinkState employeeLinkState(Map employee) {
  if (employee['status'] == 'linked') return EmployeeLinkState.linked;
  final invitation = '${(employee['invitation'] as Map?)?['status'] ?? ''}';
  return invitation == 'pending'
      ? EmployeeLinkState.pending
      : EmployeeLinkState.unlinked;
}

class EmployeeLinkBadge extends StatelessWidget {
  const EmployeeLinkBadge({super.key, required this.state, this.onDark = false});

  final EmployeeLinkState state;

  /// On the employee file's dark header the badge is a white pill.
  final bool onDark;

  static const linkedColor = Color(0xFF2E7D32);
  static const pendingColor = Color(0xFFF9A825);
  static const unlinkedColor = Color(0xFFC62828);

  static String label(EmployeeLinkState state) => switch (state) {
    EmployeeLinkState.linked => 'مرتبط',
    EmployeeLinkState.pending => 'قيد الانتظار',
    EmployeeLinkState.unlinked => 'غير مرتبط',
  };

  @override
  Widget build(BuildContext context) {
    final color = switch (state) {
      EmployeeLinkState.linked => linkedColor,
      EmployeeLinkState.pending => pendingColor,
      EmployeeLinkState.unlinked => unlinkedColor,
    };
    final icon = switch (state) {
      EmployeeLinkState.linked => Icons.verified_rounded,
      EmployeeLinkState.pending => Icons.hourglass_top_rounded,
      EmployeeLinkState.unlinked => Icons.link_off_rounded,
    };
    // Yellow text is unreadable on a light pill: the waiting state keeps the
    // yellow as its fill and dot, with dark text.
    final pending = state == EmployeeLinkState.pending;
    return Container(
      key: Key('employee-link-state-${state.name}'),
      padding: const EdgeInsets.symmetric(horizontal: 9, vertical: 3),
      decoration: BoxDecoration(
        color: onDark
            ? Colors.white
            : color.withAlpha(pending ? 46 : 22),
        borderRadius: BorderRadius.circular(20),
        border: Border.all(color: color.withAlpha(onDark ? 255 : 120)),
      ),
      child: Row(
        mainAxisSize: MainAxisSize.min,
        children: [
          Icon(icon, size: 12, color: color),
          const SizedBox(width: 4),
          Text(
            label(state),
            style: TextStyle(
              fontFamily: 'Cairo',
              fontSize: 10,
              height: 1.4,
              fontWeight: FontWeight.w800,
              color: pending ? const Color(0xFF7A5200) : color,
            ),
          ),
        ],
      ),
    );
  }
}
