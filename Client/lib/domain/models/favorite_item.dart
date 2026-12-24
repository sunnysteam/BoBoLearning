import 'package:bobo_learning/config/app_config.dart';

enum FavoriteCategory {
  earlyLearning('early_learning', '菠萝早教'),
  cloudVideo('cloud_video', '菠萝视频'),
  cloudPhoto('cloud_photo', '菠萝相册');

  const FavoriteCategory(this.value, this.label);
  final String value;
  final String label;
}

/// 来源参与唯一键，避免本地、不同网盘的同名 ID 混为同一资源。
class FavoriteRef {
  const FavoriteRef({required this.category, required this.source, required this.mediaId});
  final FavoriteCategory category;
  final String source;
  final String mediaId;

  Map<String, Object> toJson() => {
    'category': category.value,
    'source': source,
    'mediaId': mediaId,
  };

  @override
  bool operator ==(Object other) =>
      other is FavoriteRef &&
      category == other.category &&
      source == other.source &&
      mediaId == other.mediaId;
  @override
  int get hashCode => Object.hash(category, source, mediaId);
}

class FavoriteItem {
  const FavoriteItem({
    required this.ref,
    required this.title,
    required this.createdAt,
    this.coverUri,
    this.available = true,
  });
  factory FavoriteItem.fromJson(Map<String, dynamic> json, AppConfig config) {
    final category = FavoriteCategory.values
        .where((item) => item.value == json['category'])
        .firstOrNull;
    final source = json['source'];
    final id = json['mediaId'];
    final title = json['title'];
    final time = json['createdAt'];
    final available = json['available'];
    final cover = json['coverUrl'];
    // 兼容老数据库中可能残留的历史只读/可取消收藏来源（available=false），避免整批收藏解析失败。
    if (category == null ||
        source is! String ||
        !['local', 'quark', 'baidu'].contains(source) ||
        id is! String ||
        id.isEmpty ||
        title is! String ||
        time is! int ||
        available is! bool ||
        (cover != null && cover is! String)) {
      throw const FormatException('收藏数据格式不正确');
    }
    return FavoriteItem(
      ref: FavoriteRef(category: category, source: source, mediaId: id),
      title: title,
      createdAt: DateTime.fromMillisecondsSinceEpoch(time * 1000),
      coverUri: cover is String ? config.resolveResource(cover) : null,
      available: available,
    );
  }
  final FavoriteRef ref;
  final String title;
  final DateTime createdAt;
  final Uri? coverUri;
  final bool available;
}
