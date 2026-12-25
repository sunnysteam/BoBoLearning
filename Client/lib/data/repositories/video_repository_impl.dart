import 'package:bobo_learning/config/app_config.dart';
import 'package:bobo_learning/data/services/video_api_service.dart';
import 'package:bobo_learning/domain/models/cloud_media_item.dart';
import 'package:bobo_learning/domain/models/video_item.dart';
import 'package:bobo_learning/domain/repositories/video_repository.dart';

/// 视频仓储默认实现。
class VideoRepositoryImpl implements ConditionalVideoRepository, VideoDirectLeaseRepository {
  const VideoRepositoryImpl({
    required this._apiService,
    required this._config,
    this.httpHeadersProvider = _emptyHeaders,
  });

  final VideoApiService _apiService;
  final AppConfig _config;
  final Map<String, String> Function() httpHeadersProvider;

  @override
  Future<List<VideoItem>> fetchVideos() async {
    final result = await fetchVideosConditional();
    if (result.notModified || result.items == null) {
      throw const VideoApiException('视频列表返回了意外的 304 响应');
    }
    return result.items!;
  }

  @override
  Future<VideoFetchResult> fetchVideosConditional({String? ifNoneMatch}) async {
    final response = await _apiService.fetchVideosConditional(ifNoneMatch: ifNoneMatch);
    if (response.notModified) {
      return VideoFetchResult.notModified(etag: response.etag);
    }
    final models = response.items ?? const [];
    final httpHeaders = Map<String, String>.unmodifiable(httpHeadersProvider());
    final items = models
        .map(
          (model) => VideoItem(
            id: model.id,
            source: model.source,
            title: model.title,
            folderPath: model.folderPath,
            coverUri: _config.resolveResource(model.coverUrl),
            streamUri: _config.resolveResource(model.streamUrl),
            edgeStreamUri: model.edgeStreamUrl == null
                ? null
                : _config.resolveResource(model.edgeStreamUrl!),
            androidDirectLeaseUri: model.androidDirectLeaseUrl == null
                ? null
                : _config.resolveResource(model.androidDirectLeaseUrl!),
            favoriteCount: model.favoriteCount,
            commentCount: model.commentCount,
            httpHeaders: httpHeaders,
          ),
        )
        .toList(growable: false);
    return VideoFetchResult.modified(items: List.unmodifiable(items), etag: response.etag);
  }

  @override
  Future<CloudDirectLease> fetchAndroidDirectLease(VideoItem item) async {
    final leaseUri = item.androidDirectLeaseUri;
    if (leaseUri == null) {
      throw const VideoApiException('当前视频没有客户端直连入口');
    }
    final lease = await _apiService.fetchAndroidDirectLease(leaseUri);
    final streamUri = Uri.tryParse(lease.url);
    if (streamUri == null || streamUri.scheme != 'https' || streamUri.host.isEmpty) {
      throw const VideoApiException('客户端直连地址不是有效的 HTTPS 地址');
    }
    final playableSizeBytes = lease.playableSizeBytes;
    if (playableSizeBytes == null || playableSizeBytes <= 0) {
      throw const VideoApiException('客户端直连地址缺少有效的可播放长度');
    }
    return CloudDirectLease(
      streamUri: streamUri,
      httpHeaders: Map.unmodifiable(<String, String>{'Cookie': lease.cookie}),
      playableSizeBytes: playableSizeBytes,
    );
  }
}

Map<String, String> _emptyHeaders() => const {};
