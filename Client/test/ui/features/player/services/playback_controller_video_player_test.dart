import 'dart:async';

import 'package:bobo_learning/ui/features/player/services/playback_controller_video_player.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:video_player/video_player.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  const channel = MethodChannel('bobo_learning/playback_compatibility');

  tearDown(() {
    debugDefaultTargetPlatformOverride = null;
    VideoPlayerPlaybackController.resetPlatformVideoViewCache();
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger.setMockMethodCallHandler(
      channel,
      null,
    );
  });

  test('普通 Android 延迟单次创建，直连全失败回退 134 代理时恢复 TextureView 首选', () async {
    debugDefaultTargetPlatformOverride = TargetPlatform.android;
    VideoPlayerPlaybackController.resetPlatformVideoViewCache();
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger.setMockMethodCallHandler(
      channel,
      (call) async => false,
    );

    final created = <({Uri uri, Map<String, String> headers, VideoViewType viewType})>[];
    final primary = Uri.parse('https://cdn.example/video.mp4');
    final fallback = Uri.parse('https://origin.example/api/v1/cloud/media/1/content');

    final controller = VideoPlayerPlaybackController(
      primary,
      fallbackStreamUri: fallback,
      fallbackHttpHeaders: const {'Authorization': 'Bearer token'},
      controllerBuilder: (uri, headers, viewType) {
        created.add((uri: uri, headers: headers, viewType: viewType));
        // 模拟直连完全不可用；134 代理在 TextureView 下可正常播放，但 PlatformView 不可用。
        final shouldFail = uri == primary || viewType == VideoViewType.platformView;
        return _StubVideoPlayerController(shouldFailInitialize: shouldFail);
      },
    );

    // 构造阶段零创建。
    expect(created, isEmpty);

    await controller.initialize();

    expect(created.map((e) => (e.uri, e.viewType)).toList(), [
      (primary, VideoViewType.textureView),
      (primary, VideoViewType.platformView),
      (fallback, VideoViewType.textureView),
    ]);
    expect(created.last.headers, const {'Authorization': 'Bearer token'});
    expect(controller.usesExclusiveVideoView, isFalse);
    expect(controller.snapshot.isInitialized, isTrue);

    await controller.release();
  });

  test('华为或荣耀机型缓存 PlatformView 判定，首次仅创建一次且回退 134 保持 PlatformView', () async {
    debugDefaultTargetPlatformOverride = TargetPlatform.android;
    VideoPlayerPlaybackController.resetPlatformVideoViewCache();
    var channelCalls = 0;
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger.setMockMethodCallHandler(
      channel,
      (call) async {
        channelCalls += 1;
        return true;
      },
    );

    final created = <({Uri uri, VideoViewType viewType})>[];
    final primary = Uri.parse('https://cdn.example/huawei.mp4');
    final fallback = Uri.parse('https://origin.example/api/v1/cloud/media/2/content');

    final first = VideoPlayerPlaybackController(
      primary,
      fallbackStreamUri: fallback,
      controllerBuilder: (uri, headers, viewType) {
        created.add((uri: uri, viewType: viewType));
        return _StubVideoPlayerController(shouldFailInitialize: uri == primary);
      },
    );
    await first.initialize();
    expect(created, [
      (uri: primary, viewType: VideoViewType.platformView),
      (uri: fallback, viewType: VideoViewType.platformView),
    ]);
    expect(first.usesExclusiveVideoView, isTrue);
    expect(channelCalls, 1);
    await first.release();

    // 第二次播放直接复用静态缓存，不再重复跨平台调用 MethodChannel。
    created.clear();
    final second = VideoPlayerPlaybackController(
      fallback,
      controllerBuilder: (uri, headers, viewType) {
        created.add((uri: uri, viewType: viewType));
        return _StubVideoPlayerController(shouldFailInitialize: false);
      },
    );
    expect(second.usesExclusiveVideoView, isTrue);
    await second.initialize();
    expect(created, [(uri: fallback, viewType: VideoViewType.platformView)]);
    expect(channelCalls, 1);
    await second.release();
  });
}

class _StubVideoPlayerController extends ValueNotifier<VideoPlayerValue>
    implements VideoPlayerController {
  _StubVideoPlayerController({required this.shouldFailInitialize})
    : super(const VideoPlayerValue.uninitialized());

  final bool shouldFailInitialize;
  bool disposed = false;

  @override
  Future<void> initialize() async {
    if (shouldFailInitialize) {
      throw StateError('模拟初始化失败');
    }
    value = const VideoPlayerValue(
      duration: Duration(seconds: 30),
      size: Size(1280, 720),
      isInitialized: true,
    );
  }

  @override
  Future<void> setLooping(bool looping) async {}

  @override
  Future<void> dispose() async {
    disposed = true;
    super.dispose();
  }

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}
