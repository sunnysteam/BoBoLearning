import 'dart:async';
import 'dart:js_interop';
import 'dart:ui_web' as ui_web;

import 'package:bobo_learning/ui/features/player/services/playback_contract.dart';
import 'package:bobo_learning/ui/features/player/services/playback_source_fallback.dart';
import 'package:flutter/material.dart';
import 'package:flutter/rendering.dart';
import 'package:web/web.dart' as web;

@JS('Hls')
extension type _Hls._(JSObject _) implements JSObject {
  external _Hls();

  external static bool isSupported();

  external void loadSource(String source);

  external void attachMedia(web.HTMLMediaElement media);

  external void destroy();
}

/// Web 端直接使用浏览器原生 video 元素，避免等待插件的 canplay 初始化门槛。
PlaybackController createPlatformPlaybackController(
  Uri streamUri, {
  Uri? hlsUri,
  Map<String, String> httpHeaders = const <String, String>{},
  int? sourceLengthBytes,
  Uri? fallbackStreamUri,
  Map<String, String> fallbackHttpHeaders = const <String, String>{},
}) {
  return NativeWebPlaybackController(
    streamUri,
    hlsUri: hlsUri,
    fallbackStreamUri: hlsUri == null ? fallbackStreamUri : null,
  );
}

/// 可精细控制预加载和缓冲事件的 Web 原生播放器。
class NativeWebPlaybackController extends PlaybackController {
  NativeWebPlaybackController(Uri streamUri, {Uri? hlsUri, Uri? fallbackStreamUri})
    : _sourceFallback = PlaybackSourceFallback(
        primaryUri: streamUri,
        fallbackUri: hlsUri == null ? fallbackStreamUri : null,
      ),
      _hlsUri = hlsUri,
      _id = _nextId++ {
    _ensureViewFactoryRegistered();
    _elements[_id] = _videoElement;
    _videoElement
      ..autoplay = false
      ..controls = false
      ..playsInline = true
      // 上下相邻页只创建播放器，不提前下载大段视频；当前页调用 play 后浏览器
      // 会立即提升媒体请求优先级，避免三个 4 MiB 分片流同时争抢带宽。
      ..preload = 'none'
      ..disablePictureInPicture = true;
    _videoElement.setAttribute('controlsList', 'nodownload noremoteplayback noplaybackrate');
    _videoElement.setAttribute('disableRemotePlayback', 'true');
    _videoElement.style
      ..width = '100%'
      ..height = '100%'
      ..backgroundColor = '#000000'
      ..pointerEvents = 'none';
    _videoElement.style.setProperty('object-fit', 'contain');
    _ensurePreloadHost().appendChild(_videoElement);
    _attachListeners();
  }

  static const String _viewType = 'bobo-learning-native-video';
  static const String _hlsScriptSrc = 'vendor/hls-1.6.16.min.js';
  static const Duration _hlsScriptTimeout = Duration(seconds: 12);
  static const Duration _initialPlaybackFallbackTimeout = Duration(seconds: 8);
  static const Duration _stallQuietTimeout = Duration(seconds: 20);
  static const int _maxRecoveryAttempts = 2;
  static final Map<int, web.HTMLVideoElement> _elements = {};
  static int _nextId = 1;
  static bool _viewFactoryRegistered = false;
  static web.HTMLDivElement? _preloadHost;
  static Future<bool>? _hlsScriptLoadFuture;

  final PlaybackSourceFallback _sourceFallback;
  final Uri? _hlsUri;
  final int _id;
  final web.HTMLVideoElement _videoElement = web.HTMLVideoElement();
  final Map<String, web.EventListener> _listeners = {};
  final Completer<void> _viewAttachedCompleter = Completer<void>();

  Future<void>? _initializeFuture;
  Completer<void>? _playingCompleter;
  _Hls? _hls;
  bool _sourceAssigned = false;
  bool _isInitialized = false;
  bool _isPlaying = false;
  bool _isBuffering = false;
  bool _isCompleted = false;
  bool _playRequested = false;
  bool _disposed = false;
  bool _recovering = false;
  String? _errorMessage;
  Timer? _stallTimer;
  Timer? _initialPlaybackTimer;
  DateTime _lastProgressAt = DateTime.now();
  double _lastObservedPosition = -1;
  double _lastObservedBufferedEnd = -1;
  double? _pendingResumePosition;
  int _loadingProgressRevision = 0;
  int _recoveryAttempts = 0;
  int _sourceGeneration = 0;

