import 'package:flutter/foundation.dart';

/// 屏蔽浏览器 Fullscreen API 与移动端系统 UI 差异的全屏控制器。
abstract class FullscreenController extends ChangeNotifier {
  bool get isFullscreen;

  Future<void> enter();

  Future<void> exit();
}
