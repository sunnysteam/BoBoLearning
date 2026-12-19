import 'package:bobo_learning/ui/core/app_theme.dart';
import 'package:flutter/material.dart';

/// 媒体列表卡片底部的收藏与评论聚合数据。
class MediaEngagementSummary extends StatelessWidget {
  const MediaEngagementSummary({
    required this.favoriteCount,
    required this.commentCount,
    required this.accent,
    super.key,
  });

  final int favoriteCount;
  final int commentCount;
  final Color accent;

  @override
  Widget build(BuildContext context) => Semantics(
    label: '收藏 $favoriteCount，评论 $commentCount',
    child: Row(
      key: const Key('媒体互动数据'),
      crossAxisAlignment: CrossAxisAlignment.center,
      children: [
        Expanded(
          child: _Count(
            key: const Key('收藏数量'),
            icon: Icons.star_outline_rounded,
            label: '收藏',
            value: favoriteCount,
            color: accent,
          ),
        ),
        Container(width: 1, height: 18, color: AppColors.mutedInk.withValues(alpha: 0.12)),
        Expanded(
          child: _Count(
            key: const Key('评论数量'),
            icon: Icons.chat_bubble_outline_rounded,
            label: '评论',
            value: commentCount,
            color: accent,
          ),
        ),
      ],
    ),
  );
}

class _Count extends StatelessWidget {
  const _Count({
    required this.icon,
    required this.label,
    required this.value,
    required this.color,
    super.key,
  });

  final IconData icon;
  final String label;
  final int value;
  final Color color;

  @override
  Widget build(BuildContext context) => Tooltip(
    message: '$label $value',
    child: ExcludeSemantics(
      child: FittedBox(
        fit: BoxFit.scaleDown,
        child: Row(
          mainAxisAlignment: MainAxisAlignment.center,
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.center,
          children: [
            Icon(key: Key('$label图标'), icon, size: 16, color: color),
            const SizedBox(width: 4),
            Text(
              label,
              key: Key('$label文案'),
              maxLines: 1,
              style: Theme.of(context).textTheme.labelMedium
                  ?.copyWith(color: AppColors.mutedInk, fontWeight: FontWeight.w600, height: 1),
            ),
            const SizedBox(width: 4),
            Text(
              '$value',
              key: Key('$label数值'),
              maxLines: 1,
              style: Theme.of(context).textTheme.labelMedium?.copyWith(
                color: AppColors.ink,
                fontWeight: FontWeight.w800,
                height: 1,
                fontFeatures: const [FontFeature.tabularFigures()],
              ),
            ),
          ],
        ),
      ),
    ),
  );
}
