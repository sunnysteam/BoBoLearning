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

typedef VideoPlayerControllerBuilder =
    VideoPlayerController Function(
      Uri uri,
      Map<String, String> headers,
      VideoViewType viewType,
    );

/// 官方 video_player 插件适配器。
///
/// 延迟创建底层原生控制器：等本机分片代理与华为/荣耀平台视图兼容性判定都完成后，
/// 再一次性创建 `VideoPlayerController`，避免每次播放反复创建和销毁多个 Media3 实例。
class VideoPlayerPlaybackController extends PlaybackController {
  VideoPlayerPlaybackController(
    Uri streamUri, {
    Map<String, String> httpHeaders = const <String, String>{},
    this.sourceLengthBytes,
    this.fallbackStreamUri,
    this.fallbackHttpHeaders = const <String, String>{},
    VideoPlayerControllerBuilder? controllerBuilder,
  }) : _activeUri = streamUri,
       _activeHeaders = Map<String, String>.unmodifiable(httpHeaders),
       _controllerBuilder = controllerBuilder ?? _defaultControllerBuilder,
       _viewType = _cachedRequiresPlatformVideoView == true
           ? VideoViewType.platformView
           : VideoViewType.textureView;

  static Future<bool>? _requiresPlatformVideoViewFuture;
  static bool? _cachedRequiresPlatformVideoView;

  @visibleForTesting
  static void resetPlatformVideoViewCache() {
    _requiresPlatformVideoViewFuture = null;
    _cachedRequiresPlatformVideoView = null;
  }

  final VideoPlayerControllerBuilder _controllerBuilder;
  final Uri? fallbackStreamUri;
  final Map<String, String> fallbackHttpHeaders;
  final int? sourceLengthBytes;

  VideoPlayerController? _controller;
  Uri _activeUri;
  Map<String, String> _activeHeaders;
  VideoViewType _viewType;
  String? _externalError;
  bool _fallbackAttempted = false;
  bool _disposed = false;
  bool _notifierDisposed = false;
  Future<void>? _releaseFuture;
  Future<void>? _pendingDisposeFuture;
  AndroidChunkedVideoProxy? _chunkProxy;
  bool _chunkProxyPrepared = false;
  int _loadingProgressRevision = 0;
  DateTime? _lastProgressNotification;

  static VideoPlayerController _defaultControllerBuilder(
    Uri uri,
    Map<String, String> headers,
    VideoViewType viewType,
  ) {
    return VideoPlayerController.networkUrl(uri, httpHeaders: headers, viewType: viewType);
  }

