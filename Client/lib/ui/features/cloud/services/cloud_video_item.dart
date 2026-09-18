import 'package:bobo_learning/domain/models/cloud_media_item.dart';
import 'package:bobo_learning/domain/models/video_item.dart';
import 'package:bobo_learning/domain/repositories/cloud_media_repository.dart';
import 'package:flutter/foundation.dart';

const Map<String, String> _baiduDownloadHeaders = <String, String>{'User-Agent': 'pan.baidu.com'};

/// Web 优先使用不携带凭据的边缘入口；Android 的百度直连仍保持原有安全约束。
VideoItem createCloudVideoItem(
  CloudMediaItem item, {
  bool? useAndroidDirect,
  bool? useWebEdge,
  CloudDirectLease? androidLease,
}) {
  final edgeUri = item.edgeContentUri;
  if ((useWebEdge ?? kIsWeb) && edgeUri != null) {
    return VideoItem(
      id: 'cloud-${item.id}',
      title: item.fileName,
      coverUri: item.thumbnailUri,
      streamUri: edgeUri,
      fallbackStreamUri: item.contentUri,
      fallbackHttpHeaders: item.httpHeaders,
    );
  }
  if (androidLease != null) {
    return VideoItem(
      id: 'cloud-${item.id}',
      title: item.fileName,
      coverUri: item.thumbnailUri,
      streamUri: androidLease.streamUri,
      httpHeaders: androidLease.httpHeaders,
      streamLengthBytes: androidLease.playableSizeBytes,
      fallbackStreamUri: item.contentUri,
      fallbackHttpHeaders: item.httpHeaders,
    );
  }
  final platformWantsDirect =
      useAndroidDirect ?? (!kIsWeb && defaultTargetPlatform == TargetPlatform.android);
  // Android 的 307 直连可能把自定义请求头继续带到网盘 CDN；存在本站登录头时改走代理，
  // 避免把 Bearer Token 泄露给第三方域名。
  final shouldUseDirect =
      platformWantsDirect && item.httpHeaders.isEmpty && item.directContentUri != item.contentUri;
  return VideoItem(
    id: 'cloud-${item.id}',
    title: item.fileName,
    coverUri: item.thumbnailUri,
    streamUri: shouldUseDirect ? item.directContentUri : item.contentUri,
    httpHeaders: shouldUseDirect ? _baiduDownloadHeaders : item.httpHeaders,
    fallbackStreamUri: shouldUseDirect ? item.contentUri : null,
    fallbackHttpHeaders: shouldUseDirect ? item.httpHeaders : const <String, String>{},
  );
}

/// Android 在真正创建播放器前才获取直连租约；失败时无感回退到 134 代理。
Future<VideoItem> resolveCloudVideoItem(
  CloudMediaItem item,
  CloudMediaRepository repository, {
  bool? useAndroidDirect,
}) async {
  final wantsAndroidDirect =
      useAndroidDirect ?? (!kIsWeb && defaultTargetPlatform == TargetPlatform.android);
  final CloudDirectLeaseRepository? directRepository = repository is CloudDirectLeaseRepository
      ? repository as CloudDirectLeaseRepository
      : null;
  if (wantsAndroidDirect && item.androidDirectLeaseUri != null && directRepository != null) {
    try {
      final lease = await directRepository.fetchAndroidDirectLease(item);
      return createCloudVideoItem(item, androidLease: lease, useWebEdge: false);
    } on Object {
      // 获取临时直链失败不阻断播放，现有 134 代理继续作为可靠回退。
    }
  }
  return createCloudVideoItem(item, useAndroidDirect: useAndroidDirect);
}
