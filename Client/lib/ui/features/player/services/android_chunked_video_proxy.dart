import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math';
import 'dart:typed_data';

/// 把播放器的开放式 Range 请求转换为夸克可高速响应的固定长度分片请求。
///
/// 服务仅监听本机回环地址，并使用随机路径隔离同一设备上的其他进程。它不缓存整段
/// 视频，也不经过 134；视频字节仍由手机直接从夸克 CDN 获取。
class AndroidChunkedVideoProxy {
  AndroidChunkedVideoProxy({
    required this.sourceUri,
    required this.sourceLengthBytes,
    required Map<String, String> sourceHeaders,
    this.chunkSizeBytes = 4 * 1024 * 1024,
    this.maxChunkAttempts = 3,
    this.onProgress,
  }) : sourceHeaders = Map<String, String>.unmodifiable(sourceHeaders) {
    if (sourceLengthBytes <= 0) {
      throw ArgumentError.value(sourceLengthBytes, 'sourceLengthBytes', '必须大于 0');
    }
    if (chunkSizeBytes <= 0) {
      throw ArgumentError.value(chunkSizeBytes, 'chunkSizeBytes', '必须大于 0');
    }
    if (maxChunkAttempts <= 0) {
      throw ArgumentError.value(maxChunkAttempts, 'maxChunkAttempts', '必须大于 0');
    }
  }

  final Uri sourceUri;
  final int sourceLengthBytes;
  final Map<String, String> sourceHeaders;
  final int chunkSizeBytes;
  final int maxChunkAttempts;
  final void Function(int receivedBytes)? onProgress;

  final HttpClient _client = HttpClient()
    ..connectionTimeout = const Duration(seconds: 15)
    ..idleTimeout = const Duration(seconds: 30)
    ..maxConnectionsPerHost = 2;

  HttpServer? _server;
  Uri? _localUri;
  bool _disposed = false;

  Uri get localUri {
    final value = _localUri;
    if (value == null) {
      throw StateError('本地分片服务尚未启动');
    }
    return value;
  }

