import 'dart:async';
import 'dart:convert';

import 'package:bobo_learning/config/app_config.dart';
import 'package:bobo_learning/data/services/comments_api_service.dart';
import 'package:bobo_learning/domain/models/cloud_media_item.dart';
import 'package:bobo_learning/domain/models/favorite_item.dart';
import 'package:bobo_learning/ui/features/cloud/services/cloud_video_item.dart';
import 'package:bobo_learning/ui/features/cloud/views/photo_viewer_page.dart';
import 'package:bobo_learning/ui/features/comments/view_models/comments_view_model.dart';
import 'package:bobo_learning/ui/features/comments/widgets/comments_scope.dart';
import 'package:bobo_learning/ui/features/player/view_models/player_view_model.dart';
import 'package:bobo_learning/ui/features/player/views/player_page.dart';
import 'package:bobo_learning/ui/features/profile/views/favorites_page.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';

import '../../../../support/favorites_harness.dart';

void main() {
  testWidgets('三类收藏独立展示，取消同步数量，失败可重试', (tester) async {
    final h = FavoritesHarness();
    h.records.addAll([
      FavoritesHarness.record('early_learning', 'local', '1'),
      FavoritesHarness.record('cloud_video', 'quark', '2'),
      FavoritesHarness.record('cloud_photo', 'quark', '3'),
    ]);
    await tester.pumpWidget(h.wrap(const FavoritesPage()));
    await tester.pumpAndSettle();
    expect(find.text('收藏-1'), findsOneWidget);
    expect(find.text('收藏-2'), findsNothing);
    await tester.tap(find.byKey(const Key('收藏分类-cloud_video')));
    await tester.pumpAndSettle();
    expect(find.text('收藏-2'), findsOneWidget);
    h.failWrite = true;
    await tester.tap(find.byKey(const Key('取消收藏-quark-2')));
    await tester.pumpAndSettle();
    expect(find.text('保存失败，请重试'), findsOneWidget);
    expect(find.text('收藏-2'), findsOneWidget);
    h.failWrite = false;
    await tester.tap(find.byKey(const Key('取消收藏-quark-2')));
    await tester.pumpAndSettle();
    expect(find.text('这里还没有收藏'), findsOneWidget);
    expect(find.text('0 项'), findsOneWidget);
    await tester.tap(find.byKey(const Key('收藏分类-cloud_photo')));
    await tester.pumpAndSettle();
    expect(find.text('收藏-3'), findsOneWidget);
    expect(tester.takeException(), isNull);
  });

  testWidgets('收藏内容下架时提示且仍可取消', (tester) async {
    final h = FavoritesHarness();
    h.records.add(FavoritesHarness.record('early_learning', 'local', '1'));
    h.repository.missing = true;
    await tester.pumpWidget(h.wrap(const FavoritesPage()));
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(const Key('收藏内容-local-1')));
    await tester.pumpAndSettle();
    expect(find.text('内容不可用'), findsOneWidget);
    expect(find.byTooltip('取消收藏'), findsOneWidget);
    expect(find.byType(PlayerPage), findsNothing);
  });

  for (final cloud in [false, true]) {
    testWidgets('${cloud ? '云端视频' : '早教视频'}玻璃收藏不会暂停，切换视频星标独立', (tester) async {
      tester.view.physicalSize = const Size(390, 844);
      tester.view.devicePixelRatio = 1;
      addTearDown(tester.view.resetPhysicalSize);
      addTearDown(tester.view.resetDevicePixelRatio);
      final h = FavoritesHarness();
      final items = cloud
          ? [
              for (final id in ['1', '2'])
                createCloudVideoItem(FavoriteTestRepository.media(id, CloudMediaKind.video)),
            ]
          : [
              for (final id in ['1', '2']) FavoriteTestRepository.video(id),
            ];
      final player = PlayerViewModel(items: items, initialIndex: 0, controllerFactory: h.playback);
      await tester.pumpWidget(
        h.wrap(
          PlayerPage(
            viewModel: player,
            favoriteCategory: cloud ? FavoriteCategory.cloudVideo : FavoriteCategory.earlyLearning,
            favoriteSource: cloud ? 'quark' : 'local',
          ),
        ),
      );
      await tester.pumpAndSettle();
      final button = find.byKey(const Key('详情收藏按钮'));
      expect(find.byKey(const Key('收藏玻璃容器')), findsOneWidget);
      expect(tester.getRect(button).right, greaterThan(320));
      expect(
        tester.getRect(button).bottom,
        lessThan(tester.getRect(find.byKey(const Key('视频进度条'))).top),
      );
      await tester.tap(button);
      await tester.pumpAndSettle();
      expect(player.currentSnapshot.isPlaying, isTrue);
      expect(h.writes.single['mediaId'], '1');
      expect(h.writes.single['category'], cloud ? 'cloud_video' : 'early_learning');
      expect(find.byTooltip('取消收藏'), findsOneWidget);
      await tester.drag(find.byKey(const Key('纵向视频列表')), const Offset(0, -650));
      await tester.pumpAndSettle();
      expect(player.currentIndex, 1);
      expect(find.byTooltip('加入收藏'), findsOneWidget);
      await tester.pumpWidget(const SizedBox.shrink());
      await tester.pumpAndSettle();
    });
  }

  testWidgets('桌面矮窗口的收藏按钮不遮挡下一段按钮和进度条', (tester) async {
    tester.view.physicalSize = const Size(1180, 390);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);
    final h = FavoritesHarness();
    final player = PlayerViewModel(
      items: [FavoriteTestRepository.video('1'), FavoriteTestRepository.video('2')],
      initialIndex: 0,
      controllerFactory: h.playback,
    );
    await tester.pumpWidget(h.wrap(PlayerPage(viewModel: player, desktopNavigationEnabled: true)));
    await tester.pumpAndSettle();
    final favorite = tester.getRect(find.byKey(const Key('详情收藏按钮')));
    expect(favorite.overlaps(tester.getRect(find.byKey(const Key('下一个视频按钮')))), isFalse);
    expect(favorite.overlaps(tester.getRect(find.byKey(const Key('视频进度条')))), isFalse);
    expect(tester.takeException(), isNull);
    await tester.pumpWidget(const SizedBox.shrink());
    await tester.pumpAndSettle();
  });

  testWidgets('图片玻璃收藏不隐藏界面，换图后使用当前图片编号', (tester) async {
    final h = FavoritesHarness();
    final image = MemoryImage(
      base64Decode(
        'iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAYAAAAfFcSJAAAACklEQVR4nGMAAQAABQABDQottAAAAABJRU5ErkJggg==',
      ),
    );
    await tester.pumpWidget(
      h.wrap(
        PhotoViewerPage(
          items: [
            for (final id in ['1', '2']) FavoriteTestRepository.media(id, CloudMediaKind.photo),
          ],
          initialIndex: 0,
          imageProvider: (_) => image,
        ),
      ),
    );
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(const Key('详情收藏按钮')));
    await tester.pumpAndSettle();
    expect(find.byKey(const Key('照片序号')).hitTestable(), findsOneWidget);
    expect(h.writes.single['category'], 'cloud_photo');
    await tester.drag(find.byKey(const Key('横向照片列表')), const Offset(-650, 0));
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(const Key('详情收藏按钮')));
    await tester.pumpAndSettle();
    expect(h.writes.last['mediaId'], '2');
    expect(tester.takeException(), isNull);
  });

  for (final size in [const Size(320, 568), const Size(844, 390), const Size(1912, 914)]) {
    testWidgets('收藏三类导航在 $size 大字体下保持常驻且无溢出', (tester) async {
      tester.view.physicalSize = size;
      tester.view.devicePixelRatio = 1;
      tester.platformDispatcher.textScaleFactorTestValue = 1.8;
      addTearDown(tester.view.resetPhysicalSize);
      addTearDown(tester.view.resetDevicePixelRatio);
      addTearDown(tester.platformDispatcher.clearTextScaleFactorTestValue);
      final h = FavoritesHarness();
      h.records.addAll(
        List.generate(20, (i) => FavoritesHarness.record('early_learning', 'local', '$i')),
      );
      await tester.pumpWidget(h.wrap(const FavoritesPage()));
      await tester.pumpAndSettle();
      await tester.drag(find.byType(GridView), const Offset(0, -500));
      await tester.pumpAndSettle();
      expect(find.byTooltip('返回用户中心').hitTestable(), findsOneWidget);
      expect(find.byKey(const Key('收藏分类-cloud_photo')).hitTestable(), findsOneWidget);
      expect(tester.takeException(), isNull);
    });
  }

  testWidgets('收藏页切账号后旧异步打开不写入评论计数，也不误标内容不可用', (tester) async {
    final h = FavoritesHarness();
    final gate = Completer<List<CloudMediaItem>>();
    h.repository.cloudMediaGate = gate;
    h.records.add(FavoritesHarness.record('cloud_video', 'quark', '1'));
    final comments = CommentsViewModel(
      api: CommentsApiService(
        config: AppConfig(apiBaseUri: Uri.parse('https://service.test/api/v1/')),
        client: MockClient((_) async => http.Response('{"total":0,"items":[]}', 200)),
      ),
    )..setAccount(1);
    addTearDown(comments.dispose);

    await tester.pumpWidget(CommentsScope(viewModel: comments, child: h.wrap(const FavoritesPage())));
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(const Key('收藏分类-cloud_video')));
    await tester.pumpAndSettle();

    await tester.tap(find.byKey(const Key('收藏内容-quark-1')));
    await tester.pump();

    // 在异步请求完成前切换账号。
    h.model.setAccount(2);
    comments.setAccount(2);
    gate.complete([FavoriteTestRepository.media('1', CloudMediaKind.video, commentCount: 9)]);
    await tester.pumpAndSettle();

    final ref = const FavoriteRef(
      category: FavoriteCategory.cloudVideo,
      source: 'quark',
      mediaId: '1',
    );
    expect(comments.thread(ref).total, isNull);
    expect(find.byType(PlayerPage), findsNothing);
    expect(find.text('内容不可用'), findsNothing);
  });

  testWidgets('收藏页打开云端视频仅对当前索引前后 2 条预填评论总数', (tester) async {
    final h = FavoritesHarness();
    final ids = [for (var i = 0; i < 8; i += 1) '$i'];
    h.records.addAll([for (final id in ids) FavoritesHarness.record('cloud_video', 'quark', id)]);
    h.repository.customCloudItems = [
      for (var i = 0; i < ids.length; i += 1)
        FavoriteTestRepository.media(ids[i], CloudMediaKind.video, commentCount: i + 1),
    ];
    final comments = CommentsViewModel(
      api: CommentsApiService(
        config: AppConfig(apiBaseUri: Uri.parse('https://service.test/api/v1/')),
        client: MockClient((_) async => http.Response('{"total":0,"items":[]}', 200)),
      ),
    )..setAccount(1);
    addTearDown(comments.dispose);

    await tester.pumpWidget(CommentsScope(viewModel: comments, child: h.wrap(const FavoritesPage())));
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(const Key('收藏分类-cloud_video')));
    await tester.pumpAndSettle();

    // 打开索引 3（媒体 3），应仅预填索引 1..5，索引 0 与 6..7 不提前写入。
    await tester.tap(find.byKey(const Key('收藏内容-quark-3')));
    await tester.pumpAndSettle();

    for (var i = 0; i < ids.length; i += 1) {
      final ref = FavoriteRef(
        category: FavoriteCategory.cloudVideo,
        source: 'quark',
        mediaId: ids[i],
      );
      if (i >= 1 && i <= 5) {
        expect(comments.thread(ref).total, i + 1, reason: '邻域条目 $i 应预填评论总数');
      } else {
        expect(comments.thread(ref).total, isNull, reason: '远端条目 $i 不应提前预填');
      }
    }
    await tester.pumpWidget(const SizedBox.shrink());
    await tester.pumpAndSettle();
  });
}
