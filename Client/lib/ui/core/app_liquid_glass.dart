import 'package:flutter/material.dart';
import 'package:liquid_glass_widgets/liquid_glass_widgets.dart';

/// 全站液态玻璃的唯一视觉令牌。
///
/// 静态页面固定使用 premium；视频纹理上的控件固定使用高透 standard
/// 轻量着色器。两条路径都不参与运行时质量降级，避免播放期间材质突变或消失。
abstract final class AppLiquidGlass {
  static const quality = GlassQuality.premium;
  static const videoQuality = GlassQuality.standard;

  static const lightSettings = LiquidGlassSettings(
    glassColor: Color(0x16FFFDF8),
    blur: 4,
    thickness: 34,
    chromaticAberration: 0.014,
    lightIntensity: 0.94,
    ambientStrength: 0.12,
    ambientRim: 0.34,
    fresnelStrength: 1.3,
    refractiveIndex: 1.33,
    saturation: 1.26,
    glowIntensity: 1,
    specularSharpness: GlassSpecularSharpness.sharp,
    standardOpacityMultiplier: 0.5,
    shadowElevation: 2,
  );

  static const darkSettings = LiquidGlassSettings(
    glassColor: Color(0x14FFFFFF),
    blur: 4,
    thickness: 34,
    chromaticAberration: 0.014,
    lightIntensity: 0.94,
    ambientStrength: 0.12,
    ambientRim: 0.34,
    fresnelStrength: 1.3,
    refractiveIndex: 1.33,
    saturation: 1.26,
    glowIntensity: 1,
    specularSharpness: GlassSpecularSharpness.sharp,
    standardOpacityMultiplier: 0.5,
    shadowElevation: 2,
  );

  /// 视频纹理上使用的稳定高透参数。
  ///
  /// Standard 仍使用包提供的轻量液态着色器，但不执行 premium 的动态背景
  /// 捕获，因此播放、全屏切换和原生纹理重建时不会出现玻璃整块消失或白片。
  static const videoSettings = LiquidGlassSettings(
    glassColor: Color(0x14FFFFFF),
    blur: 5,
    thickness: 30,
    chromaticAberration: 0.012,
    lightIntensity: 0.9,
    ambientStrength: 0.16,
    ambientRim: 0.32,
    fresnelStrength: 1.2,
    refractiveIndex: 1.31,
    saturation: 1.18,
    glowIntensity: 0.9,
    specularSharpness: GlassSpecularSharpness.sharp,
    standardOpacityMultiplier: 0.62,
    shadowElevation: 2,
  );
}

/// 统一玻璃层入口。
///
/// 普通静态页面继续使用 premium；视频页明确传入 [GlassQuality.standard]，
/// 固定走包内轻量着色器，避免动态视频纹理参与背景捕获。这里不再维护自制
/// captureImage，防止部分 Android GPU 在播放中把玻璃层直接绘制为空。
class AppStableLiquidGlassLayer extends StatelessWidget {
  const AppStableLiquidGlassLayer({
    required this.child,
    required this.settings,
    this.layerKey,
    this.clipExpansion = EdgeInsets.zero,
    this.blendAmount = 0,
    this.quality = AppLiquidGlass.quality,
    super.key,
  });

  final Widget child;
  final LiquidGlassSettings settings;
  final Key? layerKey;
  final EdgeInsets clipExpansion;
  final double blendAmount;
  final GlassQuality quality;

  @override
  Widget build(BuildContext context) => AdaptiveLiquidGlassLayer(
    key: layerKey,
    quality: quality,
    settings: settings,
    blendAmount: blendAmount,
    clipExpansion: clipExpansion,
    child: child,
  );
}
