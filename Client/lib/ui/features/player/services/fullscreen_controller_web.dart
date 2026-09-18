import 'dart:js_interop';

import 'package:bobo_learning/ui/features/player/services/fullscreen_contract.dart';
import 'package:web/web.dart' as web;

FullscreenController createPlatformFullscreenController() => _BrowserFullscreenController();

class _BrowserFullscreenController extends FullscreenController {
  _BrowserFullscreenController() {
    _fullscreenChangeListener = _handleFullscreenChange.toJS;
    web.document.addEventListener('fullscreenchange', _fullscreenChangeListener);
    _syncFromDocument();
  }

  late final web.EventListener _fullscreenChangeListener;
  bool _isFullscreen = false;
  bool _disposed = false;

  @override
  bool get isFullscreen => _isFullscreen;

  @override
  Future<void> enter() async {
    final root = web.document.documentElement;
    if (root == null) {
      throw StateError('浏览器页面尚未就绪，无法进入全屏');
    }
    await root.requestFullscreen().toDart;
    _syncFromDocument();
  }

  @override
  Future<void> exit() async {
    if (web.document.fullscreenElement != null) {
      await web.document.exitFullscreen().toDart;
    }
    _syncFromDocument();
  }

  void _handleFullscreenChange(web.Event _) => _syncFromDocument();

  void _syncFromDocument() {
    if (_disposed) {
      return;
    }
    final next = web.document.fullscreenElement != null;
    if (_isFullscreen == next) {
      return;
    }
    _isFullscreen = next;
    notifyListeners();
  }

  @override
  void dispose() {
    _disposed = true;
    web.document.removeEventListener('fullscreenchange', _fullscreenChangeListener);
    super.dispose();
  }
}
