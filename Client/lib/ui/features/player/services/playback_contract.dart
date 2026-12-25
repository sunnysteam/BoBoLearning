import 'package:flutter/material.dart';

/// 与具体播放器实现无关的播放状态。
class PlaybackSnapshot {
  const PlaybackSnapshot({
    required this.isInitialized,
    required this.isPlaying,
    required this.isBuffering,
    required this.isCompleted,
    required this.position,
    required this.duration,
    required this.size,
    this.errorMessage,
  });

  const PlaybackSnapshot.loading({this.errorMessage})
    : isInitialized = false,
      isPlaying = false,
      isBuffering = false,
      isCompleted = false,
      position = Duration.zero,
      duration = Duration.zero,
      size = Size.zero;

  final bool isInitialized;
  final bool isPlaying;
  final bool isBuffering;
  final bool isCompleted;
  final Duration position;
  final Duration duration;
  final Size size;
  final String? errorMessage;

  double get aspectRatio {
    if (size.width <= 0 || size.height <= 0) {
      return 16 / 9;
    }
    return size.width / size.height;
  }
}

/// 可替换、可测试的视频控制器。
abstract class PlaybackController extends ChangeNotifier {
  PlaybackSnapshot get snapshot;

  /// 单调递增的加载进度版本。底层收到新的媒体字节时递增，用于把初始化超时
  /// 解释为“连续无进度”，而不是限制大文件的总准备时长。
  int get loadingProgressRevision => 0;

  /// 原生平台画面不能与相邻页面同时驻留，切换时需要独占显示并及时释放。
  bool get usesExclusiveVideoView => false;

  Widget buildVideo();

  /// 设置播放器未输出首帧时显示的封面。
  void setPoster(Uri posterUri) {}

  /// 预热下一个视频的元数据（如 Web 端按需开启 `preload = 'metadata'`）。
  void prepareMetadata() {}

  Future<void> initialize();

  Future<void> play();

  Future<void> pause();

  /// 调整播放音量，范围为 0 到 1。
  Future<void> setVolume(double volume) async {}

  Future<void> seekTo(Duration position);

  /// 在路由退出前等待底层画面和解码器完整释放。
  Future<void> release() async {
    dispose();
  }
}

abstract interface class PlaybackControllerFactory {
  PlaybackController create(Uri streamUri);
}

/// 支持请求头与备用地址的播放控制器工厂；基础工厂仍可保持原有实现。
abstract interface class ConfigurablePlaybackControllerFactory
    implements PlaybackControllerFactory {
  PlaybackController createWithOptions(
    Uri streamUri, {
    Map<String, String> httpHeaders = const <String, String>{},
    int? sourceLengthBytes,
    Uri? fallbackStreamUri,
    Map<String, String> fallbackHttpHeaders = const <String, String>{},
  });
}
