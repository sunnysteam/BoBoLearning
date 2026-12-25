import 'dart:math';

import 'package:bobo_learning/data/services/comments_api_service.dart';
import 'package:bobo_learning/domain/models/comment_item.dart';
import 'package:bobo_learning/domain/models/favorite_item.dart';
import 'package:flutter/foundation.dart';

/// 会话级草稿和资源状态，切换账号时销毁，避免异步结果串到另一账号。
class CommentsViewModel {
  CommentsViewModel({required this.api});
  final CommentsApiService api;
  final Map<FavoriteRef, CommentThread> _threads = {};
  int? _account;
  CommentThread thread(FavoriteRef ref) =>
      _threads.putIfAbsent(ref, () => CommentThread(api: api, ref: ref));
  void setAccount(int? id) {
    if (_account == id) return;
    dispose();
    _account = id;
  }

  void dispose() {
    for (final thread in _threads.values) {
      thread.dispose();
    }
    _threads.clear();
  }
}

class CommentThread extends ChangeNotifier {
  CommentThread({required this.api, required this.ref});
  final CommentsApiService api;
  final FavoriteRef ref;
  List<CommentItem> items = [];
  int? total;
  bool loading = false;
  bool loaded = false;
  bool sending = false;
  String? loadError;
  String? sendError;
  String? countError;
  String draft = '';
  CommentItem? replyTo;
  bool _disposed = false;
  bool _countLoading = false;
  int _revision = 0;
  DateTime? _countAt;
  String? _requestId;
  String? _sentText;
  int? _sentParent;

  List<CommentGroup> get groups => CommentGroup.fromItems(items);

  void _notify() {
    if (!_disposed) notifyListeners();
  }

  static String _message(Object error) => error is CommentsException ? error.message : '评论操作失败，请重试';

  /// 使用列表接口已返回的正整数评论总数预填初值，避免切集后立即重复请求 count 接口。
  /// 不预填 0 值（避免把后端聚合降级或旧字段缺省误当新鲜零值），也不覆盖已有加载或发送结果。
  void seedCount(int count) {
    if (_disposed || count <= 0 || total != null || loaded || _countLoading || _revision != 0) {
      return;
    }
    total = count;
    countError = null;
    _countAt = DateTime.now();
  }

  Future<void> loadCount() async {
    if (_disposed ||
        _countLoading ||
        (_countAt != null && DateTime.now().difference(_countAt!) < const Duration(seconds: 30))) {
      return;
    }
    _countLoading = true;
    final revision = _revision;
    try {
      final count = await api.count(ref);
      if (!_disposed && revision == _revision) {
        total = count;
        countError = null;
        _countAt = DateTime.now();
      }
    } on Object catch (e) {
      if (!_disposed && revision == _revision) countError = _message(e);
    } finally {
      _countLoading = false;
      _notify();
    }
  }

  Future<void> load() async {
    if (_disposed || loading || sending) return;
    final revision = ++_revision;
    loading = true;
    loadError = null;
    _notify();
    try {
      final page = await api.fetch(ref);
      if (_disposed || revision != _revision) return;
      final ids = <int>{};
      items = page.items.where((e) => ids.add(e.id)).toList();
      total = page.total;
      loaded = true;
      countError = null;
      _countAt = DateTime.now();
    } on Object catch (e) {
      if (!_disposed && revision == _revision) {
        loadError = _message(e);
      }
    } finally {
      if (!_disposed && revision == _revision) {
        loading = false;
        _notify();
      }
    }
  }

  void edit(String value) {
    draft = value;
    if (sendError != null) {
      sendError = null;
      _notify();
    }
  }

  void reply(CommentItem? item) {
    if (sending || _disposed) return;
    replyTo = item;
    sendError = null;
    _notify();
  }

  Future<bool> send() async {
    if (sending || _disposed) return false;
    final content = draft.trim();
    if (content.isEmpty || content.runes.length > 500) {
      sendError = '请输入 1–500 字的评论';
      _notify();
      return false;
    }
    // 使正在进行的旧列表/数量请求失效，不能覆盖发送后的新状态。
    ++_revision;
    loading = false;
    sending = true;
    sendError = null;
    _notify();
    try {
      if (_requestId == null || _sentText != content || _sentParent != replyTo?.id) {
        // 逐字节生成，避免 Web 的 32 位位移将 1 << 32 截断为 0。
        final random = Random.secure();
        final nonce = List.generate(
          16,
          (_) => random.nextInt(256).toRadixString(16).padLeft(2, '0'),
        ).join();
        _requestId = '${DateTime.now().microsecondsSinceEpoch}-$nonce';
        _sentText = content;
        _sentParent = replyTo?.id;
      }
      final result = await api.send(
        ref,
        content: content,
        requestId: _requestId!,
        parentId: replyTo?.id,
      );
      if (_disposed) return false;
      items = [result.item, ...items.where((e) => e.id != result.item.id)];
      total = result.total;
      countError = null;
      _countAt = DateTime.now();
      draft = '';
      replyTo = null;
      _requestId = null;
      return true;
    } on Object catch (e) {
      if (!_disposed) sendError = _message(e);
      return false;
    } finally {
      sending = false;
      _notify();
    }
  }

  @override
  void dispose() {
    _disposed = true;
    super.dispose();
  }
}
