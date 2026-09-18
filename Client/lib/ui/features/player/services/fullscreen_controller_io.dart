import 'dart:async';

import 'package:bobo_learning/ui/core/system_ui.dart';
import 'package:bobo_learning/ui/features/player/services/fullscreen_contract.dart';

FullscreenController createPlatformFullscreenController() => _SystemUiFullscreenController();

class _SystemUiFullscreenController extends FullscreenController {
  bool _isFullscreen = false;
  bool _disposed = false;

  @override
  bool get isFullscreen => _isFullscreen;

  @override
  Future<void> enter() async {
    await enterViewerFullscreenSystemUi();
    _setFullscreen(true);
  }

  @override
  Future<void> exit() async {
    await restoreViewerSystemUi();
    _setFullscreen(false);
  }

  void _setFullscreen(bool value) {
    if (_disposed || _isFullscreen == value) {
      return;
    }
    _isFullscreen = value;
    notifyListeners();
  }

  @override
  void dispose() {
    _disposed = true;
    if (_isFullscreen) {
      unawaited(restoreAppSystemUi());
    }
    super.dispose();
  }
}
