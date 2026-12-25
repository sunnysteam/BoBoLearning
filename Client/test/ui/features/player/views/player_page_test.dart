import 'dart:async';

import 'package:bobo_learning/domain/models/video_item.dart';
import 'package:bobo_learning/ui/core/app_liquid_glass.dart';
import 'package:bobo_learning/ui/core/app_theme.dart';
import 'package:bobo_learning/ui/core/immersive_viewer.dart';
import 'package:bobo_learning/ui/features/player/services/fullscreen_contract.dart';
import 'package:bobo_learning/ui/features/player/services/playback_controller.dart';
import 'package:bobo_learning/ui/features/player/view_models/player_view_model.dart';
import 'package:bobo_learning/ui/features/player/views/player_page.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:liquid_glass_widgets/liquid_glass_widgets.dart';

void main() {
  for (final useSystemBack in [false, true]) {
    testWidgets('${useSystemBack ? '系统返回' : '页面返回按钮'}会先撤下画面并等待原生控制器释放', (tester) async {
      final releaseGate = Completer<void>();
      final controller = _ControllablePlaybackController(releaseGate: releaseGate);
      final viewModel = PlayerViewModel(
        items: [_video('1', '视频')],
        initialIndex: 0,
        controllerFactory: _FixedPlaybackControllerFactory(controller),
      );
      await tester.pumpWidget(
        MaterialApp(
          theme: AppTheme.light,
          home: Builder(
            builder: (context) => Scaffold(
              body: TextButton(
                key: const Key('列表页入口'),
                onPressed: () => Navigator.of(context).push<void>(
                  MaterialPageRoute<void>(builder: (_) => PlayerPage(viewModel: viewModel)),
                ),
                child: const Text('进入播放'),
              ),
            ),
          ),
        ),
      );
      await tester.tap(find.byKey(const Key('列表页入口')));
      await tester.pumpAndSettle();
      expect(find.byKey(const Key('视频画面-1')), findsOneWidget);

      if (useSystemBack) {
        await tester.binding.handlePopRoute();
      } else {
        await tester.tap(find.byKey(const Key('返回首页按钮')));
      }
      await tester.pump();
      await tester.pump();

      expect(controller.releaseStarted, isTrue);
      expect(find.byKey(const Key('视频画面-1')), findsNothing);
      expect(find.byType(PlayerPage), findsOneWidget);

      releaseGate.complete();
      await tester.pump();
      await tester.pumpAndSettle();
      expect(find.byType(PlayerPage), findsNothing);
      expect(find.byKey(const Key('列表页入口')), findsOneWidget);
    });
  }

  testWidgets('桌面视频采用相册同款工具栏与限宽进度，文件名置于画面下方', (tester) async {
    tester.view.physicalSize = const Size(1912, 914);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);
    final viewModel = PlayerViewModel(
      items: [_video('1', 'VID_20260903_202114.mp4'), _video('2', '下一条.mp4')],
      initialIndex: 0,
      controllerFactory: _SequencePlaybackControllerFactory(),
    );
    await tester.pumpWidget(
      MaterialApp(
        theme: AppTheme.light,
        home: PlayerPage(viewModel: viewModel, title: '菠萝视频', desktopNavigationEnabled: true),
      ),
    );
    await tester.pumpAndSettle();

    expect(find.text('菠萝视频'), findsOneWidget);
    expect(find.byType(ViewerBackdrop), findsOneWidget);
    expect(find.byType(ViewerChrome), findsNWidgets(2));
    expect(find.byKey(const Key('视频顶部液态玻璃组')), findsOneWidget);
    expect(find.byKey(const Key('视频返回玻璃按钮')), findsOneWidget);
    expect(find.byKey(const Key('视频标题玻璃容器')), findsOneWidget);
    expect(find.byKey(const Key('视频序号玻璃容器')), findsOneWidget);
    expect(find.byType(GlassContainer), findsNWidgets(3));
    expect(tester.widget<Scaffold>(find.byType(Scaffold)).backgroundColor, AppColors.viewer);
    final picture = tester.getRect(find.byKey(const Key('视频画面-1')));
    final title = tester.getRect(find.byKey(const Key('视频文件名')));
    final progress = tester.getRect(find.byKey(const Key('视频进度条')));
    expect(picture.top, greaterThanOrEqualTo(80));
    expect(title.top, greaterThan(picture.bottom));
    expect(progress.width, lessThan(960));
    expect(tester.getRect(find.byKey(const Key('下一个视频按钮'))).right, lessThanOrEqualTo(1884));
    expect(tester.takeException(), isNull);
  });

  testWidgets('底部暂停与进度拖动不会穿透到画面或改变视频序号', (tester) async {
    final controller = _ControllablePlaybackController();
    final viewModel = PlayerViewModel(
      items: [_video('1', '视频')],
      initialIndex: 0,
      controllerFactory: _FixedPlaybackControllerFactory(controller),
    );
    await tester.pumpWidget(
      MaterialApp(
        theme: AppTheme.light,
        home: PlayerPage(viewModel: viewModel),
      ),
    );
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(const Key('底部播放按钮')));
    await tester.pumpAndSettle();
    expect(controller.snapshot.isPlaying, isFalse);
    expect(find.byKey(const Key('中央播放按钮')), findsOneWidget);
    await tester.tap(find.byKey(const Key('底部播放按钮')));
    await tester.pumpAndSettle();
    expect(controller.snapshot.isPlaying, isTrue);
    final progress = tester.getRect(find.byKey(const Key('视频进度条')));
    await tester.tapAt(Offset(progress.center.dx, progress.center.dy));
    await tester.pumpAndSettle();
    expect(controller.snapshot.position.inSeconds, closeTo(30, 3));
    expect(controller.snapshot.isPlaying, isTrue);
    expect(viewModel.currentIndex, 0);
  });

  testWidgets('播放时首次点击只唤出控制层，再次点击才暂停且暂停时常驻', (tester) async {
    final controller = _ControllablePlaybackController();
    final viewModel = PlayerViewModel(
      items: [_video('1', '视频')],
      initialIndex: 0,
      controllerFactory: _FixedPlaybackControllerFactory(controller),
    );
    await tester.pumpWidget(
      MaterialApp(
        theme: AppTheme.light,
        home: PlayerPage(viewModel: viewModel),
      ),
    );
    await tester.pumpAndSettle();
    await tester.pump(const Duration(seconds: 4));
    await tester.pump(const Duration(milliseconds: 250));

    expect(_topControlsOpacity(tester), 0);
    expect(_mediaActionsOpacity(tester), 0);
    expect(_mediaActionsIgnorePointer(tester), isTrue);
    expect(controller.snapshot.isPlaying, isTrue);
    final picture = tester.getRect(find.byKey(const Key('视频画面-1')));

    await tester.tapAt(picture.center);
    await tester.pump();

    expect(_topControlsOpacity(tester), 1);
    expect(_mediaActionsOpacity(tester), 1);
    expect(_mediaActionsIgnorePointer(tester), isFalse);
    expect(controller.snapshot.isPlaying, isTrue);

    await tester.tapAt(picture.center);
    await tester.pumpAndSettle();

    expect(controller.snapshot.isPlaying, isFalse);
    expect(_topControlsOpacity(tester), 1);
    expect(find.text('点击画面继续播放'), findsOneWidget);

    await tester.pump(const Duration(seconds: 4));
    await tester.pump(const Duration(milliseconds: 250));

    expect(controller.snapshot.isPlaying, isFalse);
    expect(_topControlsOpacity(tester), 1);
  });

  for (final size in [const Size(320, 568), const Size(390, 844), const Size(844, 390)]) {
    testWidgets('长文件名与大字体在 $size 下不溢出且视频不裁切', (tester) async {
      tester.view.physicalSize = size;
      tester.view.devicePixelRatio = 1;
      addTearDown(tester.view.resetPhysicalSize);
      addTearDown(tester.view.resetDevicePixelRatio);
      final controller = _ControllablePlaybackController(videoSize: const Size(1080, 1920));
      final viewModel = PlayerViewModel(
        items: [_video('1', 'VID_20260903_这是非常长的视频文件名称用于窄屏检查.mp4')],
        initialIndex: 0,
        useMutedWebAutoPlay: true,
        controllerFactory: _FixedPlaybackControllerFactory(controller),
      );
      await tester.pumpWidget(
        MaterialApp(
          theme: AppTheme.light,
          builder: (context, child) => MediaQuery(
            data: MediaQuery.of(context).copyWith(textScaler: const TextScaler.linear(1.8)),
            child: child!,
          ),
          home: PlayerPage(viewModel: viewModel, title: '菠萝视频'),
        ),
      );
      await tester.pumpAndSettle();
      final picture = tester.getRect(find.byKey(const Key('视频画面-1')));
      expect(picture.width / picture.height, closeTo(1080 / 1920, 0.001));
      expect(picture.height, greaterThan(0));
      expect(
        tester.getRect(find.byKey(const Key('视频文件名'))).top,
        greaterThanOrEqualTo(picture.bottom),
      );
      expect(find.byKey(const Key('开启声音按钮')), findsOneWidget);
      expect(tester.takeException(), isNull);
    });
  }

  testWidgets('静音入口在播放控件淡出后仍可见，点击开启声音不中断播放', (tester) async {
    final controller = _ControllablePlaybackController();
    final viewModel = PlayerViewModel(
      items: [_video('1', '视频')],
      initialIndex: 0,
      useMutedWebAutoPlay: true,
      controllerFactory: _FixedPlaybackControllerFactory(controller),
    );
    await tester.pumpWidget(
      MaterialApp(
        theme: AppTheme.light,
        home: PlayerPage(viewModel: viewModel),
      ),
    );
    await tester.pumpAndSettle();
    await tester.pump(const Duration(seconds: 4));
    await tester.pump(const Duration(milliseconds: 250));
    expect(_topControlsOpacity(tester), 0);
    final opacity = find.ancestor(
      of: find.byKey(const Key('开启声音按钮')),
      matching: find.byType(AnimatedOpacity),
    );
    expect(tester.widget<AnimatedOpacity>(opacity).opacity, 1);
    await tester.tap(find.byKey(const Key('开启声音按钮')));
    await tester.pumpAndSettle();
    expect(controller.snapshot.isPlaying, isTrue);
    expect(controller.volumeChanges, [0, 1]);
  });

  testWidgets('播放错误保留返回与重试入口且不出现缓冲遮罩', (tester) async {
    final controller = _ControllablePlaybackController();
    final viewModel = PlayerViewModel(
      items: [_video('1', '视频')],
      initialIndex: 0,
      controllerFactory: _FixedPlaybackControllerFactory(controller),
    );
    await tester.pumpWidget(
      MaterialApp(
        theme: AppTheme.light,
        home: PlayerPage(viewModel: viewModel),
      ),
    );
    await tester.pumpAndSettle();
    controller.fail();
    await tester.pumpAndSettle();
    expect(find.text('视频加载失败，请重试'), findsOneWidget);
    expect(find.byKey(const Key('视频错误重试按钮')), findsOneWidget);
    expect(find.byType(CircularProgressIndicator), findsNothing);
    expect(_topControlsOpacity(tester), 1);
    expect(tester.widget<IconButton>(find.byKey(const Key('底部播放按钮'))).onPressed, isNull);
  });

  testWidgets('播放完成后重新显示返回按钮和进度控制层', (tester) async {
    final controller = _ControllablePlaybackController();
    final viewModel = PlayerViewModel(
      items: [
        VideoItem(
          id: '1',
          title: '认识花朵',
          coverUri: Uri.parse('https://invalid.example/cover.png'),
          streamUri: Uri.parse('https://invalid.example/video.mp4'),
        ),
      ],
      initialIndex: 0,
      controllerFactory: _FixedPlaybackControllerFactory(controller),
    );

    await tester.pumpWidget(
      MaterialApp(
        theme: AppTheme.light,
        home: PlayerPage(viewModel: viewModel),
      ),
    );
    await tester.pump();
    await tester.pump(const Duration(seconds: 4));

    expect(_topControlsOpacity(tester), 0);

    controller.complete();
    await tester.pump();

    expect(_topControlsOpacity(tester), 1);
    expect(find.byKey(const Key('中央播放按钮')), findsOneWidget);
  });

  testWidgets('结束与缓冲事件同时到达时只显示重播入口', (tester) async {
    final controller = _ControllablePlaybackController();
    final viewModel = PlayerViewModel(
      items: [_video('1', '认识花朵')],
      initialIndex: 0,
      controllerFactory: _FixedPlaybackControllerFactory(controller),
    );

    await tester.pumpWidget(
      MaterialApp(
        theme: AppTheme.light,
        home: PlayerPage(viewModel: viewModel),
      ),
    );
    await tester.pumpAndSettle();

    controller.setBuffering(true);
    controller.complete();
    await tester.pump();

    expect(find.byKey(const ValueKey('中央反馈-重播')), findsOneWidget);
    expect(find.byKey(const Key('中央播放按钮')), findsOneWidget);
    expect(find.byType(CircularProgressIndicator), findsNothing);
    expect(find.text('正在缓冲，请稍候'), findsNothing);
  });

  testWidgets('播放完成会自动播放下一条，最后一条结束后停留且不循环', (tester) async {
    final factory = _SequencePlaybackControllerFactory();
    final viewModel = PlayerViewModel(
      items: [_video('1', '认识花朵'), _video('2', '观察自然')],
      initialIndex: 0,
      controllerFactory: factory,
    );

    await tester.pumpWidget(
      MaterialApp(
        theme: AppTheme.light,
        home: PlayerPage(viewModel: viewModel),
      ),
    );
    await tester.pumpAndSettle();

    factory.controllers[0].complete();
    await tester.pumpAndSettle();

    expect(viewModel.currentIndex, 1);
    expect(factory.controllers[0].snapshot.isPlaying, isFalse);
    expect(factory.controllers[1].snapshot.isPlaying, isTrue);
    expect(find.text('观察自然'), findsOneWidget);

    factory.controllers[1].complete();
    await tester.pumpAndSettle();

    expect(viewModel.currentIndex, 1);
    expect(find.byKey(const Key('中央播放按钮')), findsOneWidget);
  });

  testWidgets('全屏按钮进入沉浸布局，外部退出后恢复普通布局', (tester) async {
    tester.view.physicalSize = const Size(390, 844);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);
    final playbackController = _ControllablePlaybackController(videoSize: const Size(1080, 1920));
    final fullscreenController = _FakeFullscreenController();
    addTearDown(fullscreenController.dispose);
    final viewModel = PlayerViewModel(
      items: [_video('1', '认识花朵')],
      initialIndex: 0,
      controllerFactory: _FixedPlaybackControllerFactory(playbackController),
    );

    await tester.pumpWidget(
      MaterialApp(
        theme: AppTheme.light,
        home: PlayerPage(viewModel: viewModel, fullscreenController: fullscreenController),
      ),
    );
    await tester.pumpAndSettle();
    final normalHeight = tester.getSize(find.byKey(const Key('视频画面-1'))).height;

    await tester.tap(find.byKey(const Key('全屏播放按钮')));
    await tester.pumpAndSettle();

    expect(fullscreenController.isFullscreen, isTrue);
    expect(tester.widget<IconButton>(find.byKey(const Key('全屏播放按钮'))).tooltip, '退出全屏');
    expect(tester.getSize(find.byKey(const Key('视频画面-1'))).height, greaterThan(normalHeight));
    expect(tester.widget<Scaffold>(find.byType(Scaffold)).backgroundColor, Colors.black);
    expect(find.byKey(const Key('全屏纯黑背景')), findsOneWidget);
    expect(find.byType(ViewerBackdrop), findsNothing);
    expect(find.byKey(const ValueKey('视频顶部玻璃-全屏')), findsOneWidget);
    expect(
      tester.getSize(find.byKey(const Key('视频序号玻璃容器'))).height,
      tester.getSize(find.byKey(const Key('视频标题玻璃容器'))).height,
    );
    expect(
      tester.widget<AdaptiveLiquidGlassLayer>(find.byKey(const Key('视频顶部液态玻璃组'))).quality,
      AppLiquidGlass.videoQuality,
    );
    expect(
      tester
          .widget<AdaptiveLiquidGlassLayer>(find.byKey(const Key('视频顶部液态玻璃组')))
          .platformViewBackdrop,
      isFalse,
    );
    expect(
      tester
          .widget<ClipRRect>(
            find
                .descendant(of: find.byKey(const Key('视频画面-1')), matching: find.byType(ClipRRect))
                .first,
          )
          .borderRadius,
      BorderRadius.zero,
    );

    await fullscreenController.exit();
    await tester.pumpAndSettle();

    expect(tester.widget<IconButton>(find.byKey(const Key('全屏播放按钮'))).tooltip, '全屏播放');
    expect(tester.getSize(find.byKey(const Key('视频画面-1'))).height, normalHeight);
    expect(tester.widget<Scaffold>(find.byType(Scaffold)).backgroundColor, AppColors.viewer);
    expect(find.byType(ViewerBackdrop), findsOneWidget);
    expect(find.byKey(const ValueKey('视频顶部玻璃-普通')), findsOneWidget);
    expect(
      tester.widget<AdaptiveLiquidGlassLayer>(find.byKey(const Key('视频顶部液态玻璃组'))).quality,
      AppLiquidGlass.videoQuality,
    );
  });

  testWidgets('向上滑动会按顺序切换并播放下一个视频', (tester) async {
    final factory = _SequencePlaybackControllerFactory();
    final viewModel = PlayerViewModel(
      items: [_video('1', '认识花朵'), _video('2', '观察自然')],
      initialIndex: 0,
      controllerFactory: factory,
    );

    await tester.pumpWidget(
      MaterialApp(
        theme: AppTheme.light,
        home: PlayerPage(viewModel: viewModel),
      ),
    );
    await tester.pump();
    expect(find.text('认识花朵'), findsOneWidget);

    await tester.drag(find.byKey(const Key('纵向视频列表')), const Offset(0, -520));
    await tester.pumpAndSettle();

    expect(find.text('观察自然'), findsOneWidget);
    expect(viewModel.currentIndex, 1);
    expect(factory.controllers[0].snapshot.isPlaying, isFalse);
    expect(factory.controllers[1].snapshot.isPlaying, isTrue);
  });

  testWidgets('首次进入和上下切换的自动播放等待期间不显示播放按钮', (tester) async {
    final firstPlayGate = Completer<void>();
    final secondPlayGate = Completer<void>();
    final firstPauseGate = Completer<void>();
    final factory = _SequencePlaybackControllerFactory(
      playGates: [firstPlayGate, secondPlayGate],
      pauseGates: [firstPauseGate, null],
    );
    final viewModel = PlayerViewModel(
      items: [_video('1', '认识花朵'), _video('2', '观察自然')],
      initialIndex: 0,
      controllerFactory: factory,
    );

    await tester.pumpWidget(
      MaterialApp(
        theme: AppTheme.light,
        home: PlayerPage(viewModel: viewModel),
      ),
    );
    await tester.pump();

    expect(viewModel.isAutoPlayPending, isTrue);
    expect(find.byKey(const Key('中央播放按钮')), findsNothing);

    firstPlayGate.complete();
    await tester.pump();
    await tester.pump();

    expect(viewModel.isAutoPlayPending, isFalse);
    expect(factory.controllers[0].snapshot.isPlaying, isTrue);
    expect(find.byKey(const Key('中央播放按钮')), findsNothing);

    await tester.drag(find.byKey(const Key('纵向视频列表')), const Offset(0, -520));
    await tester.pump(const Duration(milliseconds: 600));

    expect(viewModel.currentIndex, 1);
    expect(viewModel.isAutoPlayPending, isTrue);
    expect(find.byKey(const Key('中央播放按钮')), findsNothing);

    firstPauseGate.complete();
    await tester.pump();

    expect(viewModel.isAutoPlayPending, isTrue);
    expect(find.byKey(const Key('中央播放按钮')), findsNothing);

    secondPlayGate.complete();
    await tester.pumpAndSettle();

    expect(viewModel.isAutoPlayPending, isFalse);
    expect(factory.controllers[1].snapshot.isPlaying, isTrue);
    expect(find.byKey(const Key('中央播放按钮')), findsNothing);
  });

  testWidgets('大屏 Web 左右按钮会按照前后视频边界显示并切换', (tester) async {
    tester.view.physicalSize = const Size(1400, 900);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);
    final factory = _SequencePlaybackControllerFactory();
    final viewModel = PlayerViewModel(
      items: [_video('1', '第一条'), _video('2', '第二条'), _video('3', '第三条')],
      initialIndex: 0,
      controllerFactory: factory,
    );

    await tester.pumpWidget(
      MaterialApp(
        theme: AppTheme.light,
        home: PlayerPage(viewModel: viewModel, desktopNavigationEnabled: true),
      ),
    );
    await tester.pumpAndSettle();

    expect(find.byKey(const Key('上一个视频按钮')), findsNothing);
    expect(find.byKey(const Key('下一个视频按钮')), findsOneWidget);

    await tester.tap(find.byKey(const Key('下一个视频按钮')));
    await tester.pumpAndSettle();

    expect(viewModel.currentIndex, 1);
    expect(find.byKey(const Key('上一个视频按钮')), findsOneWidget);
    expect(find.byKey(const Key('下一个视频按钮')), findsOneWidget);

    await tester.tap(find.byKey(const Key('下一个视频按钮')));
    await tester.pumpAndSettle();

    expect(viewModel.currentIndex, 2);
    expect(find.byKey(const Key('上一个视频按钮')), findsOneWidget);
    expect(find.byKey(const Key('下一个视频按钮')), findsNothing);
  });

  testWidgets('手机宽度不显示大屏左右切换按钮', (tester) async {
    tester.view.physicalSize = const Size(390, 844);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);
    final viewModel = PlayerViewModel(
      items: [_video('1', '第一条'), _video('2', '第二条')],
      initialIndex: 0,
      controllerFactory: _SequencePlaybackControllerFactory(),
    );

    await tester.pumpWidget(
      MaterialApp(
        theme: AppTheme.light,
        home: PlayerPage(viewModel: viewModel, desktopNavigationEnabled: true),
      ),
    );
    await tester.pumpAndSettle();

    expect(find.byKey(const Key('上一个视频按钮')), findsNothing);
    expect(find.byKey(const Key('下一个视频按钮')), findsNothing);
  });

  testWidgets('连续缓冲八秒后显示慢网络提示和重新加载入口', (tester) async {
    final controller = _ControllablePlaybackController();
    final viewModel = PlayerViewModel(
      items: [_video('1', '认识花朵')],
      initialIndex: 0,
      controllerFactory: _FixedPlaybackControllerFactory(controller),
    );

    await tester.pumpWidget(
      MaterialApp(
        theme: AppTheme.light,
        home: PlayerPage(viewModel: viewModel),
      ),
    );
    await tester.pumpAndSettle();
    controller.setBuffering(true);
    await tester.pump();

    expect(find.text('正在缓冲，请稍候'), findsOneWidget);
    expect(find.byKey(const Key('缓冲重新加载按钮')), findsNothing);

    await tester.pump(const Duration(seconds: 8));

    expect(find.text('网络有点慢，仍在努力加载'), findsOneWidget);
    expect(find.byKey(const Key('缓冲重新加载按钮')), findsOneWidget);
  });

  testWidgets('Web 静音自动播放后显示开启声音入口', (tester) async {
    final controller = _ControllablePlaybackController();
    final viewModel = PlayerViewModel(
      items: [_video('1', '认识花朵')],
      initialIndex: 0,
      controllerFactory: _FixedPlaybackControllerFactory(controller),
      useMutedWebAutoPlay: true,
    );

    await tester.pumpWidget(
      MaterialApp(
        theme: AppTheme.light,
        home: PlayerPage(viewModel: viewModel),
      ),
    );
    await tester.pumpAndSettle();

    expect(find.byKey(const Key('开启声音按钮')), findsOneWidget);
    await tester.tap(find.byKey(const Key('开启声音按钮')));
    await tester.pump();

    expect(find.byKey(const Key('开启声音按钮')), findsNothing);
    expect(controller.volumeChanges, [0, 1]);
  });

  testWidgets('播放进度高频推进时不会重复调用 buildVideo 重建视频容器', (tester) async {
    final controller = _ControllablePlaybackController();
    final viewModel = PlayerViewModel(
      items: [_video('1', '认识花朵')],
      initialIndex: 0,
      controllerFactory: _FixedPlaybackControllerFactory(controller),
    );

    await tester.pumpWidget(
      MaterialApp(
        theme: AppTheme.light,
        home: PlayerPage(viewModel: viewModel),
      ),
    );
    await tester.pumpAndSettle();
    final buildsAfterInit = controller.buildVideoCount;

    for (var second = 1; second <= 10; second += 1) {
      await controller.seekTo(Duration(seconds: second));
      await tester.pump();
    }

    expect(controller.buildVideoCount, buildsAfterInit);
  });

  testWidgets('暂停态直接进入错误态时隐藏中央播放按钮', (tester) async {
    final controller = _ControllablePlaybackController();
    final viewModel = PlayerViewModel(
      items: [_video('1', '认识花朵')],
      initialIndex: 0,
      controllerFactory: _FixedPlaybackControllerFactory(controller),
    );

    await tester.pumpWidget(
      MaterialApp(
        theme: AppTheme.light,
        home: PlayerPage(viewModel: viewModel),
      ),
    );
    await tester.pumpAndSettle();
    await controller.pause();
    await tester.pump();
    expect(find.byKey(const Key('中央播放按钮')), findsOneWidget);

    controller.fail();
    await tester.pump();
    expect(find.byKey(const Key('中央播放按钮')), findsNothing);
    expect(find.byKey(const Key('视频错误重试按钮')), findsOneWidget);
  });

  testWidgets('初始化超时移除控制器后展示超时错误与重新加载按钮，不卡在准备态', (tester) async {
    final neverInit = Completer<void>();
    final controller = _ControllablePlaybackController(initializeGate: neverInit);
    final viewModel = PlayerViewModel(
      items: [_video('1', '超时的视频')],
      initialIndex: 0,
      initializationTimeout: const Duration(milliseconds: 20),
      controllerFactory: _FixedPlaybackControllerFactory(controller),
    );

    await tester.pumpWidget(
      MaterialApp(
        theme: AppTheme.light,
        home: PlayerPage(viewModel: viewModel),
      ),
    );
    await tester.pump(const Duration(milliseconds: 50));

    expect(viewModel.currentController, isNull);
    expect(find.text('正在准备视频…'), findsNothing);
    expect(find.text('视频加载超时，请检查网络后重新加载'), findsOneWidget);
    expect(find.byKey(const Key('视频错误重试按钮')), findsOneWidget);
  });
}

