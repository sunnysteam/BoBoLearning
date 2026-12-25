import 'package:bobo_learning/data/services/cloud_media_api_service.dart';
import 'package:bobo_learning/domain/models/cloud_media_item.dart';
import 'package:bobo_learning/domain/models/video_item.dart';
import 'package:bobo_learning/domain/repositories/cloud_media_repository.dart';
import 'package:bobo_learning/ui/features/cloud/services/cloud_video_item.dart';
import 'package:flutter/foundation.dart';

enum CloudMediaLoadState { initial, loading, ready, empty, error }

/// 菠萝视频或菠萝相册的加载与刷新状态。
class CloudMediaViewModel extends ChangeNotifier {
  CloudMediaViewModel({required this.repository, required this.kind});

  final CloudMediaRepository repository;
  final CloudMediaKind kind;

  CloudMediaLoadState _state = CloudMediaLoadState.initial;
  List<CloudMediaItem> _items = const [];
  List<VideoItem> _videoItems = const [];
  String? _errorMessage;
  String? _transientMessage;
  bool _isRefreshing = false;
  bool _disposed = false;
  int? _accountId;
  int _sessionGeneration = 0;
  int _requestSequence = 0;
  String? _etag;
  bool _hasSnapshot = false;

  CloudMediaLoadState get state => _state;
  List<CloudMediaItem> get items => _items;
  List<VideoItem> get videoItems => _videoItems;
  String? get errorMessage => _errorMessage;
  String? get transientMessage => _transientMessage;
  bool get isRefreshing => _isRefreshing;
  @visibleForTesting
  String? get etag => _etag;

  /// 绑定当前登录账号；账号变化或登出时清空列表与 ETag，并使在途请求全部失效。
  void setAccount(int? accountId) {
    if (_accountId == accountId) {
      return;
    }
    _accountId = accountId;
    reset();
  }

  /// 重置云端媒体列表、ETag 及刷新状态，隔离跨账号异步回写。
  void reset() {
    _sessionGeneration += 1;
    _requestSequence += 1;
    _items = const [];
    _videoItems = const [];
    _etag = null;
    _hasSnapshot = false;
    _errorMessage = null;
    _transientMessage = null;
    _isRefreshing = false;
    _state = CloudMediaLoadState.initial;
    _notify();
  }

  Future<void> loadInitial() async {
    if (_state != CloudMediaLoadState.initial || _isRefreshing) {
      return;
    }
    _state = CloudMediaLoadState.loading;
    _notify();
    await _load(silent: false);
  }

  Future<void> retry() async {
    if (_isRefreshing || _state == CloudMediaLoadState.loading) {
      return;
    }
    _state = CloudMediaLoadState.loading;
    _errorMessage = null;
    _notify();
    await _load(silent: false);
  }

  Future<void> refresh({bool silent = false}) async {
    if (_isRefreshing || _state == CloudMediaLoadState.loading) {
      return;
    }
    _isRefreshing = true;
    _notify();
    await _load(silent: silent && _items.isNotEmpty);
  }

  void clearTransientMessage() {
    _transientMessage = null;
  }

  bool _isStaleRequest(int generation, int sequence) =>
      _disposed || generation != _sessionGeneration || sequence != _requestSequence;

  Future<void> _load({required bool silent}) async {
    final generation = _sessionGeneration;
    final sequence = ++_requestSequence;
    try {
      final conditionalRepository = repository is CloudConditionalMediaRepository
          ? repository as CloudConditionalMediaRepository
          : null;
      if (conditionalRepository != null) {
        final requestEtag = _hasSnapshot && _etag != null && _etag!.isNotEmpty ? _etag : null;
        var result = await conditionalRepository.fetchMediaConditional(
          kind,
          ifNoneMatch: requestEtag,
        );
        if (_isStaleRequest(generation, sequence)) {
          return;
        }
        if (result.notModified) {
          if (_hasSnapshot) {
            _etag = result.etag ?? _etag;
            _errorMessage = null;
            _state = _items.isEmpty ? CloudMediaLoadState.empty : CloudMediaLoadState.ready;
            return;
          }
          result = await conditionalRepository.fetchMediaConditional(kind);
          if (_isStaleRequest(generation, sequence)) {
            return;
          }
          if (result.notModified || result.items == null) {
            throw const CloudMediaApiException('云端内容列表返回了意外的 304 响应');
          }
        }
        _applyFetched(result.items ?? const [], etag: result.etag);
      } else {
        final fetched = await repository.fetchMedia(kind);
        if (_isStaleRequest(generation, sequence)) {
          return;
        }
        _applyFetched(fetched, etag: null);
      }
    } on CloudMediaApiException catch (error) {
      if (_isStaleRequest(generation, sequence)) {
        return;
      }
      _handleError(error.message, silent: silent);
    } on FormatException catch (error) {
      if (_isStaleRequest(generation, sequence)) {
        return;
      }
      _handleError('云端地址格式不正确：${error.message}', silent: silent);
    } on Object {
      if (_isStaleRequest(generation, sequence)) {
        return;
      }
      _handleError('暂时拿不到云端内容，请稍后再试', silent: silent);
    } finally {
      if (!_isStaleRequest(generation, sequence)) {
        _isRefreshing = false;
        _notify();
      }
    }
  }

  void _applyFetched(List<CloudMediaItem> fetched, {required String? etag}) {
    final immutableItems = List<CloudMediaItem>.unmodifiable(fetched);
    _items = immutableItems;
    _videoItems = kind == CloudMediaKind.video
        ? List<VideoItem>.unmodifiable(immutableItems.map(createCloudVideoItem))
        : const [];
    _hasSnapshot = true;
    _etag = etag;
    _errorMessage = null;
    _state = _items.isEmpty ? CloudMediaLoadState.empty : CloudMediaLoadState.ready;
  }

  void _handleError(String message, {required bool silent}) {
    if (silent && _items.isNotEmpty) {
      _transientMessage = '$message，已保留当前内容';
      return;
    }
    _errorMessage = message;
    _state = CloudMediaLoadState.error;
  }

  void _notify() {
    if (!_disposed) {
      notifyListeners();
    }
  }

  @override
  void dispose() {
    _disposed = true;
    super.dispose();
  }
}
