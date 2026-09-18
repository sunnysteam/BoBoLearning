import 'dart:async';

import 'package:bobo_learning/domain/models/comment_item.dart';
import 'package:bobo_learning/ui/core/app_theme.dart';
import 'package:bobo_learning/ui/features/comments/view_models/comments_view_model.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

/// 按可用宽度选择方向；窗口旋转或缩放后，抽屉布局也随之调整。
Future<void> showCommentDrawer(
  BuildContext context, {
  required CommentThread thread,
  required String title,
}) => showGeneralDialog<void>(
  context: context,
  barrierDismissible: true,
  barrierLabel: '关闭评论',
  barrierColor: Colors.black54,
  transitionDuration: MediaQuery.disableAnimationsOf(context)
      ? Duration.zero
      : const Duration(milliseconds: 280),
  transitionBuilder: (context, animation, _, child) => SlideTransition(
    position:
        Tween(
          begin: MediaQuery.sizeOf(context).width >= 768 ? const Offset(1, 0) : const Offset(0, 1),
          end: Offset.zero,
        ).animate(
          CurvedAnimation(
            parent: animation,
            curve: Curves.easeOutCubic,
            reverseCurve: Curves.easeInCubic,
          ),
        ),
    child: child,
  ),
  pageBuilder: (context, _, _) => AnimatedPadding(
    duration: MediaQuery.disableAnimationsOf(context)
        ? Duration.zero
        : const Duration(milliseconds: 160),
    padding: EdgeInsets.only(bottom: MediaQuery.viewInsetsOf(context).bottom),
    child: SafeArea(
      child: LayoutBuilder(
        builder: (context, constraints) {
          final wide = constraints.maxWidth >= 768;
          final panel = Material(
            color: AppColors.paper,
            clipBehavior: Clip.antiAlias,
            borderRadius: wide
                ? const BorderRadius.horizontal(left: Radius.circular(28))
                : const BorderRadius.vertical(top: Radius.circular(28)),
            child: CallbackShortcuts(
              bindings: {
                const SingleActivator(LogicalKeyboardKey.escape): () =>
                    Navigator.of(context).maybePop(),
              },
              child: Focus(
                autofocus: true,
                child: CommentDrawer(thread: thread, title: title, wide: wide),
              ),
            ),
          );
          return Align(
            alignment: wide ? Alignment.centerRight : Alignment.bottomCenter,
            child: wide
                ? SizedBox(
                    key: const Key('右侧评论抽屉'),
                    width: 460,
                    height: constraints.maxHeight,
                    child: panel,
                  )
                : SizedBox(
                    key: const Key('底部评论抽屉'),
                    width: constraints.maxWidth,
                    height: constraints.maxHeight * .86,
                    child: panel,
                  ),
          );
        },
      ),
    ),
  ),
);

class CommentDrawer extends StatefulWidget {
  const CommentDrawer({required this.thread, required this.title, required this.wide, super.key});
  final CommentThread thread;
  final String title;
  final bool wide;
  @override
  State<CommentDrawer> createState() => _CommentDrawerState();
}

