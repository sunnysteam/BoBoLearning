import 'package:bobo_learning/domain/repositories/cloud_media_repository.dart';
import 'package:bobo_learning/domain/repositories/video_repository.dart';
import 'package:bobo_learning/ui/features/player/services/playback_controller.dart';
import 'package:bobo_learning/ui/features/profile/view_models/favorites_view_model.dart';
import 'package:flutter/widgets.dart';

/// 让入口、详情和收藏列表共享同一份账号状态与既有播放仓储。
class FavoritesScope extends InheritedWidget {
  const FavoritesScope({
    required this.viewModel,
    required this.videoRepository,
    required this.cloudRepository,
    required this.playbackFactory,
    required this.headersProvider,
    required super.child,
    super.key,
  });
  final FavoritesViewModel viewModel;
  final VideoRepository videoRepository;
  final CloudMediaRepository cloudRepository;
  final PlaybackControllerFactory playbackFactory;
  final Map<String, String> Function() headersProvider;
  static FavoritesScope? maybeOf(BuildContext context) =>
      context.dependOnInheritedWidgetOfExactType<FavoritesScope>();
  @override
  bool updateShouldNotify(FavoritesScope oldWidget) => oldWidget.viewModel != viewModel;
}