double _mediaActionsOpacity(WidgetTester tester) =>
    tester.widget<AnimatedOpacity>(find.byKey(const Key('详情悬浮操作显隐'))).opacity;

bool _mediaActionsIgnorePointer(WidgetTester tester) =>
    tester.widget<IgnorePointer>(find.byKey(const Key('详情悬浮操作命中控制'))).ignoring;

VideoItem _video(String id, String title) {
  return VideoItem(
    id: id,
    title: title,
    coverUri: Uri.parse('https://invalid.example/$id.png'),
    streamUri: Uri.parse('https://invalid.example/$id.mp4'),
  );
}

double _topControlsOpacity(WidgetTester tester) {
  final opacityFinder = find.ancestor(
    of: find.byKey(const Key('返回首页按钮')),
    matching: find.byType(AnimatedOpacity),
  );
  return tester.widget<AnimatedOpacity>(opacityFinder).opacity;
}

class _FixedPlaybackControllerFactory implements PlaybackControllerFactory {
  const _FixedPlaybackControllerFactory(this.controller);

  final PlaybackController controller;

  @override
  PlaybackController create(Uri streamUri) => controller;
}

class _SequencePlaybackControllerFactory implements PlaybackControllerFactory {
  _SequencePlaybackControllerFactory({this.playGates = const [], this.pauseGates = const []});