class _CommentDrawerState extends State<CommentDrawer> {
  late final TextEditingController _text = TextEditingController(text: widget.thread.draft);
  final FocusNode _focus = FocusNode();
  final ScrollController _scroll = ScrollController();
  double _drag = 0;
  @override
  void initState() {
    super.initState();
    widget.thread.addListener(_syncDraft);
    // 抽屉和画面角标监听同一状态，首帧结束后再通知，避免跨路由构建中刷新。
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (mounted) unawaited(widget.thread.load());
    });
  }

  void _syncDraft() {
    if (_text.text != widget.thread.draft) {
      _text.value = TextEditingValue(
        text: widget.thread.draft,
        selection: TextSelection.collapsed(offset: widget.thread.draft.length),
      );
    }
  }

  @override
  void dispose() {
    widget.thread.removeListener(_syncDraft);
    _text.dispose();
    _focus.dispose();
    _scroll.dispose();
    super.dispose();
  }

  void _reply(CommentItem item) {
    widget.thread.reply(item);
    _focus.requestFocus();
  }

  Future<void> _send() async {
    final replying = widget.thread.replyTo != null;
    if (await widget.thread.send() && mounted) {
      // 回复仍属于正在阅读的主评论，不因发送而跳回其他评论。
      if (!replying && _scroll.hasClients) _scroll.jumpTo(0);
      // 首次列表读取失败/被发送打断时，发送后补取已有评论。
      if (!widget.thread.loaded) unawaited(widget.thread.load());
    }
  }

  @override
  Widget build(BuildContext context) => ListenableBuilder(
    listenable: widget.thread,
    builder: (context, _) => LayoutBuilder(
      builder: (context, box) {
        final model = widget.thread;
        final compact = box.maxHeight < 400;
        return Column(
          children: [
            if (!widget.wide && !compact)
              GestureDetector(
                behavior: HitTestBehavior.opaque,
                onVerticalDragStart: (_) => _drag = 0,
                onVerticalDragUpdate: (details) => _drag += details.primaryDelta ?? 0,
                onVerticalDragEnd: (details) {
                  if (_drag > 36 || (details.primaryVelocity ?? 0) > 350) {
                    Navigator.of(context).pop();
                  }
                },
                child: SizedBox(
                  height: 24,
                  width: double.infinity,
                  child: Center(
                    child: Container(
                      width: 36,
                      height: 4,
                      decoration: BoxDecoration(
                        color: AppColors.teal.withValues(alpha: .22),
                        borderRadius: BorderRadius.circular(4),
                      ),
                    ),
                  ),
                ),
              ),
            Padding(
              padding: EdgeInsets.fromLTRB(20, compact ? 4 : 12, 8, compact ? 0 : 8),
              child: Row(
                children: [
                  Expanded(
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        Row(
                          children: [
                            const Text(
                              '评论',
                              style: TextStyle(
                                fontSize: 21,
                                fontWeight: FontWeight.w800,
                                color: AppColors.ink,
                              ),
                            ),
                            const SizedBox(width: 10),
                            Flexible(
                              child: Text(
                                model.total == null ? '—' : '${model.total}',
                                maxLines: 1,
                                overflow: TextOverflow.ellipsis,
                                style: const TextStyle(
                                  color: AppColors.tealDark,
                                  fontWeight: FontWeight.w700,
                                ),
                              ),
                            ),
                          ],
                        ),
                        if (!compact)
                          Text(
                            widget.title,
                            maxLines: 1,
                            overflow: TextOverflow.ellipsis,
                            style: const TextStyle(color: AppColors.mutedInk, fontSize: 12),
                          ),
                      ],
                    ),
                  ),
                  IconButton(
                    tooltip: '刷新评论',
                    onPressed: model.loading || model.sending ? null : () => model.load(),
                    icon: const Icon(Icons.refresh_rounded),
                  ),
                  IconButton(
                    key: const Key('关闭评论'),
                    tooltip: '关闭评论',
                    onPressed: () => Navigator.of(context).pop(),
                    icon: const Icon(Icons.close_rounded),
                  ),
                ],
              ),
            ),
            Divider(height: 1, color: AppColors.teal.withValues(alpha: .12)),
            Expanded(child: _list(model)),
            // 横屏软键盘或大字体压缩空间时，输入区可滚动，不把按钮挤出屏幕。
            ConstrainedBox(
              constraints: BoxConstraints(
                maxHeight: (box.maxHeight - 64).clamp(0, box.maxHeight * .60),
              ),
              child: SingleChildScrollView(child: _composer(model, compact)),
            ),
          ],
        );
      },
    ),
  );

  Widget _list(CommentThread model) {
    if (model.loading && model.items.isEmpty) {
      return const Center(child: CircularProgressIndicator());
    }
    if (model.items.isEmpty && model.loadError == null) {
      return const Center(
        child: SingleChildScrollView(
          padding: EdgeInsets.all(24),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              Icon(Icons.chat_bubble_outline_rounded, size: 36, color: AppColors.teal),
              SizedBox(height: 12),
              Text(
                '还没有评论',
                style: TextStyle(fontSize: 17, color: AppColors.ink, fontWeight: FontWeight.w700),
              ),
              SizedBox(height: 6),
              Text('写下第一条，一起聊聊吧', textAlign: TextAlign.center),
            ],
          ),
        ),
      );
    }
    final rows = [
      for (final group in model.groups) ...[
        (item: group.root, rootId: group.root.id, isReply: false, last: group.replies.isEmpty),
        for (final reply in group.replies)
          (
            item: reply,
            rootId: group.root.id,
            isReply: true,
            last: reply.id == group.replies.last.id,
          ),
      ],
    ];
    // 数据一次加载，行仍按需渲染；回复多时不建立整块嵌套滚动列表。
    return ListView.builder(
      key: const Key('评论列表'),
      controller: _scroll,
      padding: const EdgeInsets.fromLTRB(20, 16, 20, 12),
      itemCount: rows.length + 1,
      findChildIndexCallback: (key) {
        final index = rows.indexWhere((row) => key == ValueKey('评论-${row.item.id}'));
        return index < 0 ? null : index;
      },
      itemBuilder: (context, index) {
        if (index < rows.length) {
          final row = rows[index];
          return _comment(
            row.item,
            model.sending,
            isReply: row.isReply,
            showReplyTarget: row.isReply && row.item.parentId != row.rootId,
            lastInGroup: row.last,
          );
        }
        if (model.loadError != null) {
          return Padding(
            padding: const EdgeInsets.symmetric(vertical: 12),
            child: Column(
              children: [
                Text(model.loadError!, textAlign: TextAlign.center),
                TextButton(onPressed: () => model.load(), child: const Text('重试加载')),
              ],
            ),
          );
        }
        if (model.loading) {
          return const Center(
            child: Padding(padding: EdgeInsets.all(12), child: CircularProgressIndicator()),
          );
        }
        return Padding(
          padding: const EdgeInsets.all(12),
          child: Text(
            '已经看到全部评论',
            textAlign: TextAlign.center,
            style: Theme.of(context).textTheme.bodySmall,
          ),
        );
      },
    );
  }

  Widget _comment(
    CommentItem item,
    bool sending, {
    required bool isReply,
    required bool showReplyTarget,
    required bool lastInGroup,
  }) {
    final date = item.createdAt.toLocal();
    final time =
        '${date.month}/${date.day} ${date.hour.toString().padLeft(2, '0')}:${date.minute.toString().padLeft(2, '0')}';
    return Padding(
      key: ValueKey('评论-${item.id}'),
      padding: EdgeInsets.only(left: isReply ? 44 : 0, bottom: lastInGroup ? 22 : 4),
      child: Row(
        key: ValueKey('评论内容-${item.id}'),
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          ExcludeSemantics(
            child: CircleAvatar(
              radius: isReply ? 12 : 17,
              backgroundColor: AppColors.mintMist,
              foregroundColor: AppColors.tealDark,
              child: Text(
                item.nickname.characters.firstOrNull ?? '菠',
                style: TextStyle(fontSize: isReply ? 11 : 14, fontWeight: FontWeight.w700),
              ),
            ),
          ),
          SizedBox(width: isReply ? 8 : 10),
          Expanded(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                if (isReply)
                  Text.rich(
                    key: ValueKey('回复正文-${item.id}'),
                    TextSpan(
                      children: [
                        TextSpan(
                          text: '${item.nickname}  ',
                          style: const TextStyle(
                            color: AppColors.mutedInk,
                            fontWeight: FontWeight.w600,
                          ),
                        ),
                        if (showReplyTarget) ...[
                          const TextSpan(text: '回复 '),
                          TextSpan(
                            text: '@${item.replyToNickname ?? '用户'}',
                            style: const TextStyle(
                              color: AppColors.tealDark,
                              fontWeight: FontWeight.w600,
                            ),
                          ),
                          const TextSpan(text: '：'),
                        ],
                        TextSpan(text: item.content),
                      ],
                    ),
                    style: const TextStyle(color: AppColors.ink, fontSize: 13, height: 1.6),
                  )
                else ...[
                  Text(
                    item.nickname,
                    style: const TextStyle(color: AppColors.ink, fontWeight: FontWeight.w800),
                  ),
                  const SizedBox(height: 5),
                  Text(item.content, style: const TextStyle(color: AppColors.ink, height: 1.55)),
                ],
                Row(
                  // 对齐文字基线，而不是日期文本与按钮点击区域的外框中心。
                  crossAxisAlignment: CrossAxisAlignment.baseline,
                  textBaseline: TextBaseline.alphabetic,
                  children: [
                    Flexible(
                      child: Text(
                        time,
                        key: ValueKey('评论日期-${item.id}'),
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: const TextStyle(color: AppColors.mutedInk, fontSize: 11),
                      ),
                    ),
                    const SizedBox(width: 12),
                    TextButton(
                      key: ValueKey('回复-${item.id}'),
                      onPressed: sending ? null : () => _reply(item),
                      style:
                          TextButton.styleFrom(
                            foregroundColor: AppColors.mutedInk,
                            minimumSize: const Size(48, 48),
                            padding: const EdgeInsets.symmetric(horizontal: 8),
                            textStyle: const TextStyle(fontSize: 12),
                          ).copyWith(
                            foregroundColor: WidgetStateProperty.resolveWith((states) {
                              if (states.contains(WidgetState.disabled)) return null;
                              return states.contains(WidgetState.hovered)
                                  ? Colors.blue.shade700
                                  : AppColors.mutedInk;
                            }),
                            // 悬浮只改变文字颜色，保留键盘聚焦和触摸按下的默认反馈。
                            overlayColor: WidgetStateProperty.resolveWith((states) {
                              return states.contains(WidgetState.hovered)
                                  ? Colors.transparent
                                  : null;
                            }),
                          ),
                      child: const Text('回复'),
                    ),
                  ],
                ),
              ],
            ),
          ),
        ],
      ),
    );
  }

  Widget _composer(CommentThread model, bool compact) => Container(
    padding: EdgeInsets.fromLTRB(16, compact ? 8 : 12, 16, 12),
    decoration: BoxDecoration(
      color: AppColors.cream,
      border: Border(top: BorderSide(color: AppColors.teal.withValues(alpha: .12))),
    ),
    child: Column(
      mainAxisSize: MainAxisSize.min,
      children: [
        if (model.replyTo != null)
          Row(
            children: [
              Expanded(
                child: Text(
                  '回复 ${model.replyTo!.nickname}',
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: const TextStyle(color: AppColors.tealDark, fontWeight: FontWeight.w700),
                ),
              ),
              IconButton(
                tooltip: '取消回复',
                onPressed: model.sending ? null : () => model.reply(null),
                icon: const Icon(Icons.close_rounded, size: 18),
              ),
            ],
          ),
        Row(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Expanded(
              child: TextField(
                key: const Key('评论输入框'),
                controller: _text,
                focusNode: _focus,
                enabled: !model.sending,
                minLines: 1,
                maxLines: compact ? 2 : 4,
                maxLength: 500,
                keyboardType: TextInputType.multiline,
                textInputAction: TextInputAction.newline,
                onChanged: model.edit,
                style: const TextStyle(fontSize: 14, color: AppColors.ink),
                decoration: InputDecoration(
                  labelText: model.replyTo == null ? '写评论' : '写回复',
                  hintText: '分享你的想法…',
                  filled: true,
                  fillColor: AppColors.paper,
                  border: OutlineInputBorder(borderRadius: BorderRadius.circular(18)),
                  contentPadding: const EdgeInsets.all(14),
                ),
              ),
            ),
            const SizedBox(width: 10),
            SizedBox(
              width: 52,
              height: 52,
              child: FilledButton(
                key: const Key('发送评论'),
                onPressed: model.sending ? null : _send,
                style: FilledButton.styleFrom(
                  backgroundColor: AppColors.tealDark,
                  padding: EdgeInsets.zero,
                  shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(16)),
                ),
                child: model.sending
                    ? const SizedBox.square(
                        dimension: 20,
                        child: CircularProgressIndicator(strokeWidth: 2, color: Colors.white),
                      )
                    : const Icon(Icons.arrow_upward_rounded, semanticLabel: '发送评论'),
              ),
            ),
          ],
        ),
        if (model.sendError != null)
          Semantics(
            liveRegion: true,
            child: Align(
              alignment: Alignment.centerLeft,
              child: Text(
                model.sendError!,
                style: TextStyle(color: Theme.of(context).colorScheme.error, fontSize: 12),
              ),
            ),
          ),
      ],
    ),
  );
}