  static void _ensureViewFactoryRegistered() {
    if (_viewFactoryRegistered) {
      return;
    }
    _viewFactoryRegistered = true;
    ui_web.platformViewRegistry.registerViewFactory(_viewType, (int viewId, {Object? params}) {
      final values = params! as Map<Object?, Object?>;
      final controllerId = values['controllerId']! as int;
      return _elements[controllerId] ?? web.HTMLDivElement();
    });
  }

  static web.HTMLDivElement _ensurePreloadHost() {
    final existing = _preloadHost;
    if (existing != null) {
      return existing;
    }
    final host = web.HTMLDivElement()..id = 'bobo-learning-video-preload-host';
    host.style
      ..position = 'fixed'
      ..left = '-10000px'
      ..top = '-10000px'
      ..width = '1px'
      ..height = '1px'
      ..overflow = 'hidden'
      ..opacity = '0'
      ..pointerEvents = 'none';
    web.document.body?.appendChild(host);
    _preloadHost = host;
    return host;
  }

  @override
  PlaybackSnapshot get snapshot {
    return PlaybackSnapshot(
      isInitialized: _isInitialized,
      isPlaying: _isPlaying,
      isBuffering: _isBuffering,
      isCompleted: _isCompleted,
      position: _durationFromSeconds(_videoElement.currentTime),
      duration: _durationFromSeconds(_videoElement.duration),
      size: Size(_videoElement.videoWidth.toDouble(), _videoElement.videoHeight.toDouble()),
      errorMessage: _errorMessage,
    );
  }

  @override
  int get loadingProgressRevision => _loadingProgressRevision;

  @override
  Widget buildVideo() {
    return HtmlElementView(
      viewType: _viewType,
      creationParams: <String, int>{'controllerId': _id},
      hitTestBehavior: PlatformViewHitTestBehavior.transparent,
      onPlatformViewCreated: (_) {
        Future<void>.delayed(Duration.zero, () {
          if (!_disposed && !_viewAttachedCompleter.isCompleted) {
            _viewAttachedCompleter.complete();
          }
        });
      },
    );
  }

  @override
  void setPoster(Uri posterUri) {
    if (!_disposed) {
      _videoElement.poster = posterUri.toString();
    }
  }

  @override
  Future<void> initialize() {
    if (_disposed) {
      return Future<void>.error(StateError('播放器已释放，无法继续初始化'));
    }
    if (_isInitialized) {
      return Future<void>.value();
    }
    final pending = _initializeFuture;
    if (pending != null) {
      return pending;
    }
    final initialization = _runInitialize();
    _initializeFuture = initialization;
    return initialization.whenComplete(() {
      if (identical(_initializeFuture, initialization)) {
        _initializeFuture = null;
      }
    });
  }

  Future<void> _runInitialize() async {
    final generation = _sourceGeneration;
    if (!_sourceAssigned) {
      _sourceAssigned = true;
      _errorMessage = null;
      try {
        await _assignSource(generation);
      } on Object catch (error) {
        if (_disposed || generation != _sourceGeneration) {
          throw StateError('播放器已释放，无法继续初始化');
        }
        _sourceAssigned = false;
        _errorMessage = error is StateError
            ? error.message
            : '当前浏览器暂时无法加载视频播放组件，请重新加载后再试';
        _notify();
        rethrow;
      }
    }
    if (_disposed || generation != _sourceGeneration) {
      throw StateError('播放器已释放，无法继续初始化');
    }
    // Web 初始化只负责完成元素和资源绑定，立即播放会让浏览器提升媒体请求优先级。
    _markInitialized();
  }

  Future<void> _assignSource(int generation) async {
    final hlsUri = _hlsUri;
    if (hlsUri != null && _supportsNativeHls()) {
      _videoElement.src = hlsUri.toString();
      _videoElement.load();
      return;
    }
    if (hlsUri != null) {
      final loaded = await _ensureHlsJsLoaded();
      if (_disposed || generation != _sourceGeneration) {
        return;
      }
      if (loaded) {
        final hls = _Hls();
        _hls = hls;
        hls.loadSource(hlsUri.toString());
        hls.attachMedia(_videoElement);
        return;
      }
      if (!hasIndependentDirectFallback(_sourceFallback.activeUri, hlsUri)) {
        throw StateError('当前浏览器暂时无法加载视频播放组件，请重新加载后再试');
      }
    }
    _videoElement.src = _sourceFallback.activeUri.toString();
    _videoElement.load();
  }

