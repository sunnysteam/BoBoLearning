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
    int? initialChunkSizeBytes,
    this.maxChunkAttempts = 3,
    this.chunkIdleReadTimeout = const Duration(seconds: 20),
    this.onProgress,
  }) : sourceHeaders = Map<String, String>.unmodifiable(sourceHeaders),
       initialChunkSizeBytes = min(initialChunkSizeBytes ?? _defaultInitialChunkSizeBytes, chunkSizeBytes) {
    if (sourceLengthBytes <= 0) {
      throw ArgumentError.value(sourceLengthBytes, 'sourceLengthBytes', '必须大于 0');
    }
    if (chunkSizeBytes <= 0) {
      throw ArgumentError.value(chunkSizeBytes, 'chunkSizeBytes', '必须大于 0');
    }
    if (this.initialChunkSizeBytes <= 0) {
      throw ArgumentError.value(initialChunkSizeBytes, 'initialChunkSizeBytes', '必须大于 0');
    }
    if (maxChunkAttempts <= 0) {
      throw ArgumentError.value(maxChunkAttempts, 'maxChunkAttempts', '必须大于 0');
    }
    if (chunkIdleReadTimeout <= Duration.zero) {
      throw ArgumentError.value(chunkIdleReadTimeout, 'chunkIdleReadTimeout', '必须大于 0');
    }
  }

  static const int _defaultInitialChunkSizeBytes = 1 * 1024 * 1024;

  final Uri sourceUri;
  final int sourceLengthBytes;
  final Map<String, String> sourceHeaders;
  final int chunkSizeBytes;
  final int initialChunkSizeBytes;
  final int maxChunkAttempts;
  final Duration chunkIdleReadTimeout;
  final void Function(int receivedBytes)? onProgress;

  final Set<_RequestSession> _activeSessions = <_RequestSession>{};
  _RequestSession? _latestGetSession;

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

    // 同一代理专属服务单个播放器；新 GET（如 Seek 或头部探测后跳尾部 moov）到来时，
    // 立即中止并强制关闭旧未完成 GET 的独立上游连接池，彻底防止旧阻塞流耗尽连接。
    final previousGet = _latestGetSession;
    if (previousGet != null && !previousGet.isClosed) {
      previousGet.cancel();
    }

    // 对本机回环 GET 显式声明 Connection: close 并拆出底层 Socket 实时监听读关闭，
    // 解决 Dart HttpServer 在等待停滞上游期间无法独立感知下游 TCP 断连的问题；
    // 上游夸克 CDN 仍通过每请求独立的 HttpClient 保持 2 路 HTTPS Keep-Alive 连接复用。
    response.headers.set(HttpHeaders.connectionHeader, 'close');
    final session = _RequestSession();
    _latestGetSession = session;
    _activeSessions.add(session);

    Socket? downstream;
    StreamSubscription<Uint8List>? downstreamSub;
    var streamCompleted = false;
    try {
      downstream = await response.detachSocket(writeHeaders: true);
      downstreamSub = downstream.listen(
        (_) {},
        onDone: () {
          if (!streamCompleted) {
            session.cancel();
          }
        },
        onError: (_) => session.cancel(),
        cancelOnError: true,
      );

      final chunks = _planChunks(range);
      Future<Uint8List>? prefetchedNext;
      var prefetchedIndex = -1;

      for (var index = 0; index < chunks.length; index += 1) {
        if (_disposed || session.isCancelled) {
          break;
        }
        final current = chunks[index];
        final Future<Uint8List> currentFuture =
            prefetchedIndex == index && prefetchedNext != null
                ? prefetchedNext
                : _fetchUpstreamChunkWithRetry(current.start, current.end, session);
        prefetchedNext = null;
        prefetchedIndex = -1;

        final bytes = await currentFuture;
        if (_disposed || session.isCancelled) {
          break;
        }

        // 首片（index == 0）可能仅用于播放器探测头部或快速 Seek，确认进入后续连续读取后再启动 1 片预取。
        if (index >= 1 && index + 1 < chunks.length && !_disposed && !session.isCancelled) {
          final next = chunks[index + 1];
          prefetchedIndex = index + 1;
          final nextFuture = _fetchUpstreamChunkWithRetry(next.start, next.end, session);
          // 防止当前写入失败或取消后预取异常变成未捕获错误。
          unawaited(nextFuture.then<void>((_) {}, onError: (_) {}));
          prefetchedNext = nextFuture;
        }

        downstream.add(bytes);
        await downstream.flush();
      }
      if (!_disposed && !session.isCancelled) {
        streamCompleted = true;
        await downstream.flush();
        await downstream.close();
      } else {
        downstream.destroy();
      }
    } on _CancelledRequestException {
      session.cancel();
      downstream?.destroy();
    } on Object {
      // 拖动、切换或返回时播放器会主动断开当前请求；立即取消并强制关闭该请求的独立上游连接。
      session.cancel();
      downstream?.destroy();
    } finally {
      unawaited(downstreamSub?.cancel());
      if (!streamCompleted) {
        session.cancel();
      }
      session.close();
      _activeSessions.remove(session);
      if (identical(_latestGetSession, session)) {
        _latestGetSession = null;
      }
    }
  }

  List<_ByteRange> _planChunks(_ByteRange range) {
    final chunks = <_ByteRange>[];
    var cursor = range.start;
    var isFirstChunk = true;
    while (cursor <= range.end) {
      final limit = isFirstChunk && range.start == 0 && range.isOpenEnded
          ? initialChunkSizeBytes
          : chunkSizeBytes;
      final chunkEnd = min(cursor + limit - 1, range.end);
      chunks.add(_ByteRange(cursor, chunkEnd));
      cursor = chunkEnd + 1;
      isFirstChunk = false;
    }
    return chunks;
  }

  Future<Uint8List> _fetchUpstreamChunkWithRetry(
    int start,
    int end,
    _RequestSession session,
  ) async {
    Object? lastError;
    for (var attempt = 1; attempt <= maxChunkAttempts; attempt += 1) {
      if (_disposed || session.isCancelled) {
        throw const _CancelledRequestException();
      }
      try {
        return await _fetchUpstreamChunk(start, end, session);
      } on _CancelledRequestException {
        rethrow;
      } on Object catch (error) {
        if (_disposed || session.isCancelled) {
          throw const _CancelledRequestException();
        }
        lastError = error;
        if (attempt >= maxChunkAttempts || !_isRetryable(error)) {
          rethrow;
        }
        if (error is TimeoutException) {
          // Dart HttpClientRequest.abort() 在 close() 之后无法强制销毁已挂起的底层 Socket；
          // 超时重试前重建该请求的独立 HttpClient 并强拆旧连接，避免 2 路连接槽被卡死占满。
          session.resetClient();
        }
        final survived = await session.wait(Duration(milliseconds: attempt == 1 ? 150 : 400));
        if (!survived || _disposed) {
          throw const _CancelledRequestException();
        }
      }
    }
    throw lastError ?? StateError('夸克分片读取失败');
  }

  Future<Uint8List> _fetchUpstreamChunk(
    int start,
    int end,
    _RequestSession session,
  ) async {
    if (_disposed || session.isCancelled) {
      throw const _CancelledRequestException();
    }
    final request = await session.client.getUrl(sourceUri);
    final unregisterRequest = session.registerRequest(request);
    try {
      if (_disposed || session.isCancelled) {
        request.abort();
        throw const _CancelledRequestException();
      }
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

      final upstream = await request.close().timeout(
        chunkIdleReadTimeout,
        onTimeout: () {
          try {
            request.abort();
          } on Object {
            // 忽略已关闭请求的 abort 异常。
          }
          throw TimeoutException('夸克分片响应头超时', chunkIdleReadTimeout);
        },
      );
      if (_disposed || session.isCancelled) {
        await _abortResponseStream(upstream);
        throw const _CancelledRequestException();
      }
      final expectedLength = end - start + 1;
      final contentRange = upstream.headers.value(HttpHeaders.contentRangeHeader);
      if (_isTransientStatus(upstream.statusCode)) {
        await _abortResponseStream(upstream);
        throw _RetryableChunkException('夸克分片暂时不可用：${upstream.statusCode}');
      }
      if (upstream.statusCode != HttpStatus.partialContent ||
          !_matchesContentRange(contentRange, start, end) ||
          (upstream.contentLength >= 0 && upstream.contentLength != expectedLength)) {
        // 严禁对异常响应调用 drain()，防止上游忽略 Range 返回整部视频时把尾部私有数据一并下载。
        await _abortResponseStream(upstream);
        throw const _RetryableChunkException('夸克分片响应不完整');
      }

      final buffer = Uint8List(expectedLength);
      var received = 0;
      final completer = Completer<Uint8List>();
      Timer? idleTimer;
      late final StreamSubscription<List<int>> subscription;
      late final VoidCallback unregisterSubscription;

      void fail(Object error) {
        idleTimer?.cancel();
        if (!completer.isCompleted) {
          completer.completeError(error);
        }
      }

      void armIdleTimer() {
        idleTimer?.cancel();
        idleTimer = Timer(chunkIdleReadTimeout, () {
          try {
            request.abort();
          } on Object {
            // 忽略已关闭请求的 abort 异常。
          }
          unawaited(subscription.cancel());
          fail(TimeoutException('夸克分片读取超时', chunkIdleReadTimeout));
        });
      }

      armIdleTimer();
      subscription = upstream.listen(
        (bytes) {
          if (_disposed || session.isCancelled) {
            unawaited(subscription.cancel());
            fail(const _CancelledRequestException());
            return;
          }
          if (received + bytes.length > expectedLength) {
            unawaited(subscription.cancel());
            fail(const _RetryableChunkException('夸克分片响应超过预期长度'));
            return;
          }
          armIdleTimer();
          buffer.setRange(received, received + bytes.length, bytes);
          received += bytes.length;
          onProgress?.call(received);
        },
        onError: (Object error, StackTrace _) {
          if (_disposed || session.isCancelled) {
            fail(const _CancelledRequestException());
          } else {
            fail(error);
          }
        },
        onDone: () {
          idleTimer?.cancel();
          if (_disposed || session.isCancelled) {
            fail(const _CancelledRequestException());
          } else if (received != expectedLength) {
            fail(const _RetryableChunkException('夸克分片响应提前结束'));
          } else if (!completer.isCompleted) {
            completer.complete(buffer);
          }
        },
        cancelOnError: true,
      );

      unregisterSubscription = session.registerSubscription(
        subscription,
        onCancelled: () => fail(const _CancelledRequestException()),
      );

      try {
        return await completer.future;
      } finally {
        idleTimer?.cancel();
        unregisterSubscription();
      }
    } finally {
      unregisterRequest();
    }
  }

  static Future<void> _abortResponseStream(HttpClientResponse response) async {
    try {
      final sub = response.listen((_) {}, onError: (_) {}, cancelOnError: true);
      await sub.cancel();
    } on Object {
      // 上游连接已经中断，忽略清理异常。
    }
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
    _latestGetSession = null;
    for (final session in _activeSessions.toList(growable: false)) {
      session.cancel();
      session.close();
    }
    _activeSessions.clear();
    final server = _server;
    _server = null;
    _localUri = null;
    await server?.close(force: true);
  }

  static _ByteRange? _resolveRange(String? value, int totalLength) {
    if (value == null) {
      return _ByteRange(0, totalLength - 1, isOpenEnded: true);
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
    final isOpenEnded = endText.isEmpty;
    final requestedEnd = isOpenEnded ? totalLength - 1 : int.tryParse(endText);
    if (requestedEnd == null || requestedEnd < start) {
      return null;
    }
    return _ByteRange(start, min(requestedEnd, totalLength - 1), isOpenEnded: isOpenEnded);
  }

  static bool _matchesContentRange(String? value, int start, int end) {
    if (value == null) {
      return false;
    }
    final match = RegExp(r'^bytes (\d+)-(\d+)/(\d+|\*)$').firstMatch(value.trim());
    if (match == null ||
        int.tryParse(match.group(1)!) != start ||
        int.tryParse(match.group(2)!) != end) {
      return false;
    }
    final total = match.group(3)!;
    if (total == '*') {
      return true;
    }
    final parsedTotal = int.tryParse(total);
    return parsedTotal != null && parsedTotal > end;
  }

  static String _randomToken() {
    final random = Random.secure();
    final bytes = List<int>.generate(24, (_) => random.nextInt(256), growable: false);
    return base64UrlEncode(bytes).replaceAll('=', '');
  }
}

