import 'package:bobo_learning/ui/core/app_theme.dart';
import 'package:flutter/material.dart';
import 'package:liquid_glass_widgets/liquid_glass_widgets.dart';

/// 固定在内容顶部的三段式液态玻璃导航：返回、标题信息、刷新。
class SplitGlassHeader extends StatelessWidget {
  const SplitGlassHeader({
    required this.title,
    required this.subtitle,
    required this.accent,
    required this.isRefreshing,
    required this.onBack,
    required this.onRefresh,
    this.keyPrefix,
    this.backButtonKey,
    this.titleKey,
    this.subtitleKey,
    this.refreshButtonKey,
    this.showRefresh = true,
    this.backTooltip = '返回菠萝首页',
    this.titleHeight = 64,
    super.key,
  });

  final String title;
  final String subtitle;
  final Color accent;
  final bool isRefreshing;
  final VoidCallback onBack;
  final VoidCallback onRefresh;
  final String? keyPrefix;
  final Key? backButtonKey;
  final Key? titleKey;
  final Key? subtitleKey;
  final Key? refreshButtonKey;
  final bool showRefresh;
  final String backTooltip;
  final double titleHeight;

  String get _prefix => keyPrefix ?? title;

  String _keyName(String suffix) => '$_prefix$suffix';

  @override
  Widget build(BuildContext context) {
    final glassSettings = LiquidGlassSettings(
      glassColor: AppColors.paper.withValues(alpha: 0.12),
      blur: 4,
      thickness: 34,
      chromaticAberration: 0.012,
      lightIntensity: 0.92,
      ambientStrength: 0.14,
      ambientRim: 0.3,
      fresnelStrength: 1.25,
      refractiveIndex: 1.32,
      saturation: 1.24,
      glowIntensity: 1,
      specularSharpness: GlassSpecularSharpness.sharp,
      standardOpacityMultiplier: 0.55,
      shadowElevation: 2,
    );
    return GlassIsolationScope(
      isolated: true,
      defaultQuality: GlassQuality.premium,
      child: AdaptiveLiquidGlassLayer(
        key: Key(_keyName('液态玻璃标题组')),
        settings: glassSettings,
        quality: GlassQuality.premium,
        blendAmount: 0,
        clipExpansion: const EdgeInsets.all(8),
        child: Row(
          children: [
            GlassContainer(
              key: Key(_keyName('返回玻璃按钮')),
              width: 64,
              height: 64,
              shape: const LiquidOval(),
              clipBehavior: Clip.antiAlias,
              child: IconButton(
                key: backButtonKey ?? Key(_keyName('返回按钮')),
                tooltip: backTooltip,
                onPressed: onBack,
                style: IconButton.styleFrom(
                  minimumSize: const Size.square(64),
                  foregroundColor: AppColors.ink,
                ),
                icon: const Icon(Icons.arrow_back_rounded),
              ),
            ),
            const SizedBox(width: 8),
            Expanded(
              child: GlassContainer(
                key: Key(_keyName('液态玻璃标题容器')),
                height: titleHeight,
                padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 7),
                shape: const LiquidRoundedSuperellipse(borderRadius: 25),
                clipBehavior: Clip.antiAlias,
                alignment: Alignment.center,
                child: Column(
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    Text(
                      title,
                      key: titleKey ?? Key(_keyName('子页面标题')),
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      textAlign: TextAlign.center,
                      style: Theme.of(context).textTheme.titleLarge,
                    ),
                    Text(
                      subtitle,
                      key: subtitleKey,
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      textAlign: TextAlign.center,
                      style: Theme.of(context).textTheme.bodySmall
                          ?.copyWith(color: AppColors.mutedInk, fontWeight: FontWeight.w700),
                    ),
                  ],
                ),
              ),
            ),
            if (showRefresh) ...[
              const SizedBox(width: 8),
              GlassContainer(
                key: Key(_keyName('刷新玻璃按钮')),
                width: 64,
                height: 64,
                shape: const LiquidOval(),
                clipBehavior: Clip.antiAlias,
                child: IconButton(
                  key: refreshButtonKey ?? Key(_keyName('刷新按钮')),
                  tooltip: '刷新$title',
                  onPressed: isRefreshing ? null : onRefresh,
                  style: IconButton.styleFrom(
                    minimumSize: const Size.square(64),
                    foregroundColor: accent,
                  ),
                  icon: isRefreshing
                      ? SizedBox.square(
                          dimension: 21,
                          child: CircularProgressIndicator(color: accent, strokeWidth: 2.4),
                        )
                      : const Icon(Icons.refresh_rounded),
                ),
              ),
            ],
          ],
        ),
      ),
    );
  }
}

/// 为浅色页面提供可被玻璃折射的柔和色彩层，不形成横向硬分界。
class GlassHeaderLightField extends StatelessWidget {
  const GlassHeaderLightField({required this.accent, super.key});

  final Color accent;

  @override
  Widget build(BuildContext context) {
    return Positioned(
      top: -48,
      left: 0,
      right: 0,
      height: 178,
      child: IgnorePointer(
        child: Stack(
          clipBehavior: Clip.none,
          children: [
            Positioned(left: -26, top: 18, child: _HeaderLightOrb(color: accent, size: 150)),
            const Positioned(
              left: 150,
              top: -22,
              child: _HeaderLightOrb(color: AppColors.sky, size: 132),
            ),
            const Positioned(
              right: -20,
              top: 4,
              child: _HeaderLightOrb(color: AppColors.sunshine, size: 164),
            ),
          ],
        ),
      ),
    );
  }
}

class _HeaderLightOrb extends StatelessWidget {
  const _HeaderLightOrb({required this.color, required this.size});

  final Color color;
  final double size;

  @override
  Widget build(BuildContext context) {
    return DecoratedBox(
      decoration: BoxDecoration(
        shape: BoxShape.circle,
        color: color.withValues(alpha: 0.1),
        boxShadow: [
          BoxShadow(color: color.withValues(alpha: 0.13), blurRadius: 52, spreadRadius: 20),
        ],
      ),
      child: SizedBox.square(dimension: size),
    );
  }
}

class PinnedGlassHeaderDelegate extends SliverPersistentHeaderDelegate {
  const PinnedGlassHeaderDelegate({required this.child});

  final Widget child;

  static const toolbarHeight = 88.0;
  static const height = 104.0;

  @override
  double get minExtent => height;

  @override
  double get maxExtent => height;

  @override
  Widget build(BuildContext context, double shrinkOffset, bool overlapsContent) {
    return Align(
      alignment: Alignment.topCenter,
      child: SizedBox(height: toolbarHeight, child: child),
    );
  }

  @override
  bool shouldRebuild(covariant PinnedGlassHeaderDelegate oldDelegate) => oldDelegate.child != child;
}
