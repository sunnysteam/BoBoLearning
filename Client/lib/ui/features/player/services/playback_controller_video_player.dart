import 'dart:async';

import 'package:bobo_learning/ui/features/player/services/android_chunked_video_proxy.dart';
import 'package:bobo_learning/ui/features/player/services/playback_contract.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:video_player/video_player.dart';

const MethodChannel _playbackCompatibilityChannel = MethodChannel(
  'bobo_learning/playback_compatibility',
);

/// 在 Android、iOS 和桌面端使用官方 video_player 插件。
PlaybackController createPlatformPlaybackController(
  Uri streamUri, {
  Uri? hlsUri,
  Map<String, String> httpHeaders = const <String, String>{},
  int? sourceLengthBytes,
  Uri? fallbackStreamUri,
  Map<String, String> fallbackHttpHeaders = const <String, String>{},
}) {
  return VideoPlayerPlaybackController(
    hlsUri ?? streamUri,
    httpHeaders: httpHeaders,
    sourceLengthBytes: hlsUri == null ? sourceLengthBytes : null,
    fallbackStreamUri: hlsUri == null ? fallbackStreamUri : null,
    fallbackHttpHeaders: fallbackHttpHeaders,
  );
}

/// 官方 video_player 插件适配器。
class VideoPlayerPlaybackController extends PlaybackController {
  VideoPlayerPlaybackController(
    Uri streamUri, {
    Map<String, String> httpHeaders = const <String, String>{},
    this.sourceLengthBytes,
    this.fallbackStreamUri,
    this.fallbackHttpHeaders = const <String, String>{},
  }) : _activeUri = streamUri,
       _activeHeaders = Map<String, String>.unmodifiable(httpHeaders),
       _controller = _createController(streamUri, httpHeaders, VideoViewType.textureView) {
    _controller.addListener(_onValueChanged);
  }

  VideoPlayerController _controller;
  final Uri? fallbackStreamUri;
  final Map<String, String> fallbackHttpHeaders;
  final int? sourceLengthBytes;
  Uri _activeUri;
  Map<String, String> _activeHeaders;
  VideoViewType _viewType = VideoViewType.textureView;
  String? _externalError;
  bool _fallbackAttempted = false;
  bool _disposed = false;
  bool _notifierDisposed = false;
  Future<void>? _releaseFuture;
  AndroidChunkedVideoProxy? _chunkProxy;
  bool _chunkProxyPrepared = false;
  int _loadingProgressRevision = 0;
  DateTime? _lastProgressNotification;

  static VideoPlayerController _createController(
    Uri uri,
    Map<String, String> headers,
    VideoViewType viewType,
  ) {
    return VideoPlayerController.networkUrl(uri, httpHeaders: headers, viewType: viewType);
  }

  @override
  PlaybackSnapshot get snapshot {
    final value = _controller.value;
    return PlaybackSnapshot(
      isInitialized: value.isInitialized,
      isPlaying: value.isPlaying,
      isBuffering: value.isBuffering,
      isCompleted: value.isCompleted,
      position: value.position,
      duration: value.duration,
      size: value.size,
      errorMessage: _externalError ?? _localizedError(value.errorDescription),
    );
  }

  @override
  bool get usesExclusiveVideoView => _viewType == VideoViewType.platformView;

  @override
  int get loadingProgressRevision => _loadingProgressRevision;

  @override
  Widget buildVideo() => VideoPlayer(_controller);

  @override
  Future<void> initialize() async {
    try {
      _externalError = null;
      await _prepareAndroidChunkProxy();
      await _selectCompatibleAndroidView();
      await _initializeWithAndroidViewFallback();
    } on Object {
      final fallback = fallbackStreamUri;
      if (fallback == null || _fallbackAttempted || _disposed) {
        await _disposeChunkProxy();
        _externalError = '视频加载失败，请检查网络后再试';
        _notify();
        rethrow;
      }
      _fallbackAttempted = true;
      await _disposeChunkProxy();
      await _replaceController(fallback, fallbackHttpHeaders, VideoViewType.textureView);
      try {
        await _initializeWithAndroidViewFallback();
      } on Object {
        _externalError = '视频加载失败，请检查网络后再试';
        _notify();
        rethrow;
      }
    }
  }

  /// Media3 会把 `bytes=0-` 原样发给夸克，而夸克会对这种开放式 Range 严重限速。
  /// 本地回环代理只改变请求形状，把它拆为固定 4 MiB 分片；媒体流量仍是手机直连 CDN。
  Future<void> _prepareAndroidChunkProxy() async {
    if (_chunkProxyPrepared || _disposed) {
      return;
    }
    _chunkProxyPrepared = true;
    final length = sourceLengthBytes;
    final cookie = _activeHeaders.entries
        .where((entry) => entry.key.toLowerCase() == 'cookie')
        .map((entry) => entry.value)
        .firstOrNull;
    if (defaultTargetPlatform != TargetPlatform.android ||
        _activeUri.scheme != 'https' ||
        length == null ||
        length <= 0 ||
        cookie == null ||
        cookie.isEmpty) {
      return;
    }
    final proxy = AndroidChunkedVideoProxy(
      sourceUri: _activeUri,
      sourceLengthBytes: length,
      sourceHeaders: _activeHeaders,
      onProgress: _reportLoadingProgress,
    );
    _chunkProxy = proxy;
    final localUri = await proxy.start();
    if (_disposed) {
      await _disposeChunkProxy();
      throw StateError('播放器已释放，无法启动本地分片服务');
    }
    await _replaceController(localUri, const <String, String>{}, _viewType);
  }

