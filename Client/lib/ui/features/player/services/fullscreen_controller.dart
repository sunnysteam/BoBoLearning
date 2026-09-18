import 'package:bobo_learning/ui/features/player/services/fullscreen_contract.dart';
import 'package:bobo_learning/ui/features/player/services/fullscreen_controller_io.dart'
    if (dart.library.js_interop) 'package:bobo_learning/ui/features/player/services/fullscreen_controller_web.dart'
    as platform;

export 'package:bobo_learning/ui/features/player/services/fullscreen_contract.dart';

FullscreenController createFullscreenController() => platform.createPlatformFullscreenController();
