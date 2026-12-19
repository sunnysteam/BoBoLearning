import 'dart:async';

import 'package:bobo_learning/domain/models/cloud_media_item.dart';
import 'package:bobo_learning/domain/repositories/cloud_media_repository.dart';
import 'package:bobo_learning/ui/core/app_liquid_glass.dart';
import 'package:bobo_learning/ui/core/app_theme.dart';
import 'package:bobo_learning/ui/core/media_engagement_summary.dart';
import 'package:bobo_learning/ui/features/cloud/view_models/cloud_media_view_model.dart';
import 'package:bobo_learning/ui/features/cloud/views/cloud_media_page.dart';
import 'package:bobo_learning/ui/features/player/services/playback_controller.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:liquid_glass_widgets/liquid_glass_widgets.dart';

void main() {
  testWidgets('云端加载文案不暴露具体网盘品牌', (tester) async {
    final viewModel = CloudMediaViewModel(
      repository: _PendingRepository(),
      kind: CloudMediaKind.video,
    );

    await tester.pumpWidget(
      MaterialApp(
        theme: AppTheme.light,
        home: CloudVideoPage(
          viewModel: viewModel,
          playbackControllerFactory: const VideoPlayerControllerFactory(),
        ),
      ),
    );
    await tester.pump();

    expect(find.text('正在从网盘取回内容…'), findsOneWidget);
    expect(find.textContaining('百度'), findsNothing);
    viewModel.dispose();
  });

  testWidgets('菠萝相册显示网盘图片并可进入大图页', (tester) async {
    final item = CloudMediaItem(
      id: '123',
      fileName: '快乐时光.jpg',
      kind: CloudMediaKind.photo,
      sizeBytes: 10,
      modifiedAt: 20,
      favoriteCount: 7,
      commentCount: 3,
      thumbnailUri: Uri.parse('https://example.invalid/thumb'),
      contentUri: Uri.parse('https://example.invalid/content'),
      directContentUri: Uri.parse('https://example.invalid/direct'),
    );
    final viewModel = CloudMediaViewModel(
      repository: _PhotoRepository(item),
      kind: CloudMediaKind.photo,
    );

    await tester.pumpWidget(
      MaterialApp(
        theme: AppTheme.light,
        home: CloudAlbumPage(viewModel: viewModel),
      ),
    );
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 100));

    expect(find.byKey(const Key('菠萝相册子页面')), findsOneWidget);
    expect(find.text('快乐时光.jpg'), findsNothing);
    expect(find.byKey(const Key('媒体互动数据')), findsOneWidget);
    expect(find.text('收藏'), findsOneWidget);
    expect(find.text('评论'), findsOneWidget);
    expect(find.byTooltip('收藏 7'), findsOneWidget);
    expect(find.byTooltip('评论 3'), findsOneWidget);
    expect(tester.getSize(find.byKey(const Key('媒体互动数据'))).height, 24);
    expect(
      tester.getCenter(find.byKey(const Key('收藏图标'))).dy,
      closeTo(tester.getCenter(find.byKey(const Key('评论图标'))).dy, 0.1),
    );
    expect(find.text('1 项 · 文件名倒序'), findsOneWidget);

    await tester.tap(find.byKey(const Key('相册图片-123')));
    await tester.pumpAndSettle();
    expect(find.byKey(const Key('相册大图页')), findsOneWidget);

    viewModel.dispose();
  });

  testWidgets('云端列表滚动后返回标题栏保持常驻并拆成三个玻璃组件', (tester) async {
    tester.view.physicalSize = const Size(390, 844);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);
    final items = List<CloudMediaItem>.generate(
      20,
      (index) => CloudMediaItem(
        id: '$index',
        fileName: '视频$index.mp4',
        kind: CloudMediaKind.video,
        sizeBytes: 10,
        modifiedAt: index,
        favoriteCount: index,
        commentCount: index + 1,
        thumbnailUri: Uri.parse('https://example.invalid/$index/thumb'),
        contentUri: Uri.parse('https://example.invalid/$index/content'),
        directContentUri: Uri.parse('https://example.invalid/$index/direct'),
      ),
    );
    final viewModel = CloudMediaViewModel(
      repository: _VideoRepository(items),
      kind: CloudMediaKind.video,
    );

    await tester.pumpWidget(
      MaterialApp(
        theme: AppTheme.light,
        home: CloudVideoPage(
          viewModel: viewModel,
          playbackControllerFactory: const VideoPlayerControllerFactory(),
        ),
      ),
    );
    await tester.pumpAndSettle();

    final backButton = find.byKey(const Key('菠萝视频返回按钮'));
    final before = tester.getCenter(backButton);
    expect(find.text('视频0.mp4'), findsNothing);
    expect(find.byTooltip('收藏 0'), findsWidgets);
    expect(find.byTooltip('评论 1'), findsOneWidget);
    await tester.drag(find.byKey(const Key('菠萝视频滚动区域')), const Offset(0, -600));
    await tester.pumpAndSettle();

    expect(find.byKey(const Key('菠萝视频常驻标题栏')), findsOneWidget);
    expect(find.byKey(const Key('菠萝视频液态玻璃标题组')), findsOneWidget);
    expect(find.byKey(const Key('菠萝视频返回玻璃按钮')), findsOneWidget);
    expect(find.byKey(const Key('菠萝视频液态玻璃标题容器')), findsOneWidget);
    expect(find.byKey(const Key('菠萝视频刷新玻璃按钮')), findsOneWidget);
    expect(find.byKey(const Key('云端列表玻璃光场')), findsOneWidget);
    expect(find.byType(GlassContainer), findsNWidgets(3));
    final glassLayer = tester.widget<AdaptiveLiquidGlassLayer>(
      find.byKey(const Key('菠萝视频液态玻璃标题组')),
    );
    expect(glassLayer.quality, AppLiquidGlass.quality);
    expect(glassLayer.settings, same(AppLiquidGlass.lightSettings));
    expect(tester.getCenter(backButton).dy, closeTo(before.dy, 0.1));
    expect(find.text('视频0.mp4'), findsNothing);
    expect(find.byKey(const Key('媒体互动数据')), findsWidgets);
    expect(tester.takeException(), isNull);
    viewModel.dispose();
  });

  testWidgets('窄屏大字体下互动数据保持单行水平对齐', (tester) async {
    tester.platformDispatcher.textScaleFactorTestValue = 1.8;
    addTearDown(tester.platformDispatcher.clearTextScaleFactorTestValue);

    await tester.pumpWidget(
      MaterialApp(
        theme: AppTheme.light,
        home: const Scaffold(
          body: Center(
            child: SizedBox(
              width: 156,
              height: 24,
              child: MediaEngagementSummary(
                favoriteCount: 128,
                commentCount: 256,
                accent: AppColors.coral,
              ),
            ),
          ),
        ),
      ),
    );
    await tester.pump();

    final summary = find.byKey(const Key('媒体互动数据'));
    expect(summary, findsOneWidget);
    expect(tester.getSize(summary).height, 24);
    expect(find.text('收藏'), findsOneWidget);
    expect(find.text('评论'), findsOneWidget);
    expect(find.text('128'), findsOneWidget);
    expect(find.text('256'), findsOneWidget);
    expect(
      tester.getCenter(find.byKey(const Key('收藏图标'))).dy,
      closeTo(tester.getCenter(find.byKey(const Key('评论图标'))).dy, 0.1),
    );
    expect(tester.takeException(), isNull);
  });
}

class _PendingRepository implements CloudMediaRepository {
  final Completer<List<CloudMediaItem>> _completer = Completer<List<CloudMediaItem>>();

  @override
  Future<List<CloudMediaItem>> fetchMedia(CloudMediaKind kind) => _completer.future;
}

class _PhotoRepository implements CloudMediaRepository {
  const _PhotoRepository(this.item);

  final CloudMediaItem item;

  @override
  Future<List<CloudMediaItem>> fetchMedia(CloudMediaKind kind) async => [item];
}

class _VideoRepository implements CloudMediaRepository {
  const _VideoRepository(this.items);

  final List<CloudMediaItem> items;

  @override
  Future<List<CloudMediaItem>> fetchMedia(CloudMediaKind kind) async => items;
}
