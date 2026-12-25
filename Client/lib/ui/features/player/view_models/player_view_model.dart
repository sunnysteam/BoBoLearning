import 'dart:async';

import 'package:bobo_learning/domain/models/video_item.dart';
import 'package:bobo_learning/ui/features/player/services/playback_controller.dart';
import 'package:flutter/foundation.dart';

typedef PlaybackItemResolver = Future<VideoItem> Function(int index, VideoItem item);

/// 播放页状态、控制器生命周期和顺序切换逻辑。
class PlayerViewModel extends ChangeNotifier {
  PlayerViewModel({
    required List<VideoItem> items,
    required int initialIndex,
    required this._controllerFactory,
    bool? useMutedWebAutoPlay,
    this.itemResolver,
    this.initializationTimeout = const Duration(seconds: 20),
  }) : assert(items.isNotEmpty),
       assert(initialIndex >= 0 && initialIndex < items.length),
       items = List.unmodifiable(items),
       _currentIndex = initialIndex,
       _useMutedWebAutoPlay = useMutedWebAutoPlay ?? kIsWeb;

  final List<VideoItem> items;
  final PlaybackControllerFactory _controllerFactory;
  final PlaybackItemResolver? itemResolver;
  final bool _useMutedWebAutoPlay;
  final Duration initializationTimeout;
  final Map<int, PlaybackController> _controllers = {};
  final Map<int, Future<void>> _initializations = {};
  final Map<int, VoidCallback> _cancelInitializations = {};
  final Map<int, String> _initializationErrors = {};
  final Map<int, VideoItem> _resolvedItems = {};
  final Map<int, Future<VideoItem>> _itemResolutions = {};
  final Map<int, int> _itemResolveVersions = {};

  int _currentIndex;
  int _activationVersion = 0;
  int _lifecycleGeneration = 0;
  bool _releasedForExit = false;
  bool _isAutoPlayPending = false;
  bool _requiresUserPlay = false;
  bool _isMutedForAutoPlay = false;
  bool _resumeAfterSeek = false;
  bool _disposed = false;
  bool _overlaySuspended = false;
  bool _resumeAfterOverlay = false;
  int? _overlayIndex;

  int get currentIndex => _currentIndex;
  VideoItem get currentItem => items[_currentIndex];
  bool get isAutoPlayPending => _isAutoPlayPending;
  bool get requiresUserPlay => _requiresUserPlay;
  bool get isMutedForAutoPlay => _isMutedForAutoPlay;
  PlaybackController? get currentController => _controllers[_currentIndex];
  PlaybackSnapshot get currentSnapshot =>
      currentController?.snapshot ?? const PlaybackSnapshot.loading();
  String? get currentErrorMessage =>
      _initializationErrors[_currentIndex] ?? currentController?.snapshot.errorMessage;

  PlaybackController? controllerAt(int index) => _controllers[index];

  Future<void> initialize() => _activate(_currentIndex, autoPlay: true);

  /// 评论覆盖期间连初始化完成后的自动播放也挂起，不改变原有暂停意图。
  Future<void> suspendForOverlay() async {
    _overlaySuspended = true;
    _overlayIndex = _currentIndex;
    _resumeAfterOverlay = currentSnapshot.isPlaying || _isAutoPlayPending;
    if (currentSnapshot.isPlaying) await currentController?.pause();
  }

  Future<void> resumeAfterOverlay() async {
    final resume = _resumeAfterOverlay && _overlayIndex == _currentIndex;
    _overlaySuspended = false;
    _resumeAfterOverlay = false;
    if (_disposed ||
        !resume ||
        currentController == null ||
        !currentSnapshot.isInitialized ||
        currentSnapshot.isCompleted) {
      return;
    }
    await _playWithFallback(currentController!);
    _notify();
  }

  Future<void> changePage(int index) async {
    if (index < 0 || index >= items.length || index == _currentIndex) {
      return;
    }
    await _activate(index, autoPlay: true);
  }

