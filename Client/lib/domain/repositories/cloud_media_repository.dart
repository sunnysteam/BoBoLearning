import 'package:bobo_learning/domain/models/cloud_media_item.dart';

/// 云端媒体列表条件拉取结果。
class CloudMediaFetchResult {
  const CloudMediaFetchResult.modified({required List<CloudMediaItem> this.items, this.etag})
    : notModified = false;

  const CloudMediaFetchResult.notModified({this.etag}) : notModified = true, items = null;

  final bool notModified;
  final List<CloudMediaItem>? items;
  final String? etag;
}

/// 夸克网盘只读内容仓储。
abstract interface class CloudMediaRepository {
  Future<List<CloudMediaItem>> fetchMedia(CloudMediaKind kind);
}

/// 支持 ETag / If-None-Match 条件刷新的云端媒体仓储。
abstract interface class CloudConditionalMediaRepository implements CloudMediaRepository {
  Future<CloudMediaFetchResult> fetchMediaConditional(CloudMediaKind kind, {String? ifNoneMatch});
}

/// 仅 Android 播放前按需获取；Web 不调用，避免凭据进入浏览器。
abstract interface class CloudDirectLeaseRepository {
  Future<CloudDirectLease> fetchAndroidDirectLease(CloudMediaItem item);
}