  Future<Uri> start() async {
    if (_disposed) {
      throw StateError('本地分片服务已释放');
    }
    if (_server != null) {
      return localUri;
    }
    final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0, shared: false);
    if (_disposed) {
      await server.close(force: true);
      throw StateError('本地分片服务已释放');
    }
    final token = _randomToken();
    _server = server;
    _localUri = Uri(scheme: 'http', host: 'localhost', port: server.port, path: '/$token/video');
    server.listen((request) => unawaited(_handleRequest(request, token)));
    return localUri;
  }

  Future<void> _handleRequest(HttpRequest request, String token) async {
    final response = request.response;
    if (_disposed || request.uri.path != '/$token/video') {
      response.statusCode = HttpStatus.notFound;
      await response.close();
      return;
    }
    if (request.method != 'GET' && request.method != 'HEAD') {
      response.statusCode = HttpStatus.methodNotAllowed;
      response.headers.set(HttpHeaders.allowHeader, 'GET, HEAD');
      await response.close();
      return;
    }

    final rangeHeader = request.headers.value(HttpHeaders.rangeHeader);
    final range = _resolveRange(rangeHeader, sourceLengthBytes);
    if (range == null) {
      response.statusCode = HttpStatus.requestedRangeNotSatisfiable;
      response.headers.set(HttpHeaders.contentRangeHeader, 'bytes */$sourceLengthBytes');
      response.headers.set(HttpHeaders.acceptRangesHeader, 'bytes');
      await response.close();
      return;
    }

    response.bufferOutput = false;
    response.headers
      ..set(HttpHeaders.acceptRangesHeader, 'bytes')
      ..contentType = ContentType('video', 'mp4')
      ..contentLength = range.length;
    if (rangeHeader != null) {
      response.statusCode = HttpStatus.partialContent;
      response.headers.set(
        HttpHeaders.contentRangeHeader,
        'bytes ${range.start}-${range.end}/$sourceLengthBytes',
      );
    } else {
      response.statusCode = HttpStatus.ok;
    }
    if (request.method == 'HEAD') {
      await response.close();
      return;
    }

    try {
      var cursor = range.start;
      while (!_disposed && cursor <= range.end) {
        final chunkEnd = min(cursor + chunkSizeBytes - 1, range.end);
        final bytes = await _fetchUpstreamChunkWithRetry(cursor, chunkEnd);
        response.add(bytes);
        await response.flush();
        cursor = chunkEnd + 1;
      }
      await response.close();
    } on Object {
      // 拖动、切换或返回时播放器会主动断开当前请求；直接终止对应上游分片即可。
      try {
        await response.close();
      } on Object {
        // 下游连接已经关闭，无需再次报告。
      }
    }
  }

  Future<Uint8List> _fetchUpstreamChunkWithRetry(int start, int end) async {
    Object? lastError;
    for (var attempt = 1; attempt <= maxChunkAttempts; attempt += 1) {
      try {
        return await _fetchUpstreamChunk(start, end);
      } on Object catch (error) {
        lastError = error;
        if (attempt >= maxChunkAttempts || !_isRetryable(error)) {
          rethrow;
        }
        await Future<void>.delayed(Duration(milliseconds: attempt == 1 ? 150 : 400));
      }
    }
    throw lastError ?? StateError('夸克分片读取失败');
  }

  Future<Uint8List> _fetchUpstreamChunk(int start, int end) async {
    final request = await _client.getUrl(sourceUri);
    request.followRedirects = false;
    request.headers.set(HttpHeaders.rangeHeader, 'bytes=$start-$end');
    request.headers.set(HttpHeaders.acceptEncodingHeader, 'identity');
    for (final entry in sourceHeaders.entries) {
      final name = entry.key.toLowerCase();
      if (name == HttpHeaders.hostHeader ||
          name == HttpHeaders.rangeHeader ||
          name == HttpHeaders.acceptEncodingHeader ||
          name == HttpHeaders.connectionHeader ||
          name == HttpHeaders.contentLengthHeader) {
        continue;
      }
      request.headers.set(entry.key, entry.value);
    }

    final upstream = await request.close();
    final expectedLength = end - start + 1;
    final contentRange = upstream.headers.value(HttpHeaders.contentRangeHeader);
    if (_isTransientStatus(upstream.statusCode)) {
      try {
        await upstream.drain<void>();
      } on Object {
        // 临时失败响应的正文无需参与播放，读取失败也继续按原状态重试。
      }
      throw _RetryableChunkException('夸克分片暂时不可用：${upstream.statusCode}');
    }
    if (upstream.statusCode != HttpStatus.partialContent ||
        !_matchesContentRange(contentRange, start, end) ||
        (upstream.contentLength >= 0 && upstream.contentLength != expectedLength)) {
      await upstream.drain<void>();
      throw const _RetryableChunkException('夸克分片响应不完整');
    }

    var received = 0;
    final builder = BytesBuilder(copy: false);
    await for (final bytes in upstream) {
      received += bytes.length;
      if (received > expectedLength) {
        throw const _RetryableChunkException('夸克分片响应超过预期长度');
      }
      builder.add(bytes);
      onProgress?.call(received);
    }
    if (received != expectedLength) {
      throw const _RetryableChunkException('夸克分片响应提前结束');
    }
    return builder.takeBytes();
  }

  static bool _isTransientStatus(int status) =>
      status == HttpStatus.requestTimeout ||
      status == HttpStatus.tooManyRequests ||
      status >= HttpStatus.internalServerError;

  static bool _isRetryable(Object error) =>
      error is _RetryableChunkException || error is SocketException || error is TimeoutException;

  Future<void> dispose() async {
    if (_disposed) {
      return;
    }
    _disposed = true;
    final server = _server;
    _server = null;
    _localUri = null;
    _client.close(force: true);
    await server?.close(force: true);
  }

  static _ByteRange? _resolveRange(String? value, int totalLength) {
    if (value == null) {
      return _ByteRange(0, totalLength - 1);
    }
    final match = RegExp(r'^bytes=(\d*)-(\d*)$').firstMatch(value.trim());
    if (match == null) {
      return null;
    }
    final startText = match.group(1)!;
    final endText = match.group(2)!;
    if (startText.isEmpty && endText.isEmpty) {
      return null;
    }
    if (startText.isEmpty) {
      final suffixLength = int.tryParse(endText);
      if (suffixLength == null || suffixLength <= 0) {
        return null;
      }
      final resolvedLength = min(suffixLength, totalLength);
      return _ByteRange(totalLength - resolvedLength, totalLength - 1);
    }
    final start = int.tryParse(startText);
    if (start == null || start < 0 || start >= totalLength) {
      return null;
    }
    final requestedEnd = endText.isEmpty ? totalLength - 1 : int.tryParse(endText);
    if (requestedEnd == null || requestedEnd < start) {
      return null;
    }
    return _ByteRange(start, min(requestedEnd, totalLength - 1));
  }

  static bool _matchesContentRange(String? value, int start, int end) {
    if (value == null) {
      return false;
    }
    final match = RegExp(r'^bytes (\d+)-(\d+)/(\d+|\*)$').firstMatch(value.trim());
    return match != null &&
        int.tryParse(match.group(1)!) == start &&
        int.tryParse(match.group(2)!) == end;
  }

  static String _randomToken() {
    final random = Random.secure();
    final bytes = List<int>.generate(24, (_) => random.nextInt(256), growable: false);
    return base64UrlEncode(bytes).replaceAll('=', '');
  }
}

class _RetryableChunkException implements Exception {
  const _RetryableChunkException(this.message);

  final String message;

  @override
  String toString() => message;
}

class _ByteRange {
  const _ByteRange(this.start, this.end);

  final int start;
  final int end;

  int get length => end - start + 1;
}
