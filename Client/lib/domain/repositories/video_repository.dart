import 'package:bobo_learning/domain/models/cloud_media_item.dart';
import 'package:bobo_learning/domain/models/video_item.dart';

/// 早教视频目录条件拉取结果。
class VideoFetchResult {
  const VideoFetchResult.modified({required List<VideoItem> this.items, this.etag})
    : notModified = false;

  const VideoFetchResult.notModified({this.etag}) : notModified = true, items = null;

  final bool notModified;
  final List<VideoItem>? items;
  final String? etag;
}

/// 视频目录仓储契约。
abstract interface class VideoRepository {
  Future<List<VideoItem>> fetchVideos();
}

/// 支持 ETag / If-None-Match 条件刷新的早教视频仓储。
abstract interface class ConditionalVideoRepository implements VideoRepository {
  Future<VideoFetchResult> fetchVideosConditional({String? ifNoneMatch});
}

/// 仅 Android 播放早教视频前按需获取夸克临时直连租约。
abstract interface class VideoDirectLeaseRepository {
  Future<CloudDirectLease> fetchAndroidDirectLease(VideoItem item);
}
