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

  test('未配置边缘入口时 Web 云视频使用 134 同源流式代理', () {
    final video = createCloudVideoItem(item, useWebEdge: false);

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

    final video = createCloudVideoItem(edgeItem, useWebEdge: true);

    expect(video.streamUri, edgeItem.edgeContentUri);
    expect(video.httpHeaders, isEmpty);
    expect(video.fallbackStreamUri, edgeItem.contentUri);
    expect(video.fallbackHttpHeaders, isEmpty);
  });

  test('未获取夸克直连租约时 Android 使用本站同源代理且保留登录头', () {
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

    final video = createCloudVideoItem(authenticated, useWebEdge: false);

    expect(video.streamUri, authenticated.contentUri);
    expect(video.httpHeaders, authenticated.httpHeaders);
    expect(video.fallbackStreamUri, isNull);
  });

  test('Android 播放前按需换取夸克租约并使用裁剪后的可播放长度，保留 134 回退', () async {
    final leaseItem = CloudMediaItem(
      id: item.id,
      fileName: item.fileName,
      kind: item.kind,
      sizeBytes: 1000,
      modifiedAt: item.modifiedAt,
      thumbnailUri: item.thumbnailUri,
      contentUri: item.contentUri,
      directContentUri: item.contentUri,
      androidDirectLeaseUri: Uri.parse('https://service.test/android-direct-lease'),
      httpHeaders: const {'Authorization': 'Bearer app-token'},
    );
    final repository = _LeaseRepository(playableSizeBytes: 860);

    final video = await resolveCloudVideoItem(leaseItem, repository, useAndroidDirect: true);

    expect(repository.requestCount, 1);
    expect(video.streamUri, Uri.parse('https://download.quark.cn/video.mp4'));
    expect(video.httpHeaders, const {'Cookie': '__puus=temporary'});
    expect(video.streamLengthBytes, 860);
    expect(video.fallbackStreamUri, leaseItem.contentUri);
    expect(video.fallbackHttpHeaders, leaseItem.httpHeaders);
    expect(video.httpHeaders, isNot(contains('Authorization')));
  });

  test('Android 夸克租约获取失败时无感回退到 134 同源代理', () async {
    final leaseItem = CloudMediaItem(
      id: item.id,
      fileName: item.fileName,
      kind: item.kind,
      sizeBytes: 1000,
      modifiedAt: item.modifiedAt,
      thumbnailUri: item.thumbnailUri,
      contentUri: item.contentUri,
      directContentUri: item.contentUri,
      edgeContentUri: Uri.parse('https://edge.test/v/ticket'),
      androidDirectLeaseUri: Uri.parse('https://service.test/android-direct-lease'),
      httpHeaders: const {'Authorization': 'Bearer app-token'},
    );
    final repository = _LeaseRepository(fail: true);

    final video = await resolveCloudVideoItem(leaseItem, repository, useAndroidDirect: true);

    expect(repository.requestCount, 1);
    expect(video.streamUri, leaseItem.contentUri);
    expect(video.httpHeaders, leaseItem.httpHeaders);
    expect(video.fallbackStreamUri, isNull);
  });
}

class _LeaseRepository implements CloudMediaRepository, CloudDirectLeaseRepository {
  _LeaseRepository({this.playableSizeBytes, this.fail = false});

  final int? playableSizeBytes;
  final bool fail;
  int requestCount = 0;

  @override
  Future<List<CloudMediaItem>> fetchMedia(CloudMediaKind kind) async => const [];

  @override
  Future<CloudDirectLease> fetchAndroidDirectLease(CloudMediaItem item) async {
    requestCount++;
    if (fail) {
      throw StateError('模拟租约接口暂时不可用');
    }
    return CloudDirectLease(
      streamUri: Uri.parse('https://download.quark.cn/video.mp4'),
      httpHeaders: const {'Cookie': '__puus=temporary'},
      playableSizeBytes: playableSizeBytes ?? item.sizeBytes,
    );
  }
}
