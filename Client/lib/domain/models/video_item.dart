/// 客户端使用的视频领域模型。
class VideoItem {
  const VideoItem({
    required this.id,
    required this.title,
    required this.coverUri,
    required this.streamUri,
    this.source = 'quark',
    this.httpHeaders = const <String, String>{},
    this.streamLengthBytes,
    this.fallbackStreamUri,
    this.fallbackHttpHeaders = const <String, String>{},
    this.folderPath = '',
    this.edgeStreamUri,
    this.androidDirectLeaseUri,
    this.favoriteCount = 0,
    this.commentCount = 0,
  });

  final String id;
  final String source;
  final String title;
  final String folderPath;
  final Uri coverUri;
  final Uri streamUri;
  final Map<String, String> httpHeaders;
  final int? streamLengthBytes;
  final Uri? fallbackStreamUri;
  final Map<String, String> fallbackHttpHeaders;
  final Uri? edgeStreamUri;
  final Uri? androidDirectLeaseUri;
  final int favoriteCount;
  final int commentCount;

  @override
  bool operator ==(Object other) {
    return other is VideoItem &&
        other.id == id &&
        other.source == source &&
        other.title == title &&
        other.folderPath == folderPath &&
        other.coverUri == coverUri &&
        other.streamUri == streamUri &&
        _mapsEqual(other.httpHeaders, httpHeaders) &&
        other.streamLengthBytes == streamLengthBytes &&
        other.fallbackStreamUri == fallbackStreamUri &&
        _mapsEqual(other.fallbackHttpHeaders, fallbackHttpHeaders) &&
        other.edgeStreamUri == edgeStreamUri &&
        other.androidDirectLeaseUri == androidDirectLeaseUri &&
        other.favoriteCount == favoriteCount &&
        other.commentCount == commentCount;
  }

  @override
  int get hashCode => Object.hash(
    id,
    source,
    title,
    folderPath,
    coverUri,
    streamUri,
    _mapHash(httpHeaders),
    streamLengthBytes,
    fallbackStreamUri,
    _mapHash(fallbackHttpHeaders),
    edgeStreamUri,
    androidDirectLeaseUri,
    favoriteCount,
    commentCount,
  );
}

bool _mapsEqual(Map<String, String> left, Map<String, String> right) {
  if (identical(left, right)) {
    return true;
  }
  if (left.length != right.length) {
    return false;
  }
  return left.entries.every((entry) => right[entry.key] == entry.value);
}

int _mapHash(Map<String, String> values) =>
    Object.hashAllUnordered(values.entries.map((entry) => Object.hash(entry.key, entry.value)));