  bool _supportsNativeHls() {
    return _videoElement.canPlayType('application/vnd.apple.mpegurl').isNotEmpty;
  }

  static bool _supportsHlsJs() {
    try {
      return _Hls.isSupported();
    } on Object {
      return false;
    }
  }

  static Future<bool> _ensureHlsJsLoaded() {
    if (_supportsHlsJs()) {
      return Future<bool>.value(true);
    }
    final existing = _hlsScriptLoadFuture;
    if (existing != null) {
      return existing;
    }
    final completer = Completer<bool>();
    final script = web.HTMLScriptElement()
      ..src = _hlsScriptSrc
      ..async = true;
    Timer? timeout;

    void finish(bool loaded, {bool removeScript = false}) {
      if (completer.isCompleted) {
        return;
      }
      timeout?.cancel();
      if (removeScript) {
        script.remove();
      }
      if (!loaded) {
        _hlsScriptLoadFuture = null;
      }
      completer.complete(loaded);
    }

    script.addEventListener(
      'load',
      (web.Event _) {
        final supported = _supportsHlsJs();
        finish(supported, removeScript: !supported);
      }.toJS,
    );
    script.addEventListener(
      'error',
      (web.Event _) {
        finish(false, removeScript: true);
      }.toJS,
    );
    timeout = Timer(_hlsScriptTimeout, () => finish(false, removeScript: true));

    final parent = web.document.head ?? web.document.body;
    if (parent == null) {
      finish(false);
      return completer.future;
    }
    final future = completer.future;
    _hlsScriptLoadFuture = future;
    parent.appendChild(script);
    return future;
  }

  @override
  Future<void> play() async {
    if (!_isInitialized) {
      await initialize();
    }
    await _viewAttachedCompleter.future.timeout(
      const Duration(seconds: 3),
      onTimeout: () {
        // 页面暂未挂载时仍允许浏览器尝试在离屏预加载容器内播放。
      },
    );
    if (!_playRequested) {
      _recoveryAttempts = 0;
    }
    _playRequested = true;
    _isCompleted = false;
    _errorMessage = null;
    _setBuffering(true);
    final playingCompleter = Completer<void>();
    _playingCompleter = playingCompleter;
    _lastProgressAt = DateTime.now();
    _armInitialPlaybackFallback();
    _armStallWatchdog();
    unawaited(_beginBrowserPlay(_sourceGeneration));
    try {
      await playingCompleter.future;
    } on Object catch (error) {
      _playRequested = false;
      _isPlaying = false;
      _isBuffering = false;
      _initialPlaybackTimer?.cancel();
      _stallTimer?.cancel();
      if (!_isAutoPlayRestriction(error)) {
        _errorMessage ??= '视频播放失败，请重新加载后再试';
      }
      _notify();
      rethrow;
    } finally {
      if (identical(_playingCompleter, playingCompleter)) {
        _playingCompleter = null;
      }
    }
  }

  @override
  Future<void> pause() async {
    if (_disposed) {
      return;
    }
    _playRequested = false;
    _initialPlaybackTimer?.cancel();
    _stallTimer?.cancel();
    _videoElement.pause();
    _isPlaying = false;
    _isBuffering = false;
    _notify();
  }

  @override
  Future<void> setVolume(double volume) async {
    if (_disposed) {
      return;
    }
    final resolved = volume.clamp(0, 1).toDouble();
    _videoElement.muted = resolved == 0;
    if (resolved > 0) {
      _videoElement.volume = resolved;
    }
  }

  @override
  Future<void> seekTo(Duration position) async {
    if (!_isInitialized) {
      await initialize();
    }
    _isCompleted = false;
    _videoElement.currentTime = position.inMilliseconds / 1000;
    _notify();
  }

