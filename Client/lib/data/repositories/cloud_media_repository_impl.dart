import 'package:bobo_learning/config/app_config.dart';
import 'package:bobo_learning/data/services/cloud_media_api_service.dart';
import 'package:bobo_learning/domain/models/cloud_media_item.dart';
import 'package:bobo_learning/domain/repositories/cloud_media_repository.dart';

/// 夸克网盘内容仓储默认实现。
class CloudMediaRepositoryImpl
    implements CloudConditionalMediaRepository, CloudDirectLeaseRepository {
  const CloudMediaRepositoryImpl({
    required this.apiService,
    required this.config,
    this.httpHeadersProvider = _emptyHeaders,
  });

  final CloudMediaApiService apiService;
  final AppConfig config;
  final Map<String, String> Function() httpHeadersProvider;

  @override
  Future<List<CloudMediaItem>> fetchMedia(CloudMediaKind kind) async {
    final result = await fetchMediaConditional(kind);
    if (result.notModified || result.items == null) {
      throw const CloudMediaApiException('云端内容列表返回了意外的 304 响应');
    }
    return result.items!;
  }

  @override
  Future<CloudMediaFetchResult> fetchMediaConditional(
    CloudMediaKind kind, {
    String? ifNoneMatch,
  }) async {
    final response = await apiService.fetchMediaConditional(kind, ifNoneMatch: ifNoneMatch);
    if (response.notModified) {
      return CloudMediaFetchResult.notModified(etag: response.etag);
    }
    final models = response.items ?? const [];
    final httpHeaders = Map<String, String>.unmodifiable(httpHeadersProvider());
    final items = models
        .where((model) => model.kind == kind)
        .map(
          (model) => CloudMediaItem(
            id: model.id,
            source: model.source,
            fileName: model.fileName,
            kind: model.kind,
            sizeBytes: model.sizeBytes,
            modifiedAt: model.modifiedAt,
            favoriteCount: model.favoriteCount,
            commentCount: model.commentCount,
            thumbnailUri: config.resolveResource(model.thumbnailUrl),
            contentUri: config.resolveResource(model.contentUrl),
            directContentUri: config.resolveResource(model.directContentUrl),
            edgeContentUri: model.edgeContentUrl == null
                ? null
                : config.resolveResource(model.edgeContentUrl!),
            androidDirectLeaseUri: model.androidDirectLeaseUrl == null
                ? null
                : config.resolveResource(model.androidDirectLeaseUrl!),
            httpHeaders: httpHeaders,
          ),
        )
        .toList(growable: true);
    if (!_isSortedDescending(items)) {
      items.sort(_compareCloudMediaItems);
    }
    return CloudMediaFetchResult.modified(items: List.unmodifiable(items), etag: response.etag);
  }

  @override
  Future<CloudDirectLease> fetchAndroidDirectLease(CloudMediaItem item) async {
    final leaseUri = item.androidDirectLeaseUri;
    if (leaseUri == null) {
      throw const CloudMediaApiException('当前视频没有客户端直连入口');
    }
    final lease = await apiService.fetchAndroidDirectLease(leaseUri);
    final streamUri = Uri.tryParse(lease.url);
    if (streamUri == null || streamUri.scheme != 'https' || streamUri.host.isEmpty) {
      throw const CloudMediaApiException('客户端直连地址不是有效的 HTTPS 地址');
    }
    final playableSizeBytes = lease.playableSizeBytes;
    if (playableSizeBytes == null || playableSizeBytes <= 0) {
      throw const CloudMediaApiException('客户端直连地址缺少有效的可播放长度');
    }
    return CloudDirectLease(
      streamUri: streamUri,
      httpHeaders: Map.unmodifiable(<String, String>{'Cookie': lease.cookie}),
      playableSizeBytes: playableSizeBytes,
    );
  }
}

Map<String, String> _emptyHeaders() => const {};

int _compareCloudMediaItems(CloudMediaItem left, CloudMediaItem right) {
  final normalized = right.fileName.toLowerCase().compareTo(left.fileName.toLowerCase());
  return normalized != 0 ? normalized : right.fileName.compareTo(left.fileName);
}

bool _isSortedDescending(List<CloudMediaItem> items) {
  for (var index = 1; index < items.length; index += 1) {
    if (_compareCloudMediaItems(items[index - 1], items[index]) > 0) {
      return false;
    }
  }
  return true;
}