  final List<Completer<void>?> playGates;
  final List<Completer<void>?> pauseGates;
  final List<_ControllablePlaybackController> controllers = [];

  @override
  PlaybackController create(Uri streamUri) {
    final index = controllers.length;
    final controller = _ControllablePlaybackController(
      playGate: index < playGates.length ? playGates[index] : null,
      pauseGate: index < pauseGates.length ? pauseGates[index] : null,
    );
    controllers.add(controller);
    return controller;
  }
}

class _ControllablePlaybackController extends PlaybackController {
  _ControllablePlaybackController({
    this.initializeGate,
    this.playGate,
    this.pauseGate,
    this.releaseGate,
    this.videoSize = const Size(1920, 1080),
  });

  final Completer<void>? initializeGate;
  final Completer<void>? playGate;
  final Completer<void>? pauseGate;
  final Completer<void>? releaseGate;
  final Size videoSize;
  PlaybackSnapshot _snapshot = const PlaybackSnapshot.loading();
  final List<double> volumeChanges = [];
  bool releaseStarted = false;
  int buildVideoCount = 0;

  @override
  PlaybackSnapshot get snapshot => _snapshot;

  @override
  Widget buildVideo() {
    buildVideoCount += 1;
    return const ColoredBox(color: Colors.black);
  }