  void _attachListeners() {
    _listen('loadedmetadata', (_) {
      _markInitialized();
      _restorePendingPosition();
      _recordLoadingProgress(force: true);
    });
    _listen('durationchange', (_) {
      if (_videoElement.readyState >= web.HTMLMediaElement.HAVE_METADATA) {
        _markInitialized();
      } else {
        _notify();
      }
    });
    _listen('loadeddata', (_) {
      _recordLoadingProgress(force: true);
      _setBuffering(false);
    });
    _listen('canplay', (_) {
      _recordLoadingProgress(force: true);
      _setBuffering(false);
    });
    _listen('play', (_) {
      _playRequested = true;
      _isPlaying = true;
      _isCompleted = false;
      _notify();
    });
    _listen('playing', (_) {
      _isPlaying = true;
      _recoveryAttempts = 0;
      _recordLoadingProgress(force: true);
      _initialPlaybackTimer?.cancel();
      _stallTimer?.cancel();
      final playingCompleter = _playingCompleter;
      if (playingCompleter != null && !playingCompleter.isCompleted) {
        playingCompleter.complete();
      }
      _setBuffering(false);
    });
    _listen('waiting', (_) {
      if (_playRequested && !_isAtOrNearPlaybackEnd) {
        _setBuffering(true);
        _armStallWatchdog();
      }
    });
    _listen('stalled', (_) {
      // stalled 只表示浏览器暂时没有继续取到网络数据；当本地缓冲仍足够播放时，
      // Chromium 不一定再次触发 playing，不能据此一直显示缓冲遮罩。
      if (_playRequested &&
          !_isAtOrNearPlaybackEnd &&
          _videoElement.readyState < web.HTMLMediaElement.HAVE_FUTURE_DATA) {
        _setBuffering(true);
        _armStallWatchdog();
      }
    });
    _listen('pause', (_) {
      if (!_videoElement.ended) {
        _isPlaying = false;
        if (!_playRequested) {
          _stallTimer?.cancel();
        }
        _notify();
      }
    });
    _listen('ended', (_) {
      _playRequested = false;
      _isPlaying = false;
      _isBuffering = false;
      _isCompleted = true;
      _initialPlaybackTimer?.cancel();
      _stallTimer?.cancel();
      _notify();
    });
    _listen('timeupdate', (_) => _handlePlaybackProgress());
    _listen('progress', (_) => _handlePlaybackProgress());
    _listen('seeking', (_) {
      if (_playRequested) {
        _setBuffering(true);
        _armStallWatchdog();
      }
    });
    _listen('seeked', (_) {
      _recordLoadingProgress(force: true);
      _setBuffering(false);
    });
    _listen('error', (_) => _handleMediaError());
  }

  void _listen(String eventName, void Function(web.Event event) callback) {
    final listener = callback.toJS;
    _listeners[eventName] = listener;
    _videoElement.addEventListener(eventName, listener);
  }

  void _markInitialized() {
    if (_disposed) {
      return;
    }
    final changed = !_isInitialized;
    _isInitialized = true;
    if (changed || _videoElement.readyState >= web.HTMLMediaElement.HAVE_METADATA) {
      _notify();
    }
  }

  void _setBuffering(bool value) {
    if (_disposed) {
      return;
    }
    // Chromium 在媒体抵达结尾前可能先派发 waiting/stalled，随后才派发 ended。
    // 不让这段极短的事件窗口把结束画面切成缓冲层，避免原生 video 与 Flutter
    // 控制层连续重组时留下旧图层。
    final resolved = value && !_isCompleted && !_videoElement.ended && !_isAtOrNearPlaybackEnd;
    if (_isBuffering == resolved) {
      return;
    }
    _isBuffering = resolved;
    _notify();
  }

  bool get _isAtOrNearPlaybackEnd {
    final duration = _videoElement.duration;
    final position = _videoElement.currentTime;
    return duration.isFinite && duration > 0 && position.isFinite && position >= duration - 0.35;
  }

  void _handlePlaybackProgress() {
    if (_disposed) {
      return;
    }
    if (_playRequested &&
        !_videoElement.paused &&
        _videoElement.readyState >= web.HTMLMediaElement.HAVE_FUTURE_DATA) {
      _isPlaying = true;
      _isBuffering = false;
    }
    if (_isAtOrNearPlaybackEnd) {
      _isBuffering = false;
    }
    _recordLoadingProgress();
    // timeupdate 同时驱动进度条，因此即使缓冲状态没有变化也要通知界面。
    _notify();
  }

