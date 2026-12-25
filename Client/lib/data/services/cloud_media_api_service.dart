import 'dart:async';
import 'dart:convert';

import 'package:bobo_learning/data/models/cloud_media_api_model.dart';
import 'package:bobo_learning/domain/models/cloud_media_item.dart';
import 'package:http/http.dart' as http;

/// 夸克网盘内容接口调用失败。
class CloudMediaApiException implements Exception {
  const CloudMediaApiException(this.message);

  final String message;

  @override
  String toString() => message;
}

/// 后端夸克网盘只读 HTTP 服务。
class CloudMediaApiService {
  const CloudMediaApiService({required this.client, required this.apiBaseUri});

  final http.Client client;
  final Uri apiBaseUri;

  Future<List<CloudMediaApiModel>> fetchMedia(CloudMediaKind kind) async {
    final result = await fetchMediaConditional(kind);
    if (result.notModified || result.items == null) {
      throw const CloudMediaApiException('云端内容列表返回了意外的 304 响应');
    }
    return result.items!;
  }

  Future<({bool notModified, List<CloudMediaApiModel>? items, String? etag})> fetchMediaConditional(
    CloudMediaKind kind, {
    String? ifNoneMatch,
  }) async {
    final path = kind == CloudMediaKind.video ? 'cloud/videos' : 'cloud/photos';
    final normalizedIfNoneMatch = _normalizeEtag(ifNoneMatch);
    final headers = normalizedIfNoneMatch == null
        ? null
        : <String, String>{'If-None-Match': normalizedIfNoneMatch};
    try {
      final response = await client
          .get(apiBaseUri.resolve(path), headers: headers)
          .timeout(const Duration(seconds: 15));
      if (response.statusCode == 304) {
        return (
          notModified: true,
          items: null,
          etag: _extractEtag(response) ?? normalizedIfNoneMatch,
        );
      }
      if (response.statusCode != 200) {
        throw CloudMediaApiException(_extractErrorMessage(response));
      }

      final Object? decoded = jsonDecode(utf8.decode(response.bodyBytes));
      if (decoded is! Map<String, dynamic>) {
        throw const CloudMediaApiException('云端内容列表格式不正确');
      }
      final rawItems = decoded['items'];
      if (rawItems is! List<dynamic>) {
        throw const CloudMediaApiException('云端内容列表缺少 items 字段');
      }
      final items = rawItems
          .map((Object? item) {
            if (item is! Map<String, dynamic>) {
              throw const CloudMediaApiException('云端内容条目格式不正确');
            }
            return CloudMediaApiModel.fromJson(Map<String, Object?>.from(item));
          })
          .toList(growable: false);
      return (notModified: false, items: items, etag: _extractEtag(response));
    } on TimeoutException {
      throw const CloudMediaApiException('连接夸克网盘超时啦，请稍后再试');
    } on http.ClientException {
      throw const CloudMediaApiException('暂时连接不到夸克网盘，请稍后再试');
    } on FormatException catch (error) {
      throw CloudMediaApiException('云端内容解析失败：${error.message}');
    }
  }

  Future<({String url, String cookie, int? playableSizeBytes})> fetchAndroidDirectLease(
    Uri leaseUri,
  ) async {
    try {
      final response = await client.get(leaseUri).timeout(const Duration(seconds: 15));
      if (response.statusCode != 200) {
        throw CloudMediaApiException(_extractErrorMessage(response));
      }
      final Object? decoded = jsonDecode(utf8.decode(response.bodyBytes));
      if (decoded is! Map<String, dynamic>) {
        throw const CloudMediaApiException('客户端直连地址格式不正确');
      }
      final url = decoded['url'];
      final cookie = decoded['cookie'];
      final playableSizeBytes = decoded['playableSizeBytes'];
      if (url is! String || url.trim().isEmpty || cookie is! String || cookie.trim().isEmpty) {
        throw const CloudMediaApiException('客户端直连地址缺少必要字段');
      }
      if (playableSizeBytes != null && (playableSizeBytes is! int || playableSizeBytes <= 0)) {
        throw const CloudMediaApiException('客户端直连地址的可播放长度无效');
      }
      return (url: url, cookie: cookie, playableSizeBytes: playableSizeBytes as int?);
    } on TimeoutException {
      throw const CloudMediaApiException('获取客户端直连地址超时');
    } on http.ClientException {
      throw const CloudMediaApiException('暂时无法获取客户端直连地址');
    } on FormatException catch (error) {
      throw CloudMediaApiException('客户端直连地址解析失败：${error.message}');
    }
  }

  String _extractErrorMessage(http.Response response) {
    try {
      final Object? decoded = jsonDecode(utf8.decode(response.bodyBytes));
      if (decoded is Map<String, dynamic>) {
        final error = decoded['error'];
        if (error is Map<String, dynamic>) {
          final message = error['message'];
          if (message is String && message.trim().isNotEmpty) {
            return message;
          }
        }
      }
    } on FormatException {
      // 非 JSON 错误响应使用统一中文提示。
    }
    return '夸克网盘服务开小差了（${response.statusCode}）';
  }

  String? _extractEtag(http.Response response) {
    for (final entry in response.headers.entries) {
      if (entry.key.toLowerCase() == 'etag') {
        return _normalizeEtag(entry.value);
      }
    }
    return null;
  }

  String? _normalizeEtag(String? value) {
    final trimmed = value?.trim();
    if (trimmed == null || trimmed.isEmpty) {
      return null;
    }
    return trimmed;
  }
}
