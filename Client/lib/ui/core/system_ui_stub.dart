import 'dart:async';

/// Web 等非原生平台不需要调整系统状态栏。
Future<void> restoreAppSystemUi() async {}

/// Web 等非原生平台不需要调整沉浸详情页系统栏。
Future<void> restoreViewerSystemUi() async {}

/// Web 全屏由浏览器 Fullscreen API 管理，不切换原生系统栏。
Future<void> enterViewerFullscreenSystemUi() async {}