  Future<void> togglePlayback() async {
    final controller = currentController;
    if (_isAutoPlayPending || controller == null || !controller.snapshot.isInitialized) {
      return;
    }
    if (controller.snapshot.isPlaying) {
      await controller.pause();
      _requiresUserPlay = false;
    } else {
      if (controller.snapshot.isCompleted) {
        await controller.seekTo(Duration.zero);
      }
      await _playWithFallback(controller);
    }
    _notify();
  }

  /// 在用户明确点击后恢复 Web 自动播放视频的声音。
  Future<void> enableSound() async {
    final controller = currentController;
    if (!_isMutedForAutoPlay || controller == null || !controller.snapshot.isInitialized) {
      return;
    }
    try {
      await controller.setVolume(1);
      _isMutedForAutoPlay = false;
    } on Object {
      // 恢复声音失败时保持静音状态，避免中断正在播放的视频。
    }
    _notify();
  }

  Future<void> beginSeek() async {
    final controller = currentController;
    if (controller == null || !controller.snapshot.isInitialized) {
      return;
    }
    _resumeAfterSeek = controller.snapshot.isPlaying;
    if (_resumeAfterSeek) {
      await controller.pause();
    }
  }

  Future<void> completeSeek(Duration position) async {
    final controller = currentController;
    if (controller == null || !controller.snapshot.isInitialized) {
      return;
    }
    final duration = controller.snapshot.duration;
    final target = position < Duration.zero
        ? Duration.zero
        : position > duration
        ? duration
        : position;
    await controller.seekTo(target);
    if (_resumeAfterSeek) {
      await _playWithFallback(controller);
    }
    _resumeAfterSeek = false;
    _notify();
  }

  Future<void> retryCurrent() async {
    final old = _controllers.remove(_currentIndex);
    _initializations.remove(_currentIndex);
    _resolvedItems.remove(_currentIndex);
    _itemResolutions.remove(_currentIndex);
    _itemResolveVersions[_currentIndex] = (_itemResolveVersions[_currentIndex] ?? 0) + 1;
    old?.dispose();
    _initializationErrors.remove(_currentIndex);
    _requiresUserPlay = false;
    _isMutedForAutoPlay = false;
    await _activate(_currentIndex, autoPlay: true);
  }

  /// 撤下播放页前等待原生画面完整释放，避免 SurfaceView 跨路由残留。
  Future<void> releaseForExit() async {
    if (_disposed) {
      return;
    }
    _releasedForExit = true;
    _lifecycleGeneration++;
    _activationVersion++;
    _isAutoPlayPending = false;
    _requiresUserPlay = false;
    _isMutedForAutoPlay = false;
    _resumeAfterSeek = false;
    final controllers = _controllers.values.toList(growable: false);
    final cancellations = _cancelInitializations.values.toList(growable: false);
    _cancelInitializations.clear();
    for (final cancel in cancellations) {
      cancel();
    }
    _controllers.clear();
    _initializations.clear();
    _initializationErrors.clear();
    _resolvedItems.clear();
    _itemResolutions.clear();
    _itemResolveVersions.clear();
    _notify();
    await Future.wait(controllers.map((controller) => controller.release()));
  }

