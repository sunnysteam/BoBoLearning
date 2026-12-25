import 'package:bobo_learning/data/services/favorites_api_service.dart';
import 'package:bobo_learning/domain/models/cloud_media_item.dart';
import 'package:bobo_learning/domain/models/favorite_item.dart';
import 'package:bobo_learning/ui/core/app_theme.dart';
import 'package:bobo_learning/ui/features/cloud/services/cloud_video_item.dart';
import 'package:bobo_learning/ui/features/cloud/views/photo_viewer_page.dart';
import 'package:bobo_learning/ui/features/comments/widgets/comments_scope.dart';
import 'package:bobo_learning/ui/features/player/view_models/player_view_model.dart';
import 'package:bobo_learning/ui/features/player/views/player_page.dart';
import 'package:bobo_learning/ui/features/profile/views/profile_scaffold.dart';
import 'package:bobo_learning/ui/features/profile/widgets/favorites_scope.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';

/// 三类收藏共享账号数据，打开时重新解析媒体，复用原有直连和播放流程。
class FavoritesPage extends StatefulWidget {
  const FavoritesPage({super.key});
  @override
  State<FavoritesPage> createState() => _FavoritesPageState();
}

class _FavoritesPageState extends State<FavoritesPage> {
  FavoriteCategory _category = FavoriteCategory.earlyLearning;
  FavoriteRef? _opening;
  final Set<FavoriteRef> _unavailable = {};
  bool _initialized = false;

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    if (_initialized) return;
    _initialized = true;
    final model = FavoritesScope.maybeOf(context)?.viewModel;
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (mounted) model?.load(force: true);
    });
  }

  Color _accent(FavoriteCategory category) => switch (category) {
    FavoriteCategory.earlyLearning => AppColors.tealDark,
    FavoriteCategory.cloudVideo => AppColors.coral,
    FavoriteCategory.cloudPhoto => AppColors.lavender,
  };
  IconData _icon(FavoriteCategory category) => switch (category) {
    FavoriteCategory.earlyLearning => Icons.menu_book_rounded,
    FavoriteCategory.cloudVideo => Icons.smart_display_rounded,
    FavoriteCategory.cloudPhoto => Icons.photo_library_rounded,
  };

  void _message(String text) => ScaffoldMessenger.of(context)
    ..hideCurrentSnackBar()
    ..showSnackBar(SnackBar(content: Text(text)));

  Future<void> _refresh() async {
    _unavailable.clear();
    await FavoritesScope.maybeOf(context)!.viewModel.load(force: true);
  }

  Future<void> _remove(FavoriteItem item) async {
    try {
      await FavoritesScope.maybeOf(context)!.viewModel.setFavorite(item, false);
      if (mounted) _message('已取消收藏');
    } on Object catch (error) {
      if (mounted) _message(error is FavoritesException ? error.message : '取消失败，请重试');
    }
  }

  Future<void> _open(FavoriteItem selected) async {
    if (_opening != null) return;
    final scope = FavoritesScope.maybeOf(context)!;
    final generation = scope.viewModel.sessionGeneration;
    final category = _category;
    final refs = scope.viewModel.inCategory(category).map((entry) => entry.ref).toList();
    bool isStale() => !mounted || category != _category || generation != scope.viewModel.sessionGeneration;
    setState(() => _opening = selected.ref);
    try {
      Widget page;
      if (category == FavoriteCategory.earlyLearning) {
        final catalog = await scope.videoRepository.fetchVideos();
        if (isStale()) return;
        final byKey = {for (final video in catalog) (video.source, video.id): video};
        final items = refs
            .map((ref) => byKey[(ref.source, ref.mediaId)])
            .nonNulls
            .toList(growable: false);
        final index = items.indexWhere(
          (item) => item.id == selected.ref.mediaId && item.source == selected.ref.source,
        );
        if (index < 0) throw const _MissingFavorite();
        if (items.isNotEmpty) {
          final comments = CommentsScope.maybeOf(context);
          if (comments != null) {
            final start = (index - 2).clamp(0, items.length - 1);
            final end = (index + 2).clamp(0, items.length - 1);
            for (var itemIndex = start; itemIndex <= end; itemIndex += 1) {
              final video = items[itemIndex];
              if (video.commentCount > 0) {
                comments
                    .thread(
                      FavoriteRef(
                        category: FavoriteCategory.earlyLearning,
                        source: video.source,
                        mediaId: video.id,
                      ),
                    )
                    .seedCount(video.commentCount);
              }
            }
          }
        }
        page = PlayerPage(
          favoriteCategory: FavoriteCategory.earlyLearning,
          favoriteSource: selected.ref.source,
          viewModel: PlayerViewModel(
            items: items.map(createEarlyLearningVideoItem).toList(growable: false),
            initialIndex: index,
            controllerFactory: scope.playbackFactory,
            itemResolver: (itemIndex, _) =>
                resolveEarlyLearningVideoItem(items[itemIndex], scope.videoRepository),
            initializationTimeout: const Duration(seconds: 45),
          ),
        );
      } else {
        final kind = category == FavoriteCategory.cloudVideo
            ? CloudMediaKind.video
            : CloudMediaKind.photo;
        final catalog = await scope.cloudRepository.fetchMedia(kind);
        if (isStale()) return;
        final byKey = {for (final item in catalog) (item.source, item.id): item};
        final items = refs
            .map((ref) => byKey[(ref.source, ref.mediaId)])
            .nonNulls
            .toList(growable: false);
        final index = items.indexWhere(
          (item) => item.id == selected.ref.mediaId && item.source == selected.ref.source,
        );
        if (index < 0) throw const _MissingFavorite();
        if (kind == CloudMediaKind.video && items.isNotEmpty) {
          final comments = CommentsScope.maybeOf(context);
          if (comments != null) {
            final start = (index - 2).clamp(0, items.length - 1);
            final end = (index + 2).clamp(0, items.length - 1);
            for (var itemIndex = start; itemIndex <= end; itemIndex += 1) {
              final cloudItem = items[itemIndex];
              if (cloudItem.commentCount > 0) {
                comments
                    .thread(
                      FavoriteRef(
                        category: FavoriteCategory.cloudVideo,
                        source: cloudItem.source,
                        mediaId: cloudItem.id,
                      ),
                    )
                    .seedCount(cloudItem.commentCount);
              }
            }
          }
        }
        page = kind == CloudMediaKind.photo
            ? PhotoViewerPage(items: items, initialIndex: index)
            : PlayerPage(
                title: '菠萝视频',
                favoriteCategory: FavoriteCategory.cloudVideo,
                favoriteSource: selected.ref.source,
                viewModel: PlayerViewModel(
                  items: items.map(createCloudVideoItem).toList(),
                  initialIndex: index,
                  controllerFactory: scope.playbackFactory,
                  itemResolver: (itemIndex, _) =>
                      resolveCloudVideoItem(items[itemIndex], scope.cloudRepository),
                  initializationTimeout: const Duration(seconds: 45),
                ),
              );
      }
      if (isStale()) {
        if (page is PlayerPage) page.viewModel.dispose();
        return;
      }
      await Navigator.of(context).push<void>(MaterialPageRoute<void>(builder: (_) => page));
      if (mounted && generation == scope.viewModel.sessionGeneration) {
        await scope.viewModel.load(force: true);
      }
    } on _MissingFavorite {
      if (!isStale()) {
        _unavailable.add(selected.ref);
        _message('内容已不存在或来源已变化，可以取消这条收藏');
      }
    } on Object {
      if (!isStale()) _message('暂时无法打开内容，请检查网络后重试');
    } finally {
      if (mounted) setState(() => _opening = null);
    }
  }

  @override
  Widget build(BuildContext context) {
    final scope = FavoritesScope.maybeOf(context)!;
    final model = scope.viewModel;
    return ListenableBuilder(
      listenable: model,
      builder: (context, _) {
        final items = model.inCategory(_category);
        return ProfileScaffold(
          title: '我的收藏',
          subtitle: '收好喜欢，随时再看',
          maxWidth: 1180,
          scrollBody: false,
          onRefresh: _refresh,
          isRefreshing: model.loading,
          belowHeader: Padding(
            padding: const EdgeInsets.fromLTRB(20, 0, 20, 20),
            child: Row(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                for (final category in FavoriteCategory.values) ...[
                  if (category != FavoriteCategory.earlyLearning) const SizedBox(width: 8),
                  Expanded(child: _categoryTab(category, model.inCategory(category).length)),
                ],
              ],
            ),
          ),
          child: Column(
            children: [
              if (model.error != null && model.loaded)
                Padding(
                  padding: const EdgeInsets.symmetric(horizontal: 20),
                  child: Text(
                    '${model.error}，已保留当前收藏',
                    style: TextStyle(color: Theme.of(context).colorScheme.error),
                  ),
                ),
              Expanded(
                child: !model.loaded && model.loading
                    ? const Center(child: CircularProgressIndicator(semanticsLabel: '正在加载收藏'))
                    : !model.loaded && model.error != null
                    ? _emptyState(model.error!, retry: true)
                    : items.isEmpty
                    ? _emptyState('这里还没有收藏')
                    : LayoutBuilder(
                        builder: (context, constraints) {
                          final columns = constraints.maxWidth >= 1000
                              ? 4
                              : constraints.maxWidth >= 700
                              ? 3
                              : constraints.maxWidth >= 360
                              ? 2
                              : 1;
                          final extra = (MediaQuery.textScalerOf(context).scale(16) - 16).clamp(
                            0.0,
                            80.0,
                          );
                          return RefreshIndicator(
                            onRefresh: _refresh,
                            child: GridView.builder(
                              key: PageStorageKey('收藏列表-${_category.value}'),
                              padding: const EdgeInsets.fromLTRB(20, 4, 20, 32),
                              physics: const AlwaysScrollableScrollPhysics(),
                              gridDelegate: SliverGridDelegateWithFixedCrossAxisCount(
                                crossAxisCount: columns,
                                mainAxisExtent: 240 + extra * 3,
                                crossAxisSpacing: 16,
                                mainAxisSpacing: 16,
                              ),
                              itemCount: items.length,
                              itemBuilder: (context, index) => _card(items[index], scope),
                            ),
                          );
                        },
                      ),
              ),
            ],
          ),
        );
      },
    );
  }

  Widget _categoryTab(FavoriteCategory category, int count) {
    final selected = category == _category;
    final accent = _accent(category);
    return Semantics(
      selected: selected,
      child: Material(
        color: selected ? accent.withValues(alpha: 0.12) : AppColors.paper,
        shape: RoundedRectangleBorder(
          borderRadius: BorderRadius.circular(20),
          side: BorderSide(color: accent.withValues(alpha: selected ? 0.5 : 0.14)),
        ),
        clipBehavior: Clip.antiAlias,
        child: InkWell(
          key: Key('收藏分类-${category.value}'),
          onTap: () => setState(() => _category = category),
          child: Padding(
            padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 12),
            child: Column(
              children: [
                Icon(_icon(category), color: accent, size: 24),
                const SizedBox(height: 6),
                Text(
                  category.label,
                  textAlign: TextAlign.center,
                  style: Theme.of(context).textTheme.titleSmall
                      ?.copyWith(color: AppColors.ink, fontWeight: FontWeight.w700),
                ),
                const SizedBox(height: 4),
                Text(
                  '$count 项',
                  style: Theme.of(context).textTheme.bodySmall?.copyWith(color: AppColors.mutedInk),
                ),
              ],
            ),
          ),
        ),
      ),
    );
  }

  Widget _emptyState(String title, {bool retry = false}) => Center(
    child: SingleChildScrollView(
      padding: const EdgeInsets.all(24),
      child: Column(
        mainAxisSize: MainAxisSize.min,
        children: [
          Container(
            padding: const EdgeInsets.all(24),
            decoration: BoxDecoration(
              color: AppColors.paper,
              borderRadius: BorderRadius.circular(32),
            ),
            child: Icon(
              retry ? Icons.cloud_off_rounded : _icon(_category),
              size: 48,
              color: _accent(_category),
            ),
          ),
          const SizedBox(height: 24),
          Text(title, textAlign: TextAlign.center, style: Theme.of(context).textTheme.titleLarge),
          const SizedBox(height: 12),
          Text(
            retry ? '稍后再试，收藏不会丢失' : '在${_category.label}详情页轻点星标\n喜欢的内容就会留在这里',
            textAlign: TextAlign.center,
            style: Theme.of(context).textTheme.bodyMedium,
          ),
          const SizedBox(height: 24),
          TextButton.icon(
            onPressed: retry ? _refresh : () => Navigator.of(context).pop(),
            icon: Icon(retry ? Icons.refresh_rounded : Icons.arrow_back_rounded),
            label: Text(retry ? '重新加载' : '返回用户中心'),
            style: TextButton.styleFrom(minimumSize: const Size(160, 48)),
          ),
        ],
      ),
    ),
  );

  Widget _card(FavoriteItem item, FavoritesScope scope) {
    final available = item.available && !_unavailable.contains(item.ref);
    final busy = scope.viewModel.busy(item.ref);
    final opening = _opening == item.ref;
    final accent = _accent(item.ref.category);
    return Material(
      color: AppColors.paper,
      shape: RoundedRectangleBorder(
        borderRadius: BorderRadius.circular(24),
        side: BorderSide(color: accent.withValues(alpha: 0.15)),
      ),
      clipBehavior: Clip.antiAlias,
      child: InkWell(
        key: Key('收藏内容-${item.ref.source}-${item.ref.mediaId}'),
        onTap: available && _opening == null ? () => _open(item) : null,
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            Expanded(
              child: Stack(
                fit: StackFit.expand,
                children: [
                  ColoredBox(
                    color: accent.withValues(alpha: 0.08),
                    child: Icon(_icon(item.ref.category), size: 40, color: accent),
                  ),
                  if (available && item.coverUri != null)
                    Image.network(
                      item.coverUri.toString(),
                      headers: scope.headersProvider(),
                      cacheWidth: kIsWeb
                          ? null
                          : (280 * MediaQuery.devicePixelRatioOf(context)).round().clamp(160, 1200),
                      fit: BoxFit.cover,
                      errorBuilder: (_, _, _) => const SizedBox.shrink(),
                    ),
                  if (opening)
                    const Center(child: CircularProgressIndicator(semanticsLabel: '正在打开收藏')),
                ],
              ),
            ),
            Padding(
              padding: const EdgeInsets.fromLTRB(12, 12, 12, 0),
              child: Tooltip(
                message: item.title,
                child: Text(
                  item.title,
                  maxLines: 2,
                  overflow: TextOverflow.ellipsis,
                  style: Theme.of(context).textTheme.titleMedium,
                ),
              ),
            ),
            Padding(
              padding: const EdgeInsets.only(left: 12, right: 4, bottom: 4),
              child: Row(
                children: [
                  Expanded(
                    child: Text(
                      available
                          ? item.ref.category == FavoriteCategory.cloudPhoto
                                ? '查看照片'
                                : '播放视频'
                          : '内容不可用',
                      style: Theme.of(context).textTheme.bodySmall
                          ?.copyWith(color: AppColors.mutedInk),
                    ),
                  ),
                  IconButton(
                    key: Key('取消收藏-${item.ref.source}-${item.ref.mediaId}'),
                    tooltip: '取消收藏',
                    onPressed: busy ? null : () => _remove(item),
                    style: IconButton.styleFrom(
                      minimumSize: const Size.square(48),
                      foregroundColor: AppColors.tealDark,
                    ),
                    icon: busy
                        ? const SizedBox.square(
                            dimension: 20,
                            child: CircularProgressIndicator(strokeWidth: 2),
                          )
                        : const Icon(Icons.star_rounded),
                  ),
                ],
              ),
            ),
          ],
        ),
      ),
    );
  }
}

class _MissingFavorite implements Exception {
  const _MissingFavorite();
}