  @override
  PlaybackSnapshot get snapshot {
    final controller = _controller;
    if (controller == null) {
      return PlaybackSnapshot.loading(errorMessage: _externalError);
    }
    final value = controller.value;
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
  Widget buildVideo() {
    final controller = _controller;
    if (controller == null) {
      return const SizedBox.expand();
    }
    return VideoPlayer(controller);
  }

  @override
  Future<void> initialize() async {
    if (_disposed) {
      throw StateError('播放器已释放，无法继续初始化');
    }
    try {
      _externalError = null;
      await _prepareAndroidChunkProxy();
      await _selectCompatibleAndroidView();
      if (_disposed) {
        await _disposeChunkProxy();
        throw StateError('播放器已释放，无法继续初始化');
      }
      await _ensureControllerCreated();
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
      // 华为/荣耀始终优先 PlatformView；普通 Android 切到 134 新播放源时恢复 TextureView 首选
      // 并保留运行时 PlatformView 兜底，避免直连网络失败误将 134 锁死在独占视图。
      final fallbackViewType = _cachedRequiresPlatformVideoView == true
          ? VideoViewType.platformView
          : VideoViewType.textureView;
      await _replaceController(fallback, fallbackHttpHeaders, fallbackViewType);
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
  /// 本地回环代理只改变请求形状，将其拆分为首片 1 MiB + 后续 4 MiB 分片；媒体流量仍是手机直连 CDN。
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
    _activeUri = localUri;
    _activeHeaders = const <String, String>{};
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
  /// SurfaceView。初始化前查询并静态缓存机型判定，避免每次播放重复跨原生通道和重建控制器。
  Future<void> _selectCompatibleAndroidView() async {
    if (_disposed ||
        defaultTargetPlatform != TargetPlatform.android ||
        _viewType == VideoViewType.platformView) {
      return;
    }
    final requiresPlatformView = await _resolveRequiresPlatformVideoView();
    if (requiresPlatformView && !_disposed) {
      _viewType = VideoViewType.platformView;
    }
  }

  static Future<bool> _resolveRequiresPlatformVideoView() {
    final cached = _cachedRequiresPlatformVideoView;
    if (cached != null) {
      return Future<bool>.value(cached);
    }
    final pending = _requiresPlatformVideoViewFuture;
    if (pending != null) {
      return pending;
    }
    final query = _queryRequiresPlatformVideoView();
    _requiresPlatformVideoViewFuture = query;
    return query.whenComplete(() {
      if (identical(_requiresPlatformVideoViewFuture, query)) {
        _requiresPlatformVideoViewFuture = null;
      }
    });
  }

  static Future<bool> _queryRequiresPlatformVideoView() async {
    try {
      final result =
          await _playbackCompatibilityChannel.invokeMethod<bool>('requiresPlatformVideoView') ??
          false;
      _cachedRequiresPlatformVideoView = result;
      return result;
    } on MissingPluginException {
      // 非 Android 测试环境没有原生通道时，继续使用通用 TextureView 路径。
      return false;
    } on PlatformException {
      // 兼容性探测失败不应阻断播放，后续仍保留运行时回退。
      return false;
    }
  }

  Future<void> _ensureControllerCreated() async {
    if (_disposed) {
      throw StateError('播放器已释放，无法创建控制器');
    }
    if (_controller != null) {
      return;
    }
    final created = _controllerBuilder(_activeUri, _activeHeaders, _viewType);
    if (_disposed) {
      try {
        await created.dispose();
      } on Object {
        // 已释放状态下忽略销毁异常。
      }
      throw StateError('播放器已释放，无法创建控制器');
    }
    _controller = created;
    created.addListener(_onValueChanged);
    _notify();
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
    final controller = _controller;
    if (controller == null || _disposed) {
      throw StateError('播放器尚未创建或已释放');
    }
    await controller.initialize();
    if (_disposed) {
      return;
    }
    await controller.setLooping(false);
  }

  Future<void> _replaceController(
    Uri uri,
    Map<String, String> headers,
    VideoViewType viewType,
  ) async {
    final previous = _controller;
    _controller = null;
    if (previous != null) {
      previous.removeListener(_onValueChanged);
      final disposeFuture = previous.dispose().catchError((Object _) {
        // 首选直连已失败，释放异常不应阻止回退到 134 代理。
      });
      _pendingDisposeFuture = disposeFuture;
      try {
        await disposeFuture;
      } finally {
        if (identical(_pendingDisposeFuture, disposeFuture)) {
          _pendingDisposeFuture = null;
        }
      }
    }
    if (_disposed) {
      throw StateError('播放器已释放，无法回退到代理播放');
    }
    _activeUri = uri;
    _activeHeaders = Map<String, String>.unmodifiable(headers);
    _viewType = viewType;
    final created = _controllerBuilder(uri, headers, viewType);
    if (_disposed) {
      try {
        await created.dispose();
      } on Object {
        // 已释放状态下忽略销毁异常。
      }
      throw StateError('播放器已释放，无法回退到代理播放');
    }
    _controller = created;
    created.addListener(_onValueChanged);
    _externalError = null;
    _notify();
  }

  @override
  Future<void> pause() async => _controller?.pause();

  @override
  Future<void> play() async => _controller?.play();

  @override
  Future<void> setVolume(double volume) async =>
      _controller?.setVolume(volume.clamp(0, 1).toDouble());

  @override
  Future<void> seekTo(Duration position) async => _controller?.seekTo(position);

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
    final controller = _controller;
    _controller = null;
    controller?.removeListener(_onValueChanged);
    final pendingDispose = _pendingDisposeFuture;
    try {
      await Future.wait<void>([
        ?pendingDispose,
        if (controller != null) controller.dispose(),
      ]);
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
