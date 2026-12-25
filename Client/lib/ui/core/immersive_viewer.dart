import 'dart:ui' as ui;

import 'package:bobo_learning/ui/core/app_liquid_glass.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import 'package:liquid_glass_widgets/liquid_glass_widgets.dart';

/// 相册和视频详情共用的轻量控制层，隐藏时不截获画面手势。
class ViewerChrome extends StatelessWidget {
  const ViewerChrome({
    required this.visible,
    required this.child,
    this.bottom = false,
    this.animate = true,
    super.key,
  });

  final bool visible;
  final bool bottom;
  final bool animate;
  final Widget child;

  @override
  Widget build(BuildContext context) => IgnorePointer(
    ignoring: !visible,
    child: AnimatedOpacity(
      opacity: visible ? 1 : 0,
      duration: !animate || MediaQuery.disableAnimationsOf(context)
          ? Duration.zero
          : const Duration(milliseconds: 200),
      child: DecoratedBox(
        decoration: BoxDecoration(
          gradient: LinearGradient(
            begin: bottom ? Alignment.bottomCenter : Alignment.topCenter,
            end: bottom ? Alignment.topCenter : Alignment.bottomCenter,
            colors: const [Color(0xAA11171D), Color(0x0011171D)],
          ),
        ),
        child: child,
      ),
    ),
  );
}

/// 与详情页顶栏共用显隐节奏，但不额外绘制上下渐变。
///
/// 适用于悬浮在画面右侧的收藏、评论等操作；隐藏后同时停止命中测试。
class ViewerControlVisibility extends StatelessWidget {
  const ViewerControlVisibility({
    required this.visible,
    required this.child,
    this.animate = true,
    super.key,
  });

  final bool visible;
  final bool animate;
  final Widget child;

  @override
  Widget build(BuildContext context) => IgnorePointer(
    key: const Key('详情悬浮操作命中控制'),
    ignoring: !visible,
    child: AnimatedOpacity(
      key: const Key('详情悬浮操作显隐'),
      opacity: visible ? 1 : 0,
      duration: !animate || MediaQuery.disableAnimationsOf(context)
          ? Duration.zero
          : const Duration(milliseconds: 200),
      child: child,
    ),
  );
}

/// 统一返回键和上一项、下一项按钮的尺寸、描边与悬停反馈。
class ViewerButton extends StatelessWidget {
  const ViewerButton({
    required this.label,
    required this.icon,
    required this.onPressed,
    this.large = false,
    super.key,
  });

  final String label;
  final IconData icon;
  final VoidCallback? onPressed;
  final bool large;

  @override
  Widget build(BuildContext context) => IconButton(
    tooltip: label,
    onPressed: onPressed,
    icon: Icon(icon, size: large ? 32 : 22),
    style: IconButton.styleFrom(
      minimumSize: Size.square(large ? 60 : 48),
      backgroundColor: Colors.black.withValues(alpha: 0.16),
      foregroundColor: Colors.white,
      disabledForegroundColor: Colors.white30,
      side: BorderSide(color: Colors.white.withValues(alpha: 0.16)),
      shape: const CircleBorder(),
    ),
  );
}

/// 视频与照片详情页共用的三段式液态玻璃顶栏。
///
/// 返回、标题与序号各自形成独立玻璃组件；中间标题弹性收缩并省略，
/// 避免小屏布局挤掉两侧控件，同时保持至少 48dp 的可点击区域。
class ViewerGlassTopBar extends StatelessWidget {
  const ViewerGlassTopBar({
    required this.title,
    required this.backLabel,
    required this.backIcon,
    required this.onBack,
    required this.position,
    required this.positionSemanticsLabel,
    required this.keyPrefix,
    required this.backButtonKey,
    required this.positionKey,
    this.stableBackdrop = false,
    super.key,
  });

  final String title;
  final String backLabel;
  final IconData backIcon;
  final VoidCallback onBack;
  final String position;
  final String positionSemanticsLabel;
  final String keyPrefix;
  final Key backButtonKey;
  final Key positionKey;
  final bool stableBackdrop;

  @override
  Widget build(BuildContext context) {
    final quality = stableBackdrop ? AppLiquidGlass.videoQuality : AppLiquidGlass.quality;
    final settings = stableBackdrop ? AppLiquidGlass.videoSettings : AppLiquidGlass.darkSettings;
    return GlassIsolationScope(
      isolated: true,
      defaultQuality: quality,
      child: AppStableLiquidGlassLayer(
        layerKey: Key('$keyPrefix顶部液态玻璃组'),
        settings: settings,
        quality: quality,
        blendAmount: 0,
        clipExpansion: const EdgeInsets.all(8),
        child: Row(
          children: [
            GlassContainer(
              key: Key('$keyPrefix返回玻璃按钮'),
              width: 56,
              height: 56,
              shape: const LiquidOval(),
              clipBehavior: Clip.antiAlias,
              child: IconButton(
                key: backButtonKey,
                tooltip: backLabel,
                onPressed: onBack,
                style: IconButton.styleFrom(
                  minimumSize: const Size.square(56),
                  foregroundColor: Colors.white,
                  overlayColor: Colors.white.withValues(alpha: 0.12),
                ),
                icon: Icon(backIcon, size: 24),
              ),
            ),
            const SizedBox(width: 8),
            Expanded(
              child: GlassContainer(
                key: Key('$keyPrefix标题玻璃容器'),
                height: 56,
                padding: const EdgeInsets.symmetric(horizontal: 12),
                shape: const LiquidRoundedSuperellipse(borderRadius: 23),
                clipBehavior: Clip.antiAlias,
                alignment: Alignment.center,
                child: Text(
                  title,
                  key: Key('$keyPrefix来源标题'),
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  textAlign: TextAlign.center,
                  style: const TextStyle(
                    color: Colors.white,
                    fontSize: 16,
                    fontWeight: FontWeight.w700,
                  ),
                ),
              ),
            ),
            const SizedBox(width: 8),
            GlassContainer(
              key: Key('$keyPrefix序号玻璃容器'),
              height: 56,
              padding: const EdgeInsets.symmetric(horizontal: 16),
              shape: const LiquidRoundedSuperellipse(borderRadius: 22),
              clipBehavior: Clip.antiAlias,
              alignment: Alignment.center,
              child: Text(
                position,
                key: positionKey,
                semanticsLabel: positionSemanticsLabel,
                style: const TextStyle(
                  color: Colors.white,
                  fontSize: 13,
                  fontWeight: FontWeight.w700,
                  fontFeatures: [ui.FontFeature.tabularFigures()],
                ),
              ),
            ),
          ],
        ),
      ),
    );
  }
}

/// 仅对静态封面模糊，独立重绘边界避免跟随视频帧刷新。
class ViewerBackdrop extends StatelessWidget {
  const ViewerBackdrop({required this.image, super.key});

  final ImageProvider<Object> image;

  @override
  Widget build(BuildContext context) {
    final resolvedImage = !kIsWeb && image is NetworkImage
        ? ResizeImage(image, width: 160)
        : image;
    return ExcludeSemantics(
      child: RepaintBoundary(
        child: ClipRect(
          child: ImageFiltered(
            imageFilter: ui.ImageFilter.blur(sigmaX: 28, sigmaY: 28),
            child: Image(
              image: resolvedImage,
              fit: BoxFit.cover,
              color: Colors.black.withValues(alpha: 0.76),
              colorBlendMode: BlendMode.darken,
              errorBuilder: (_, _, _) => const SizedBox.expand(),
            ),
          ),
        ),
      ),
    );
  }
}
