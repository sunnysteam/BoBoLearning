import 'package:bobo_learning/domain/models/favorite_item.dart';
import 'package:bobo_learning/ui/core/app_liquid_glass.dart';
import 'package:bobo_learning/ui/features/comments/view_models/comments_view_model.dart';
import 'package:bobo_learning/ui/features/comments/widgets/comment_drawer.dart';
import 'package:bobo_learning/ui/features/comments/widgets/comments_scope.dart';
import 'package:bobo_learning/ui/features/profile/widgets/favorite_toggle_button.dart';
import 'package:flutter/material.dart';
import 'package:liquid_glass_widgets/liquid_glass_widgets.dart';

typedef CommentPresentation = Future<void> Function(Future<void> Function() present);

class MediaActions extends StatelessWidget {
  const MediaActions({
    required this.item,
    this.stableBackdrop = false,
    this.presentComments,
    super.key,
  });
  final FavoriteItem item;
  final bool stableBackdrop;
  final CommentPresentation? presentComments;
  @override
  Widget build(BuildContext context) {
    final comments = CommentsScope.maybeOf(context);
    final showComments = comments != null;
    Widget actions() => Column(
      mainAxisSize: MainAxisSize.min,
      children: [
        FavoriteToggleButton(item: item),
        if (showComments) ...[
          const SizedBox(height: 12),
          CommentButton(
            key: ValueKey(item.ref),
            thread: comments.thread(item.ref),
            onPressed: () async {
              Future<void> present() =>
                  showCommentDrawer(context, thread: comments.thread(item.ref), title: item.title);
              if (presentComments != null) {
                await presentComments!(present);
              } else {
                await present();
              }
            },
          ),
        ],
      ],
    );
    final quality = stableBackdrop ? AppLiquidGlass.videoQuality : AppLiquidGlass.quality;
    final settings = stableBackdrop ? AppLiquidGlass.videoSettings : AppLiquidGlass.darkSettings;
    return GlassIsolationScope(
      isolated: true,
      defaultQuality: quality,
      child: AppStableLiquidGlassLayer(
        layerKey: const Key('详情操作液态玻璃组'),
        settings: settings,
        quality: quality,
        blendAmount: 0,
        clipExpansion: const EdgeInsets.all(6),
        child: actions(),
      ),
    );
  }
}

class CommentButton extends StatefulWidget {
  const CommentButton({required this.thread, required this.onPressed, super.key});
  final CommentThread thread;
  final Future<void> Function() onPressed;
  @override
  State<CommentButton> createState() => _CommentButtonState();
}

class _CommentButtonState extends State<CommentButton> {
  bool _opening = false;
  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (mounted) widget.thread.loadCount();
    });
  }

  Future<void> _open() async {
    if (_opening) return;
    _opening = true;
    try {
      await widget.onPressed();
    } finally {
      _opening = false;
    }
  }

  @override
  Widget build(BuildContext context) {
    const foregroundColor = Colors.white;
    return ListenableBuilder(
      listenable: widget.thread,
      builder: (context, _) {
        final count = widget.thread.total;
        final hasComments = (count ?? 0) > 0;
        final iconSize = hasComments ? 22.0 : 26.0;
        final iconTop = (56 - iconSize) / 2;
        final iconRight = (56 + iconSize) / 2;
        return Stack(
          clipBehavior: Clip.none,
          children: [
            GlassContainer(
              key: const Key('评论玻璃容器'),
              width: 56,
              height: 56,
              shape: const LiquidOval(),
              clipBehavior: Clip.antiAlias,
              child: IconButton(
                key: const Key('详情评论按钮'),
                tooltip: count == null ? '查看评论' : '查看评论，共 $count 条（含回复）',
                onPressed: _open,
                style: IconButton.styleFrom(
                  minimumSize: const Size.square(56),
                  foregroundColor: foregroundColor,
                  overlayColor: Colors.white.withValues(alpha: .16),
                ),
                icon: Icon(Icons.chat_bubble_outline_rounded, size: iconSize),
              ),
            ),
            if (hasComments)
              Positioned(
                // 抵消图标与文字的字形留白，让数字紧贴气泡右上角。
                top: iconTop - 8,
                left: iconRight - 2,
                child: IgnorePointer(
                  child: ExcludeSemantics(
                    // 大字体和 99+ 都留在按钮内；完整数量由按钮语义及提示提供。
                    child: ConstrainedBox(
                      key: const Key('评论数量显示区域'),
                      constraints: const BoxConstraints(maxWidth: 14, maxHeight: 12),
                      child: FittedBox(
                        fit: BoxFit.scaleDown,
                        alignment: Alignment.topLeft,
                        child: Text(
                          (count ?? 0) > 99 ? '99+' : '$count',
                          key: const Key('评论数量角标'),
                          style: const TextStyle(
                            color: foregroundColor,
                            fontSize: 10,
                            height: 1.2,
                            fontWeight: FontWeight.w800,
                          ),
                        ),
                      ),
                    ),
                  ),
                ),
              ),
          ],
        );
      },
    );
  }
}
