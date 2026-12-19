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
}
