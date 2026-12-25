import 'dart:async';

import 'package:bobo_learning/domain/models/video_item.dart';
import 'package:bobo_learning/ui/features/player/services/playback_controller.dart';
import 'package:bobo_learning/ui/features/player/view_models/player_view_model.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  group('PlayerViewModel', () {
    test('评论覆盖期间初始化完成也不自动播放，关闭后恢复', () async {
      final gate = Completer<void>();
      final factory = _FakePlaybackControllerFactory(initializeGate: gate);
      final model = PlayerViewModel(
        items: [_video('1')],
        initialIndex: 0,
        controllerFactory: factory,
      );
      final pending = model.initialize();
      await Future<void>.delayed(Duration.zero);
      await model.suspendForOverlay();
      gate.complete();
      await pending;
      expect(model.currentSnapshot.isPlaying, isFalse);
      await model.resumeAfterOverlay();
      expect(model.currentSnapshot.isPlaying, isTrue);
      model.dispose();
    });

    test('已经暂停的视频关闭评论后仍暂停', () async {
      final factory = _FakePlaybackControllerFactory();
      final model = PlayerViewModel(
        items: [_video('1')],
        initialIndex: 0,
        controllerFactory: factory,
      );
      await model.initialize();
      await model.togglePlayback();
      await model.suspendForOverlay();
      await model.resumeAfterOverlay();
      expect(model.currentSnapshot.isPlaying, isFalse);
      model.dispose();
    });

    test('初始化后自动播放并预加载相邻视频', () async {
      final factory = _FakePlaybackControllerFactory();
      final viewModel = PlayerViewModel(
        items: [_video('1'), _video('2'), _video('3')],
        initialIndex: 0,
        controllerFactory: factory,
      );

      await viewModel.initialize();
      await Future<void>.delayed(Duration.zero);

      expect(factory.controllers[0].initializeCount, 1);
      expect(factory.controllers[0].posterUri, Uri.parse('https://example.com/1.jpg'));
      expect(factory.controllers[0].playCount, 1);
      expect(factory.controllers[1].initializeCount, 1);
      expect(factory.controllers[1].prepareMetadataCount, 1);
      expect(factory.controllers, hasLength(2));
      viewModel.dispose();
    });

    test('仅在当前页真实起播后才预热下一条元数据，不预热上一条、独占视图或起播失败页', () async {
      // 1. 中间页起播成功：只对 index + 1 调用 prepareMetadata，不对 index - 1 调用。
      final factory = _FakePlaybackControllerFactory();
      final viewModel = PlayerViewModel(
        items: [_video('0'), _video('1'), _video('2')],
        initialIndex: 1,
        controllerFactory: factory,
      );
      await viewModel.initialize();
      await Future<void>.delayed(Duration.zero);

      expect(viewModel.controllerAt(0)?.snapshot.isInitialized, isTrue);
      expect((viewModel.controllerAt(0) as _FakePlaybackController).prepareMetadataCount, 0);
      expect((viewModel.controllerAt(2) as _FakePlaybackController).prepareMetadataCount, 1);
      viewModel.dispose();

      // 2. 自动播放被拦截未起播时，不对下一条触发元数据预热。
      final blockedFactory = _FakePlaybackControllerFactory(playShouldFail: true);
      final blockedModel = PlayerViewModel(
        items: [_video('0'), _video('1')],
        initialIndex: 0,
        controllerFactory: blockedFactory,
      );
      await blockedModel.initialize();
      await Future<void>.delayed(Duration.zero);

      expect(blockedModel.requiresUserPlay, isTrue);
      final nextBlocked = blockedModel.controllerAt(1) as _FakePlaybackController?;
      expect(nextBlocked?.prepareMetadataCount ?? 0, 0);
      blockedModel.dispose();
    });

    test('后台元数据预热期间异步出错的控制器在切入时自动丢弃并重新初始化', () async {
      var created = 0;
      final controllers = <_FakePlaybackController>[];
      final cleanModel = PlayerViewModel(
        items: [_video('0'), _video('1')],
        initialIndex: 0,
        controllerFactory: _DynamicPlaybackFactory(() {
          created += 1;
          final controller = _FakePlaybackController(
            playShouldFail: false,
            playGate: null,
            initializeGate: null,
          );
          controllers.add(controller);
          return controller;
        }),
      );
      await cleanModel.initialize();
      await Future<void>.delayed(Duration.zero);
      expect(created, 2);
      expect(controllers[1].prepareMetadataCount, 1);

      // 模拟后台预热期间发生异步媒体错误。
      controllers[1].simulateAsyncError('预热连接中断');
      await cleanModel.changePage(1);

      expect(created, 3);
      expect(controllers[1].wasDisposed, isTrue);
      expect(cleanModel.currentController, same(controllers[2]));
      expect(cleanModel.currentSnapshot.isPlaying, isTrue);
      expect(cleanModel.currentErrorMessage, isNull);
      cleanModel.dispose();
    });

    test('快速切页导致旧激活过期后，不再对旧页下一条触发元数据预热', () async {
      final firstPlayGate = Completer<void>();
      final controllers = <_FakePlaybackController>[];
      final model = PlayerViewModel(
        items: [_video('0'), _video('1'), _video('2'), _video('3')],
        initialIndex: 0,
        controllerFactory: _DynamicPlaybackFactory(() {
          final isFirst = controllers.isEmpty;
          final controller = _FakePlaybackController(
            playShouldFail: false,
            playGate: isFirst ? firstPlayGate : null,
            initializeGate: null,
          );
          controllers.add(controller);
          return controller;
        }),
      );

      final firstInit = model.initialize();
      await Future<void>.delayed(Duration.zero);
      await model.changePage(2);
      firstPlayGate.complete();
      await firstInit;
      await Future<void>.delayed(Duration.zero);

      expect(model.currentIndex, 2);
      // 第 1 条只是第 2 条的上一页（index - 1），绝不应触发 prepareMetadata。
      expect((model.controllerAt(1) as _FakePlaybackController?)?.prepareMetadataCount ?? 0, 0);
      // 第 3 条是当前第 2 条的下一页（index + 1），应触发一次 prepareMetadata。
      expect((model.controllerAt(3) as _FakePlaybackController?)?.prepareMetadataCount, 1);
      model.dispose();
    });

    test('切换页面会暂停旧视频并播放新视频', () async {
      final factory = _FakePlaybackControllerFactory();
      final viewModel = PlayerViewModel(
        items: [_video('1'), _video('2')],
        initialIndex: 0,
        controllerFactory: factory,
      );
      await viewModel.initialize();

      await viewModel.changePage(1);

      expect(viewModel.currentIndex, 1);
      expect(factory.controllers[0].pauseCount, 1);
      expect(factory.controllers[1].playCount, 1);
      viewModel.dispose();
    });

    test('原生独占画面切页时立即释放旧控制器且不预加载相邻视频', () async {
      final factory = _FakePlaybackControllerFactory(usesExclusiveVideoView: true);
      final viewModel = PlayerViewModel(
        items: [_video('1'), _video('2')],
        initialIndex: 0,
        controllerFactory: factory,
      );

      await viewModel.initialize();
      await Future<void>.delayed(Duration.zero);

      expect(factory.controllers, hasLength(1));
      final first = factory.controllers.first;

      await viewModel.changePage(1);

      expect(first.wasDisposed, isTrue);
      expect(viewModel.currentIndex, 1);
      expect(factory.controllers, hasLength(2));
      expect(factory.controllers.last.snapshot.isPlaying, isTrue);
      viewModel.dispose();
    });

    test('相邻预加载控制器在初始化期间转为独占视图后立即释放，不在后台驻留', () async {
      final exclusivePreload = _FakePlaybackController(
        playShouldFail: false,
        playGate: null,
        initializeGate: null,
        usesExclusiveVideoView: true,
      );
      final current = _FakePlaybackController(
        playShouldFail: false,
        playGate: null,
        initializeGate: null,
        usesExclusiveVideoView: false,
      );
      var count = 0;
      final viewModel = PlayerViewModel(
        items: [_video('1'), _video('2')],
        initialIndex: 0,
        controllerFactory: _DynamicPlaybackFactory(() => count++ == 0 ? current : exclusivePreload),
      );

      await viewModel.initialize();
      await Future<void>.delayed(Duration.zero);

      expect(current.wasDisposed, isFalse);
      expect(exclusivePreload.wasDisposed, isTrue);
      expect(viewModel.controllerAt(1), isNull);
      viewModel.dispose();
    });

    test('退出播放页时清空并等待所有播放控制器释放', () async {
      final factory = _FakePlaybackControllerFactory();
      final viewModel = PlayerViewModel(
        items: [_video('1'), _video('2')],
        initialIndex: 0,
        controllerFactory: factory,
      );
      await viewModel.initialize();
      await Future<void>.delayed(Duration.zero);

      await viewModel.releaseForExit();

      expect(viewModel.currentController, isNull);
      expect(factory.controllers, isNotEmpty);
      expect(factory.controllers.every((controller) => controller.wasReleased), isTrue);
      viewModel.dispose();
    });

    test('拖动进度会暂停并在定位后恢复播放', () async {
      final factory = _FakePlaybackControllerFactory();
      final viewModel = PlayerViewModel(
        items: [_video('1')],
        initialIndex: 0,
        controllerFactory: factory,
      );
      await viewModel.initialize();

      await viewModel.beginSeek();
      await viewModel.completeSeek(const Duration(seconds: 36));

      final controller = factory.controllers.single;
      expect(controller.pauseCount, 1);
      expect(controller.lastSeek, const Duration(seconds: 36));
      expect(controller.playCount, 2);
      viewModel.dispose();
    });

    test('点击画面会在暂停和播放之间切换', () async {
      final factory = _FakePlaybackControllerFactory();
      final viewModel = PlayerViewModel(
        items: [_video('1')],
        initialIndex: 0,
        controllerFactory: factory,
      );
      await viewModel.initialize();

      await viewModel.togglePlayback();
      expect(factory.controllers.single.snapshot.isPlaying, isFalse);

      await viewModel.togglePlayback();
      expect(factory.controllers.single.snapshot.isPlaying, isTrue);
      viewModel.dispose();
    });

    test('自动播放被浏览器拒绝时提示用户点击播放', () async {
      final factory = _FakePlaybackControllerFactory(playShouldFail: true);
      final viewModel = PlayerViewModel(
        items: [_video('1')],
        initialIndex: 0,
        controllerFactory: factory,
      );

      await viewModel.initialize();

      expect(viewModel.requiresUserPlay, isTrue);
      expect(viewModel.isAutoPlayPending, isFalse);
      viewModel.dispose();
    });

    test('Web 自动播放会先静音并允许用户恢复声音', () async {
      final factory = _FakePlaybackControllerFactory();
      final viewModel = PlayerViewModel(
        items: [_video('1')],
        initialIndex: 0,
        controllerFactory: factory,
        useMutedWebAutoPlay: true,
      );

      await viewModel.initialize();

      expect(factory.controllers.single.volumeChanges, [0]);
      expect(factory.controllers.single.snapshot.isPlaying, isTrue);
      expect(viewModel.isMutedForAutoPlay, isTrue);

      await viewModel.enableSound();

      expect(factory.controllers.single.volumeChanges, [0, 1]);
      expect(viewModel.isMutedForAutoPlay, isFalse);
      viewModel.dispose();
    });

    test('播放器初始化超时会提供中文错误而不是无限等待', () async {
      final initializeGate = Completer<void>();
      final factory = _FakePlaybackControllerFactory(initializeGate: initializeGate);
      final viewModel = PlayerViewModel(
        items: [_video('1')],
        initialIndex: 0,
        controllerFactory: factory,
        initializationTimeout: const Duration(milliseconds: 5),
      );

      await viewModel.initialize();

      expect(viewModel.currentErrorMessage, '视频加载超时，请检查网络后重新加载');
      expect(viewModel.isAutoPlayPending, isFalse);
      expect(factory.controllers.single.wasDisposed, isTrue);
      viewModel.dispose();
    });

    test('初始化持续收到分片进度时会重置静默超时', () async {
      final initializeGate = Completer<void>();
      final factory = _FakePlaybackControllerFactory(initializeGate: initializeGate);
      final viewModel = PlayerViewModel(
        items: [_video('1')],
        initialIndex: 0,
        controllerFactory: factory,
        initializationTimeout: const Duration(milliseconds: 30),
      );

      final initialization = viewModel.initialize();
      await Future<void>.delayed(const Duration(milliseconds: 20));
      factory.controllers.single.reportLoadingProgress();
      await Future<void>.delayed(const Duration(milliseconds: 20));
      factory.controllers.single.reportLoadingProgress();
      await Future<void>.delayed(const Duration(milliseconds: 20));
      initializeGate.complete();
      await initialization;

      expect(viewModel.currentSnapshot.isInitialized, isTrue);
      expect(viewModel.currentErrorMessage, isNull);
      expect(factory.controllers.single.wasDisposed, isFalse);
      viewModel.dispose();
    });

    test('切页撞上后台预加载失败时会用新控制器重试', () async {
      final factory = _PreloadRetryFactory();
      final viewModel = PlayerViewModel(
        items: [_video('1'), _video('2')],
        initialIndex: 0,
        controllerFactory: factory,
      );

      await viewModel.initialize();
      await Future<void>.delayed(Duration.zero);
      expect(factory.secondVideoCreateCount, 1);

      final pageChange = viewModel.changePage(1);
      await Future<void>.delayed(Duration.zero);
      factory.firstPreloadGate.completeError(StateError('后台预加载超时'));
      await pageChange;

      expect(factory.secondVideoCreateCount, 2);
      expect(viewModel.currentSnapshot.isPlaying, isTrue);
      expect(viewModel.currentErrorMessage, isNull);
      viewModel.dispose();
    });

    test('自动播放调用完成前保持等待态，完成后自动清除', () async {
      final playGate = Completer<void>();
      final factory = _FakePlaybackControllerFactory(playGate: playGate);
      final viewModel = PlayerViewModel(
        items: [_video('1')],
        initialIndex: 0,
        controllerFactory: factory,
      );

      final initialization = viewModel.initialize();
      await Future<void>.delayed(Duration.zero);

      expect(viewModel.isAutoPlayPending, isTrue);
      expect(factory.controllers.single.snapshot.isPlaying, isFalse);

      playGate.complete();
      await initialization;

      expect(viewModel.isAutoPlayPending, isFalse);
      expect(factory.controllers.single.snapshot.isPlaying, isTrue);
      viewModel.dispose();
    });

    test('可配置播放器收到直连请求头与代理回退地址', () async {
      final factory = _ConfigurableFactory();
      final fallback = Uri.parse('https://service.test/content');
      final item = VideoItem(
        id: 'cloud',
        title: '云视频',
        coverUri: Uri.parse('https://service.test/thumb'),
        streamUri: Uri.parse('https://download.quark.cn/video.mp4'),
        httpHeaders: const {'Cookie': '__puus=temporary'},
        fallbackStreamUri: fallback,
      );
      final viewModel = PlayerViewModel(items: [item], initialIndex: 0, controllerFactory: factory);

      await viewModel.initialize();

      expect(factory.streamUri, item.streamUri);
      expect(factory.httpHeaders, item.httpHeaders);
      expect(factory.fallbackStreamUri, fallback);
      viewModel.dispose();
    });

    test('播放器创建前按需解析临时直连地址且同一条目只解析一次', () async {
      final factory = _ConfigurableFactory();
      final source = _video('lease');
      var resolveCount = 0;
      final resolved = VideoItem(
        id: source.id,
        title: source.title,
        coverUri: source.coverUri,
        streamUri: Uri.parse('https://download.quark.cn/video.mp4'),
        httpHeaders: const {'Cookie': '__puus=temporary'},
        fallbackStreamUri: source.streamUri,
      );
      final viewModel = PlayerViewModel(
        items: [source],
        initialIndex: 0,
        controllerFactory: factory,
        itemResolver: (index, item) async {
          resolveCount++;
          return resolved;
        },
      );

      expect(resolveCount, 0);
      await viewModel.initialize();

      expect(resolveCount, 1);
      expect(factory.streamUri, resolved.streamUri);
      expect(factory.httpHeaders, resolved.httpHeaders);
      expect(factory.fallbackStreamUri, source.streamUri);
      viewModel.dispose();
    });

    test('退出播放页或重试覆盖时，迟到的异步租约绝不创建过期控制器', () async {
      final exitGate = Completer<VideoItem>();
      final exitFactory = _FakePlaybackControllerFactory();
      final exitModel = PlayerViewModel(
        items: [_video('exit-1')],
        initialIndex: 0,
        controllerFactory: exitFactory,
        itemResolver: (_, _) => exitGate.future,
      );
      final initExit = exitModel.initialize();
      await exitModel.releaseForExit();
      exitGate.complete(_video('exit-1'));
      await initExit;
      expect(exitFactory.controllers, isEmpty);
      exitModel.dispose();

      final firstRetryGate = Completer<VideoItem>();
      final secondRetryGate = Completer<VideoItem>();
      var resolveCall = 0;
      final retryFactory = _ConfigurableFactory();
      final retryModel = PlayerViewModel(
        items: [_video('retry-1')],
        initialIndex: 0,
        controllerFactory: retryFactory,
        itemResolver: (_, item) {
          resolveCall += 1;
          return resolveCall == 1 ? firstRetryGate.future : secondRetryGate.future;
        },
      );
      final firstInit = retryModel.initialize();
      final secondInit = retryModel.retryCurrent();
      firstRetryGate.complete(
        VideoItem(
          id: 'retry-1',
          title: '旧租约',
          coverUri: Uri.parse('https://example.com/old.jpg'),
          streamUri: Uri.parse('https://download.quark.cn/old.mp4'),
        ),
      );
      await firstInit;
      expect(retryFactory.streamUri, isNull);

      secondRetryGate.complete(
        VideoItem(
          id: 'retry-1',
          title: '新租约',
          coverUri: Uri.parse('https://example.com/new.jpg'),
          streamUri: Uri.parse('https://download.quark.cn/new.mp4'),
        ),
      );
      await secondInit;
      expect(retryFactory.streamUri, Uri.parse('https://download.quark.cn/new.mp4'));
      retryModel.dispose();
    });

    test('快速切页后已作废的租约不入缓存，回到原页重新获取新租约', () async {
      final firstLeaseGate = Completer<VideoItem>();
      final resolveCounts = <int, int>{};
      final factory = _FakePlaybackControllerFactory();
      final viewModel = PlayerViewModel(
        items: [_video('0'), _video('1'), _video('2')],
        initialIndex: 0,
        controllerFactory: factory,
        itemResolver: (index, item) {
          resolveCounts[index] = (resolveCounts[index] ?? 0) + 1;
          if (index == 0 && resolveCounts[0] == 1) {
            return firstLeaseGate.future;
          }
          return Future<VideoItem>.value(item);
        },
      );

      final firstInit = viewModel.initialize();
      await viewModel.changePage(2);
      firstLeaseGate.complete(_video('0-stale'));
      await firstInit;

      // 再次回到第 0 页时，必须重新触发租约解析而不是复用已作废的旧租约。
      await viewModel.changePage(0);
      expect(resolveCounts[0], 2);
      viewModel.dispose();
    });

    test('华为独占视图切页并切回后，旧初始化超时不得污染新播放器状态', () async {
      final slowFirstInit = Completer<void>();
      var createCount = 0;
      final viewModel = PlayerViewModel(
        items: [_video('a'), _video('b')],
        initialIndex: 0,
        initializationTimeout: const Duration(milliseconds: 25),
        controllerFactory: _DynamicPlaybackFactory(() {
          createCount += 1;
          return _FakePlaybackController(
            playShouldFail: false,
            playGate: null,
            initializeGate: createCount == 1 ? slowFirstInit : null,
            usesExclusiveVideoView: true,
          );
        }),
      );

      final firstInit = viewModel.initialize();
      await Future<void>.delayed(Duration.zero);
      await viewModel.changePage(1);
      await viewModel.changePage(0);
      // 等待超过首实例超时时间，确认旧实例超时被取消/忽略，不覆盖新实例播放态。
      await Future<void>.delayed(const Duration(milliseconds: 45));
      await firstInit;

      expect(viewModel.currentErrorMessage, isNull);
      expect(viewModel.currentController, isNotNull);
      expect(viewModel.currentSnapshot.isPlaying, isTrue);
      viewModel.dispose();
    });

    test('反复切回同一视频共享失败初始化时仅最新激活请求重试，不卡在准备态', () async {
      final factory = _PreloadRetryFactory();
      final viewModel = PlayerViewModel(
        items: [_video('1'), _video('2')],
        initialIndex: 0,
        controllerFactory: factory,
      );

      await viewModel.initialize();
      await Future<void>.delayed(Duration.zero);

      final firstSwitch = viewModel.changePage(1);
      await Future<void>.delayed(Duration.zero);
      await viewModel.changePage(0);
      final secondSwitch = viewModel.changePage(1);
      await Future<void>.delayed(Duration.zero);

      factory.firstPreloadGate.completeError(StateError('预加载失败'));
      await Future.wait([firstSwitch, secondSwitch]);

      expect(factory.secondVideoCreateCount, 2);
      expect(viewModel.currentController, isNotNull);
      expect(viewModel.currentSnapshot.isPlaying, isTrue);
      expect(viewModel.currentErrorMessage, isNull);
      viewModel.dispose();
    });

    test('前台控制器初始化期间快速滑出邻域时立即释放旧实例', () async {
      final slowFirstInit = Completer<void>();
      final controllers = <_FakePlaybackController>[];
      final viewModel = PlayerViewModel(
        items: [_video('0'), _video('1'), _video('2')],
        initialIndex: 0,
        controllerFactory: _DynamicPlaybackFactory(() {
          final isFirst = controllers.isEmpty;
          final controller = _FakePlaybackController(
            playShouldFail: false,
            playGate: null,
            initializeGate: isFirst ? slowFirstInit : null,
          );
          controllers.add(controller);
          return controller;
        }),
      );

      final init0 = viewModel.initialize();
      await Future<void>.delayed(Duration.zero);
      await viewModel.changePage(2);
      await init0;

      expect(controllers.first.wasDisposed, isTrue);
      expect(viewModel.controllerAt(0), isNull);
      expect(viewModel.currentIndex, 2);
      expect(viewModel.currentSnapshot.isPlaying, isTrue);
      viewModel.dispose();
    });
  });
}

