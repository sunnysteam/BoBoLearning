import 'dart:async';

import 'package:bobo_learning/config/app_config.dart';
import 'package:bobo_learning/data/services/comments_api_service.dart';
import 'package:bobo_learning/domain/models/comment_item.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';

import '../../../support/comments_harness.dart';
import '../../../support/favorites_harness.dart';

void main() {
  test('评论 JSON 保留中文回复、昵称和时间，拒绝错误数据', () {
    final item = CommentItem.fromJson(CommentsHarness.record(2, parentId: 1));
    expect(item.parentId, 1);
    expect(item.replyToNickname, '小菠萝');
    expect(item.content, contains('🍍'));
    expect(() => CommentItem.fromJson({'id': '2'}), throwsFormatException);
    expect(() => CommentPage.fromJson({'items': <Object>[], 'total': -1}), throwsFormatException);
  });
  test('发送携带资源键和回复编号，失败保留草稿且重试复用请求号', () async {
    final h = CommentsHarness()..failWrite = true;
    final thread = h.model.thread(commentRef);
    thread.edit('  评论🍍  ');
    thread.reply(CommentItem.fromJson(CommentsHarness.record(1)));
    expect(await thread.send(), isFalse);
    expect(thread.draft, '  评论🍍  ');
    expect(thread.replyTo?.id, 1);
    h.failWrite = false;
    expect(await thread.send(), isTrue);
    expect(h.writes[0]['requestId'], h.writes[1]['requestId']);
    expect(h.writes[1]['requestId'], matches(RegExp(r'^\d+-[a-f0-9]{32}$')));
    expect(h.writes[1]['category'], 'early_learning');
    expect(h.writes[1]['parentId'], 1);
    expect(h.writes[1]['content'], '评论🍍');
    expect(thread.draft, isEmpty);
    expect(thread.total, 1);
    expect(thread.replyTo, isNull);
    h.model.dispose();
  });
  test('旧数量和旧列表响应不能覆盖发送后的状态', () async {
    final h = CommentsHarness()
      ..countGate = Completer<http.Response>()
      ..readGate = Completer<http.Response>();
    final thread = h.model.thread(commentRef);
    final count = thread.loadCount();
    final list = thread.load();
    thread.edit('新评论');
    await thread.send();
    h.countGate!.complete(FavoritesHarness.reply({'total': 0}));
    h.readGate!.complete(FavoritesHarness.reply({'items': <Object>[], 'total': 0}));
    await Future.wait([count, list]);
    expect(thread.total, 1);
    expect(thread.items.single.content, '新评论');
    h.model.dispose();
  });
  test('退出账号清理草稿并丢弃进行中的发送结果', () async {
    final h = CommentsHarness()..writeGate = Completer<http.Response>();
    final old = h.model.thread(commentRef)..edit('秘密草稿');
    final pending = old.send();
    h.model.setAccount(2);
    h.writeGate!.complete(FavoritesHarness.reply({'item': CommentsHarness.record(1), 'total': 1}));
    expect(await pending, isFalse);
    expect(h.model.thread(commentRef).draft, isEmpty);
    expect(h.model.thread(commentRef).total, isNull);
    h.model.dispose();
  });
  test('空评论和超长评论不发请求，超过 50 条仍一次获取完整列表', () async {
    final h = CommentsHarness();
    h.records.addAll(List.generate(75, (index) => CommentsHarness.record(75 - index)));
    final thread = h.model.thread(commentRef);
    expect(await thread.send(), isFalse);
    thread.edit(List.filled(501, '字').join());
    expect(await thread.send(), isFalse);
    expect(h.writes, isEmpty);
    await thread.load();
    expect(thread.items.length, 75);
    expect(thread.total, 75);
    expect(h.requests.length, 1);
    expect(
      h.requests.single.url.queryParameters.keys,
      unorderedEquals(['category', 'source', 'mediaId']),
    );
    h.records
      ..clear()
      ..add(CommentsHarness.record(1))
      ..add(CommentsHarness.record(1));
    await thread.load();
    expect(thread.items.map((e) => e.id), [1]);
    h.model.dispose();
  });
  test('乱序数据按主评论分组，多级回复同层且按发送顺序排列', () {
    final items = [
      CommentsHarness.record(7, parentId: 3),
      CommentsHarness.record(6, parentId: 4),
      CommentsHarness.record(5, parentId: 1),
      CommentsHarness.record(4),
      CommentsHarness.record(3, parentId: 2),
      CommentsHarness.record(2, parentId: 1),
      CommentsHarness.record(1),
    ].map(CommentItem.fromJson).toList();
    final groups = CommentGroup.fromItems(items);
    expect(groups.map((g) => g.root.id), [4, 1]);
    expect(groups[0].replies.map((r) => r.id), [6]);
    expect(groups[1].replies.map((r) => r.id), [2, 3, 5, 7]);
    expect(groups[1].replies.last.parentId, 3);
    expect(items.first.id, 7);
  });
  test('深层回复迭代归组，缺失父项仍保留内容且不丢失重复之外的数据', () {
    final items = List.generate(
      2000,
      (index) => CommentItem.fromJson(
        CommentsHarness.record(index + 1, parentId: index == 0 ? null : index),
      ),
    );
    final groups = CommentGroup.fromItems(items.reversed);
    expect(groups.length, 1);
    expect(groups.single.root.id, 1);
    expect(groups.single.replies.length, 1999);
    final orphan = CommentItem.fromJson(CommentsHarness.record(2001, parentId: 9999));
    final fallback = CommentGroup.fromItems([...items, orphan, orphan]);
    expect(fallback.map((g) => g.root.id), [2001, 1]);
    expect(fallback.fold<int>(0, (n, g) => n + 1 + g.replies.length), 2001);
  });
  test('认证失败、网络错误及畸形响应提供可理解提示', () async {
    for (final status in [401, 502, 200]) {
      final api = CommentsApiService(
        config: AppConfig(apiBaseUri: Uri.parse('https://service.test/')),
        client: MockClient((_) async => http.Response('<html>error</html>', status)),
      );
      await expectLater(api.count(commentRef), throwsA(isA<CommentsException>()));
    }
    final api = CommentsApiService(
      config: AppConfig(apiBaseUri: Uri.parse('https://service.test/')),
      client: MockClient((_) async => throw http.ClientException('offline')),
    );
    await expectLater(api.fetch(commentRef), throwsA(isA<CommentsException>()));
  });
  test('seedCount 仅预填正整数评论数并免除 30 秒内重复请求，不覆盖真实加载与零值', () async {
    final h = CommentsHarness();
    final thread = h.model.thread(commentRef);
    thread.seedCount(0);
    expect(thread.total, isNull);

    thread.seedCount(7);
    expect(thread.total, 7);
    await thread.loadCount();
    expect(h.requests, isEmpty);

    // 已有计数后再次 seedCount 不会覆盖已有状态。
    thread.seedCount(99);
    expect(thread.total, 7);
    h.model.dispose();
  });
}
