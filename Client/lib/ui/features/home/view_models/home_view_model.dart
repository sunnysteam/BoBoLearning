import 'package:bobo_learning/data/services/video_api_service.dart';
import 'package:bobo_learning/domain/models/video_item.dart';
import 'package:bobo_learning/domain/repositories/video_repository.dart';
import 'package:flutter/foundation.dart';

enum HomeLoadState { initial, loading, ready, empty, error }

/// 首页按媒体文件夹形成的只读视频分区。
class VideoFolderGroup {
  const VideoFolderGroup({required this.folderPath, required this.items});

  final String folderPath;
  final List<VideoItem> items;

  String get displayName => folderPath.isEmpty ? '未分类' : folderPath;
}

/// 首页展示状态与刷新行为。
class HomeViewModel extends ChangeNotifier {
  HomeViewModel({required this._repository});

  final VideoRepository _repository;

  HomeLoadState _state = HomeLoadState.initial;
  List<VideoItem> _items = const [];
  List<VideoFolderGroup> _groups = const [];
  String? _errorMessage;
  String? _transientMessage;
  bool _isRefreshing = false;
  bool _disposed = false;
  int? _accountId;
  int _sessionGeneration = 0;
  int _requestSequence = 0;
  String? _etag;
  bool _hasSnapshot = false;

  VideoRepository get repository => _repository;
  HomeLoadState get state => _state;
  List<VideoItem> get items => _items;
  List<VideoFolderGroup> get groups => _groups;
  String? get errorMessage => _errorMessage;
  String? get transientMessage => _transientMessage;
  bool get isRefreshing => _isRefreshing;
  @visibleForTesting
  String? get etag => _etag;

  /// 绑定当前登录账号；账号变化或登出时清空早教列表，避免复用已吊销的认证头。
  void setAccount(int? accountId) {
    if (_accountId == accountId) {
      return;
    }
    _accountId = accountId;
    reset();
  }

  /// 重置早教列表状态，使旧账号在途请求失效。
  void reset() {
    _sessionGeneration += 1;
    _requestSequence += 1;
    _items = const [];
    _groups = const [];
    _etag = null;
    _hasSnapshot = false;
    _errorMessage = null;
    _transientMessage = null;
    _isRefreshing = false;
    _state = HomeLoadState.initial;
    _notify();
  }

  Future<void> loadInitial() async {
    if (_isRefreshing || _state == HomeLoadState.loading) {
      return;
    }
    _state = HomeLoadState.loading;
    _errorMessage = null;
    _notify();
    await _load(silent: false);
  }

  Future<void> refresh({bool silent = false}) async {
    if (_isRefreshing || _state == HomeLoadState.loading) {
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
      final conditionalRepository = _repository is ConditionalVideoRepository ? _repository : null;
      if (conditionalRepository != null) {
        final requestEtag = _hasSnapshot && _etag != null && _etag!.isNotEmpty ? _etag : null;
        var result = await conditionalRepository.fetchVideosConditional(ifNoneMatch: requestEtag);
        if (_isStaleRequest(generation, sequence)) {
          return;
        }
        if (result.notModified) {
          if (_hasSnapshot) {
            _etag = result.etag ?? _etag;
            _errorMessage = null;
            _state = _items.isEmpty ? HomeLoadState.empty : HomeLoadState.ready;
            return;
          }
          result = await conditionalRepository.fetchVideosConditional();
          if (_isStaleRequest(generation, sequence)) {
            return;
          }
          if (result.notModified || result.items == null) {
            throw const VideoApiException('视频列表返回了意外的 304 响应');
          }
        }
        _applyFetched(result.items ?? const [], etag: result.etag);
      } else {
        final result = await _repository.fetchVideos();
        if (_isStaleRequest(generation, sequence)) {
          return;
        }
        _applyFetched(result, etag: null);
      }
    } on VideoApiException catch (error) {
      if (_isStaleRequest(generation, sequence)) {
        return;
      }
      _handleError(error.message, silent: silent);
    } on FormatException catch (error) {
      if (_isStaleRequest(generation, sequence)) {
        return;
      }
      _handleError('视频地址格式不正确：${error.message}', silent: silent);
    } on Object {
      if (_isStaleRequest(generation, sequence)) {
        return;
      }
      _handleError('暂时拿不到视频，请稍后再试', silent: silent);
    } finally {
      if (!_isStaleRequest(generation, sequence)) {
        _isRefreshing = false;
        _notify();
      }
    }
  }

  void _applyFetched(List<VideoItem> result, {required String? etag}) {
    _items = List.unmodifiable(result);
    _groups = _groupByFolder(_items);
    _hasSnapshot = true;
    _etag = etag;
    _errorMessage = null;
    _state = _items.isEmpty ? HomeLoadState.empty : HomeLoadState.ready;
  }

  List<VideoFolderGroup> _groupByFolder(List<VideoItem> items) {
    final grouped = <String, List<VideoItem>>{};
    for (final item in items) {
      grouped.putIfAbsent(item.folderPath, () => <VideoItem>[]).add(item);
    }
    return List.unmodifiable(
      grouped.entries.map(
        (entry) => VideoFolderGroup(folderPath: entry.key, items: List.unmodifiable(entry.value)),
      ),
    );
  }

  void _handleError(String message, {required bool silent}) {
    if (silent && _items.isNotEmpty) {
      _transientMessage = '$message，已保留当前内容';
      return;
    }
    _errorMessage = message;
    _state = HomeLoadState.error;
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
