import 'dart:async';

import 'package:bobo_learning/data/services/cloud_media_api_service.dart';
import 'package:bobo_learning/domain/models/cloud_media_item.dart';
import 'package:bobo_learning/domain/repositories/cloud_media_repository.dart';
import 'package:bobo_learning/ui/features/cloud/view_models/cloud_media_view_model.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  test('云端内容首次加载成功并保留指定类型', () async {
    final item = _item('2', '照片2.jpg');
    final viewModel = CloudMediaViewModel(
      repository: _FakeRepository(result: [item]),
      kind: CloudMediaKind.photo,
    );

    await viewModel.loadInitial();

    expect(viewModel.state, CloudMediaLoadState.ready);
    expect(viewModel.items, [item]);
    viewModel.dispose();
  });

  test('云端内容加载失败显示后端中文原因', () async {
    final viewModel = CloudMediaViewModel(
      repository: const _FakeRepository(error: CloudMediaApiException('夸克网盘登录已失效')),
      kind: CloudMediaKind.video,
    );

    await viewModel.loadInitial();

    expect(viewModel.state, CloudMediaLoadState.error);
    expect(viewModel.errorMessage, '夸克网盘登录已失效');
    viewModel.dispose();
  });

  test('条件刷新命中 304 复用现有列表与视频模型，200 无 ETag 时清空旧标签', () async {
    final video = _item('10', '视频10.mp4', kind: CloudMediaKind.video);
    final sentEtags = <String?>[];
    var call = 0;
    final repo = _ConditionalFakeRepository((kind, ifNoneMatch) async {
      sentEtags.add(ifNoneMatch);
      call += 1;
      if (call == 1) {
        return CloudMediaFetchResult.modified(items: [video], etag: 'W/"v1"');
      }
      if (call == 2) {
        return const CloudMediaFetchResult.notModified(etag: 'W/"v1"');
      }
      return CloudMediaFetchResult.modified(items: [video], etag: null);
    });
    final viewModel = CloudMediaViewModel(repository: repo, kind: CloudMediaKind.video);

    await viewModel.loadInitial();
    final initialItems = viewModel.items;
    final initialVideos = viewModel.videoItems;
    expect(viewModel.etag, 'W/"v1"');

    await viewModel.refresh();
    expect(identical(viewModel.items, initialItems), isTrue);
    expect(identical(viewModel.videoItems, initialVideos), isTrue);
    expect(viewModel.isRefreshing, isFalse);
    expect(viewModel.state, CloudMediaLoadState.ready);

    await viewModel.refresh();
    expect(viewModel.etag, isNull);
    expect(sentEtags, [null, 'W/"v1"', 'W/"v1"']);
    viewModel.dispose();
  });

  test('切换账号清空 ETag 与列表，且旧账号在途请求绝不覆盖新账号状态', () async {
    final firstCompleter = Completer<CloudMediaFetchResult>();
    final secondCompleter = Completer<CloudMediaFetchResult>();
    final sentEtags = <String?>[];
    var call = 0;
    final repo = _ConditionalFakeRepository((kind, ifNoneMatch) {
      sentEtags.add(ifNoneMatch);
      call += 1;
      return call == 1 ? firstCompleter.future : secondCompleter.future;
    });
    final viewModel = CloudMediaViewModel(repository: repo, kind: CloudMediaKind.video);
    viewModel.setAccount(1);

    final firstLoad = viewModel.loadInitial();
    expect(viewModel.state, CloudMediaLoadState.loading);

    // 账号切换后，旧请求不应污染新账号的加载态、列表或 ETag。
    viewModel.setAccount(2);
    expect(viewModel.state, CloudMediaLoadState.initial);
    expect(viewModel.items, isEmpty);
    expect(viewModel.etag, isNull);

    final secondLoad = viewModel.loadInitial();
    expect(viewModel.state, CloudMediaLoadState.loading);

    // 旧账号请求后返回（甚至带数据/ETag），必须被彻底忽略。
    firstCompleter.complete(
      CloudMediaFetchResult.modified(
        items: [_item('old', '旧账号.mp4', kind: CloudMediaKind.video)],
        etag: 'W/"old-account"',
      ),
    );
    await firstLoad;
    expect(viewModel.state, CloudMediaLoadState.loading);
    expect(viewModel.items, isEmpty);
    expect(viewModel.etag, isNull);

    final newItem = _item('new', '新账号.mp4', kind: CloudMediaKind.video);
    secondCompleter.complete(
      CloudMediaFetchResult.modified(items: [newItem], etag: 'W/"new-account"'),
    );
    await secondLoad;
    expect(viewModel.state, CloudMediaLoadState.ready);
    expect(viewModel.items, [newItem]);
    expect(viewModel.etag, 'W/"new-account"');
    expect(sentEtags, [null, null]);
    viewModel.dispose();
  });

  test('刷新进行中调用 retry 不并发发请求，旧账号异常不清除新账号刷新标记', () async {
    final firstCompleter = Completer<CloudMediaFetchResult>();
    final secondCompleter = Completer<CloudMediaFetchResult>();
    var calls = 0;
    final repo = _ConditionalFakeRepository((kind, ifNoneMatch) {
      calls += 1;
      return calls == 1 ? firstCompleter.future : secondCompleter.future;
    });
    final viewModel = CloudMediaViewModel(repository: repo, kind: CloudMediaKind.video);
    viewModel.setAccount(1);

    final firstRefresh = viewModel.refresh();
    expect(viewModel.isRefreshing, isTrue);
    // 同账号刷新中点击 retry 不应发出并发请求。
    await viewModel.retry();
    expect(calls, 1);

    // 切换账号后新账号开始刷新，旧账号抛错不得覆盖状态或清掉 isRefreshing。
    viewModel.setAccount(2);
    final secondRefresh = viewModel.refresh();
    expect(viewModel.isRefreshing, isTrue);

    firstCompleter.completeError(const CloudMediaApiException('旧账号超时'));
    await firstRefresh;
    expect(viewModel.isRefreshing, isTrue);
    expect(viewModel.errorMessage, isNull);

    final newItem = _item('20', '视频20.mp4', kind: CloudMediaKind.video);
    secondCompleter.complete(CloudMediaFetchResult.modified(items: [newItem], etag: 'W/"v20"'));
    await secondRefresh;
    expect(viewModel.isRefreshing, isFalse);
    expect(viewModel.state, CloudMediaLoadState.ready);
    expect(viewModel.items, [newItem]);
    viewModel.dispose();
  });
}