  void complete() {
    _snapshot = _copySnapshot(isPlaying: false, isCompleted: true);
    notifyListeners();
  }

  void setBuffering(bool isBuffering) {
    _snapshot = _copySnapshot(isBuffering: isBuffering);
    notifyListeners();
  }

  void fail() {
    _snapshot = PlaybackSnapshot(
      isInitialized: true,
      isPlaying: false,
      isBuffering: false,
      isCompleted: false,
      position: _snapshot.position,
      duration: _snapshot.duration,
      size: videoSize,
      errorMessage: '视频加载失败，请重试',
    );
    notifyListeners();
  }

  @override
  Future<void> initialize() async {
    await initializeGate?.future;
    _snapshot = PlaybackSnapshot(
      isInitialized: true,
      isPlaying: false,
      isBuffering: false,
      isCompleted: false,
      position: Duration.zero,
      duration: const Duration(minutes: 1),
      size: videoSize,
    );
    notifyListeners();
  }

  @override
  Future<void> pause() async {
    _snapshot = _copySnapshot(isPlaying: false);
    notifyListeners();
    await pauseGate?.future;
  }

  @override
  Future<void> play() async {
    await playGate?.future;
    _snapshot = _copySnapshot(isPlaying: true, isCompleted: false);
    notifyListeners();
  }

