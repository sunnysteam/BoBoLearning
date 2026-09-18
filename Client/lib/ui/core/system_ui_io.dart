import 'dart:io';

import 'package:bobo_learning/ui/core/app_theme.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

const _appSystemUiStyle = SystemUiOverlayStyle(
  statusBarColor: Colors.transparent,
  statusBarIconBrightness: Brightness.dark,
  statusBarBrightness: Brightness.light,
  systemStatusBarContrastEnforced: false,
  systemNavigationBarColor: AppColors.cream,
  systemNavigationBarDividerColor: Colors.transparent,
  systemNavigationBarIconBrightness: Brightness.dark,
  systemNavigationBarContrastEnforced: false,
);

const _viewerSystemUiStyle = SystemUiOverlayStyle(
  statusBarColor: AppColors.viewer,
  statusBarIconBrightness: Brightness.light,
  statusBarBrightness: Brightness.dark,
  systemStatusBarContrastEnforced: false,
  systemNavigationBarColor: AppColors.viewer,
  systemNavigationBarDividerColor: Colors.transparent,
  systemNavigationBarIconBrightness: Brightness.light,
  systemNavigationBarContrastEnforced: false,
);

const _viewerFullscreenSystemUiStyle = SystemUiOverlayStyle(
  statusBarColor: Colors.black,
  statusBarIconBrightness: Brightness.light,
  statusBarBrightness: Brightness.dark,
  systemStatusBarContrastEnforced: false,
  systemNavigationBarColor: Colors.black,
  systemNavigationBarDividerColor: Colors.black,
  systemNavigationBarIconBrightness: Brightness.light,
  systemNavigationBarContrastEnforced: false,
);

/// 让 Android 系统栏与应用米白背景连续，并恢复深色系统图标。
Future<void> restoreAppSystemUi() async {
  if (!Platform.isAndroid) {
    return;
  }
  await SystemChrome.setEnabledSystemUIMode(SystemUiMode.edgeToEdge);
  SystemChrome.setSystemUIOverlayStyle(_appSystemUiStyle);
}

/// 让视频和照片详情页的系统栏与深色查看器背景连续。
Future<void> restoreViewerSystemUi() async {
  if (!Platform.isAndroid) {
    return;
  }
  await SystemChrome.setEnabledSystemUIMode(SystemUiMode.edgeToEdge);
  SystemChrome.setSystemUIOverlayStyle(_viewerSystemUiStyle);
}

/// 进入视频全屏时使用纯黑系统表面，避免隐藏栏位残留查看器灰色边带。
Future<void> enterViewerFullscreenSystemUi() async {
  if (Platform.isAndroid) {
    SystemChrome.setSystemUIOverlayStyle(_viewerFullscreenSystemUiStyle);
  }
  await SystemChrome.setEnabledSystemUIMode(SystemUiMode.immersiveSticky);
  if (Platform.isAndroid) {
    SystemChrome.setSystemUIOverlayStyle(_viewerFullscreenSystemUiStyle);
  }
}
