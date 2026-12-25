import 'dart:async';
import 'dart:convert';

import 'package:bobo_learning/config/app_config.dart';
import 'package:bobo_learning/data/services/comments_api_service.dart';
import 'package:bobo_learning/domain/models/favorite_item.dart';
import 'package:bobo_learning/ui/features/comments/view_models/comments_view_model.dart';
import 'package:bobo_learning/ui/features/comments/widgets/comments_scope.dart';
import 'package:flutter/widgets.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';

import 'favorites_harness.dart';

const commentRef = FavoriteRef(
  category: FavoriteCategory.earlyLearning,
  source: 'quark',
  mediaId: '1',
);

class CommentsHarness {
  final favorites = FavoritesHarness();
  final records = <Map<String, dynamic>>[];
  final writes = <Map<String, dynamic>>[];
  final requests = <http.Request>[];
  bool failRead = false;
  bool failWrite = false;
  Completer<http.Response>? countGate;
  Completer<http.Response>? readGate;
  Completer<http.Response>? writeGate;
  late final api = CommentsApiService(
    config: AppConfig(apiBaseUri: Uri.parse('https://service.test/api/v1/')),
    client: MockClient((request) async {
      requests.add(request);
      if (request.url.path.endsWith('/count')) {
        return countGate?.future ?? FavoritesHarness.reply({'total': records.length});
      }
      if (request.method == 'GET') {
        return readGate?.future ??
            (failRead
                ? FavoritesHarness.reply({
                    'error': {'message': '读取失败，请重试'},
                  }, 503)
                : FavoritesHarness.reply({'items': records, 'total': records.length}));
      }
      final body = jsonDecode(request.body) as Map<String, dynamic>;
      writes.add(body);
      if (writeGate != null) return writeGate!.future;
      if (failWrite) {
        return FavoritesHarness.reply({
          'error': {'message': '发送失败，请重试'},
        }, 503);
      }
      final item = record(
        records.length + 1,
        content: body['content'] as String,
        parentId: body['parentId'] as int?,
      );
      records.insert(0, item);
      return FavoritesHarness.reply({'item': item, 'total': records.length});
    }),
  );
  late final model = CommentsViewModel(api: api)..setAccount(1);
  Widget wrap(Widget child) => CommentsScope(viewModel: model, child: favorites.wrap(child));
  static Map<String, dynamic> record(int id, {String content = '好喜欢这个视频🍍', int? parentId}) => {
    'id': id,
    'nickname': '菠萝朋友',
    'content': content,
    'createdAt': 1770000000,
    'parentId': parentId,
    'replyToNickname': parentId == null ? null : '小菠萝',
    'replyToContent': parentId == null ? null : '一起看吧',
  };
}
