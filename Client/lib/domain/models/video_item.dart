/// 客户端使用的视频领域模型。
class VideoItem {
  const VideoItem({
    required this.id,
    required this.title,
    required this.coverUri,
    required this.streamUri,
    this.hlsUri,
    this.httpHeaders = const <String, String>{},
    this.streamLengthBytes,
    this.fallbackStreamUri,
    this.fallbackHttpHeaders = const <String, String>{},
    this.folderPath = '',
  });

  final String id;
  final String title;
  final String folderPath;
  final Uri coverUri;
  final Uri streamUri;
  final Uri? hlsUri;
  final Map<String, String> httpHeaders;
  final int? streamLengthBytes;
  final Uri? fallbackStreamUri;
  final Map<String, String> fallbackHttpHeaders;

  @override
  bool operator ==(Object other) {
    return other is VideoItem &&
        other.id == id &&
        other.title == title &&
        other.folderPath == folderPath &&
        other.coverUri == coverUri &&
        other.streamUri == streamUri &&
        other.hlsUri == hlsUri &&
        _mapsEqual(other.httpHeaders, httpHeaders) &&
        other.streamLengthBytes == streamLengthBytes &&
        other.fallbackStreamUri == fallbackStreamUri &&
        _mapsEqual(other.fallbackHttpHeaders, fallbackHttpHeaders);
  }

  @override
  int get hashCode => Object.hash(
    id,
    title,
    folderPath,
    coverUri,
    streamUri,
    hlsUri,
    _mapHash(httpHeaders),
    streamLengthBytes,
    fallbackStreamUri,
    _mapHash(fallbackHttpHeaders),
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
