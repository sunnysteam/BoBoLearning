import 'package:bobo_learning/app.dart';
import 'package:bobo_learning/config/app_config.dart';
import 'package:bobo_learning/ui/core/system_ui.dart';
import 'package:flutter/material.dart';
import 'package:liquid_glass_widgets/liquid_glass_widgets.dart';

Future<void> main() async {
  WidgetsFlutterBinding.ensureInitialized();
  await restoreAppSystemUi();
  await LiquidGlassWidgets.initialize(enablePerformanceMonitor: false);
  runApp(
    LiquidGlassWidgets.wrap(
      adaptiveQuality: true,
      brightnessResolver: Theme.maybeBrightnessOf,
      child: BoBoLearningApp(config: AppConfig.fromEnvironment()),
    ),
  );
}