  void _handleMediaError() {
    if (_disposed) {
      return;
    }
    final mediaError = _videoElement.error;
    // Chromium 会把跨源媒体被拦截、重定向响应不可用等问题上报为
    // MEDIA_ERR_SRC_NOT_SUPPORTED。主地址尚有同源回退时先切源，再决定是否向用户
    // 展示格式错误；已经切过源后的网络错误仍沿用原有恢复次数。
    if (!_recovering &&
        _playRequested &&
        (_sourceFallback.canActivateFallback ||
            mediaError?.code == web.MediaError.MEDIA_ERR_NETWORK)) {
      unawaited(_recoverFromStall());
      return;
    }
    _errorMessage = switch (mediaError?.code) {
      web.MediaError.MEDIA_ERR_ABORTED => '视频加载已取消，请重新加载后再试',
      web.MediaError.MEDIA_ERR_NETWORK => '视频连接中断，请检查网络后重新加载',
      web.MediaError.MEDIA_ERR_DECODE => '当前视频暂时无法解码播放',
      web.MediaError.MEDIA_ERR_SRC_NOT_SUPPORTED => '当前浏览器不支持这个视频格式',
      _ => '视频加载失败，请重新加载后再试',
    };
    _playRequested = false;
    _isPlaying = false;
    _isBuffering = false;
    _initialPlaybackTimer?.cancel();
    final playingCompleter = _playingCompleter;
    if (playingCompleter != null && !playingCompleter.isCompleted) {
      playingCompleter.completeError(StateError(_errorMessage!));
    }
    _notify();
  }

  Future<void> _beginBrowserPlay(int generation) async {
    try {
      await _videoElement.play().toDart;
      if (_disposed || generation != _sourceGeneration) {
        return;
      }
      if (_isPlaying) {
        final completer = _playingCompleter;
        if (completer != null && !completer.isCompleted) {
          completer.complete();
        }
      }
    } on Object catch (error, stackTrace) {
      if (_disposed || generation != _sourceGeneration) {
        return;
      }
      if (_isAutoPlayRestriction(error)) {
        _playRequested = false;
        _initialPlaybackTimer?.cancel();
        _stallTimer?.cancel();
        final completer = _playingCompleter;
        if (completer != null && !completer.isCompleted) {
          completer.completeError(error, stackTrace);
        }
        return;
      }
      await _recoverFromStall();
    }
  }

  void _recordLoadingProgress({bool force = false}) {
    if (_disposed) {
      return;
    }
    final position = _videoElement.currentTime;
    var bufferedEnd = 0.0;
    final buffered = _videoElement.buffered;
    for (var index = 0; index < buffered.length; index += 1) {
      try {
        bufferedEnd = bufferedEnd < buffered.end(index) ? buffered.end(index) : bufferedEnd;
      } on Object {
        // 浏览器在 SourceBuffer 切换时可能让刚读取的索引失效，下一次事件继续观察。
      }
    }
    final advanced =
        force ||
        (position.isFinite && position > _lastObservedPosition + 0.05) ||
        (bufferedEnd.isFinite && bufferedEnd > _lastObservedBufferedEnd + 0.05);
    if (!advanced) {
      return;
    }
    if (position.isFinite) {
      _lastObservedPosition = position;
    }
    if (bufferedEnd.isFinite) {
      _lastObservedBufferedEnd = bufferedEnd;
    }
    _lastProgressAt = DateTime.now();
    _loadingProgressRevision += 1;
    if (_playRequested && _isBuffering) {
      _armStallWatchdog();
    }
  }

  void _armStallWatchdog() {
    if (_disposed || !_playRequested || _isCompleted) {
      return;
    }
    _stallTimer?.cancel();
    _stallTimer = Timer(_stallQuietTimeout, () {
      if (_disposed || !_playRequested || _isCompleted) {
        return;
      }
      final quietFor = DateTime.now().difference(_lastProgressAt);
      if (quietFor < _stallQuietTimeout) {
        _armStallWatchdog();
        return;
      }
      unawaited(_recoverFromStall());
    });
  }

  /// 边缘分片对尾部索引 MP4 可能持续顺序扫描，网络虽一直有字节抵达，播放器却
  /// 始终无法进入 playing。首播八秒仍未开始时直接切换同源代理，避免下载数百 MB
  /// 后才暴露为“无限加载”。
  void _armInitialPlaybackFallback() {
    _initialPlaybackTimer?.cancel();
    if (_disposed || !_playRequested || !_sourceFallback.canActivateFallback) {
      return;
    }
    _initialPlaybackTimer = Timer(_initialPlaybackFallbackTimeout, () {
      // play 事件在浏览器真正取得可播放数据前就会派发，不能用 _isPlaying 判断首帧。
      final hasPlayableData =
          !_videoElement.paused &&
          _videoElement.readyState >= web.HTMLMediaElement.HAVE_FUTURE_DATA;
      if (_disposed || !_playRequested || hasPlayableData || !_sourceFallback.canActivateFallback) {
        return;
      }
      unawaited(_recoverFromStall());
    });
  }

