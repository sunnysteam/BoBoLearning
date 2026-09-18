import 'package:bobo_learning/data/services/favorites_api_service.dart';
import 'package:bobo_learning/domain/models/favorite_item.dart';
import 'package:bobo_learning/ui/core/app_theme.dart';
import 'package:bobo_learning/ui/features/profile/widgets/favorites_scope.dart';
import 'package:flutter/material.dart';
import 'package:liquid_glass_widgets/liquid_glass_widgets.dart';

/// 独立于画面点击手势的右下角玻璃收藏开关。
class FavoriteToggleButton extends StatefulWidget {
  const FavoriteToggleButton({required this.item, this.stableBackdrop = false, super.key});
  final FavoriteItem item;
  final bool stableBackdrop;
  @override
  State<FavoriteToggleButton> createState() => _FavoriteToggleButtonState();
}

class _FavoriteToggleButtonState extends State<FavoriteToggleButton> {
  bool _submitting = false;
  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    final model = FavoritesScope.maybeOf(context)?.viewModel;
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (mounted) model?.load();
    });
  }

  Future<void> _toggle() async {
    if (_submitting) return;
    final model = FavoritesScope.maybeOf(context)!.viewModel;
    setState(() => _submitting = true);
    try {
      final selected = await model.toggle(widget.item);
      if (mounted) _message(selected ? '已加入收藏' : '已取消收藏');
    } on Object catch (error) {
      if (mounted) _message(error is FavoritesException ? error.message : '收藏操作失败，请重试');
    } finally {
      if (mounted) setState(() => _submitting = false);
    }
  }

  void _message(String message) => ScaffoldMessenger.of(context)
    ..hideCurrentSnackBar()
    ..showSnackBar(SnackBar(content: Text(message)));

  @override
  Widget build(BuildContext context) {
    final model = FavoritesScope.maybeOf(context)?.viewModel;
    if (model == null) return const SizedBox.shrink();
    final quality = widget.stableBackdrop ? GlassQuality.standard : GlassQuality.premium;
    return ListenableBuilder(
      listenable: model,
      builder: (context, _) {
        final selected = model.contains(widget.item.ref);
        final busy = _submitting || model.busy(widget.item.ref) || (!model.loaded && model.loading);
        final label = !model.loaded && model.error != null
            ? '重试收藏状态'
            : selected
            ? '取消收藏'
            : '加入收藏';
        return GlassIsolationScope(
          isolated: true,
          defaultQuality: quality,
          child: AdaptiveLiquidGlassLayer(
            quality: quality,
            settings: LiquidGlassSettings(
              glassColor: Colors.white.withValues(alpha: 0.10),
              blur: 5,
              thickness: 30,
              lightIntensity: 0.9,
              ambientRim: 0.32,
              refractiveIndex: 1.31,
              standardOpacityMultiplier: 0.62,
            ),
            child: GlassContainer(
              key: const Key('收藏玻璃容器'),
              width: 56,
              height: 56,
              shape: const LiquidOval(),
              clipBehavior: Clip.antiAlias,
              child: Semantics(
                toggled: selected,
                child: IconButton(
                  key: const Key('详情收藏按钮'),
                  tooltip: label,
                  onPressed: busy ? null : _toggle,
                  style: IconButton.styleFrom(
                    minimumSize: const Size.square(56),
                    foregroundColor: selected ? AppColors.sunshine : Colors.white,
                    disabledForegroundColor: Colors.white54,
                    overlayColor: Colors.white.withValues(alpha: 0.16),
                  ),
                  icon: busy
                      ? const SizedBox.square(
                          dimension: 22,
                          child: CircularProgressIndicator(strokeWidth: 2, color: Colors.white),
                        )
                      : Icon(
                          !model.loaded && model.error != null
                              ? Icons.refresh_rounded
                              : selected
                              ? Icons.star_rounded
                              : Icons.star_border_rounded,
                          size: 28,
                        ),
                ),
              ),
            ),
          ),
        );
      },
    );
  }
}