VideoItem _video(String id) {
  return VideoItem(
    id: id,
    title: '视频 $id',
    coverUri: Uri.parse('https://example.com/$id.jpg'),
    streamUri: Uri.parse('https://example.com/$id.mp4'),
  );
}

class _FakePlaybackControllerFactory implements PlaybackControllerFactory {
  _FakePlaybackControllerFactory({
    this.playShouldFail = false,
    this.playGate,
    this.initializeGate,
    this.usesExclusiveVideoView = false,
  });

  final bool playShouldFail;
  final Completer<void>? playGate;
  final Completer<void>? initializeGate;
  final bool usesExclusiveVideoView;
  final List<_FakePlaybackController> controllers = [];

  @override
  PlaybackController create(Uri streamUri) {
    final controller = _FakePlaybackController(
      playShouldFail: playShouldFail,
      playGate: playGate,
      initializeGate: initializeGate,
      usesExclusiveVideoView: usesExclusiveVideoView,
    );
    controllers.add(controller);
    return controller;
  }
}

class _PreloadRetryFactory implements PlaybackControllerFactory {
  final Completer<void> firstPreloadGate = Completer<void>();
  int secondVideoCreateCount = 0;

  @override
  PlaybackController create(Uri streamUri) {
    final isSecondVideo = streamUri.path.endsWith('/2.mp4');
    if (isSecondVideo) {
      secondVideoCreateCount++;
    }
    return _FakePlaybackController(
      playShouldFail: false,
      playGate: null,
      initializeGate: isSecondVideo && secondVideoCreateCount == 1 ? firstPreloadGate : null,
    );
  }
}

