import 'package:bobo_learning/domain/models/video_item.dart';
import 'package:bobo_learning/ui/core/app_theme.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';

/// 首页书架与文件夹详情页共用的视频封面卡片。
class VideoCard extends StatelessWidget {
  const VideoCard({
    required this.video,
    required this.colorIndex,
    required this.onTap,
    this.info,
    super.key,
  });

  final VideoItem video;
  final int colorIndex;
  final VoidCallback onTap;
  final Widget? info;

  @override
  Widget build(BuildContext context) {
    const accentColors = [AppColors.teal, AppColors.coral, AppColors.sky, AppColors.sunshine];
    final accent = accentColors[colorIndex % accentColors.length];
    final hasInfo = info != null;
    final titleStyle = hasInfo ? null : Theme.of(context).textTheme.titleMedium;
    final titleSlotHeight = hasInfo ? 24.0 : _measureTwoLineTitleHeight(context, titleStyle);
    final decodeCacheWidth = kIsWeb
        ? null
        : (280 * MediaQuery.devicePixelRatioOf(context)).round().clamp(160, 1200);
    return Semantics(
      button: true,
      label: '播放${video.title}',
      child: Material(
        color: AppColors.paper,
        elevation: 0,
        shadowColor: AppColors.ink.withValues(alpha: 0.14),
        borderRadius: BorderRadius.circular(26),
        clipBehavior: Clip.antiAlias,
        child: InkWell(
          key: Key('视频卡片-${video.id}'),
          onTap: onTap,
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              Expanded(
                child: Stack(
                  fit: StackFit.expand,
                  children: [
                    Image.network(
                      video.coverUri.toString(),
                      headers: video.httpHeaders,
                      cacheWidth: decodeCacheWidth,
                      fit: BoxFit.cover,
                      loadingBuilder: (context, child, progress) {
                        if (progress == null) {
                          return child;
                        }
                        return _CoverPlaceholder(accent: accent, loading: true);
                      },
                      errorBuilder: (context, error, stackTrace) {
                        return _CoverPlaceholder(accent: accent, loading: false);
                      },
                    ),
                    Positioned(
                      right: 12,
                      bottom: 12,
                      child: DecoratedBox(
                        decoration: BoxDecoration(
                          color: Colors.white.withValues(alpha: 0.94),
                          shape: BoxShape.circle,
                          boxShadow: [
                            BoxShadow(
                              color: AppColors.ink.withValues(alpha: 0.15),
                              blurRadius: 12,
                              offset: const Offset(0, 4),
                            ),
                          ],
                        ),
                        child: Padding(
                          padding: const EdgeInsets.all(10),
                          child: Icon(Icons.play_arrow_rounded, color: accent, size: 28),
                        ),
                      ),
                    ),
                  ],
                ),
              ),
              Padding(
                padding: hasInfo
                    ? const EdgeInsets.fromLTRB(12, 10, 12, 11)
                    : const EdgeInsets.fromLTRB(16, 14, 14, 15),
                child: SizedBox(
                  height: hasInfo ? 24 : titleSlotHeight,
                  child:
                      info ??
                      Row(
                        crossAxisAlignment: CrossAxisAlignment.start,
                        children: [
                          Padding(
                            padding: EdgeInsets.only(top: (titleSlotHeight / 4) - 4.5),
                            child: DecoratedBox(
                              decoration: BoxDecoration(color: accent, shape: BoxShape.circle),
                              child: const SizedBox.square(dimension: 9),
                            ),
                          ),
                          const SizedBox(width: 10),
                          Expanded(
                            child: Align(
                              key: Key('视频标题区域-${video.id}'),
                              alignment: Alignment.topLeft,
                              child: Text(
                                video.title,
                                maxLines: 2,
                                overflow: TextOverflow.ellipsis,
                                style: titleStyle,
                              ),
                            ),
                          ),
                        ],
                      ),
                ),
              ),
            ],
          ),
        ),
      ),
    );
  }
}

(TextStyle?, TextScaler, TextDirection)? _cachedTitleHeightKey;
double? _cachedTitleHeightValue;

/// 根据当前字体、文字缩放和文本方向计算并缓存固定的两行标题高度。
double _measureTwoLineTitleHeight(BuildContext context, TextStyle? style) {
  final scaler = MediaQuery.textScalerOf(context);
  final direction = Directionality.of(context);
  final key = (style, scaler, direction);
  if (_cachedTitleHeightKey == key && _cachedTitleHeightValue != null) {
    return _cachedTitleHeightValue!;
  }
  final painter = TextPainter(
    text: TextSpan(text: '标题Ag\n标题Ag', style: style),
    maxLines: 2,
    textDirection: direction,
    textScaler: scaler,
  )..layout();
  _cachedTitleHeightKey = key;
  _cachedTitleHeightValue = painter.height;
  return painter.height;
}

class _CoverPlaceholder extends StatelessWidget {
  const _CoverPlaceholder({required this.accent, required this.loading});

  final Color accent;
  final bool loading;

  @override
  Widget build(BuildContext context) {
    return DecoratedBox(
      decoration: BoxDecoration(
        gradient: LinearGradient(
          begin: Alignment.topLeft,
          end: Alignment.bottomRight,
          colors: [accent.withValues(alpha: 0.22), accent.withValues(alpha: 0.08)],
        ),
      ),
      child: Center(
        child: loading
            ? CircularProgressIndicator(color: accent, strokeWidth: 3)
            : Icon(Icons.image_not_supported_rounded, color: accent, size: 42),
      ),
    );
  }
}
