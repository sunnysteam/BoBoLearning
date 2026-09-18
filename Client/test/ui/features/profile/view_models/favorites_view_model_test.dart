import 'dart:async';

import 'package:bobo_learning/config/app_config.dart';
import 'package:bobo_learning/data/services/favorites_api_service.dart';
import 'package:bobo_learning/domain/models/favorite_item.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;

import '../../../../support/favorites_harness.dart';

void main() {
  final ref = FavoriteRef(category: FavoriteCategory.earlyLearning, source: 'local', mediaId: '1');
  final item = FavoriteItem(ref: ref, title: '测试内容', createdAt: DateTime(2026));

  test('收藏模型按三类解析且写请求不包含地址或用户编号', () {
    final config = AppConfig(apiBaseUri: Uri.parse('https://service.test/api/v1/'));
    for (final category in FavoriteCategory.values) {
      final json = FavoritesHarness.record(
        category.value,
        category == FavoriteCategory.earlyLearning ? 'local' : 'quark',
        '1',
      );
      final entry = FavoriteItem.fromJson(json, config);
      expect(entry.ref.category, category);
      expect(entry.ref.toJson().keys, unorderedEquals(['category', 'source', 'mediaId']));
    }
    expect(() => FavoriteItem.fromJson({'category': 'invalid'}, config), throwsFormatException);
  });

  test('加入取消会同步状态且写入失败不改变已有收藏', () async {
    final h = FavoritesHarness();
    await h.model.load();
    expect(await h.model.toggle(item), isTrue);
    expect(h.model.contains(ref), isTrue);
    h.failWrite = true;
    await expectLater(h.model.toggle(item), throwsA(isA<FavoritesException>()));
    expect(h.model.contains(ref), isTrue);
    expect(h.model.busy(ref), isFalse);
    h.failWrite = false;
    expect(await h.model.toggle(item), isFalse);
    expect(h.model.items, isEmpty);
    h.model.dispose();
  });

  test('读取失败不能把未知状态当未收藏，重试后可操作', () async {
    final h = FavoritesHarness()..failRead = true;
    await expectLater(h.model.toggle(item), throwsA(isA<FavoritesException>()));
    expect(h.writes, isEmpty);
    h.failRead = false;
    await h.model.toggle(item);
    expect(h.model.contains(ref), isTrue);
    h.model.dispose();
  });

  test('旧列表晚于收藏完成返回时不得覆盖新状态', () async {
    final h = FavoritesHarness();
    await h.model.load();
    h.readGate = Completer<http.Response>();
    final pending = h.model.load(force: true);
    await h.model.setFavorite(item, true);
    h.readGate!.complete(FavoritesHarness.reply({'items': <Object>[]}));
    await pending;
    expect(h.model.contains(ref), isTrue);
    h.model.dispose();
  });

  test('退出切换账号后丢弃旧列表和未完成写入', () async {
    final h = FavoritesHarness();
    await h.model.load();
    h.writeGate = Completer<http.Response>();
    final write = h.model.setFavorite(item, true);
    final check = expectLater(write, throwsA(isA<FavoritesException>()));
    h.model.setAccount(null);
    h.model.setAccount(2);
    h.writeGate!.complete(FavoritesHarness.reply({'isFavorite': true}));
    await check;
    expect(h.model.items, isEmpty);
    h.readGate = Completer<http.Response>();
    final read = h.model.load();
    h.model.setAccount(3);
    h.readGate!.complete(
      FavoritesHarness.reply({
        'items': [FavoritesHarness.record('early_learning', 'local', '1')],
      }),
    );
    await read;
    expect(h.model.items, isEmpty);
    expect(h.model.loaded, isFalse);
    h.model.dispose();
  });
}