class _FakePlaybackController extends PlaybackController {
  _FakePlaybackController({
    required this.playShouldFail,
    required this.playGate,
    required this.initializeGate,
    this.usesExclusiveVideoView = false,
  });

  final bool playShouldFail;
  final Completer<void>? playGate;
  final Completer<void>? initializeGate;
  @override
  final bool usesExclusiveVideoView;
  int initializeCount = 0;
  int prepareMetadataCount = 0;
  int playCount = 0;
  int pauseCount = 0;
  Duration? lastSeek;
  final List<double> volumeChanges = [];
  Uri? posterUri;
  bool wasDisposed = false;
  bool wasReleased = false;
  int _loadingProgressRevision = 0;
  PlaybackSnapshot _snapshot = const PlaybackSnapshot.loading();

  @override
  PlaybackSnapshot get snapshot => _snapshot;

  @override
  int get loadingProgressRevision => _loadingProgressRevision;

  void reportLoadingProgress() {
    _loadingProgressRevision += 1;
    notifyListeners();
  }

  @override
  Widget buildVideo() => const ColoredBox(color: Colors.blue);

  @override
  void setPoster(Uri posterUri) {
    this.posterUri = posterUri;
  }

  @override
  void prepareMetadata() {
    prepareMetadataCount++;
  }