CloudMediaItem _item(String id, String fileName, {CloudMediaKind kind = CloudMediaKind.photo}) {
  return CloudMediaItem(
    id: id,
    fileName: fileName,
    kind: kind,
    sizeBytes: 10,
    modifiedAt: 20,
    thumbnailUri: Uri.parse('https://example.test/thumb/$id'),
    contentUri: Uri.parse('https://example.test/content/$id'),
    directContentUri: Uri.parse('https://example.test/direct/$id'),
  );
}

class _FakeRepository implements CloudMediaRepository {
  const _FakeRepository({this.result = const [], this.error});

  final List<CloudMediaItem> result;
  final Object? error;

  @override
  Future<List<CloudMediaItem>> fetchMedia(CloudMediaKind kind) async {
    if (error != null) {
      throw error!;
    }
    return result;
  }
}

class _ConditionalFakeRepository implements CloudConditionalMediaRepository {
  const _ConditionalFakeRepository(this._handler);

  final Future<CloudMediaFetchResult> Function(CloudMediaKind kind, String? ifNoneMatch) _handler;

  @override
  Future<List<CloudMediaItem>> fetchMedia(CloudMediaKind kind) async {
    final result = await _handler(kind, null);
    return result.items ?? const [];
  }

  @override
  Future<CloudMediaFetchResult> fetchMediaConditional(CloudMediaKind kind, {String? ifNoneMatch}) {
    return _handler(kind, ifNoneMatch);
  }
}