  @override
  Future<void> setVolume(double volume) async {
    volumeChanges.add(volume);
  }

  @override
  Future<void> seekTo(Duration position) async {
    _snapshot = _copySnapshot(position: position);
    notifyListeners();
  }

  @override
  Future<void> release() async {
    releaseStarted = true;
    await releaseGate?.future;
    await super.release();
  }

  PlaybackSnapshot _copySnapshot({
    bool? isPlaying,
    bool? isBuffering,
    bool? isCompleted,
    Duration? position,
  }) {
    return PlaybackSnapshot(
      isInitialized: _snapshot.isInitialized,
      isPlaying: isPlaying ?? _snapshot.isPlaying,
      isBuffering: isBuffering ?? _snapshot.isBuffering,
      isCompleted: isCompleted ?? _snapshot.isCompleted,
      position: position ?? _snapshot.position,
      duration: _snapshot.duration,
      size: _snapshot.size,
      errorMessage: _snapshot.errorMessage,
    );
  }
}

class _FakeFullscreenController extends FullscreenController {
  bool _isFullscreen = false;

  @override
  bool get isFullscreen => _isFullscreen;

  @override
  Future<void> enter() async {
    _isFullscreen = true;
    notifyListeners();
  }

  @override
  Future<void> exit() async {
    _isFullscreen = false;
    notifyListeners();
  }
}