  Future<void> _activate(int index, {required bool autoPlay}) async {
    final version = ++_activationVersion;
    final previousIndex = _currentIndex;
    final previous = _controllers[previousIndex];
    _currentIndex = index;
    _isAutoPlayPending = autoPlay;
    _requiresUserPlay = false;
    _isMutedForAutoPlay = false;
    _notify();

    try {
      if (previous?.snapshot.isPlaying ?? false) {
        try {
          await previous?.pause();
        } on Object {
          // 旧视频暂停失败不应阻断新页面的初始化和自动播放。
        }
      }
      if (_disposed || version != _activationVersion || index != _currentIndex) {
        return;
      }
      if (previousIndex != index && (previous?.usesExclusiveVideoView ?? false)) {
        // PlatformView 使用独立原生 Surface；旧实例继续驻留会在竖向切页时压住新画面。
        _disposeController(previousIndex);
        _notify();
      }
      _pruneControllers();
      final controller = await _ensureInitialized(
        index,
        retryFailedPreload: true,
        expectedActivationVersion: version,
      );
      if (_disposed || _releasedForExit || version != _activationVersion || index != _currentIndex) {
        return;
      }
      if (autoPlay) {
        await _playWithFallback(controller, isAutomatic: true);
      }
      if (_disposed ||
          _releasedForExit ||
          version != _activationVersion ||
          index != _currentIndex) {
        return;
      }
      _notify();
      if (!controller.usesExclusiveVideoView) {
        unawaited(_preload(index - 1, activationVersion: version));
        final shouldWarmMetadata = controller.snapshot.isPlaying && !_overlaySuspended;
        unawaited(
          _preload(
            index + 1,
            warmMetadata: shouldWarmMetadata,
            activationVersion: version,
          ),
        );
      }
    } on Object {
      if (!_disposed && version == _activationVersion) {
        _notify();
      }
    } finally {
      if (!_disposed && version == _activationVersion && index == _currentIndex) {
        _isAutoPlayPending = false;
        _notify();
      }
    }
  }

  Future<PlaybackController> _ensureInitialized(
    int index, {
    bool retryFailedPreload = false,
    int? expectedActivationVersion,
    bool warmMetadata = false,
    int? preloadActivationVersion,
  }) async {
    final lifecycleGeneration = _lifecycleGeneration;
    final resolveVersion = _itemResolveVersions[index] ?? 0;
    final item = await _resolveItem(index);
    final isStaleActivation =
        expectedActivationVersion != null && expectedActivationVersion != _activationVersion;
    final isStalePreload =
        expectedActivationVersion == null &&
        (!_isAdjacent(index) ||
            (preloadActivationVersion != null && preloadActivationVersion != _activationVersion));
    if (_disposed ||
        _releasedForExit ||
        lifecycleGeneration != _lifecycleGeneration ||
        (_itemResolveVersions[index] ?? 0) != resolveVersion ||
        isStaleActivation ||
        isStalePreload) {
      throw StateError('播放器已释放或已切换，取消过期的初始化请求');
    }
    if (itemResolver != null) {
      _resolvedItems[index] = item;
    }
    bool canWarmMetadataFor(PlaybackController candidate) =>
        warmMetadata &&
        !_disposed &&
        !_releasedForExit &&
        !_overlaySuspended &&
        !candidate.usesExclusiveVideoView &&
        (preloadActivationVersion == null || preloadActivationVersion == _activationVersion) &&
        index == _currentIndex + 1 &&
        (currentController?.snapshot.isPlaying ?? false);

    final controller = _controllers.putIfAbsent(index, () {
      final created = switch (_controllerFactory) {
        ConfigurablePlaybackControllerFactory configurable => configurable.createWithOptions(
          item.streamUri,
          httpHeaders: item.httpHeaders,
          sourceLengthBytes: item.streamLengthBytes,
          fallbackStreamUri: item.fallbackStreamUri,
          fallbackHttpHeaders: item.fallbackHttpHeaders,
        ),
        _ => _controllerFactory.create(item.streamUri),
      };
      created.setPoster(item.coverUri);
      if (canWarmMetadataFor(created)) {
        created.prepareMetadata();
      }
      _notify();
      return created;
    });
    if (controller.snapshot.isInitialized) {
      if (retryFailedPreload && controller.snapshot.errorMessage != null) {
        // 后台元数据预热期间异步出错的实例不能复用，切入当前页时丢弃并重新初始化一次。
        _disposeController(index);
        return _ensureInitialized(index, expectedActivationVersion: expectedActivationVersion);
      }
      if (controller.snapshot.errorMessage == null && canWarmMetadataFor(controller)) {
        controller.prepareMetadata();
      }
      return controller;
    }

    final existing = _initializations[index];
    if (existing != null) {
      try {
        await existing;
        return controller;
      } on Object {
        if (!retryFailedPreload ||
            _disposed ||
            _releasedForExit ||
            index != _currentIndex ||
            (expectedActivationVersion != null && expectedActivationVersion != _activationVersion) ||
            !identical(_controllers[index], controller)) {
          rethrow;
        }
        // 切页撞上后台预加载失败时丢弃旧实例，只自动重试一次。
        _disposeController(index);
        return _ensureInitialized(index, expectedActivationVersion: expectedActivationVersion);
      }
    }

    _initializationErrors.remove(index);
    final initialization = _initializeWithProgressTimeout(index, controller);
    _initializations[index] = initialization;
    bool isCurrentInitialization() =>
        !_disposed &&
        !_releasedForExit &&
        identical(_controllers[index], controller) &&
        identical(_initializations[index], initialization);
    try {
      await initialization;
      if (!isCurrentInitialization()) {
        throw StateError('播放器实例已替换，丢弃过期初始化结果');
      }
      if (!_isAdjacent(index) || (index != _currentIndex && controller.usesExclusiveVideoView)) {
        _disposeControllerIfSame(index, controller);
        throw StateError('播放器已离开有效范围或转为独占视图，释放过期实例');
      }
      return controller;
    } on TimeoutException {
      if (isCurrentInitialization()) {
        _controllers.remove(index)?.dispose();
        _initializationErrors[index] = '视频加载超时，请检查网络后重新加载';
        _notify();
      }
      rethrow;
    } on Object {
      if (isCurrentInitialization()) {
        _initializationErrors.putIfAbsent(index, () => '视频加载失败，请检查网络后重新加载');
        _notify();
      }
      rethrow;
    } finally {
      if (identical(_initializations[index], initialization)) {
        _initializations.remove(index);
      }
    }
  }