  Future<void> _recoverFromStall() async {
    if (_disposed || !_playRequested || _recovering || _isCompleted) {
      return;
    }
    final switchingToFallback = _sourceFallback.canActivateFallback;
    if (!switchingToFallback && _recoveryAttempts >= _maxRecoveryAttempts) {
      _failPlayback('视频连接中断，请检查网络后重新加载');
      return;
    }
    _recovering = true;
    if (switchingToFallback) {
      _sourceFallback.activateFallback();
      _recoveryAttempts = 0;
    } else {
      _recoveryAttempts += 1;
    }
    _initialPlaybackTimer?.cancel();
    _stallTimer?.cancel();
    final position = _videoElement.currentTime;
    _pendingResumePosition = position.isFinite && position > 0 ? position : null;
    _sourceGeneration += 1;
    final generation = _sourceGeneration;
    _isPlaying = false;
    _isBuffering = true;
    _errorMessage = null;
    _lastObservedPosition = -1;
    _lastObservedBufferedEnd = -1;
    _lastProgressAt = DateTime.now();
    _notify();
    try {
      _hls?.destroy();
      _hls = null;
      _videoElement.pause();
      _videoElement.removeAttribute('src');
      _videoElement.load();
      await _assignSource(generation);
    } on Object catch (error) {
      if (_disposed || generation != _sourceGeneration) {
        return;
      }
      _recovering = false;
      if (!_playRequested || _isCompleted) {
        _isBuffering = false;
        _notify();
        return;
      }
      if (_recoveryAttempts >= _maxRecoveryAttempts) {
        _failPlayback(
          error is StateError ? error.message : '视频连接中断，请检查网络后重新加载',
        );
      } else {
        _armStallWatchdog();
      }
      return;
    }
    if (_disposed || generation != _sourceGeneration) {
      return;
    }
    _recovering = false;
    if (!_playRequested || _isCompleted) {
      _isBuffering = false;
      _notify();
      return;
    }
    _armInitialPlaybackFallback();
    _armStallWatchdog();
    unawaited(_beginBrowserPlay(generation));
  }

  void _restorePendingPosition() {
    final position = _pendingResumePosition;
    if (position == null || !position.isFinite) {
      return;
    }
    final duration = _videoElement.duration;
    final maxPosition = duration.isFinite && duration > 0 ? duration - 0.1 : position;
    try {
      _videoElement.currentTime = position.clamp(0, maxPosition < 0 ? 0 : maxPosition).toDouble();
      _pendingResumePosition = null;
    } on Object {
      // metadata 刚就绪但尚不可定位时保留目标，后续 loadedmetadata/progress 再恢复。
    }
  }

  void _failPlayback(String message) {
    if (_disposed) {
      return;
    }
    _stallTimer?.cancel();
    _initialPlaybackTimer?.cancel();
    _errorMessage = message;
    _playRequested = false;
    _isPlaying = false;
    _isBuffering = false;
    final completer = _playingCompleter;
    if (completer != null && !completer.isCompleted) {
      completer.completeError(StateError(message));
    }
    _notify();
  }

  bool _isAutoPlayRestriction(Object error) {
    final normalized = error.toString().toLowerCase();
    return normalized.contains('notallowederror') ||
        normalized.contains('not allowed') ||
        normalized.contains('user gesture');
  }

  Duration _durationFromSeconds(double seconds) {
    if (!seconds.isFinite || seconds <= 0) {
      return Duration.zero;
    }
    return Duration(milliseconds: (seconds * 1000).round());
  }

  void _notify() {
    if (!_disposed) {
      notifyListeners();
    }
  }

  @override
  void dispose() {
    if (_disposed) {
      return;
    }
    _disposed = true;
    _initialPlaybackTimer?.cancel();
    _stallTimer?.cancel();
    final playingCompleter = _playingCompleter;
    if (playingCompleter != null && !playingCompleter.isCompleted) {
      playingCompleter.completeError(StateError('播放器已释放，播放请求已取消'));
    }
    for (final entry in _listeners.entries) {
      _videoElement.removeEventListener(entry.key, entry.value);
    }
    _listeners.clear();
    _hls?.destroy();
    _hls = null;
    _videoElement.pause();
    _videoElement.removeAttribute('src');
    _videoElement.load();
    _videoElement.remove();
    _elements.remove(_id);
    super.dispose();
  }
}
