import 'dart:async';
import 'dart:convert';

import 'package:bobo_learning/domain/models/cloud_media_item.dart';
import 'package:bobo_learning/ui/core/app_liquid_glass.dart';
import 'package:bobo_learning/ui/core/app_theme.dart';
import 'package:bobo_learning/ui/features/cloud/views/photo_viewer_page.dart';
import 'package:bobo_learning/ui/features/comments/widgets/comment_drawer.dart';
import 'package:bobo_learning/ui/features/comments/widgets/media_actions.dart';
import 'package:bobo_learning/ui/features/player/view_models/player_view_model.dart';
import 'package:bobo_learning/ui/features/player/views/player_page.dart';
import 'package:flutter/gestures.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:liquid_glass_widgets/liquid_glass_widgets.dart';

import '../../../support/comments_harness.dart';
import '../../../support/favorites_harness.dart';

void main() {
  Future<void> clean(WidgetTester tester, CommentsHarness h) async {
    await tester.pumpWidget(const SizedBox.shrink());
    await tester.pumpAndSettle();
    h.model.dispose();
    h.favorites.model.dispose();
  }

  for (final size in [const Size(320, 568), const Size(1912, 914)]) {
    for (final scale in [1.0, 1.8]) {
      testWidgets('日期与回复在同一文字基线上 $size 字体 $scale', (tester) async {
        tester.view.physicalSize = size;
        tester.view.devicePixelRatio = 1;
        tester.platformDispatcher.textScaleFactorTestValue = scale;
        addTearDown(tester.view.resetPhysicalSize);
        addTearDown(tester.view.resetDevicePixelRatio);
        addTearDown(tester.platformDispatcher.clearTextScaleFactorTestValue);
        final h = CommentsHarness();
        h.records.addAll([CommentsHarness.record(1), CommentsHarness.record(2, parentId: 1)]);
        await tester.pumpWidget(
          h.wrap(
            Scaffold(
              body: Align(
                alignment: Alignment.centerRight,
                child: SizedBox(
                  width: 460,
                  child: CommentDrawer(
                    thread: h.model.thread(commentRef),
                    title: '测试视频',
                    wide: size.width >= 768,
                  ),
                ),
              ),
            ),
          ),
        );
        await tester.pumpAndSettle();

        double baseline(Finder finder) {
          final box = tester.renderObject<RenderBox>(finder);
          return box
              .localToGlobal(
                Offset(0, box.getDryBaseline(box.constraints, TextBaseline.alphabetic)!),
              )
              .dy;
        }

        for (final id in [1, 2]) {
          final date = find.byKey(ValueKey('评论日期-$id'));
          final button = find.byKey(ValueKey('回复-$id'));
          final label = find.descendant(of: button, matching: find.text('回复'));
          expect(baseline(date), closeTo(baseline(label), .01));
          expect(tester.getRect(date).right, lessThan(tester.getRect(button).left));
          expect(tester.getSize(button).height, greaterThanOrEqualTo(48));
        }
        expect(tester.takeException(), isNull);
        await clean(tester, h);
      });
    }
  }

  testWidgets('主评论和嵌套回复悬浮只变蓝，移出恢复且点击区域不变', (tester) async {
    final h = CommentsHarness();
    h.records.addAll([CommentsHarness.record(1), CommentsHarness.record(2, parentId: 1)]);
    final thread = h.model.thread(commentRef);
    await tester.pumpWidget(
      h.wrap(
        Scaffold(
          body: CommentDrawer(thread: thread, title: '测试视频', wide: true),
        ),
      ),
    );
    await tester.pumpAndSettle();
    final mouse = await tester.createGesture(kind: PointerDeviceKind.mouse);
    await mouse.addPointer(location: Offset.zero);

    for (final id in [1, 2]) {
      final reply = find.byKey(ValueKey('回复-$id'));
      final label = find.descendant(of: reply, matching: find.text('回复'));
      Color? textColor() => DefaultTextStyle.of(tester.element(label)).style.color;
      final initialRect = tester.getRect(reply);
      expect(initialRect.width, greaterThanOrEqualTo(48));
      expect(initialRect.height, greaterThanOrEqualTo(48));
      expect(textColor(), AppColors.mutedInk);

      await mouse.moveTo(initialRect.center);
      await tester.pumpAndSettle();
      expect(textColor(), Colors.blue.shade700);
      expect(tester.getRect(reply), initialRect);
      final style = tester.widget<TextButton>(reply).style!;
      expect(style.overlayColor!.resolve({WidgetState.hovered}), Colors.transparent);
      expect(style.foregroundColor!.resolve({WidgetState.disabled, WidgetState.hovered}), isNull);
      expect(style.overlayColor!.resolve({WidgetState.focused}), isNull);
      expect(style.overlayColor!.resolve({WidgetState.pressed}), isNull);

      await mouse.moveTo(Offset.zero);
      await tester.pumpAndSettle();
      expect(textColor(), AppColors.mutedInk);
      await tester.tap(reply);
      await tester.pumpAndSettle();
      expect(thread.replyTo!.id, id);
    }

    await mouse.removePointer();
    expect(tester.takeException(), isNull);
    await clean(tester, h);
  });

  for (final size in [const Size(390, 844), const Size(1912, 914), const Size(844, 390)]) {
    testWidgets('视频收藏下方玻璃评论和抽屉适配 $size，关闭仅恢复原播放状态', (tester) async {
      tester.view.physicalSize = size;
      tester.view.devicePixelRatio = 1;
      addTearDown(tester.view.resetPhysicalSize);
      addTearDown(tester.view.resetDevicePixelRatio);
      final h = CommentsHarness();
      final player = PlayerViewModel(
        items: [FavoriteTestRepository.video('1'), FavoriteTestRepository.video('2')],
        initialIndex: 0,
        controllerFactory: h.favorites.playback,
      );
      await tester.pumpWidget(
        h.wrap(PlayerPage(viewModel: player, desktopNavigationEnabled: true)),
      );
      await tester.pumpAndSettle();
      final star = tester.getRect(find.byKey(const Key('详情收藏按钮')));
      final comment = tester.getRect(find.byKey(const Key('详情评论按钮')));
      expect(comment.top, greaterThan(star.bottom));
      expect(comment.center.dx, star.center.dx);
      expect(find.byKey(const Key('评论玻璃容器')), findsOneWidget);
      final glassLayers = tester.widgetList<AdaptiveLiquidGlassLayer>(
        find.byType(AdaptiveLiquidGlassLayer),
      );
      // 顶栏一层、收藏与评论共用一层；视频固定使用不捕获动态纹理的稳定着色器。
      expect(glassLayers.length, 2);
      expect(glassLayers.every((layer) => layer.quality == AppLiquidGlass.videoQuality), isTrue);
      expect(
        glassLayers.every((layer) => identical(layer.settings, AppLiquidGlass.videoSettings)),
        isTrue,
      );
      expect(find.byKey(const Key('详情操作液态玻璃组')), findsOneWidget);
      final icon = tester.getRect(find.byIcon(Icons.chat_bubble_outline_rounded));
      expect(find.byKey(const Key('评论数量角标')), findsNothing);
      expect(icon.size, const Size.square(26));
      expect(icon.center, comment.center);
      expect(comment.overlaps(tester.getRect(find.byKey(const Key('视频进度条')))), isFalse);
      await tester.tap(find.byKey(const Key('详情评论按钮')));
      await tester.pumpAndSettle();
      expect(player.currentSnapshot.isPlaying, isFalse);
      final wide = size.width >= 768;
      expect(find.byKey(Key(wide ? '右侧评论抽屉' : '底部评论抽屉')), findsOneWidget);
      final rect = tester.getRect(find.byType(CommentDrawer));
      if (wide) {
        expect(rect.right, size.width);
        expect(rect.width, 460);
      } else {
        expect(rect.bottom, size.height);
      }
      await tester.enterText(find.byKey(const Key('评论输入框')), '留一条评论');
      await tester.tap(find.byKey(const Key('发送评论')));
      await tester.pumpAndSettle();
      expect(find.text('留一条评论'), findsOneWidget);
      expect(find.text('菠萝朋友'), findsOneWidget);
      await tester.tap(find.byKey(const Key('关闭评论')));
      await tester.pumpAndSettle();
      expect(player.currentSnapshot.isPlaying, isTrue);
      expect(tester.widget<Text>(find.byKey(const Key('评论数量角标'))).data, '1');
      final smallerIcon = tester.getRect(find.byIcon(Icons.chat_bubble_outline_rounded));
      expect(smallerIcon.size, const Size.square(22));
      expect(smallerIcon.center, comment.center);
      await player.togglePlayback();
      await tester.pump();
      await tester.tap(find.byKey(const Key('详情评论按钮')));
      await tester.pumpAndSettle();
      await tester.tap(find.byKey(const Key('关闭评论')));
      await tester.pumpAndSettle();
      expect(player.currentSnapshot.isPlaying, isFalse);
      expect(tester.takeException(), isNull);
      await clean(tester, h);
    });
  }

  for (final count in [null, 0, 1, 2, 99, 100]) {
    testWidgets('评论数量 $count 仅缩放图标且始终居中，数字贴近右上角且大字体不越界', (tester) async {
      final h = CommentsHarness();
      if (count == null) {
        h.countGate = Completer();
      } else {
        h.records.addAll(List.generate(count, (index) => CommentsHarness.record(index + 1)));
      }
      var opened = 0;
      await tester.pumpWidget(
        h.wrap(
          Scaffold(
            body: Center(
              child: CommentButton(
                thread: h.model.thread(commentRef),
                onPressed: () async => opened++,
              ),
            ),
          ),
        ),
      );
      await tester.pumpAndSettle();
      final counter = find.byKey(const Key('评论数量角标'));
      final button = tester.widget<IconButton>(find.byKey(const Key('详情评论按钮')));
      final buttonRect = tester.getRect(find.byKey(const Key('详情评论按钮')));
      final icon = tester.getRect(find.byIcon(Icons.chat_bubble_outline_rounded));
      final hasComments = (count ?? 0) > 0;
      expect(buttonRect.size, const Size.square(56));
      expect(icon.size, Size.square(hasComments ? 22 : 26));
      expect(icon.center, buttonRect.center);
      if (hasComments) {
        final text = tester.widget<Text>(counter);
        expect(text.data, (count ?? 0) > 99 ? '99+' : '$count');
        expect(text.style!.color, button.style!.foregroundColor!.resolve({}));
        expect(text.style!.backgroundColor, isNull);
        expect(text.style!.background, isNull);
      } else {
        expect(counter, findsNothing);
      }

      addTearDown(tester.platformDispatcher.clearTextScaleFactorTestValue);
      for (final scale in [1.0, 1.8, 3.0]) {
        tester.platformDispatcher.textScaleFactorTestValue = scale;
        await tester.pumpAndSettle();
        expect(
          tester.getRect(find.byIcon(Icons.chat_bubble_outline_rounded)).center,
          buttonRect.center,
        );
        if (hasComments) {
          final area = tester.getRect(find.byKey(const Key('评论数量显示区域')));
          // 检查与图标的相对位置，防止角标重新被推回按钮外沿。
          expect(area.left, closeTo(icon.right - 2, .01));
          expect(area.top, closeTo(icon.top - 8, .01));
          expect(area.right, lessThanOrEqualTo(buttonRect.right - 5));
          expect(area.left, greaterThan(buttonRect.left));
          expect(area.top, greaterThan(buttonRect.top));
          expect(area.bottom, lessThanOrEqualTo(icon.top + 4.01));
        } else {
          expect(counter, findsNothing);
        }
      }
      await tester.tap(find.byKey(const Key('详情评论按钮')));
      await tester.pumpAndSettle();
      expect(opened, 1);
      expect(tester.takeException(), isNull);
      h.countGate?.complete(FavoritesHarness.reply({'total': 0}));
      await tester.pumpAndSettle();
      if (hasComments) {
        h.records.clear();
        await h.model.thread(commentRef).load();
        await tester.pumpAndSettle();
        expect(counter, findsNothing);
        final restoredIcon = tester.getRect(find.byIcon(Icons.chat_bubble_outline_rounded));
        expect(restoredIcon.size, const Size.square(26));
        expect(restoredIcon.center, buttonRect.center);
      }
      await clean(tester, h);
    });
  }

  testWidgets('回复发送失败草稿保留，关闭重开可以继续，成功挂入原评论', (tester) async {
    final h = CommentsHarness()..failWrite = true;
    h.records.add(CommentsHarness.record(1));
    await tester.pumpWidget(
      h.wrap(
        Scaffold(
          body: Builder(
            builder: (context) => TextButton(
              onPressed: () =>
                  showCommentDrawer(context, thread: h.model.thread(commentRef), title: '测试视频'),
              child: const Text('打开评论'),
            ),
          ),
        ),
      ),
    );
    await tester.tap(find.text('打开评论'));
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(const ValueKey('回复-1')));
    await tester.pumpAndSettle();
    await tester.enterText(find.byKey(const Key('评论输入框')), '回复草稿');
    await tester.tap(find.byKey(const Key('发送评论')));
    await tester.pumpAndSettle();
    expect(find.text('发送失败，请重试'), findsOneWidget);
    await tester.tap(find.byKey(const Key('关闭评论')));
    await tester.pumpAndSettle();
    await tester.tap(find.text('打开评论'));
    await tester.pumpAndSettle();
    expect(tester.widget<TextField>(find.byKey(const Key('评论输入框'))).controller!.text, '回复草稿');
    expect(find.text('回复 菠萝朋友'), findsOneWidget);
    h.failWrite = false;
    await tester.tap(find.byKey(const Key('发送评论')));
    await tester.pumpAndSettle();
    final reply = tester.widget<Text>(find.byKey(const ValueKey('回复正文-2')));
    expect(reply.textSpan!.toPlainText(), contains('回复草稿'));
    expect(find.text('回复 小菠萝'), findsNothing);
    expect(
      tester.getTopLeft(find.byKey(const ValueKey('评论内容-2'))).dx,
      greaterThan(tester.getTopLeft(find.byKey(const ValueKey('评论内容-1'))).dx),
    );
    expect(h.model.thread(commentRef).total, 2);
    expect(h.writes.last['parentId'], 1);
    expect(tester.takeException(), isNull);
    await tester.sendKeyEvent(LogicalKeyboardKey.escape);
    await tester.pumpAndSettle();
    expect(find.byType(CommentDrawer), findsNothing);
    await clean(tester, h);
  });

  for (final size in [const Size(390, 844), const Size(1912, 914)]) {
    testWidgets('评论 $size 主评论下内嵌全部回复，多级回复保持同一缩进且不分页', (tester) async {
      tester.view.physicalSize = size;
      tester.view.devicePixelRatio = 1;
      addTearDown(tester.view.resetPhysicalSize);
      addTearDown(tester.view.resetDevicePixelRatio);
      final h = CommentsHarness();
      h.records.addAll([
        {...CommentsHarness.record(4), 'content': '另一条主评论'},
        {...CommentsHarness.record(3, parentId: 2), 'content': '继续回复', 'replyToNickname': '小菠萝'},
        {...CommentsHarness.record(2, parentId: 1), 'nickname': '小菠萝', 'content': '第一条回复'},
        {...CommentsHarness.record(1), 'content': '原来的主评论'},
      ]);
      await tester.pumpWidget(
        h.wrap(
          Scaffold(
            body: CommentDrawer(
              thread: h.model.thread(commentRef),
              title: '测试视频',
              wide: size.width >= 768,
            ),
          ),
        ),
      );
      await tester.pumpAndSettle();
      Rect row(int id) => tester.getRect(find.byKey(ValueKey('评论内容-$id')));
      expect(row(4).top, lessThan(row(1).top));
      expect(row(1).bottom, lessThan(row(2).top));
      expect(row(2).bottom, lessThan(row(3).top));
      expect(row(2).left, row(1).left + 44);
      expect(row(3).left, row(2).left);
      expect(find.text('原来的主评论'), findsOneWidget);
      expect(find.text('加载更多评论'), findsNothing);
      final nested = tester.widget<Text>(find.byKey(const ValueKey('回复正文-3')));
      expect(nested.textSpan!.toPlainText(), contains('回复 @小菠萝：继续回复'));
      final direct = tester.widget<Text>(find.byKey(const ValueKey('回复正文-2')));
      expect(direct.textSpan!.toPlainText(), '小菠萝  第一条回复');
      expect(h.requests.where((r) => r.method == 'GET').length, 1);
      await tester.tap(find.byKey(const ValueKey('回复-2')));
      await tester.pumpAndSettle();
      await tester.enterText(find.byKey(const Key('评论输入框')), '新回复');
      await tester.tap(find.byKey(const Key('发送评论')));
      await tester.pumpAndSettle();
      expect(h.writes.last['parentId'], 2);
      expect(h.model.thread(commentRef).groups.last.root.id, 1);
      expect(h.model.thread(commentRef).groups.last.replies.map((r) => r.id), [2, 3, 5]);
      expect(tester.takeException(), isNull);
      await clean(tester, h);
    });
  }

  for (final size in [const Size(320, 568), const Size(844, 390)]) {
    testWidgets('评论抽屉 $size 大字体和键盘不溢出', (tester) async {
      tester.view.physicalSize = size;
      tester.view.devicePixelRatio = 1;
      tester.platformDispatcher.textScaleFactorTestValue = 1.8;
      addTearDown(tester.view.resetPhysicalSize);
      addTearDown(tester.view.resetDevicePixelRatio);
      addTearDown(tester.platformDispatcher.clearTextScaleFactorTestValue);
      addTearDown(tester.view.resetViewInsets);
      final h = CommentsHarness();
      h.records.add(CommentsHarness.record(1));
      h.records.add({
        ...CommentsHarness.record(2, parentId: 1),
        'nickname': '很长的回复用户昵称',
        'content': '回复正文较长，需要自动换行，不应挤出抽屉边缘。',
      });
      h.records.add({...CommentsHarness.record(3, parentId: 2), 'replyToNickname': '很长的回复用户昵称'});
      await tester.pumpWidget(
        h.wrap(
          Scaffold(
            body: Builder(
              builder: (context) => TextButton(
                onPressed: () => showCommentDrawer(
                  context,
                  thread: h.model.thread(commentRef),
                  title: '长标题' * 20,
                ),
                child: const Text('打开评论'),
              ),
            ),
          ),
        ),
      );
      await tester.tap(find.text('打开评论'));
      await tester.pumpAndSettle();
      expect(tester.takeException(), isNull);
      tester.view.viewInsets = const FakeViewPadding(bottom: 220);
      await tester.pumpAndSettle();
      expect(find.byKey(const Key('关闭评论')).hitTestable(), findsOneWidget);
      expect(tester.takeException(), isNull);
      await clean(tester, h);
    });
  }
  testWidgets('相册滑动后评论绑定新图片，不串到前一张', (tester) async {
    tester.view.physicalSize = const Size(390, 844);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);
    final h = CommentsHarness();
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
    tester.widget<GestureDetector>(find.byKey(const Key('照片手势-1'))).onTap!.call();
    await tester.pump();
    await tester.pumpAndSettle();
    expect(tester.widget<AnimatedOpacity>(find.byKey(const Key('详情悬浮操作显隐'))).opacity, 0);
    expect(tester.widget<IgnorePointer>(find.byKey(const Key('详情悬浮操作命中控制'))).ignoring, isTrue);
    expect(find.byKey(const Key('照片序号')).hitTestable(), findsNothing);
    expect(find.byKey(const Key('详情评论按钮')).hitTestable(), findsNothing);
    tester.widget<GestureDetector>(find.byKey(const Key('照片手势-1'))).onTap!.call();
    await tester.pump();
    await tester.pumpAndSettle();
    expect(tester.widget<AnimatedOpacity>(find.byKey(const Key('详情悬浮操作显隐'))).opacity, 1);
    expect(tester.widget<IgnorePointer>(find.byKey(const Key('详情悬浮操作命中控制'))).ignoring, isFalse);
    await tester.drag(find.byKey(const Key('横向照片列表')), const Offset(-650, 0));
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(const Key('详情评论按钮')));
    await tester.pumpAndSettle();
    await tester.enterText(find.byKey(const Key('评论输入框')), '照片评论');
    await tester.tap(find.byKey(const Key('发送评论')));
    await tester.pumpAndSettle();
    expect(h.writes.single['mediaId'], '2');
    expect(h.writes.single['category'], 'cloud_photo');
    expect(h.writes.single['source'], 'quark');
    expect(tester.takeException(), isNull);
    await clean(tester, h);
  });
}