typedef VoidCallback = void Function();

/// 单个下游 GET 请求的隔离会话：自带独立 HttpClient（最多 2 路连接），
/// 一旦取消可立即 `close(force: true)` 强拆该会话下所有挂起或停滞的上游 Socket，
/// 彻底避免旧请求占满连接池阻塞后续 Seek。
class _RequestSession {
  HttpClient _client = _createClient();

  static HttpClient _createClient() => HttpClient()
    ..connectionTimeout = const Duration(seconds: 15)
    ..idleTimeout = const Duration(seconds: 30)
    ..maxConnectionsPerHost = 2;

  HttpClient get client => _client;

  void resetClient() {
    if (_cancelled || _closed) {
      return;
    }
    final oldClient = _client;
    _client = _createClient();
    oldClient.close(force: true);
  }

  bool _cancelled = false;
  bool _closed = false;
  final Set<HttpClientRequest> _requests = <HttpClientRequest>{};
  final Set<VoidCallback> _cancelCallbacks = <VoidCallback>{};

  bool get isCancelled => _cancelled;
  bool get isClosed => _closed;

  VoidCallback registerRequest(HttpClientRequest request) {
    if (_cancelled) {
      try {
        request.abort();
      } on Object {
        // 忽略已关闭请求的 abort 异常。
      }
      return () {};
    }
    _requests.add(request);
    return () => _requests.remove(request);
  }

