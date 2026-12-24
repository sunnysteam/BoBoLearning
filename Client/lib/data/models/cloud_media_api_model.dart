import 'package:bobo_learning/domain/models/cloud_media_item.dart';

/// 后端夸克网盘列表中的单条原始模型。
class CloudMediaApiModel {
  const CloudMediaApiModel({
    required this.id,
    required this.fileName,
    required this.kind,
    required this.sizeBytes,
    required this.modifiedAt,
    required this.favoriteCount,
    required this.commentCount,
    required this.thumbnailUrl,
    required this.contentUrl,
    required this.directContentUrl,
    required this.edgeContentUrl,
    required this.androidDirectLeaseUrl,
    this.source = 'unknown',
  });

  factory CloudMediaApiModel.fromJson(Map<String, Object?> json) {
    final kindValue = _requiredString(json, 'kind');
    final kind = switch (kindValue) {
      'video' => CloudMediaKind.video,
      'photo' => CloudMediaKind.photo,
      _ => throw const FormatException('云端媒体类型无效'),
    };
    final contentUrl = _requiredString(json, 'contentUrl');
    return CloudMediaApiModel(
      id: _requiredString(json, 'id'),
      source: _optionalString(json, 'source') ?? 'unknown',
      fileName: _requiredString(json, 'fileName'),
      kind: kind,
      sizeBytes: _requiredInt(json, 'sizeBytes'),
      modifiedAt: _requiredInt(json, 'modifiedAt'),
      favoriteCount: _optionalNonNegativeInt(json, 'favoriteCount'),
      commentCount: _optionalNonNegativeInt(json, 'commentCount'),
      thumbnailUrl: _requiredString(json, 'thumbnailUrl'),
      contentUrl: contentUrl,
      directContentUrl: _optionalString(json, 'directContentUrl') ?? contentUrl,
      edgeContentUrl: _optionalString(json, 'edgeContentUrl'),
      androidDirectLeaseUrl: _optionalString(json, 'androidDirectLeaseUrl'),
    );
  }

  final String id;
  final String source;
  final String fileName;
  final CloudMediaKind kind;
  final int sizeBytes;
  final int modifiedAt;
  final int favoriteCount;
  final int commentCount;
  final String thumbnailUrl;
  final String contentUrl;
  final String directContentUrl;
  final String? edgeContentUrl;
  final String? androidDirectLeaseUrl;

  static String _requiredString(Map<String, Object?> json, String key) {
    final value = json[key];
    if (value is! String || value.trim().isEmpty) {
      throw FormatException('云端媒体数据缺少有效字段：$key');
    }
    return value;
  }

  static int _requiredInt(Map<String, Object?> json, String key) {
    final value = json[key];
    if (value is! int || value < 0) {
      throw FormatException('云端媒体数据缺少有效字段：$key');
    }
    return value;
  }

  /// 兼容客户端先于服务端发布的短暂窗口；旧服务端缺省计数按 0 展示。
  static int _optionalNonNegativeInt(Map<String, Object?> json, String key) {
    final value = json[key];
    if (value == null) return 0;
    if (value is! int || value < 0) {
      throw FormatException('云端媒体数据字段无效：$key');
    }
    return value;
  }

  static String? _optionalString(Map<String, Object?> json, String key) {
    final value = json[key];
    return value is String && value.trim().isNotEmpty ? value : null;
  }
}
