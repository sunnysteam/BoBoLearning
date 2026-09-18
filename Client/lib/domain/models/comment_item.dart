/// 评论正文按纯文本展示；parentId 保留直接回复对象，用于归组与昵称提示。
class CommentItem {
  const CommentItem({
    required this.id,
    required this.nickname,
    required this.content,
    required this.createdAt,
    this.parentId,
    this.replyToNickname,
    this.replyToContent,
  });

  factory CommentItem.fromJson(Map<String, dynamic> json) {
    if (json['id'] is! int ||
        (json['id'] as int) <= 0 ||
        json['nickname'] is! String ||
        json['content'] is! String ||
        json['createdAt'] is! int ||
        (json['parentId'] != null && json['parentId'] is! int) ||
        (json['replyToNickname'] != null && json['replyToNickname'] is! String) ||
        (json['replyToContent'] != null && json['replyToContent'] is! String)) {
      throw const FormatException('评论数据格式不正确');
    }
    return CommentItem(
      id: json['id'] as int,
      nickname: json['nickname'] as String,
      content: json['content'] as String,
      createdAt: DateTime.fromMillisecondsSinceEpoch((json['createdAt'] as int) * 1000),
      parentId: json['parentId'] as int?,
      replyToNickname: json['replyToNickname'] as String?,
      replyToContent: json['replyToContent'] as String?,
    );
  }
  final int id;
  final String nickname;
  final String content;
  final DateTime createdAt;
  final int? parentId;
  final String? replyToNickname;
  final String? replyToContent;
}

class CommentPage {
  const CommentPage({required this.items, required this.total});
  factory CommentPage.fromJson(Map<String, dynamic> json) {
    final items = json['items'];
    if (items is! List || json['total'] is! int || (json['total'] as int) < 0) {
      throw const FormatException('评论列表格式不正确');
    }
    return CommentPage(
      items: items.map((e) => CommentItem.fromJson(e as Map<String, dynamic>)).toList(),
      total: json['total'] as int,
    );
  }
  final List<CommentItem> items;
  final int total;
}

/// 主评论倒序排列；任意层级的回复归到同一主评论下，按发送顺序平铺。
class CommentGroup {
  const CommentGroup({required this.root, required this.replies});
  final CommentItem root;
  final List<CommentItem> replies;

  static List<CommentGroup> fromItems(Iterable<CommentItem> items) {
    final ordered = {for (final item in items) item.id: item}.values.toList()
      ..sort((a, b) => a.id.compareTo(b.id));
    final rootIds = <int, int>{};
    final roots = <int, CommentItem>{};
    final replies = <int, List<CommentItem>>{};
    // 服务端只允许回复已存在的记录，因此父 ID 早于子 ID；迭代归组避免深层递归。
    for (final item in ordered) {
      final rootId = rootIds[item.parentId];
      if (rootId == null) {
        rootIds[item.id] = item.id;
        roots[item.id] = item;
        replies[item.id] = [];
      } else {
        rootIds[item.id] = rootId;
        replies[rootId]!.add(item);
      }
    }
    return [
      for (final root in roots.values.toList().reversed)
        CommentGroup(root: root, replies: List.unmodifiable(replies[root.id]!)),
    ];
  }
}