  VoidCallback registerSubscription(
    StreamSubscription<List<int>> subscription, {
    required VoidCallback onCancelled,
  }) {
    void abort() {
      unawaited(subscription.cancel());
      onCancelled();
    }

    if (_cancelled) {
      abort();
      return () {};
    }
    _cancelCallbacks.add(abort);
    return () => _cancelCallbacks.remove(abort);
  }

  Future<bool> wait(Duration duration) {
    if (_cancelled) {
      return Future<bool>.value(false);
    }
    final completer = Completer<bool>();
    late final VoidCallback unregister;
    final timer = Timer(duration, () {
      unregister();
      if (!completer.isCompleted) {
        completer.complete(true);
      }
    });
    void onCancel() {
      timer.cancel();
      if (!completer.isCompleted) {
        completer.complete(false);
      }
    }

    _cancelCallbacks.add(onCancel);
    unregister = () => _cancelCallbacks.remove(onCancel);
    return completer.future;
  }

  void cancel() {
    if (_cancelled) {
      return;
    }
    _cancelled = true;
    for (final request in _requests.toList(growable: false)) {
      try {
        request.abort();
      } on Object {
        // 忽略底层连接已关闭时的异常。
      }
    }
    _requests.clear();
    for (final callback in _cancelCallbacks.toList(growable: false)) {
      callback();
    }
    _cancelCallbacks.clear();
    // 强制关闭该会话独立的 HttpClient，确保已收到响应头但停滞的上游 Socket 立刻销毁释放。
    _client.close(force: true);
  }

  void close() {
    if (_closed) {
      return;
    }
    _closed = true;
    _client.close(force: _cancelled);
  }
}

class _CancelledRequestException implements Exception {
  const _CancelledRequestException();
}

class _RetryableChunkException implements Exception {
  const _RetryableChunkException(this.message);

  final String message;

  @override
  String toString() => message;
}

class _ByteRange {
  const _ByteRange(this.start, this.end, {this.isOpenEnded = false});

  final int start;
  final int end;
  final bool isOpenEnded;

  int get length => end - start + 1;
}
