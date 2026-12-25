import 'dart:convert';

import 'package:bobo_learning/config/app_config.dart';
import 'package:bobo_learning/data/repositories/video_repository_impl.dart';
import 'package:bobo_learning/data/services/video_api_service.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';

void main() {
  test('Repository 将夸克早教地址解析为同源完整地址，并支持条件 304 与直连租约', () async {
    var step = 0;
    String? seenIfNoneMatch;
    final client = MockClient((request) async {
      if (request.url.path.endsWith('/android-direct-lease')) {
        return http.Response(
          jsonEncode({
            'url': 'https://download.quark.cn/early.mp4',
            'cookie': '__puus=early-token',
            'playableSizeBytes': 1024,
          }),
          200,
          headers: {'content-type': 'application/json; charset=utf-8'},
        );
      }
      step += 1;
      if (step == 1) {
        return http.Response(
          jsonEncode({
            'items': [
              {
                'id': 'fid-1',
                'source': 'quark',
                'title': '认识颜色',
                'folderPath': '颜色启蒙',
                'coverUrl': '/api/v1/cloud/media/fid-1/thumbnail',
                'streamUrl': '/api/v1/cloud/media/fid-1/content',
                'edgeStreamUrl': '/api/v1/cloud/media/fid-1/direct',
                'androidDirectLeaseUrl': '/api/v1/cloud/media/fid-1/android-direct-lease',
                'favoriteCount': 3,
                'commentCount': 2,
              },
            ],
          }),
          200,
          headers: {
            'content-type': 'application/json; charset=utf-8',
            'etag': 'W/"early-learning-1"',
          },
        );
      }
      seenIfNoneMatch = request.headers['If-None-Match'];
      return http.Response('', 304, headers: {'etag': 'W/"early-learning-1"'});
    });
    final config = AppConfig(apiBaseUri: Uri.parse('https://learning.example/server/api/v1/'));
    final repository = VideoRepositoryImpl(
      apiService: VideoApiService(client: client, apiBaseUri: config.apiBaseUri),
      config: config,
      httpHeadersProvider: () => const {'Authorization': 'Bearer test-token'},
    );

    final first = await repository.fetchVideosConditional();
    expect(first.notModified, isFalse);
    expect(first.etag, 'W/"early-learning-1"');
    final video = first.items!.single;
    expect(video.source, 'quark');
    expect(
      video.coverUri,
      Uri.parse('https://learning.example/server/api/v1/cloud/media/fid-1/thumbnail'),
    );
    expect(
      video.streamUri,
      Uri.parse('https://learning.example/server/api/v1/cloud/media/fid-1/content'),
    );
    expect(
      video.edgeStreamUri,
      Uri.parse('https://learning.example/server/api/v1/cloud/media/fid-1/direct'),
    );
    expect(
      video.androidDirectLeaseUri,
      Uri.parse('https://learning.example/server/api/v1/cloud/media/fid-1/android-direct-lease'),
    );
    expect(video.folderPath, '颜色启蒙');
    expect(video.favoriteCount, 3);
    expect(video.commentCount, 2);
    expect(video.httpHeaders, {'Authorization': 'Bearer test-token'});

    final second = await repository.fetchVideosConditional(ifNoneMatch: first.etag);
    expect(second.notModified, isTrue);
    expect(seenIfNoneMatch, 'W/"early-learning-1"');

    final lease = await repository.fetchAndroidDirectLease(video);
    expect(lease.streamUri, Uri.parse('https://download.quark.cn/early.mp4'));
    expect(lease.httpHeaders, const {'Cookie': '__puus=early-token'});
    expect(lease.playableSizeBytes, 1024);
  });
}
