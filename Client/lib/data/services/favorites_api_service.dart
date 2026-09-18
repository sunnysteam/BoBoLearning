import 'dart:async';
import 'dart:convert';

import 'package:bobo_learning/config/app_config.dart';
import 'package:bobo_learning/domain/models/favorite_item.dart';
import 'package:http/http.dart' as http;

class FavoritesException implements Exception {
  const FavoritesException(this.message);
  final String message;
  @override
  String toString() => message;
}

class FavoritesApiService {
  const FavoritesApiService({required this.client, required this.config});
  final http.Client client;
  final AppConfig config;

  Future<List<FavoriteItem>> fetch() async {
    final json = await _request(() => client.get(config.apiBaseUri.resolve('favorites')));
    final items = json['items'];
    if (items is! List) throw const FavoritesException('收藏数据格式不正确，请重试');
    try {
      return items
          .map((item) => FavoriteItem.fromJson(item as Map<String, dynamic>, config))
          .toList();
    } on Object {
      throw const FavoritesException('收藏数据格式不正确，请重试');
    }
  }

  Future<void> set(FavoriteRef ref, bool isFavorite) async {
    final json = await _request(
      () => client.post(
        config.apiBaseUri.resolve('favorites'),
        headers: const {'Content-Type': 'application/json; charset=utf-8'},
        body: jsonEncode({...ref.toJson(), 'isFavorite': isFavorite}),
      ),
    );
    if (json['isFavorite'] != isFavorite) throw const FavoritesException('收藏状态未确认，请刷新后重试');
  }

  Future<Map<String, dynamic>> _request(Future<http.Response> Function() send) async {
    try {
      final response = await send().timeout(const Duration(seconds: 20));
      if (response.statusCode == 401) throw const FavoritesException('登录已失效，请重新登录');
      Map<String, dynamic>? decoded;
      try {
        final json = jsonDecode(utf8.decode(response.bodyBytes));
        if (json is Map<String, dynamic>) decoded = json;
      } on FormatException {
        // 非 JSON 响应保留统一提示，不将代理页面暴露给用户。
      }
      if (response.statusCode != 200) {
        final error = decoded?['error'];
        final message = error is Map ? error['message'] : null;
        throw FavoritesException(message is String ? message : '收藏服务暂时不可用，请重试');
      }
      if (decoded == null) throw const FavoritesException('收藏数据解析失败，请重试');
      return decoded;
    } on TimeoutException {
      throw const FavoritesException('收藏请求超时，请检查网络后重试');
    } on http.ClientException {
      throw const FavoritesException('暂时连接不到收藏服务，请检查网络后重试');
    }
  }
}
