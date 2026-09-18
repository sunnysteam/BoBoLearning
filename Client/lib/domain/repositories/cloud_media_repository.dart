import 'package:bobo_learning/domain/models/cloud_media_item.dart';

/// 百度网盘只读内容仓储。
abstract interface class CloudMediaRepository {
  Future<List<CloudMediaItem>> fetchMedia(CloudMediaKind kind);
}

/// 仅 Android 播放前按需获取；Web 不调用，避免凭据进入浏览器。
abstract interface class CloudDirectLeaseRepository {
  Future<CloudDirectLease> fetchAndroidDirectLease(CloudMediaItem item);
}
