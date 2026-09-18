import 'package:bobo_learning/data/services/favorites_api_service.dart';
import 'package:bobo_learning/domain/models/favorite_item.dart';
import 'package:flutter/foundation.dart';

/// 应用内共用收藏状态，退出/切换账号时立即清空，旧请求不得回写。
class FavoritesViewModel extends ChangeNotifier {
  FavoritesViewModel({required this.api});
  final FavoritesApiService api;
  int? _accountId;
  int _epoch = 0;
  int _revision = 0;
  bool _disposed = false;
  bool loaded = false;
  String? error;
  Future<void>? _loadRequest;
  final Map<FavoriteRef, FavoriteItem> _items = {};
  final Set<FavoriteRef> _pending = {};
  bool get loading => _loadRequest != null;
  int get sessionGeneration => _epoch;
  List<FavoriteItem> get items =>
      List.unmodifiable(_items.values.toList()..sort((a, b) => b.createdAt.compareTo(a.createdAt)));
  bool contains(FavoriteRef ref) => _items.containsKey(ref);
  bool busy(FavoriteRef ref) => _pending.contains(ref);
  List<FavoriteItem> inCategory(FavoriteCategory category) =>
      items.where((item) => item.ref.category == category).toList();

  void setAccount(int? id) {
    if (id == _accountId) return;
    _accountId = id;
    _epoch++;
    _revision++;
    _items.clear();
    _pending.clear();
    _loadRequest = null;
    loaded = false;
    error = null;
    _notify();
  }

  Future<void> load({bool force = false}) {
    if (_accountId == null || (loaded && !force)) return Future.value();
    if (_loadRequest != null) return _loadRequest!;
    final epoch = _epoch;
    final revision = _revision;
    error = null;
    final request = _load(epoch, revision);
    _loadRequest = request;
    _notify();
    return request;
  }

  Future<void> _load(int epoch, int revision) async {
    try {
      final entries = await api.fetch();
      if (!_current(epoch)) return;
      // 刷新期间发生收藏操作时，以刚确认的操作为准，避免旧列表覆盖新状态。
      if (revision == _revision) {
        _items
          ..clear()
          ..addEntries(entries.map((item) => MapEntry(item.ref, item)));
      }
      loaded = true;
    } on Object catch (exception) {
      if (_current(epoch)) {
        error = exception is FavoritesException ? exception.message : '收藏加载失败，请重试';
      }
    } finally {
      if (_current(epoch)) {
        _loadRequest = null;
        _notify();
      }
    }
  }

  Future<void> setFavorite(FavoriteItem item, bool selected) async {
    final epoch = _epoch;
    if (_accountId == null) throw const FavoritesException('请先登录');
    if (busy(item.ref)) return;
    _pending.add(item.ref);
    _notify();
    try {
      await api.set(item.ref, selected);
      if (!_current(epoch)) throw const FavoritesException('账号已变化，请重新打开页面');
      _revision++;
      if (selected) {
        _items[item.ref] = item;
      } else {
        _items.remove(item.ref);
      }
    } finally {
      if (_current(epoch)) {
        _pending.remove(item.ref);
        _notify();
      }
    }
  }

  Future<bool> toggle(FavoriteItem item) async {
    final epoch = _epoch;
    await load();
    if (!_current(epoch)) throw const FavoritesException('账号已变化，请重试');
    if (!loaded) throw FavoritesException(error ?? '无法读取收藏状态，请重试');
    final selected = !contains(item.ref);
    await setFavorite(item, selected);
    return selected;
  }

  bool _current(int epoch) => !_disposed && epoch == _epoch;
  void _notify() {
    if (!_disposed) notifyListeners();
  }

  @override
  void dispose() {
    _disposed = true;
    _epoch++;
    super.dispose();
  }
}