  void simulateAsyncError(String message) {
    _snapshot = PlaybackSnapshot(
      isInitialized: _snapshot.isInitialized,
      isPlaying: false,
      isBuffering: false,
      isCompleted: false,
      position: _snapshot.position,
      duration: _snapshot.duration,
      size: _snapshot.size,
      errorMessage: message,
    );
    notifyListeners();
  }

  @override
  Future<void> initialize() async {
    initializeCount++;
    await initializeGate?.future;
    _snapshot = const PlaybackSnapshot(
      isInitialized: true,
      isPlaying: false,
      isBuffering: false,
      isCompleted: false,
      position: Duration.zero,
      duration: Duration(minutes: 2),
      size: Size(1920, 1080),
    );
    notifyListeners();
  }

  @override
  Future<void> pause() async {
    pauseCount++;
    _snapshot = _copySnapshot(isPlaying: false);
    notifyListeners();
  }

  @override
  Future<void> play() async {
    playCount++;
    await playGate?.future;
    if (playShouldFail) {
      throw StateError('浏览器禁止自动播放');
    }
    _snapshot = _copySnapshot(isPlaying: true);
    notifyListeners();
  }

  @override
  Future<void> setVolume(double volume) async {
    volumeChanges.add(volume);
  }

  @override
  Future<void> seekTo(Duration position) async {
    lastSeek = position;
    _snapshot = _copySnapshot(position: position);
    notifyListeners();
  }

