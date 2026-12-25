import 'dart:convert';

import 'package:bobo_learning/config/app_config.dart';
import 'package:bobo_learning/data/repositories/cloud_media_repository_impl.dart';
import 'package:bobo_learning/data/services/cloud_media_api_service.dart';
import 'package:bobo_learning/domain/models/cloud_media_item.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';

void main() {
  test('夸克媒体仓储按文件名倒序并解析为本站同源地址', () async {
    final client = MockClient((request) async {
      expect(request.url.toString(), 'https://example.test/server/api/v1/cloud/videos');
      return http.Response.bytes(
        utf8.encode('''
          {"items":[
            {"id":"1","title":"A.mp4","fileName":"A.mp4","kind":"video","sizeBytes":10,"modifiedAt":20,"favoriteCount":2,"commentCount":5,"thumbnailUrl":"/api/v1/cloud/media/1/thumbnail","contentUrl":"/api/v1/cloud/media/1/content","directContentUrl":"/api/v1/cloud/media/1/direct"},
            {"id":"2","title":"C.mp4","fileName":"C.mp4","kind":"video","sizeBytes":30,"modifiedAt":40,"favoriteCount":7,"commentCount":11,"thumbnailUrl":"/api/v1/cloud/media/2/thumbnail","contentUrl":"/api/v1/cloud/media/2/content","directContentUrl":"/api/v1/cloud/media/2/direct","edgeContentUrl":"/api/v1/cloud/media/2/direct","androidDirectLeaseUrl":"/api/v1/cloud/media/2/android-direct-lease"}
          ]}
        '''),
        200,
        headers: {'content-type': 'application/json; charset=utf-8'},
      );
    });
    final config = AppConfig.fromApiServerUrl('https://example.test/server/');
    final repository = CloudMediaRepositoryImpl(
      apiService: CloudMediaApiService(client: client, apiBaseUri: config.apiBaseUri),
      config: config,
      httpHeadersProvider: () => const {'Authorization': 'Bearer test-token'},
    );

    final items = await repository.fetchMedia(CloudMediaKind.video);

    expect(items.map((item) => item.fileName), ['C.mp4', 'A.mp4']);
    expect(items.first.favoriteCount, 7);
    expect(items.first.commentCount, 11);
    expect(
      items.first.contentUri.toString(),
      'https://example.test/server/api/v1/cloud/media/2/content',
    );
    expect(
      items.first.directContentUri.toString(),
      'https://example.test/server/api/v1/cloud/media/2/direct',
    );
    expect(items.first.httpHeaders, {'Authorization': 'Bearer test-token'});
    expect(
      items.first.edgeContentUri.toString(),
      'https://example.test/server/api/v1/cloud/media/2/direct',
    );
    expect(
      items.first.androidDirectLeaseUri.toString(),
      'https://example.test/server/api/v1/cloud/media/2/android-direct-lease',
    );
  });

  test('Android 直连租约只返回夸克地址与最小 Cookie 请求头', () async {
    final client = MockClient((request) async {
      expect(
        request.url.toString(),
        'https://example.test/server/api/v1/cloud/media/2/android-direct-lease',
      );
      return http.Response.bytes(
        utf8.encode(
          '{"url":"https://download.quark.cn/video.mp4","cookie":"__puus=temporary","playableSizeBytes":24}',
        ),
        200,
        headers: {'content-type': 'application/json; charset=utf-8'},
      );
    });
    final config = AppConfig.fromApiServerUrl('https://example.test/server/');
    final repository = CloudMediaRepositoryImpl(
      apiService: CloudMediaApiService(client: client, apiBaseUri: config.apiBaseUri),
      config: config,
    );
    final item = CloudMediaItem(
      id: '2',
      fileName: 'C.mp4',
      kind: CloudMediaKind.video,
      sizeBytes: 30,
      modifiedAt: 40,
      thumbnailUri: Uri.parse('https://example.test/thumb'),
      contentUri: Uri.parse('https://example.test/content'),
      directContentUri: Uri.parse('https://example.test/content'),
      androidDirectLeaseUri: Uri.parse(
        'https://example.test/server/api/v1/cloud/media/2/android-direct-lease',
      ),
    );

    final lease = await repository.fetchAndroidDirectLease(item);

    expect(lease.streamUri, Uri.parse('https://download.quark.cn/video.mp4'));
    expect(lease.httpHeaders, const {'Cookie': '__puus=temporary'});
    expect(lease.playableSizeBytes, 24);
    expect(lease.httpHeaders, isNot(contains('Authorization')));
  });

  test('直连租约缺少可播放长度时拒绝直连，避免绕过华为尾部裁剪', () async {
    final client = MockClient(
      (_) async => http.Response(
        '{"url":"https://download.quark.cn/video.mp4","cookie":"__puus=temporary"}',
        200,
      ),
    );
    final config = AppConfig.fromApiServerUrl('https://example.test/server/');
    final repository = CloudMediaRepositoryImpl(
      apiService: CloudMediaApiService(client: client, apiBaseUri: config.apiBaseUri),
      config: config,
    );
    final item = CloudMediaItem(
      id: '2',
      fileName: 'C.mp4',
      kind: CloudMediaKind.video,
      sizeBytes: 30,
      modifiedAt: 40,
      thumbnailUri: Uri.parse('https://example.test/thumb'),
      contentUri: Uri.parse('https://example.test/content'),
      directContentUri: Uri.parse('https://example.test/content'),
      androidDirectLeaseUri: Uri.parse('https://example.test/server/lease'),
    );

    await expectLater(
      () => repository.fetchAndroidDirectLease(item),
      throwsA(isA<CloudMediaApiException>()),
    );
  });

  test('旧服务未返回直连地址时安全回退到代理地址', () async {
    final client = MockClient(
      (_) async => http.Response.bytes(
        utf8.encode('''
          {"items":[
            {"id":"1","title":"A.mp4","fileName":"A.mp4","kind":"video","sizeBytes":10,"modifiedAt":20,"thumbnailUrl":"/thumb","contentUrl":"/content"}
          ]}
        '''),
        200,
        headers: {'content-type': 'application/json; charset=utf-8'},
      ),
    );
    final config = AppConfig.fromApiServerUrl('https://example.test/');
    final repository = CloudMediaRepositoryImpl(
      apiService: CloudMediaApiService(client: client, apiBaseUri: config.apiBaseUri),
      config: config,
    );

    final items = await repository.fetchMedia(CloudMediaKind.video);

    expect(items.single.directContentUri, items.single.contentUri);
  });

  test('夸克媒体接口优先展示后端中文错误', () async {
    final client = MockClient(
      (_) async => http.Response(
        '{"error":{"code":"quark_unauthorized","message":"夸克网盘登录已失效，请重新复制 Cookie"}}',
        503,
        headers: {'content-type': 'application/json; charset=utf-8'},
      ),
    );
    final service = CloudMediaApiService(
      client: client,
      apiBaseUri: Uri.parse('https://example.test/api/v1/'),
    );

    expect(
      () => service.fetchMedia(CloudMediaKind.photo),
      throwsA(
        isA<CloudMediaApiException>().having(
          (error) => error.message,
          '中文消息',
          '夸克网盘登录已失效，请重新复制 Cookie',
        ),
      ),
    );
  });

  test('条件拉取携带 If-None-Match 命中 304 跳过解析，200 无 ETag 清空标签', () async {
    var step = 0;
    final sentIfNoneMatch = <String?>[];
    final client = MockClient((request) async {
      sentIfNoneMatch.add(request.headers['If-None-Match']);
      step += 1;
      if (step == 1) {
        return http.Response.bytes(
          utf8.encode('''
            {"items":[
              {"id":"2","title":"C.mp4","fileName":"C.mp4","kind":"video","sizeBytes":30,"modifiedAt":40,"favoriteCount":1,"commentCount":2,"thumbnailUrl":"/thumb/2","contentUrl":"/content/2"},
              {"id":"1","title":"A.mp4","fileName":"A.mp4","kind":"video","sizeBytes":10,"modifiedAt":20,"favoriteCount":0,"commentCount":0,"thumbnailUrl":"/thumb/1","contentUrl":"/content/1"}
            ]}
          '''),
          200,
          headers: {
            'content-type': 'application/json; charset=utf-8',
            'etag': 'W/"cloud-video-1-1"',
          },
        );
      }
      if (step == 2) {
        return http.Response('', 304, headers: {'etag': 'W/"cloud-video-1-1"'});
      }
      return http.Response.bytes(
        utf8.encode('{"items":[]}'),
        200,
        headers: {'content-type': 'application/json; charset=utf-8'},
      );
    });
    final config = AppConfig.fromApiServerUrl('https://example.test/');
    final repository = CloudMediaRepositoryImpl(
      apiService: CloudMediaApiService(client: client, apiBaseUri: config.apiBaseUri),
      config: config,
    );

    final first = await repository.fetchMediaConditional(CloudMediaKind.video);
    expect(first.notModified, isFalse);
    expect(first.etag, 'W/"cloud-video-1-1"');
    expect(first.items!.map((item) => item.fileName), ['C.mp4', 'A.mp4']);

    final second = await repository.fetchMediaConditional(
      CloudMediaKind.video,
      ifNoneMatch: first.etag,
    );
    expect(second.notModified, isTrue);
    expect(second.items, isNull);
    expect(second.etag, 'W/"cloud-video-1-1"');

    final third = await repository.fetchMediaConditional(
      CloudMediaKind.video,
      ifNoneMatch: second.etag,
    );
    expect(third.notModified, isFalse);
    expect(third.items, isEmpty);
    expect(third.etag, isNull);
    expect(sentIfNoneMatch, [null, 'W/"cloud-video-1-1"', 'W/"cloud-video-1-1"']);
  });
}
