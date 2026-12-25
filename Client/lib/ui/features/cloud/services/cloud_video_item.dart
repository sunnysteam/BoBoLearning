import 'package:bobo_learning/domain/models/cloud_media_item.dart';
import 'package:bobo_learning/domain/models/video_item.dart';
import 'package:bobo_learning/domain/repositories/cloud_media_repository.dart';
import 'package:bobo_learning/domain/repositories/video_repository.dart';
import 'package:flutter/foundation.dart';

/// Web 优先使用不携带凭据的边缘入口；Android 优先按需换取夸克短时直连租约，
/// 其余情况统一使用本站同源代理。
VideoItem createCloudVideoItem(
  CloudMediaItem item, {
  bool? useWebEdge,
  CloudDirectLease? androidLease,
}) {
  final edgeUri = item.edgeContentUri;
  if ((useWebEdge ?? kIsWeb) && edgeUri != null) {
    return VideoItem(
      id: 'cloud-${item.id}',
      source: item.source,
      title: item.fileName,
      coverUri: item.thumbnailUri,
      streamUri: edgeUri,
      fallbackStreamUri: item.contentUri,
      fallbackHttpHeaders: item.httpHeaders,
      favoriteCount: item.favoriteCount,
      commentCount: item.commentCount,
    );
  }
  if (androidLease != null) {
    return VideoItem(
      id: 'cloud-${item.id}',
      source: item.source,
      title: item.fileName,
      coverUri: item.thumbnailUri,
      streamUri: androidLease.streamUri,
      httpHeaders: androidLease.httpHeaders,
      streamLengthBytes: androidLease.playableSizeBytes,
      fallbackStreamUri: item.contentUri,
      fallbackHttpHeaders: item.httpHeaders,
      favoriteCount: item.favoriteCount,
      commentCount: item.commentCount,
    );
  }
  return VideoItem(
    id: 'cloud-${item.id}',
    source: item.source,
    title: item.fileName,
    coverUri: item.thumbnailUri,
    streamUri: item.contentUri,
    httpHeaders: item.httpHeaders,
    favoriteCount: item.favoriteCount,
    commentCount: item.commentCount,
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
  return createCloudVideoItem(item, useWebEdge: wantsAndroidDirect ? false : null);
}

/// 为早教视频构造面向当前平台的播放项（保留原始 fid 作为收藏与评论资源键）。
VideoItem createEarlyLearningVideoItem(
  VideoItem item, {
  bool? useWebEdge,
  CloudDirectLease? androidLease,
}) {
  final edgeUri = item.edgeStreamUri;
  if ((useWebEdge ?? kIsWeb) && edgeUri != null) {
    return VideoItem(
      id: item.id,
      source: item.source,
      title: item.title,
      folderPath: item.folderPath,
      coverUri: item.coverUri,
      streamUri: edgeUri,
      fallbackStreamUri: item.streamUri,
      fallbackHttpHeaders: item.httpHeaders,
      edgeStreamUri: item.edgeStreamUri,
      androidDirectLeaseUri: item.androidDirectLeaseUri,
      favoriteCount: item.favoriteCount,
      commentCount: item.commentCount,
    );
  }
  if (androidLease != null) {
    return VideoItem(
      id: item.id,
      source: item.source,
      title: item.title,
      folderPath: item.folderPath,
      coverUri: item.coverUri,
      streamUri: androidLease.streamUri,
      httpHeaders: androidLease.httpHeaders,
      streamLengthBytes: androidLease.playableSizeBytes,
      fallbackStreamUri: item.streamUri,
      fallbackHttpHeaders: item.httpHeaders,
      edgeStreamUri: item.edgeStreamUri,
      androidDirectLeaseUri: item.androidDirectLeaseUri,
      favoriteCount: item.favoriteCount,
      commentCount: item.commentCount,
    );
  }
  return item;
}

/// Android 播放早教视频前按需换取夸克短时直连租约；失败时无感回退到同源代理。
Future<VideoItem> resolveEarlyLearningVideoItem(
  VideoItem item,
  VideoRepository repository, {
  bool? useAndroidDirect,
}) async {
  final wantsAndroidDirect =
      useAndroidDirect ?? (!kIsWeb && defaultTargetPlatform == TargetPlatform.android);
  final VideoDirectLeaseRepository? directRepository = repository is VideoDirectLeaseRepository
      ? repository as VideoDirectLeaseRepository
      : null;
  if (wantsAndroidDirect && item.androidDirectLeaseUri != null && directRepository != null) {
    try {
      final lease = await directRepository.fetchAndroidDirectLease(item);
      return createEarlyLearningVideoItem(item, androidLease: lease, useWebEdge: false);
    } on Object {
      // 获取临时直链失败不阻断播放，回退到同源代理。
    }
  }
  return createEarlyLearningVideoItem(item, useWebEdge: wantsAndroidDirect ? false : null);
}