  /// 超时只统计连续没有新媒体字节的时间。大视频即使总准备时长超过阈值，只要
  /// 分片仍在抵达就继续等待；真正卡死时则及时释放底层控制器，避免晚到的初始化
  /// 结果重新挂回已经离开的页面。
  Future<void> _initializeWithProgressTimeout(int index, PlaybackController controller) {
    final completer = Completer<void>();
    Timer? quietTimer;
    var revision = controller.loadingProgressRevision;

    void cancelInitialization() {
      quietTimer?.cancel();
      if (!completer.isCompleted) {
        completer.completeError(StateError('播放器初始化已取消'));
      }
    }

    void armQuietTimer() {
      quietTimer?.cancel();
      quietTimer = Timer(initializationTimeout, () {
        if (!completer.isCompleted) {
          completer.completeError(TimeoutException('视频初始化超时', initializationTimeout));
        }
      });
    }

    void handleControllerProgress() {
      final nextRevision = controller.loadingProgressRevision;
      if (nextRevision == revision) {
        return;
      }
      revision = nextRevision;
      armQuietTimer();
    }

    _cancelInitializations[index]?.call();
    _cancelInitializations[index] = cancelInitialization;
    controller.addListener(handleControllerProgress);
    armQuietTimer();
    Future<void>.sync(controller.initialize).then(
      (_) {
        if (!completer.isCompleted) {
          completer.complete();
        }
      },
      onError: (Object error, StackTrace stackTrace) {
        if (!completer.isCompleted) {
          completer.completeError(error, stackTrace);
        }
      },
    );
    return completer.future.whenComplete(() {
      quietTimer?.cancel();
      if (identical(_cancelInitializations[index], cancelInitialization)) {
        _cancelInitializations.remove(index);
      }
      controller.removeListener(handleControllerProgress);
    });
  }

