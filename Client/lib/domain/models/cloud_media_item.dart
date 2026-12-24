/// 夸克网盘内容类型。
enum CloudMediaKind { video, photo }

/// 客户端使用的夸克网盘只读媒体模型。
class CloudMediaItem {
  const CloudMediaItem({
    required this.id,
    required this.fileName,
    required this.kind,
    required this.sizeBytes,
    required this.modifiedAt,
    required this.thumbnailUri,
    required this.contentUri,
    required this.directContentUri,
    this.edgeContentUri,
    this.androidDirectLeaseUri,
    this.httpHeaders = const <String, String>{},
    this.source = 'unknown',
    this.favoriteCount = 0,
    this.commentCount = 0,
  });

  final String id;
  final String source;
  final String fileName;
  final CloudMediaKind kind;
  final int sizeBytes;
  final int modifiedAt;
  final int favoriteCount;
  final int commentCount;
  final Uri thumbnailUri;
  final Uri contentUri;
  final Uri directContentUri;
  final Uri? edgeContentUri;
  final Uri? androidDirectLeaseUri;
  final Map<String, String> httpHeaders;
}

/// Android 单次直连夸克媒体所需的短时地址与最小请求头。
class CloudDirectLease {
  const CloudDirectLease({
    required this.streamUri,
    required this.httpHeaders,
    required this.playableSizeBytes,
  });

  final Uri streamUri;
  final Map<String, String> httpHeaders;
  final int playableSizeBytes;
}
