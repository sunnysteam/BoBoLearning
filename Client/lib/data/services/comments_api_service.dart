import 'dart:async';
import 'dart:convert';

import 'package:bobo_learning/config/app_config.dart';
import 'package:bobo_learning/domain/models/comment_item.dart';
import 'package:bobo_learning/domain/models/favorite_item.dart';
import 'package:http/http.dart' as http;

class CommentsException implements Exception {
  const CommentsException(this.message);
  final String message;
  @override
  String toString() => message;
}

class CommentsApiService {
  const CommentsApiService({required this.client, required this.config});
  final http.Client client;
  final AppConfig config;

  Uri _uri(String path, FavoriteRef ref) => config.apiBaseUri
      .resolve(path)
      .replace(
        queryParameters: {
          for (final entry in ref.toJson().entries) entry.key: entry.value.toString(),
        },
      );

  Future<int> count(FavoriteRef ref) async => _parse(() async {
    final json = await _request(() => client.get(_uri('comments/count', ref)));
    return _total(json);
  });

  Future<CommentPage> fetch(FavoriteRef ref) => _parse(
    () async => CommentPage.fromJson(await _request(() => client.get(_uri('comments', ref)))),
  );

  Future<({CommentItem item, int total})> send(
    FavoriteRef ref, {
    required String content,
    required String requestId,
    int? parentId,
  }) => _parse(() async {
    final json = await _request(
      () => client.post(
        config.apiBaseUri.resolve('comments'),
        headers: const {'Content-Type': 'application/json; charset=utf-8'},
        body: jsonEncode({
          ...ref.toJson(),
          'content': content,
          'parentId': parentId,
          'requestId': requestId,
        }),
      ),
    );
    return (item: CommentItem.fromJson(json['item'] as Map<String, dynamic>), total: _total(json));
  });

  int _total(Map<String, dynamic> json) {
    final value = json['total'];
    if (value is! int || value < 0) throw const FormatException('评论数量无效');
    return value;
  }

  Future<T> _parse<T>(Future<T> Function() action) async {
    try {
      return await action();
    } on FormatException {
      throw const CommentsException('评论数据格式不正确，请重试');
    } on TypeError {
      throw const CommentsException('评论数据格式不正确，请重试');
    }
  }

  Future<Map<String, dynamic>> _request(Future<http.Response> Function() send) async {
    try {
      final response = await send().timeout(const Duration(seconds: 20));
      if (response.statusCode == 401) throw const CommentsException('登录已失效，请重新登录');
      Map<String, dynamic>? data;
      try {
        final value = jsonDecode(utf8.decode(response.bodyBytes));
        if (value is Map<String, dynamic>) data = value;
      } on FormatException {
        /* 代理返回 HTML 时使用统一错误提示。 */
      }
      if (response.statusCode != 200) {
        final error = data?['error'];
        final message = error is Map ? error['message'] : null;
        throw CommentsException(message is String ? message : '评论服务暂时不可用，请重试');
      }
      if (data == null) throw const CommentsException('评论数据解析失败，请重试');
      return data;
    } on TimeoutException {
      throw const CommentsException('发送或加载超时，请重试；重复发送不会重复评论');
    } on http.ClientException {
      throw const CommentsException('暂时连接不到评论服务，请检查网络后重试');
    }
  }
}