  Future<VideoItem> _resolveItem(int index) async {
    final cached = _resolvedItems[index];
    if (cached != null) {
      return cached;
    }
    final existing = _itemResolutions[index];
    if (existing != null) {
      return existing;
    }
    final resolver = itemResolver;
    if (resolver == null) {
      return items[index];
    }
    final resolution = resolver(index, items[index]);
    _itemResolutions[index] = resolution;
    try {
      return await resolution;
    } finally {
      if (identical(_itemResolutions[index], resolution)) {
        _itemResolutions.remove(index);
      }
    }
  }

  Future<void> _preload(
    int index, {
    bool warmMetadata = false,
    int? activationVersion,
  }) async {
    if (_disposed ||
        _releasedForExit ||
        index < 0 ||
        index >= items.length ||
        (activationVersion != null && activationVersion != _activationVersion)) {
      return;
    }
    try {
      final controller = await _ensureInitialized(
        index,
        warmMetadata: warmMetadata,
        preloadActivationVersion: activationVersion,
      );
      if (!_disposed && index != _currentIndex && controller.usesExclusiveVideoView) {
        // 相邻预加载若运行时回退成了独占 PlatformView，立刻释放避免后台驻留原生 SurfaceView。
        _disposeController(index);
      }
    } on Object {
      // 相邻视频预加载失败不影响当前视频，切换后仍可主动重试。
      // 仅在仍属于同一激活版本时清理，避免过期任务误删新激活版本共享的控制器或解析态。
      final isCurrentActivation =
          activationVersion == null || activationVersion == _activationVersion;
      if (isCurrentActivation && index != _currentIndex) {
        _disposeController(index);
      }
    } finally {
      if (!_isAdjacent(index)) {
        _disposeController(index);
      }
    }
  }

  Future<void> _playWithFallback(PlaybackController controller, {bool isAutomatic = false}) async {
    if (_overlaySuspended || _disposed) return;
    try {
      if (isAutomatic && _useMutedWebAutoPlay) {
        await controller.setVolume(0);
        _isMutedForAutoPlay = true;
      }
      if (_overlaySuspended || _disposed) return;
      await controller.play();
      if (_overlaySuspended && !_disposed) await controller.pause();
      _requiresUserPlay = false;
    } on Object {
      _requiresUserPlay = true;
      _isMutedForAutoPlay = false;
    }
  }

  bool _isAdjacent(int index) => (index - _currentIndex).abs() <= 1;

  void _pruneControllers() {
    final indexes = <int>{
      ..._controllers.keys,
      ..._initializations.keys,
      ..._resolvedItems.keys,
      ..._itemResolutions.keys,
    };
    for (final index in indexes) {
      if (!_isAdjacent(index)) {
        _disposeController(index);
      }
    }
  }

  void _disposeControllerIfSame(int index, PlaybackController controller) {
    if (identical(_controllers[index], controller)) {
      _disposeController(index);
    }
  }

  void _disposeController(int index) {
    _cancelInitializations.remove(index)?.call();
    _initializations.remove(index);
    _initializationErrors.remove(index);
    _resolvedItems.remove(index);
    _itemResolutions.remove(index);
    _itemResolveVersions[index] = (_itemResolveVersions[index] ?? 0) + 1;
    _controllers.remove(index)?.dispose();
  }

  void _notify() {
    if (!_disposed) {
      notifyListeners();
    }
  }

  @override
  void dispose() {
    _disposed = true;
    _lifecycleGeneration++;
    _activationVersion++;
    final cancellations = _cancelInitializations.values.toList(growable: false);
    _cancelInitializations.clear();
    for (final cancel in cancellations) {
      cancel();
    }
    for (final controller in _controllers.values) {
      controller.dispose();
    }
    _controllers.clear();
    _initializations.clear();
    _initializationErrors.clear();
    _resolvedItems.clear();
    _itemResolutions.clear();
    _itemResolveVersions.clear();
    super.dispose();
  }
}
