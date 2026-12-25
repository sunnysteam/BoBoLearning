import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:bobo_learning/ui/features/player/services/android_chunked_video_proxy.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  test('开放式 Range 被拆为连续固定分片且保持原始响应语义', () async {
    final source = utf8.encode('abcdefghijklmnopqrstuvwxyz');
    final requestedRanges = <String>[];
    final upstream = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    upstream.listen((request) async {
      final range = request.headers.value(HttpHeaders.rangeHeader)!;
      requestedRanges.add(range);
      expect(request.headers.value(HttpHeaders.cookieHeader), '__puus=temporary');
      final match = RegExp(r'^bytes=(\d+)-(\d+)$').firstMatch(range)!;
      final start = int.parse(match.group(1)!);
      final end = int.parse(match.group(2)!);
      request.response
        ..statusCode = HttpStatus.partialContent
        ..headers.set(HttpHeaders.contentRangeHeader, 'bytes $start-$end/${source.length}')
        ..contentLength = end - start + 1
        ..add(source.sublist(start, end + 1));
      await request.response.close();
    });
    final proxy = AndroidChunkedVideoProxy(
      sourceUri: Uri.parse('http://127.0.0.1:${upstream.port}/video.mp4'),
      sourceLengthBytes: source.length,
      sourceHeaders: const {'Cookie': '__puus=temporary'},
      chunkSizeBytes: 5,
    );
    final client = HttpClient();
    addTearDown(() async {
      client.close(force: true);
      await proxy.dispose();
      await upstream.close(force: true);
    });

    final localUri = await proxy.start();
    final request = await client.getUrl(localUri);
    request.headers.set(HttpHeaders.rangeHeader, 'bytes=2-');
    final response = await request.close();
    final body = await response.fold<List<int>>(<int>[], (bytes, part) => bytes..addAll(part));

    expect(response.statusCode, HttpStatus.partialContent);
    expect(response.headers.value(HttpHeaders.contentRangeHeader), 'bytes 2-25/26');
    expect(response.contentLength, 24);
    expect(utf8.decode(body), 'cdefghijklmnopqrstuvwxyz');
    expect(requestedRanges, [
      'bytes=2-6',
      'bytes=7-11',
      'bytes=12-16',
      'bytes=17-21',
      'bytes=22-25',
    ]);
  });

  test('HEAD 和无效 Range 不触发上游下载', () async {
    var upstreamRequests = 0;
    final upstream = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    upstream.listen((request) async {
      upstreamRequests++;
      request.response.statusCode = HttpStatus.internalServerError;
      await request.response.close();
    });
    final proxy = AndroidChunkedVideoProxy(
      sourceUri: Uri.parse('http://127.0.0.1:${upstream.port}/video.mp4'),
      sourceLengthBytes: 20,
      sourceHeaders: const {},
      chunkSizeBytes: 5,
    );
    final client = HttpClient();
    addTearDown(() async {
      client.close(force: true);
      await proxy.dispose();
      await upstream.close(force: true);
    });

    final localUri = await proxy.start();
    final headRequest = await client.openUrl('HEAD', localUri);
    headRequest.headers.set(HttpHeaders.rangeHeader, 'bytes=5-10');
    final headResponse = await headRequest.close();
    await headResponse.drain<void>();
    expect(headResponse.statusCode, HttpStatus.partialContent);
    expect(headResponse.contentLength, 6);

    final invalidRequest = await client.getUrl(localUri);
    invalidRequest.headers.set(HttpHeaders.rangeHeader, 'bytes=100-');
    final invalidResponse = await invalidRequest.close();
    await invalidResponse.drain<void>();
    expect(invalidResponse.statusCode, HttpStatus.requestedRangeNotSatisfiable);
    expect(invalidResponse.headers.value(HttpHeaders.contentRangeHeader), 'bytes */20');
    expect(upstreamRequests, 0);
  });

  test('临时失败会对同一分片自动重试且上报加载进度', () async {
    final source = utf8.encode('abcdefghij');
    final requestedRanges = <String>[];
    var attempts = 0;
    var progressEvents = 0;
    final upstream = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    upstream.listen((request) async {
      final range = request.headers.value(HttpHeaders.rangeHeader)!;
      requestedRanges.add(range);
      attempts += 1;
      if (attempts == 1) {
        request.response.statusCode = HttpStatus.serviceUnavailable;
        await request.response.close();
        return;
      }
      final match = RegExp(r'^bytes=(\d+)-(\d+)$').firstMatch(range)!;
      final start = int.parse(match.group(1)!);
      final end = int.parse(match.group(2)!);
      request.response
        ..statusCode = HttpStatus.partialContent
        ..headers.set(HttpHeaders.contentRangeHeader, 'bytes $start-$end/${source.length}')
        ..contentLength = end - start + 1
        ..add(source.sublist(start, end + 1));
      await request.response.close();
    });
    final proxy = AndroidChunkedVideoProxy(
      sourceUri: Uri.parse('http://127.0.0.1:${upstream.port}/video.mp4'),
      sourceLengthBytes: source.length,
      sourceHeaders: const {},
      chunkSizeBytes: source.length,
      onProgress: (_) => progressEvents += 1,
    );
    final client = HttpClient();
    addTearDown(() async {
      client.close(force: true);
      await proxy.dispose();
      await upstream.close(force: true);
    });

    final request = await client.getUrl(await proxy.start());
    request.headers.set(HttpHeaders.rangeHeader, 'bytes=0-');
    final response = await request.close();
    final body = await response.fold<List<int>>(<int>[], (bytes, part) => bytes..addAll(part));

    expect(utf8.decode(body), 'abcdefghij');
    expect(requestedRanges, ['bytes=0-9', 'bytes=0-9']);
    expect(progressEvents, greaterThan(0));
  });

  test('开放式首片采用更小分片提速起播，后续恢复常规分片并完整按序输出', () async {
    final source = utf8.encode('0123456789abcdefghij');
    final requestedRanges = <String>[];
    final upstream = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    upstream.listen((request) async {
      final range = request.headers.value(HttpHeaders.rangeHeader)!;
      requestedRanges.add(range);
      final match = RegExp(r'^bytes=(\d+)-(\d+)$').firstMatch(range)!;
      final start = int.parse(match.group(1)!);
      final end = int.parse(match.group(2)!);
      request.response
        ..statusCode = HttpStatus.partialContent
        ..headers.set(HttpHeaders.contentRangeHeader, 'bytes $start-$end/${source.length}')
        ..contentLength = end - start + 1
        ..add(source.sublist(start, end + 1));
      await request.response.close();
    });
    final proxy = AndroidChunkedVideoProxy(
      sourceUri: Uri.parse('http://127.0.0.1:${upstream.port}/video.mp4'),
      sourceLengthBytes: source.length,
      sourceHeaders: const {},
      initialChunkSizeBytes: 3,
      chunkSizeBytes: 6,
    );
    final client = HttpClient();
    addTearDown(() async {
      client.close(force: true);
      await proxy.dispose();
      await upstream.close(force: true);
    });

    final request = await client.getUrl(await proxy.start());
    request.headers.set(HttpHeaders.rangeHeader, 'bytes=0-');
    final response = await request.close();
    final body = await response.fold<List<int>>(<int>[], (bytes, part) => bytes..addAll(part));

    expect(utf8.decode(body), '0123456789abcdefghij');
    expect(requestedRanges, [
      'bytes=0-2',
      'bytes=3-8',
      'bytes=9-14',
      'bytes=15-19',
    ]);
  });

  test('上游忽略 Range 返回 200 时立刻取消并重试，拒绝读取越界尾部', () async {
    final source = utf8.encode('abcdefghij');
    var attempts = 0;
    final upstream = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    upstream.listen((request) async {
      attempts += 1;
      if (attempts == 1) {
        // 模拟忽略 Range 返回整文件 200 且追加尾部数据。
        request.response
          ..statusCode = HttpStatus.ok
          ..add(utf8.encode('${utf8.decode(source)}model_debugVideoInfo_tail'));
        await request.response.close();
        return;
      }
      final range = request.headers.value(HttpHeaders.rangeHeader)!;
      final match = RegExp(r'^bytes=(\d+)-(\d+)$').firstMatch(range)!;
      final start = int.parse(match.group(1)!);
      final end = int.parse(match.group(2)!);
      request.response
        ..statusCode = HttpStatus.partialContent
        ..headers.set(HttpHeaders.contentRangeHeader, 'bytes $start-$end/${source.length}')
        ..contentLength = end - start + 1
        ..add(source.sublist(start, end + 1));
      await request.response.close();
    });
    final proxy = AndroidChunkedVideoProxy(
      sourceUri: Uri.parse('http://127.0.0.1:${upstream.port}/video.mp4'),
      sourceLengthBytes: source.length,
      sourceHeaders: const {},
      chunkSizeBytes: source.length,
    );
    final client = HttpClient();
    addTearDown(() async {
      client.close(force: true);
      await proxy.dispose();
      await upstream.close(force: true);
    });

    final request = await client.getUrl(await proxy.start());
    request.headers.set(HttpHeaders.rangeHeader, 'bytes=0-');
    final response = await request.close();
    final body = await response.fold<List<int>>(<int>[], (bytes, part) => bytes..addAll(part));

    expect(attempts, 2);
    expect(utf8.decode(body), 'abcdefghij');
  });

  test('释放代理立即打断在途退避重试，不再继续请求上游', () async {
    var attempts = 0;
    final firstAttemptSeen = Completer<void>();
    final upstream = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    upstream.listen((request) async {
      attempts += 1;
      if (!firstAttemptSeen.isCompleted) {
        firstAttemptSeen.complete();
      }
      request.response.statusCode = HttpStatus.serviceUnavailable;
      await request.response.close();
    });
    final proxy = AndroidChunkedVideoProxy(
      sourceUri: Uri.parse('http://127.0.0.1:${upstream.port}/video.mp4'),
      sourceLengthBytes: 20,
      sourceHeaders: const {},
      chunkSizeBytes: 4,
    );
    final client = HttpClient();
    addTearDown(() async {
      client.close(force: true);
      await proxy.dispose();
      await upstream.close(force: true);
    });

    final request = await client.getUrl(await proxy.start());
    request.headers.set(HttpHeaders.rangeHeader, 'bytes=0-');
    final responseFuture = request.close();
    unawaited(responseFuture.then<void>((_) {}, onError: (_) {}));
    await firstAttemptSeen.future;
    await proxy.dispose();
    await Future<void>.delayed(const Duration(milliseconds: 500));

    expect(attempts, 1);
  });

  test('下游断连后终止剩余分片下载且不影响后续 Seek 请求', () async {
    const chunkBytes = 64 * 1024;
    const totalLength = chunkBytes * 6;
    final requestedRanges = <String>[];
    final secondChunkGate = Completer<void>();
    final upstream = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    upstream.listen((request) async {
      final range = request.headers.value(HttpHeaders.rangeHeader)!;
      requestedRanges.add(range);
      if (range == 'bytes=${chunkBytes ~/ 2}-${chunkBytes ~/ 2 + chunkBytes - 1}') {
        await secondChunkGate.future;
      } else if (requestedRanges.length > 2) {
        await Future<void>.delayed(const Duration(milliseconds: 15));
      }
      final match = RegExp(r'^bytes=(\d+)-(\d+)$').firstMatch(range)!;
      final start = int.parse(match.group(1)!);
      final end = int.parse(match.group(2)!);
      final len = end - start + 1;
      request.response
        ..statusCode = HttpStatus.partialContent
        ..headers.set(HttpHeaders.contentRangeHeader, 'bytes $start-$end/$totalLength')
        ..contentLength = len
        ..add(List<int>.filled(len, 65));
      await request.response.close();
    });
    final proxy = AndroidChunkedVideoProxy(
      sourceUri: Uri.parse('http://127.0.0.1:${upstream.port}/video.mp4'),
      sourceLengthBytes: totalLength,
      sourceHeaders: const {},
      initialChunkSizeBytes: chunkBytes ~/ 2,
      chunkSizeBytes: chunkBytes,
    );
    final seekClient = HttpClient();
    Socket? rawSocket;
    addTearDown(() async {
      if (!secondChunkGate.isCompleted) {
        secondChunkGate.complete();
      }
      rawSocket?.destroy();
      seekClient.close(force: true);
      await proxy.dispose();
      await upstream.close(force: true);
    });

    final localUri = await proxy.start();
    rawSocket = await Socket.connect(localUri.host, localUri.port);
    rawSocket.write(
      'GET ${localUri.path} HTTP/1.1\r\n'
      'Host: ${localUri.host}:${localUri.port}\r\n'
      'Range: bytes=0-\r\n'
      'Connection: close\r\n\r\n',
    );
    await rawSocket.flush();
    final firstBytes = await rawSocket.first;
    expect(firstBytes, isNotEmpty);
    // 模拟 ExoPlayer 取消旧连接：直接销毁底层 TCP Socket 触发 RST。
    rawSocket.destroy();
    await Future<void>.delayed(const Duration(milliseconds: 50));
    secondChunkGate.complete();
    await Future<void>.delayed(const Duration(milliseconds: 200));
    // 7 个分片在收到第 1 片后断连，应及时中止后续剩余分片（不下载完整 7 片）。
    expect(requestedRanges.length, lessThan(6));

    // 后续新的 Seek 请求不受旧请求取消影响，正常返回数据。
    final seekRequest = await seekClient.getUrl(localUri);
    seekRequest.headers.set(HttpHeaders.rangeHeader, 'bytes=10-13');
    final seekResponse = await seekRequest.close();
    final body = await seekResponse.fold<List<int>>(<int>[], (bytes, part) => bytes..addAll(part));
    expect(seekResponse.statusCode, HttpStatus.partialContent);
    expect(body, [65, 65, 65, 65]);
  });

  test('同一持久连接连续发送多个 Range 请求均正常关闭并完成', () async {
    final source = utf8.encode('0123456789abcdef');
    var upstreamRequests = 0;
    final upstream = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    upstream.listen((request) async {
      upstreamRequests += 1;
      final range = request.headers.value(HttpHeaders.rangeHeader)!;
      final match = RegExp(r'^bytes=(\d+)-(\d+)$').firstMatch(range)!;
      final start = int.parse(match.group(1)!);
      final end = int.parse(match.group(2)!);
      request.response
        ..statusCode = HttpStatus.partialContent
        ..headers.set(HttpHeaders.contentRangeHeader, 'bytes $start-$end/${source.length}')
        ..contentLength = end - start + 1
        ..add(source.sublist(start, end + 1));
      await request.response.close();
    });
    final proxy = AndroidChunkedVideoProxy(
      sourceUri: Uri.parse('http://127.0.0.1:${upstream.port}/video.mp4'),
      sourceLengthBytes: source.length,
      sourceHeaders: const {},
      chunkSizeBytes: 8,
    );
    // 强制只允许 1 条持久连接，确保第二次请求复用同一底层连接。
    final client = HttpClient()..maxConnectionsPerHost = 1;
    addTearDown(() async {
      client.close(force: true);
      await proxy.dispose();
      await upstream.close(force: true);
    });

    final localUri = await proxy.start();

    final firstReq = await client.getUrl(localUri);
    firstReq.headers.set(HttpHeaders.rangeHeader, 'bytes=0-7');
    final firstRes = await firstReq.close().timeout(const Duration(seconds: 2));
    final firstBody = await firstRes.fold<List<int>>(<int>[], (b, p) => b..addAll(p));
    expect(firstRes.statusCode, HttpStatus.partialContent);
    expect(utf8.decode(firstBody), '01234567');

    final secondReq = await client.getUrl(localUri);
    secondReq.headers.set(HttpHeaders.rangeHeader, 'bytes=8-15');
    final secondRes = await secondReq.close().timeout(const Duration(seconds: 2));
    final secondBody = await secondRes.fold<List<int>>(<int>[], (b, p) => b..addAll(p));
    expect(secondRes.statusCode, HttpStatus.partialContent);
    expect(utf8.decode(secondBody), '89abcdef');
    expect(upstreamRequests, 2);
  });

  test('上游停滞且连续两次断连后，第三次 Seek 立即完成且前两次上游连接被释放', () async {
    const initialChunk = 1 * 1024 * 1024;
    const regularChunk = 4 * 1024 * 1024;
    const totalLength = initialChunk + regularChunk * 2;
    var stalledSeen = 0;
    var stalledReleased = 0;
    final stalledOne = Completer<void>();
    final stalledTwo = Completer<void>();
    final bothReleased = Completer<void>();
    final stalledSockets = <Socket>[];

    final upstream = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    upstream.listen((request) async {
      final range = request.headers.value(HttpHeaders.rangeHeader)!;
      final match = RegExp(r'^bytes=(\d+)-(\d+)$').firstMatch(range)!;
      final start = int.parse(match.group(1)!);
      final end = int.parse(match.group(2)!);
      final len = end - start + 1;
      request.response
        ..bufferOutput = false
        ..statusCode = HttpStatus.partialContent
        ..headers.set(HttpHeaders.contentRangeHeader, 'bytes $start-$end/$totalLength')
        ..contentLength = len;
      if (start == initialChunk + regularChunk) {
        stalledSeen += 1;
        // 拆出底层上游 Socket：发送 1 字节后停滞，直接监听对端强拆连接事件（onDone/onError）。
        final socket = await request.response.detachSocket(writeHeaders: true);
        stalledSockets.add(socket);
        socket.add(const [66]);
        await socket.flush();
        if (stalledSeen == 1 && !stalledOne.isCompleted) {
          stalledOne.complete();
        } else if (stalledSeen == 2 && !stalledTwo.isCompleted) {
          stalledTwo.complete();
        }
        var marked = false;
        void markReleased() {
          if (marked) return;
          marked = true;
          stalledReleased += 1;
          if (stalledReleased == 2 && !bothReleased.isCompleted) {
            bothReleased.complete();
          }
        }

        socket.listen((_) {}, onDone: markReleased, onError: (_) => markReleased());
        return;
      }
      request.response.add(List<int>.filled(len, 65));
      await request.response.close();
    });

    final proxy = AndroidChunkedVideoProxy(
      sourceUri: Uri.parse('http://127.0.0.1:${upstream.port}/video.mp4'),
      sourceLengthBytes: totalLength,
      sourceHeaders: const {},
    );
    final seekClient = HttpClient();
    final rawSockets = <Socket>[];
    addTearDown(() async {
      for (final socket in stalledSockets) {
        socket.destroy();
      }
      for (final socket in rawSockets) {
        socket.destroy();
      }
      seekClient.close(force: true);
      await proxy.dispose();
      await upstream.close(force: true);
    });

    final localUri = await proxy.start();

    Future<void> startAndDropAfterStall(Completer<void> stallGate) async {
      final socket = await Socket.connect(localUri.host, localUri.port);
      rawSockets.add(socket);
      socket.write(
        'GET ${localUri.path} HTTP/1.1\r\n'
        'Host: ${localUri.host}:${localUri.port}\r\n'
        'Range: bytes=0-\r\n'
        'Connection: close\r\n\r\n',
      );
      await socket.flush();
      final sub = socket.listen((_) {}, onError: (_) {});
      await stallGate.future.timeout(const Duration(seconds: 5));
      await sub.cancel();
      socket.destroy();
    }

    await startAndDropAfterStall(stalledOne);
    await startAndDropAfterStall(stalledTwo);

    final seekReq = await seekClient.getUrl(localUri);
    seekReq.headers.set(HttpHeaders.rangeHeader, 'bytes=10-13');
    final seekRes = await seekReq.close().timeout(const Duration(seconds: 2));
    final seekBody = await seekRes.fold<List<int>>(<int>[], (b, p) => b..addAll(p));

    expect(seekRes.statusCode, HttpStatus.partialContent);
    expect(seekBody, [65, 65, 65, 65]);
    // 强断言：两次停滞的上游 TCP Socket 均已被代理强拆关闭。
    await bothReleased.future.timeout(const Duration(seconds: 2));
    expect(stalledSeen, 2);
    expect(stalledReleased, 2);
  });

  test('单次分片连续两次响应头超时后立即释放连接，第三次重试成功完成', () async {
    final source = utf8.encode('abcdefghij');
    var attempts = 0;
    final stalledSockets = <Socket>[];
    final upstream = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    upstream.listen((request) async {
      attempts += 1;
      if (attempts <= 2) {
        // 前两次接受请求后不回任何响应头，触发响应头超时并测试连接槽是否及时归还。
        final socket = await request.response.detachSocket(writeHeaders: false);
        stalledSockets.add(socket);
        return;
      }
      final range = request.headers.value(HttpHeaders.rangeHeader)!;
      final match = RegExp(r'^bytes=(\d+)-(\d+)$').firstMatch(range)!;
      final start = int.parse(match.group(1)!);
      final end = int.parse(match.group(2)!);
      request.response
        ..statusCode = HttpStatus.partialContent
        ..headers.set(HttpHeaders.contentRangeHeader, 'bytes $start-$end/${source.length}')
        ..contentLength = end - start + 1
        ..add(source.sublist(start, end + 1));
      await request.response.close();
    });
    final proxy = AndroidChunkedVideoProxy(
      sourceUri: Uri.parse('http://127.0.0.1:${upstream.port}/video.mp4'),
      sourceLengthBytes: source.length,
      sourceHeaders: const {},
      chunkSizeBytes: source.length,
      chunkIdleReadTimeout: const Duration(milliseconds: 120),
    );
    final client = HttpClient();
    addTearDown(() async {
      for (final socket in stalledSockets) {
        socket.destroy();
      }
      client.close(force: true);
      await proxy.dispose();
      await upstream.close(force: true);
    });

    final request = await client.getUrl(await proxy.start());
    request.headers.set(HttpHeaders.rangeHeader, 'bytes=0-');
    final response = await request.close().timeout(const Duration(seconds: 3));
    final body = await response.fold<List<int>>(<int>[], (b, p) => b..addAll(p));

    expect(attempts, 3);
    expect(response.statusCode, HttpStatus.partialContent);
    expect(utf8.decode(body), 'abcdefghij');
  });

  test('无后续 GET 且未释放代理时，下游独立断连立即关闭停滞上游且不重试', () async {
    const initialChunk = 1 * 1024 * 1024;
    const regularChunk = 4 * 1024 * 1024;
    const totalLength = initialChunk + regularChunk * 2;
    var stalledAttempts = 0;
    final stalled = Completer<void>();
    final upstreamClosed = Completer<void>();
    Socket? stalledSocket;

    final upstream = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    upstream.listen((request) async {
      final range = request.headers.value(HttpHeaders.rangeHeader)!;
      final match = RegExp(r'^bytes=(\d+)-(\d+)$').firstMatch(range)!;
      final start = int.parse(match.group(1)!);
      final end = int.parse(match.group(2)!);
      final len = end - start + 1;
      request.response
        ..bufferOutput = false
        ..statusCode = HttpStatus.partialContent
        ..headers.set(HttpHeaders.contentRangeHeader, 'bytes $start-$end/$totalLength')
        ..contentLength = len;
      if (start == initialChunk + regularChunk) {
        stalledAttempts += 1;
        final socket = await request.response.detachSocket(writeHeaders: true);
        stalledSocket = socket;
        socket.listen(
          (_) {},
          onDone: () {
            if (!upstreamClosed.isCompleted) upstreamClosed.complete();
          },
          onError: (_) {
            if (!upstreamClosed.isCompleted) upstreamClosed.complete();
          },
        );
        socket.add(const [66]);
        await socket.flush();
        if (!stalled.isCompleted) stalled.complete();
        return;
      }
      request.response.add(List<int>.filled(len, 65));
      await request.response.close();
    });

    final proxy = AndroidChunkedVideoProxy(
      sourceUri: Uri.parse('http://127.0.0.1:${upstream.port}/video.mp4'),
      sourceLengthBytes: totalLength,
      sourceHeaders: const {},
      // 刻意设置 400ms 短超时，用于确认断连后不会进入任何重试。
      chunkIdleReadTimeout: const Duration(milliseconds: 400),
    );
    Socket? clientSocket;
    addTearDown(() async {
      stalledSocket?.destroy();
      clientSocket?.destroy();
      await proxy.dispose();
      await upstream.close(force: true);
    });

    final localUri = await proxy.start();
    clientSocket = await Socket.connect(localUri.host, localUri.port);
    clientSocket.write(
      'GET ${localUri.path} HTTP/1.1\r\n'
      'Host: ${localUri.host}:${localUri.port}\r\n'
      'Range: bytes=0-\r\n'
      'Connection: close\r\n\r\n',
    );
    await clientSocket.flush();
    final sub = clientSocket.listen((_) {}, onError: (_) {});

    await stalled.future.timeout(const Duration(seconds: 5));
    // 独立断开下游 TCP，不发任何新 GET，也不调用 proxy.dispose()。
    await sub.cancel();
    clientSocket.destroy();

    // 必须在远小于 400ms 超时的极短时间内立即释放上游连接，且之后等待超过重试窗口依然 0 次重试。
    await upstreamClosed.future.timeout(const Duration(milliseconds: 300));
    await Future<void>.delayed(const Duration(milliseconds: 600));
    expect(stalledAttempts, 1);
  });
}
