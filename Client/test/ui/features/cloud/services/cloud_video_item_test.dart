import 'package:bobo_learning/domain/models/cloud_media_item.dart';
import 'package:bobo_learning/domain/repositories/cloud_media_repository.dart';
import 'package:bobo_learning/ui/features/cloud/services/cloud_video_item.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  final item = CloudMediaItem(
    id: '123',
    fileName: '旅行.mp4',
    kind: CloudMediaKind.video,
    sizeBytes: 100,
    modifiedAt: 200,
    thumbnailUri: Uri.parse('https://service.test/thumb'),
    contentUri: Uri.parse('https://service.test/content'),
    directContentUri: Uri.parse('https://service.test/direct'),
  );

  test('Android 云视频使用带百度 UA 的直连入口并保留代理回退', () {
    final video = createCloudVideoItem(item, useAndroidDirect: true);

    expect(video.streamUri, item.directContentUri);
    expect(video.httpHeaders, {'User-Agent': 'pan.baidu.com'});
    expect(video.fallbackStreamUri, item.contentUri);
    expect(video.fallbackHttpHeaders, isEmpty);
  });

  test('Web 云视频只使用 134 同源流式代理', () {
    final video = createCloudVideoItem(item, useAndroidDirect: false);

    expect(video.streamUri, item.contentUri);
    expect(video.httpHeaders, isEmpty);
    expect(video.fallbackStreamUri, isNull);
  });

  test('服务端发布边缘入口时 Web 优先边缘播放并保留 134 回退', () {
    final edgeItem = CloudMediaItem(
      id: item.id,
      fileName: item.fileName,
      kind: item.kind,
      sizeBytes: item.sizeBytes,
      modifiedAt: item.modifiedAt,
      thumbnailUri: item.thumbnailUri,
      contentUri: item.contentUri,
      directContentUri: item.directContentUri,
      edgeContentUri: Uri.parse('https://edge.test/v/ticket'),
    );

    final video = createCloudVideoItem(edgeItem, useAndroidDirect: false, useWebEdge: true);

    expect(video.streamUri, edgeItem.edgeContentUri);
    expect(video.httpHeaders, isEmpty);
    expect(video.fallbackStreamUri, edgeItem.contentUri);
    expect(video.fallbackHttpHeaders, isEmpty);
  });

  test('夸克未发布独立直链时 Android 仍使用同源代理且不携带百度请求头', () {
    final proxyOnly = CloudMediaItem(
      id: item.id,
      fileName: item.fileName,
      kind: item.kind,
      sizeBytes: item.sizeBytes,
      modifiedAt: item.modifiedAt,
      thumbnailUri: item.thumbnailUri,
      contentUri: item.contentUri,
      directContentUri: item.contentUri,
    );

    final video = createCloudVideoItem(proxyOnly, useAndroidDirect: true);

    expect(video.streamUri, proxyOnly.contentUri);
    expect(video.httpHeaders, isEmpty);
    expect(video.fallbackStreamUri, isNull);
  });

  test('存在本站登录头时 Android 禁止把令牌带到第三方直链', () {
    final authenticated = CloudMediaItem(
      id: item.id,
      fileName: item.fileName,
      kind: item.kind,
      sizeBytes: item.sizeBytes,
      modifiedAt: item.modifiedAt,
      thumbnailUri: item.thumbnailUri,
      contentUri: item.contentUri,
      directContentUri: item.directContentUri,
      httpHeaders: const {'Authorization': 'Bearer test-token'},
    );

    final video = createCloudVideoItem(authenticated, useAndroidDirect: true);

    expect(video.streamUri, authenticated.contentUri);
    expect(video.httpHeaders, authenticated.httpHeaders);
    expect(video.fallbackStreamUri, isNull);
  });

  test('Android 播放前按需换取夸克租约并保留 134 代理回退', () async {
    final leaseItem = CloudMediaItem(
      id: item.id,
      fileName: item.fileName,
      kind: item.kind,
      sizeBytes: item.sizeBytes,
      modifiedAt: item.modifiedAt,
      thumbnailUri: item.thumbnailUri,
      contentUri: item.contentUri,
      directContentUri: item.contentUri,
      androidDirectLeaseUri: Uri.parse('https://service.test/android-direct-lease'),
      httpHeaders: const {'Authorization': 'Bearer app-token'},
    );
    final repository = _LeaseRepository();

    final video = await resolveCloudVideoItem(leaseItem, repository, useAndroidDirect: true);

    expect(repository.requestCount, 1);
    expect(video.streamUri, Uri.parse('https://download.quark.cn/video.mp4'));
    expect(video.httpHeaders, const {'Cookie': '__puus=temporary'});
    expect(video.streamLengthBytes, leaseItem.sizeBytes);
    expect(video.fallbackStreamUri, leaseItem.contentUri);
    expect(video.fallbackHttpHeaders, leaseItem.httpHeaders);
    expect(video.httpHeaders, isNot(contains('Authorization')));
  });
}

class _LeaseRepository implements CloudMediaRepository, CloudDirectLeaseRepository {
  int requestCount = 0;

  @override
  Future<List<CloudMediaItem>> fetchMedia(CloudMediaKind kind) async => const [];

  @override
  Future<CloudDirectLease> fetchAndroidDirectLease(CloudMediaItem item) async {
    requestCount++;
    return CloudDirectLease(
      streamUri: Uri.parse('https://download.quark.cn/video.mp4'),
      httpHeaders: const {'Cookie': '__puus=temporary'},
      playableSizeBytes: item.sizeBytes,
    );
  }
}