  Future<void> _disposeChunkProxy() async {
    final proxy = _chunkProxy;
    _chunkProxy = null;
    await proxy?.dispose();
  }

  void _reportLoadingProgress(int _) {
    if (_disposed) {
      return;
    }
    final now = DateTime.now();
    final previous = _lastProgressNotification;
    if (previous != null && now.difference(previous) < const Duration(milliseconds: 250)) {
      return;
    }
    _lastProgressNotification = now;
    _loadingProgressRevision += 1;
    _notify();
  }

  /// 华为/荣耀部分系统的 SurfaceTexture 与海思硬解码器组合会先失败，再回退到
  /// SurfaceView。初始化前直接选择已验证可用的原生视图，避免大视频重复解析和建链。
  Future<void> _selectCompatibleAndroidView() async {
    if (_disposed ||
        defaultTargetPlatform != TargetPlatform.android ||
        _viewType == VideoViewType.platformView) {
      return;
    }
    try {
      final requiresPlatformView =
          await _playbackCompatibilityChannel.invokeMethod<bool>('requiresPlatformVideoView') ??
          false;
      if (requiresPlatformView && !_disposed) {
        await _replaceController(_activeUri, _activeHeaders, VideoViewType.platformView);
      }
    } on MissingPluginException {
      // 非 Android 测试环境没有原生通道时，继续使用通用 TextureView 路径。
    } on PlatformException {
      // 兼容性探测失败不应阻断播放，后续仍保留运行时回退。
    }
  }

  /// 部分华为系统的 SurfaceTexture 播放通道会在 Media3 初始化阶段失败；同一资源改用
  /// Android 原生 PlatformView 可绕过该显示通道。其他平台保持原有 TextureView。
  Future<void> _initializeWithAndroidViewFallback() async {
    try {
      await _initializeActiveController();
    } on Object {
      if (_disposed ||
          defaultTargetPlatform != TargetPlatform.android ||
          _viewType == VideoViewType.platformView) {
        rethrow;
      }
      await _replaceController(_activeUri, _activeHeaders, VideoViewType.platformView);
      await _initializeActiveController();
    }
  }

  Future<void> _initializeActiveController() async {
    await _controller.initialize();
    await _controller.setLooping(false);
  }

  Future<void> _replaceController(
    Uri uri,
    Map<String, String> headers,
    VideoViewType viewType,
  ) async {
    final previous = _controller;
    previous.removeListener(_onValueChanged);
    try {
      await previous.dispose();
    } on Object {
      // 首选直连已失败，释放异常不应阻止回退到 134 代理。
    }
    if (_disposed) {
      throw StateError('播放器已释放，无法回退到代理播放');
    }
    _activeUri = uri;
    _activeHeaders = Map<String, String>.unmodifiable(headers);
    _viewType = viewType;
    _controller = _createController(uri, headers, viewType);
    _controller.addListener(_onValueChanged);
    _externalError = null;
    _notify();
  }

  @override
  Future<void> pause() => _controller.pause();

  @override
  Future<void> play() => _controller.play();

  @override
  Future<void> setVolume(double volume) => _controller.setVolume(volume.clamp(0, 1).toDouble());

  @override
  Future<void> seekTo(Duration position) => _controller.seekTo(position);

  String? _localizedError(String? error) {
    if (error == null || error.trim().isEmpty) {
      return null;
    }
    if (RegExp(r'[\u4e00-\u9fff]').hasMatch(error)) {
      return error;
    }
    final normalized = error.toLowerCase();
    if (normalized.contains('user gesture') ||
        normalized.contains('notallowederror') ||
        normalized.contains('not allowed')) {
      return '浏览器暂时阻止了播放，请重新加载后再试';
    }
    if (normalized.contains('network') ||
        normalized.contains('source') ||
        normalized.contains('media')) {
      return '视频连接中断，请检查网络后重新加载';
    }
    return '视频播放失败，请重新加载后再试';
  }

  void _onValueChanged() => _notify();

  void _notify() {
    if (!_disposed) {
      notifyListeners();
    }
  }

  @override
  Future<void> release() => _releaseFuture ??= _releaseController();

  Future<void> _releaseController() async {
    if (_disposed) {
      return;
    }
    _disposed = true;
    _controller.removeListener(_onValueChanged);
    try {
      await _controller.dispose();
    } finally {
      await _disposeChunkProxy();
      if (!_notifierDisposed) {
        _notifierDisposed = true;
        super.dispose();
      }
    }
  }

  @override
  void dispose() {
    unawaited(release());
    if (!_notifierDisposed) {
      _notifierDisposed = true;
      super.dispose();
    }
  }
}
