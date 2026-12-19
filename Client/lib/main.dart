import 'package:bobo_learning/app.dart';
import 'package:bobo_learning/config/app_config.dart';
import 'package:bobo_learning/ui/core/system_ui.dart';
import 'package:flutter/material.dart';
import 'package:liquid_glass_widgets/liquid_glass_widgets.dart';

Future<void> main() async {
  WidgetsFlutterBinding.ensureInitialized();
  await restoreAppSystemUi();
  await LiquidGlassWidgets.initialize(
    enablePerformanceMonitor: false,
    // Android 会自动预热 premium 多通道着色器；Web 不强行加载不会使用的
    // Impeller 着色器，避免为了视觉一致性反而拖慢首屏。
    warmUpMode: GlassWarmUpMode.auto,
  );
  runApp(
    LiquidGlassWidgets.wrap(
      // 产品只使用统一的高透 premium 玻璃；关闭运行时性能探测，防止它
      // 根据短时帧耗时把局部效果降级成普通毛玻璃。
      adaptiveQuality: false,
      respectSystemAccessibility: true,
      brightnessResolver: Theme.maybeBrightnessOf,
      child: BoBoLearningApp(config: AppConfig.fromEnvironment()),
    ),
  );
}
