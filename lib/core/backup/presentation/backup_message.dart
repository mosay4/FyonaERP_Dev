import 'package:flutter/material.dart';

/// What a message in the backup section says about the operation.
enum BackupMessageKind { success, error, warning, info }

/// One message style for the backup, import and export screens (owner,
/// 28-11): green for success, red for failure, amber for a warning, blue for
/// information — white text, an icon, the WHOLE text (never cut), in both
/// languages. The newest message replaces the one on screen.
void showBackupMessage(BuildContext context, String text,
    {BackupMessageKind kind = BackupMessageKind.success, String? actionLabel, VoidCallback? onAction}) {
  final messenger = ScaffoldMessenger.maybeOf(context);
  if (messenger == null) return;
  final (color, icon) = switch (kind) {
    BackupMessageKind.success => (const Color(0xFF2E7D32), Icons.check_circle_rounded),
    BackupMessageKind.error => (const Color(0xFFC62828), Icons.error_rounded),
    BackupMessageKind.warning => (const Color(0xFFB45309), Icons.warning_amber_rounded),
    BackupMessageKind.info => (const Color(0xFF1E5AA8), Icons.info_rounded),
  };
  messenger
    ..hideCurrentSnackBar()
    ..showSnackBar(SnackBar(
      behavior: SnackBarBehavior.floating,
      backgroundColor: color,
      shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(16)),
      margin: const EdgeInsets.fromLTRB(14, 0, 14, 14),
      // Long enough to read the whole sentence.
      duration: Duration(milliseconds: (2500 + text.length * 45).clamp(3000, 9000)),
      content: Row(crossAxisAlignment: CrossAxisAlignment.start, children: [
        Icon(icon, color: Colors.white, size: 22),
        const SizedBox(width: 10),
        Expanded(
          child: Text(text,
              softWrap: true,
              style: const TextStyle(
                  fontFamily: 'Cairo', fontSize: 13.5, height: 1.45, fontWeight: FontWeight.w700, color: Colors.white)),
        ),
      ]),
      action: actionLabel == null || onAction == null
          ? null
          : SnackBarAction(label: actionLabel, textColor: Colors.white, onPressed: onAction),
    ));
}
