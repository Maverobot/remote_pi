import 'package:app/domain/session_state.dart';
import 'package:app/ui/core/themes/themes.dart';
import 'package:flutter/material.dart';
import 'package:lucide_icons_flutter/lucide_icons.dart';

class FileChip extends StatelessWidget {
  const FileChip(this.file, {super.key, this.onRemove});

  final MessageFile file;
  final VoidCallback? onRemove;

  static const _sizeFont = 11.0;
  static const _padding = EdgeInsets.symmetric(horizontal: 10, vertical: 6);

  /// A horizontal ListView must reserve both scaled lines plus the border.
  static double previewHeight(BuildContext context) {
    final style = context.typo.sansBody;
    final scaler = MediaQuery.textScalerOf(context);
    double line(double size) =>
        (scaler.scale(size) * style.height!).ceilToDouble();
    return line(style.fontSize!) + line(_sizeFont) + _padding.vertical + 2;
  }

  String get _size {
    if (file.size < 1024) return '${file.size} B';
    if (file.size < 1024 * 1024) {
      return '${(file.size / 1024).toStringAsFixed(1)} KB';
    }
    return '${(file.size / (1024 * 1024)).toStringAsFixed(1)} MB';
  }

  @override
  Widget build(BuildContext context) {
    final colors = context.colors;
    return Container(
      constraints: const BoxConstraints(maxWidth: 250),
      padding: _padding,
      decoration: BoxDecoration(
        color: colors.userBubble,
        border: Border.all(color: colors.border),
        borderRadius: BorderRadius.circular(12),
      ),
      child: Row(
        mainAxisSize: MainAxisSize.min,
        children: [
          Icon(LucideIcons.file, color: colors.accent, size: 18),
          const SizedBox(width: 8),
          Flexible(
            child: Column(
              mainAxisSize: MainAxisSize.min,
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Text(
                  file.name,
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: context.typo.sansBody.copyWith(color: colors.text),
                ),
                Text(
                  _size,
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: context.typo.sansBody.copyWith(
                    color: colors.muted,
                    fontSize: _sizeFont,
                  ),
                ),
              ],
            ),
          ),
          if (onRemove != null)
            IconButton(
              onPressed: onRemove,
              tooltip: 'Remove ${file.name}',
              icon: Icon(LucideIcons.x, size: 16, color: colors.muted),
              visualDensity: VisualDensity.compact,
            ),
        ],
      ),
    );
  }
}