  @override
  void dispose() {
    wasDisposed = true;
    super.dispose();
  }

  @override
  Future<void> release() async {
    wasReleased = true;
    await super.release();
  }

  PlaybackSnapshot _copySnapshot({bool? isPlaying, Duration? position}) {
    return PlaybackSnapshot(
      isInitialized: _snapshot.isInitialized,
      isPlaying: isPlaying ?? _snapshot.isPlaying,
      isBuffering: _snapshot.isBuffering,
      isCompleted: _snapshot.isCompleted,
      position: position ?? _snapshot.position,
      duration: _snapshot.duration,
      size: _snapshot.size,
      errorMessage: _snapshot.errorMessage,
    );
  }
}

class _DynamicPlaybackFactory implements PlaybackControllerFactory {
  const _DynamicPlaybackFactory(this.createController);

  final PlaybackController Function() createController;

  @override
  PlaybackController create(Uri streamUri) => createController();
}

class _ConfigurableFactory implements ConfigurablePlaybackControllerFactory {
  Uri? streamUri;
  Map<String, String>? httpHeaders;
  Uri? fallbackStreamUri;

  @override
  PlaybackController create(Uri streamUri) {
    throw StateError('应调用可配置工厂');
  }

  @override
  PlaybackController createWithOptions(
    Uri streamUri, {
    Map<String, String> httpHeaders = const <String, String>{},
    int? sourceLengthBytes,
    Uri? fallbackStreamUri,
    Map<String, String> fallbackHttpHeaders = const <String, String>{},
  }) {
    this.streamUri = streamUri;
    this.httpHeaders = httpHeaders;
    this.fallbackStreamUri = fallbackStreamUri;
    return _FakePlaybackController(playShouldFail: false, playGate: null, initializeGate: null);
  }
}
