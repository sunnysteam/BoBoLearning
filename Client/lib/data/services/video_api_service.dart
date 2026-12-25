import 'dart:async';
import 'dart:convert';

import 'package:bobo_learning/data/models/video_api_model.dart';
import 'package:http/http.dart' as http;

/// 后端接口调用失败。
class VideoApiException implements Exception {
  const VideoApiException(this.message);

  final String message;

  @override
  String toString() => message;
}

/// 视频目录 HTTP 服务。
class VideoApiService {
  const VideoApiService({required this._client, required this._apiBaseUri});

  final http.Client _client;
  final Uri _apiBaseUri;

  Future<List<VideoApiModel>> fetchVideos() async {
    final result = await fetchVideosConditional();
    if (result.notModified || result.items == null) {
      throw const VideoApiException('视频列表返回了意外的 304 响应');
    }
    return result.items!;
  }

  Future<({bool notModified, List<VideoApiModel>? items, String? etag})> fetchVideosConditional({
    String? ifNoneMatch,
  }) async {
    final normalizedIfNoneMatch = _normalizeEtag(ifNoneMatch);
    final headers = normalizedIfNoneMatch == null
        ? null
        : <String, String>{'If-None-Match': normalizedIfNoneMatch};
    try {
      final response = await _client
          .get(_apiBaseUri.resolve('videos'), headers: headers)
          .timeout(const Duration(seconds: 15));
      if (response.statusCode == 304) {
        return (
          notModified: true,
          items: null,
          etag: _extractEtag(response) ?? normalizedIfNoneMatch,
        );
      }
      if (response.statusCode != 200) {
        throw VideoApiException(_extractErrorMessage(response));
      }

      final Object? decoded = jsonDecode(utf8.decode(response.bodyBytes));
      if (decoded is! Map<String, dynamic>) {
        throw const VideoApiException('视频列表格式不正确');
      }
      final map = Map<String, Object?>.from(decoded);
      final rawItems = map['items'];
      if (rawItems is! List<dynamic>) {
        throw const VideoApiException('视频列表缺少 items 字段');
      }

      final items = rawItems
          .map((Object? item) {
            if (item is! Map<String, dynamic>) {
              throw const VideoApiException('视频条目格式不正确');
            }
            return VideoApiModel.fromJson(Map<String, Object?>.from(item));
          })
          .toList(growable: false);
      return (notModified: false, items: items, etag: _extractEtag(response));
    } on TimeoutException {
      throw const VideoApiException('连接超时啦，请检查网络后再试');
    } on http.ClientException {
      throw const VideoApiException('暂时连接不到视频服务，请稍后再试');
    } on FormatException catch (error) {
      throw VideoApiException('视频数据解析失败：${error.message}');
    }
  }

  Future<({String url, String cookie, int? playableSizeBytes})> fetchAndroidDirectLease(
    Uri leaseUri,
  ) async {
    try {
      final response = await _client.get(leaseUri).timeout(const Duration(seconds: 15));
      if (response.statusCode != 200) {
        throw VideoApiException(_extractErrorMessage(response));
      }
      final Object? decoded = jsonDecode(utf8.decode(response.bodyBytes));
      if (decoded is! Map<String, dynamic>) {
        throw const VideoApiException('客户端直连地址格式不正确');
      }
      final url = decoded['url'];
      final cookie = decoded['cookie'];
      final playableSizeBytes = decoded['playableSizeBytes'];
      if (url is! String || url.trim().isEmpty || cookie is! String || cookie.trim().isEmpty) {
        throw const VideoApiException('客户端直连地址缺少必要字段');
      }
      if (playableSizeBytes != null && (playableSizeBytes is! int || playableSizeBytes <= 0)) {
        throw const VideoApiException('客户端直连地址的可播放长度无效');
      }
      return (url: url, cookie: cookie, playableSizeBytes: playableSizeBytes as int?);
    } on TimeoutException {
      throw const VideoApiException('获取客户端直连地址超时');
    } on http.ClientException {
      throw const VideoApiException('暂时无法获取客户端直连地址');
    } on FormatException catch (error) {
      throw VideoApiException('客户端直连地址解析失败：${error.message}');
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
    return '视频服务开小差了（${response.statusCode}）';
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
