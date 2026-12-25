import 'dart:async';

import 'package:bobo_learning/domain/models/favorite_item.dart';
import 'package:bobo_learning/domain/models/video_item.dart';
import 'package:bobo_learning/ui/core/app_theme.dart';
import 'package:bobo_learning/ui/core/immersive_viewer.dart';
import 'package:bobo_learning/ui/core/system_ui.dart';
import 'package:bobo_learning/ui/features/comments/widgets/media_actions.dart';
import 'package:bobo_learning/ui/features/player/services/fullscreen_controller.dart';
import 'package:bobo_learning/ui/features/player/services/playback_controller.dart';
import 'package:bobo_learning/ui/features/player/view_models/player_view_model.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';

class PlayerPage extends StatefulWidget {
  const PlayerPage({
    required this.viewModel,
    this.title = '菠萝早教',
    this.desktopNavigationEnabled = kIsWeb,
    this.fullscreenController,
    this.favoriteCategory = FavoriteCategory.earlyLearning,
    this.favoriteSource = 'quark',
    super.key,
  });

  final PlayerViewModel viewModel;
  final String title;
  final bool desktopNavigationEnabled;
  final FullscreenController? fullscreenController;
  final FavoriteCategory favoriteCategory;
  final String favoriteSource;

  @override
  State<PlayerPage> createState() => _PlayerPageState();
}

class _PlayerPageState extends State<PlayerPage> {
  late final PageController _pageController;
  late final FullscreenController _fullscreenController;
  late final bool _ownsFullscreenController;
  PlaybackController? _observedController;
  Timer? _hideControlsTimer;
  Timer? _slowBufferingTimer;
  bool _controlsVisible = true;
  bool _isBufferingSlow = false;
  bool _observedWasCompleted = false;
  bool _autoAdvanceInProgress = false;
  bool _isPageTransitionInProgress = false;
  bool _isExiting = false;
  bool _allowPop = false;
  bool _commentsOpen = false;
  Duration? _dragPosition;
  DateTime? _lastBoundaryMessageAt;

  @override
  void initState() {
    super.initState();
    unawaited(restoreViewerSystemUi());
    _pageController = PageController(initialPage: widget.viewModel.currentIndex);
    _ownsFullscreenController = widget.fullscreenController == null;
    _fullscreenController = widget.fullscreenController ?? createFullscreenController();
    _fullscreenController.addListener(_handleFullscreenChanged);
    widget.viewModel.addListener(_syncPlaybackController);
    WidgetsBinding.instance.addPostFrameCallback((_) async {
      await widget.viewModel.initialize();
      if (mounted) {
        _scheduleControlsHide();
      }
    });
  }

  @override
  void dispose() {
    _hideControlsTimer?.cancel();
    _slowBufferingTimer?.cancel();
    _fullscreenController.removeListener(_handleFullscreenChanged);
    if (_ownsFullscreenController) {
      _fullscreenController.dispose();
    }
    widget.viewModel.removeListener(_syncPlaybackController);
    _observedController?.removeListener(_handlePlaybackChanged);
    _pageController.dispose();
    widget.viewModel.dispose();
    unawaited(restoreAppSystemUi());
    super.dispose();
  }

  void _handleFullscreenChanged() {
    if (!_fullscreenController.isFullscreen) {
      unawaited(restoreViewerSystemUi());
    }
    if (mounted) {
      setState(() {});
    }
  }

  Future<void> _toggleFullscreen() async {
    _showControls();
    try {
      if (_fullscreenController.isFullscreen) {
        await _fullscreenController.exit();
      } else {
        await _fullscreenController.enter();
      }
    } on Object {
      if (mounted) {
        ScaffoldMessenger.of(context)
          ..hideCurrentSnackBar()
          ..showSnackBar(const SnackBar(content: Text('当前环境无法进入全屏，请检查浏览器权限')));
      }
    }
  }

  Future<void> _handleBack() async {
    if (_fullscreenController.isFullscreen) {
      await _fullscreenController.exit();
      return;
    }
    await _exitPlayer();
  }

  Future<void> _exitPlayer() async {
    if (_isExiting || !mounted) {
      return;
    }
    setState(() {
      _isExiting = true;
      _controlsVisible = false;
    });

    // 先提交一帧不含 PlatformView 的画面，再释放原生播放器。
    await WidgetsBinding.instance.endOfFrame;
    await widget.viewModel.releaseForExit();
    if (!mounted) {
      return;
    }
    await WidgetsBinding.instance.endOfFrame;
    if (!mounted) {
      return;
    }
    setState(() => _allowPop = true);
    await WidgetsBinding.instance.endOfFrame;
    if (mounted) {
      Navigator.of(context).pop();
    }
  }

  void _syncPlaybackController() {
    final current = widget.viewModel.currentController;
    if (identical(current, _observedController)) {
      return;
    }
    _observedController?.removeListener(_handlePlaybackChanged);
    _observedController = current;
    _observedWasCompleted = false;
    _observedController?.addListener(_handlePlaybackChanged);
    _handlePlaybackChanged();
  }

  void _handlePlaybackChanged() {
    final snapshot = _observedController?.snapshot;
    if (!mounted || snapshot == null) {
      return;
    }
    final shouldAutoAdvance =
        !_commentsOpen &&
        snapshot.isCompleted &&
        !_observedWasCompleted &&
        widget.viewModel.currentIndex < widget.viewModel.items.length - 1;
    _observedWasCompleted = snapshot.isCompleted;
    if (shouldAutoAdvance) {
      unawaited(_autoAdvanceToNext());
      return;
    }
    _syncSlowBufferingState(snapshot);
    if (_controlsVisible) {
      return;
    }
    final shouldKeepControls =
        snapshot.errorMessage != null ||
        snapshot.isBuffering ||
        (snapshot.isInitialized && !snapshot.isPlaying);
    if (shouldKeepControls) {
      _hideControlsTimer?.cancel();
      setState(() => _controlsVisible = true);
    }
  }

  void _syncSlowBufferingState(PlaybackSnapshot snapshot) {
    final isBuffering = snapshot.isBuffering && snapshot.errorMessage == null;
    if (isBuffering) {
      _slowBufferingTimer ??= Timer(const Duration(seconds: 8), () {
        if (mounted && (_observedController?.snapshot.isBuffering ?? false)) {
          setState(() => _isBufferingSlow = true);
        }
      });
      return;
    }
    _slowBufferingTimer?.cancel();
    _slowBufferingTimer = null;
    if (_isBufferingSlow) {
      setState(() => _isBufferingSlow = false);
    }
  }

  void _showControls() {
    _hideControlsTimer?.cancel();
    if (!_controlsVisible) {
      setState(() => _controlsVisible = true);
    }
    _scheduleControlsHide();
  }

  void _scheduleControlsHide() {
    _hideControlsTimer?.cancel();
    _hideControlsTimer = Timer(const Duration(seconds: 3), () {
      if (mounted &&
          !_commentsOpen &&
          widget.viewModel.currentSnapshot.isPlaying &&
          !widget.viewModel.currentSnapshot.isBuffering &&
          _dragPosition == null &&
          widget.viewModel.currentErrorMessage == null) {
        setState(() => _controlsVisible = false);
      }
    });
  }

  Future<void> _presentComments(Future<void> Function() present) async {
    if (_commentsOpen || _isExiting || _autoAdvanceInProgress || _isPageTransitionInProgress) {
      return;
    }
    _commentsOpen = true;
    _showControls();
    try {
      await widget.viewModel.suspendForOverlay();
      if (mounted && !_isExiting) await present();
    } on Object {
      if (mounted) {
        ScaffoldMessenger.of(context).showSnackBar(const SnackBar(content: Text('暂时无法打开评论，请重试')));
      }
    } finally {
      if (mounted && !_isExiting) await widget.viewModel.resumeAfterOverlay();
      _commentsOpen = false;
      if (mounted) _scheduleControlsHide();
    }
  }

  Future<void> _togglePlayback() async {
    _showControls();
    await widget.viewModel.togglePlayback();
    if (mounted) {
      _scheduleControlsHide();
    }
  }

  Future<void> _handleVideoTap() async {
    if (!_controlsVisible) {
      // 播放中控制层已淡出时，第一次点击只唤出信息，不改变播放状态。
      _showControls();
      return;
    }
    await _togglePlayback();
  }

  Future<void> _changePage(int index) async {
    _slowBufferingTimer?.cancel();
    _slowBufferingTimer = null;
    setState(() {
      _dragPosition = null;
      _controlsVisible = true;
      _isBufferingSlow = false;
    });
    await widget.viewModel.changePage(index);
    if (mounted) {
      _scheduleControlsHide();
    }
  }

  Future<void> _navigateToPage(int index) async {
    if (index < 0 || index >= widget.viewModel.items.length || !_pageController.hasClients) {
      return;
    }
    _showControls();
    await _pageController.animateToPage(
      index,
      duration: const Duration(milliseconds: 320),
      curve: Curves.easeOutCubic,
    );
  }

  Future<void> _autoAdvanceToNext() async {
    if (_autoAdvanceInProgress || !mounted || !_pageController.hasClients) {
      return;
    }
    final nextIndex = widget.viewModel.currentIndex + 1;
    if (nextIndex >= widget.viewModel.items.length) {
      return;
    }
    _autoAdvanceInProgress = true;
    try {
      await _pageController.animateToPage(
        nextIndex,
        duration: const Duration(milliseconds: 320),
        curve: Curves.easeOutCubic,
      );
    } finally {
      _autoAdvanceInProgress = false;
    }
  }

  bool _handleScrollNotification(ScrollNotification notification) {
    if (notification is ScrollStartNotification && !_isPageTransitionInProgress) {
      // 原生 PlatformView 在 PageView 动画中可能跨页残留；手势开始即先移除视频层。
      setState(() => _isPageTransitionInProgress = true);
    } else if (notification is ScrollEndNotification && _isPageTransitionInProgress) {
      setState(() => _isPageTransitionInProgress = false);
    }
    if (notification is! OverscrollNotification) {
      return false;
    }
    final atStart = notification.metrics.pixels <= notification.metrics.minScrollExtent;
    final atEnd = notification.metrics.pixels >= notification.metrics.maxScrollExtent;
    if ((atStart && notification.overscroll < 0) || (atEnd && notification.overscroll > 0)) {
      final now = DateTime.now();
      if (_lastBoundaryMessageAt == null ||
          now.difference(_lastBoundaryMessageAt!) > const Duration(milliseconds: 900)) {
        _lastBoundaryMessageAt = now;
        final message = atStart ? '已经是第一个啦' : '已经是最后一个啦';
        ScaffoldMessenger.of(context)
          ..hideCurrentSnackBar()
          ..showSnackBar(
            SnackBar(duration: const Duration(milliseconds: 900), content: Text(message)),
          );
      }
    }
    return false;
  }

  @override
  Widget build(BuildContext context) {
    final isFullscreen = _fullscreenController.isFullscreen;
    return PopScope(
      canPop: _allowPop && !isFullscreen,
      onPopInvokedWithResult: (didPop, _) {
        if (didPop) {
          return;
        }
        if (_fullscreenController.isFullscreen) {
          unawaited(_fullscreenController.exit());
        } else {
          unawaited(_exitPlayer());
        }
      },
      child: Scaffold(
        backgroundColor: isFullscreen ? Colors.black : AppColors.viewer,
        body: ListenableBuilder(
          listenable: widget.viewModel,
          builder: (context, _) => LayoutBuilder(
            builder: (context, constraints) {
              final desktop = widget.desktopNavigationEnabled && constraints.maxWidth >= 1024;
              final compact = constraints.maxHeight < 500;
              final textExtra = (MediaQuery.textScalerOf(context).scale(14) - 14).clamp(0, 60);
              return Stack(
                fit: StackFit.expand,
                children: [
                  AnimatedSwitcher(
                    duration: isFullscreen || kIsWeb || MediaQuery.disableAnimationsOf(context)
                        ? Duration.zero
                        : const Duration(milliseconds: 420),
                    child: isFullscreen
                        ? const ColoredBox(key: Key('全屏纯黑背景'), color: Colors.black)
                        : SizedBox.expand(
                            key: ValueKey(widget.viewModel.currentItem.id),
                            child: ViewerBackdrop(
                              image: NetworkImage(
                                widget.viewModel.currentItem.coverUri.toString(),
                                headers: widget.viewModel.currentItem.httpHeaders,
                              ),
                            ),
                          ),
                  ),
                  SafeArea(
                    top: !isFullscreen,
                    right: !isFullscreen,
                    bottom: !isFullscreen,
                    left: !isFullscreen,
                    child: NotificationListener<ScrollNotification>(
                      onNotification: _handleScrollNotification,
                      child: PageView.builder(
                        key: const Key('纵向视频列表'),
                        controller: _pageController,
                        scrollDirection: Axis.vertical,
                        itemCount: widget.viewModel.items.length,
                        allowImplicitScrolling: false,
                        onPageChanged: _changePage,
                        itemBuilder: (context, index) {
                          final isActivePage =
                              index == widget.viewModel.currentIndex &&
                              !_isPageTransitionInProgress &&
                              !_isExiting;
                          return _VideoPage(
                            video: widget.viewModel.items[index],
                            controller: isActivePage ? widget.viewModel.currentController : null,
                            errorMessage: isActivePage
                                ? widget.viewModel.currentErrorMessage
                                : null,
                            borderRadius: isFullscreen ? 0 : 4,
                            padding: EdgeInsets.fromLTRB(
                              isFullscreen
                                  ? 0
                                  : desktop
                                  ? 100
                                  : 0,
                              isFullscreen
                                  ? 0
                                  : compact
                                  ? 64
                                  : 80,
                              isFullscreen
                                  ? 0
                                  : desktop
                                  ? 100
                                  : 0,
                              isFullscreen ? 0 : (compact ? 112 : 144) + textExtra * 2,
                            ),
                            onTap: _handleVideoTap,
                            onRetry: index == widget.viewModel.currentIndex
                                ? widget.viewModel.retryCurrent
                                : null,
                          );
                        },
                      ),
                    ),
                  ),
                  if (desktop) ..._buildDesktopNavigation(),
                  _buildTopControls(desktop),
                  _buildBottomControls(desktop, compact),
                  _buildCenterFeedback(),
                  if (!_isExiting)
                    Positioned(
                      // 矮桌面窗口让出右侧居中的下一段按钮，避免两个点击区重叠。
                      right: desktop ? 104 : 20,
                      bottom: (compact ? 112.0 : 156.0) + textExtra * 2,
                      child: SafeArea(
                        top: false,
                        left: false,
                        child: ViewerControlVisibility(
                          visible: _controlsVisible,
                          animate: !kIsWeb,
                          child: MediaActions(
                            key: ValueKey('视频收藏-${widget.viewModel.currentItem.id}'),
                            stableBackdrop: true,
                            presentComments: _presentComments,
                            item: FavoriteItem(
                              ref: FavoriteRef(
                                category: widget.favoriteCategory,
                                source: widget.favoriteSource,
                                mediaId: widget.favoriteCategory == FavoriteCategory.cloudVideo
                                    ? widget.viewModel.currentItem.id.replaceFirst(
                                        RegExp(r'^cloud-'),
                                        '',
                                      )
                                    : widget.viewModel.currentItem.id,
                              ),
                              title: widget.viewModel.currentItem.title,
                              createdAt: DateTime.now(),
                              // 播放器可能持有 CDN 专用请求头，列表封面由服务端重新解析。
                            ),
                          ),
                        ),
                      ),
                    ),
                ],
              );
            },
          ),
        ),
      ),
    );
  }

  List<Widget> _buildDesktopNavigation() {
    final index = widget.viewModel.currentIndex;
    return [
      if (index > 0)
        Positioned(
          left: 28,
          top: 0,
          bottom: 0,
          child: Center(
            child: ViewerButton(
              key: const Key('上一个视频按钮'),
              label: '上一个视频',
              icon: Icons.chevron_left_rounded,
              large: true,
              onPressed: () => _navigateToPage(index - 1),
            ),
          ),
        ),
      if (index < widget.viewModel.items.length - 1)
        Positioned(
          right: 28,
          top: 0,
          bottom: 0,
          child: Center(
            child: ViewerButton(
              key: const Key('下一个视频按钮'),
              label: '下一个视频',
              icon: Icons.chevron_right_rounded,
              large: true,
              onPressed: () => _navigateToPage(index + 1),
            ),
          ),
        ),
    ];
  }

  Widget _buildTopControls(bool desktop) => Positioned(
    top: 0,
    left: 0,
    right: 0,
    child: ViewerChrome(
      visible: _controlsVisible,
      animate: !kIsWeb,
      child: SafeArea(
        bottom: false,
        child: Padding(
          padding: EdgeInsets.fromLTRB(desktop ? 32 : 16, 12, desktop ? 32 : 20, 24),
          child: ViewerGlassTopBar(
            key: ValueKey(_fullscreenController.isFullscreen ? '视频顶部玻璃-全屏' : '视频顶部玻璃-普通'),
            keyPrefix: '视频',
            title: widget.title,
            backLabel: _fullscreenController.isFullscreen ? '退出全屏' : '返回列表',
            backIcon: _fullscreenController.isFullscreen
                ? Icons.fullscreen_exit_rounded
                : Icons.arrow_back_rounded,
            onBack: _handleBack,
            backButtonKey: const Key('返回首页按钮'),
            position: '${widget.viewModel.currentIndex + 1} / ${widget.viewModel.items.length}',
            positionKey: const Key('视频序号'),
            positionSemanticsLabel:
                '第 ${widget.viewModel.currentIndex + 1} 个，共 ${widget.viewModel.items.length} 个视频',
            stableBackdrop: true,
          ),
        ),
      ),
    ),
  );

  Widget _buildBottomControls(bool desktop, bool compact) {
    final controller = widget.viewModel.currentController;
    final visible = _controlsVisible || widget.viewModel.isMutedForAutoPlay;
    return Positioned(
      left: 0,
      right: 0,
      bottom: 0,
      child: ViewerChrome(
        visible: visible,
        bottom: true,
        animate: !kIsWeb,
        child: SafeArea(
          top: false,
          child: Center(
            child: ConstrainedBox(
              constraints: const BoxConstraints(maxWidth: 960),
              child: Padding(
                padding: EdgeInsets.fromLTRB(
                  desktop ? 28 : 16,
                  16,
                  desktop ? 28 : 16,
                  compact ? 8 : 18,
                ),
                // 控制栏隐藏时不订阅高频播放进度通知，避免后台每秒重绘进度条；唤出后自动同步最新进度。
                child: ListenableBuilder(
                  listenable: visible ? (controller ?? widget.viewModel) : widget.viewModel,
                  builder: (context, _) {
                    final snapshot = widget.viewModel.currentSnapshot;
                    final durationMs = snapshot.duration.inMilliseconds;
                    final position = _dragPosition ?? snapshot.position;
                    final positionMs = position.inMilliseconds.clamp(
                      0,
                      durationMs > 0 ? durationMs : 1,
                    );
                    final canControl =
                        snapshot.isInitialized && widget.viewModel.currentErrorMessage == null;
                    return Column(
                      mainAxisSize: MainAxisSize.min,
                      children: [
                        ConstrainedBox(
                          constraints: const BoxConstraints(minHeight: 48),
                          child: Row(
                            children: [
                              Expanded(
                                child: Text(
                                  widget.viewModel.currentItem.title,
                                  key: const Key('视频文件名'),
                                  textAlign: TextAlign.center,
                                  maxLines: 1,
                                  overflow: TextOverflow.ellipsis,
                                  style: const TextStyle(
                                    color: Colors.white70,
                                    fontSize: 13,
                                    height: 1.5,
                                  ),
                                ),
                              ),
                              if (widget.viewModel.isMutedForAutoPlay && snapshot.isPlaying) ...[
                                const SizedBox(width: 12),
                                TextButton.icon(
                                  key: const Key('开启声音按钮'),
                                  onPressed: () {
                                    _showControls();
                                    widget.viewModel.enableSound();
                                  },
                                  style: TextButton.styleFrom(
                                    foregroundColor: Colors.white,
                                    backgroundColor: Colors.white.withValues(alpha: 0.08),
                                    minimumSize: const Size(48, 48),
                                    padding: const EdgeInsets.symmetric(horizontal: 14),
                                    textStyle: const TextStyle(
                                      fontSize: 12,
                                      fontWeight: FontWeight.w500,
                                    ),
                                  ),
                                  icon: const Icon(Icons.volume_up_rounded, size: 18),
                                  label: const Text('点击开启声音'),
                                ),
                              ],
                            ],
                          ),
                        ),
                        Row(
                          children: [
                            IconButton(
                              key: const Key('底部播放按钮'),
                              tooltip: snapshot.isPlaying
                                  ? '暂停视频'
                                  : snapshot.isCompleted
                                  ? '重新播放'
                                  : '播放视频',
                              onPressed: canControl && !widget.viewModel.isAutoPlayPending
                                  ? _togglePlayback
                                  : null,
                              icon: Icon(
                                snapshot.isPlaying ? Icons.pause_rounded : Icons.play_arrow_rounded,
                              ),
                              color: Colors.white,
                              disabledColor: Colors.white30,
                              constraints: const BoxConstraints(minWidth: 48, minHeight: 48),
                            ),
                            _TimeLabel(_formatDuration(position)),
                            Expanded(
                              child: SliderTheme(
                                data: SliderTheme.of(context).copyWith(
                                  activeTrackColor: Colors.white.withValues(alpha: 0.9),
                                  inactiveTrackColor: Colors.white.withValues(alpha: 0.18),
                                  thumbColor: Colors.white,
                                  overlayColor: Colors.white.withValues(alpha: 0.12),
                                  trackHeight: 3,
                                  thumbShape: const RoundSliderThumbShape(enabledThumbRadius: 5),
                                  overlayShape: const RoundSliderOverlayShape(overlayRadius: 18),
                                ),
                                child: Slider(
                                  key: const Key('视频进度条'),
                                  semanticFormatterCallback: (value) =>
                                      '播放位置 ${_formatDuration(Duration(milliseconds: value.round()))}',
                                  value: positionMs.toDouble(),
                                  max: (durationMs > 0 ? durationMs : 1).toDouble(),
                                  onChangeStart: canControl
                                      ? (value) {
                                          _showControls();
                                          _hideControlsTimer?.cancel();
                                          setState(
                                            () => _dragPosition = Duration(
                                              milliseconds: value.round(),
                                            ),
                                          );
                                          widget.viewModel.beginSeek();
                                        }
                                      : null,
                                  onChanged: canControl
                                      ? (value) {
                                          setState(
                                            () => _dragPosition = Duration(
                                              milliseconds: value.round(),
                                            ),
                                          );
                                        }
                                      : null,
                                  onChangeEnd: canControl
                                      ? (value) async {
                                          await widget.viewModel.completeSeek(
                                            Duration(milliseconds: value.round()),
                                          );
                                          if (mounted) {
                                            setState(() => _dragPosition = null);
                                            _scheduleControlsHide();
                                          }
                                        }
                                      : null,
                                ),
                              ),
                            ),
                            _TimeLabel(_formatDuration(snapshot.duration)),
                            IconButton(
                              key: const Key('全屏播放按钮'),
                              tooltip: _fullscreenController.isFullscreen ? '退出全屏' : '全屏播放',
                              onPressed: _toggleFullscreen,
                              icon: Icon(
                                _fullscreenController.isFullscreen
                                    ? Icons.fullscreen_exit_rounded
                                    : Icons.fullscreen_rounded,
                              ),
                              color: Colors.white,
                              constraints: const BoxConstraints(minWidth: 48, minHeight: 48),
                            ),
                          ],
                        ),
                        if (!compact) ...[
                          const SizedBox(height: 6),
                          Text(
                            widget.viewModel.items.length == 1
                                ? snapshot.isPlaying
                                      ? '点击画面暂停'
                                      : '点击画面继续播放'
                                : desktop
                                ? snapshot.isPlaying
                                      ? '左右切换 · 点击画面暂停'
                                      : '左右切换 · 点击画面继续播放'
                                : snapshot.isPlaying
                                ? '上下滑动切换 · 点击画面暂停'
                                : '上下滑动切换 · 点击画面继续播放',
                            style: TextStyle(
                              color: Colors.white.withValues(alpha: 0.42),
                              fontSize: 11,
                              letterSpacing: 0.5,
                            ),
                          ),
                        ],
                      ],
                    );
                  },
                ),
              ),
            ),
          ),
        ),
      ),
    );
  }

  Widget _buildCenterFeedback() {
    final controller = widget.viewModel.currentController;
    if (controller == null) {
      if (widget.viewModel.currentErrorMessage != null) {
        return const KeyedSubtree(key: ValueKey('中央反馈-隐藏'), child: SizedBox.shrink());
      }
      return const IgnorePointer(
        child: Center(child: _LoadingFeedback(message: '正在准备视频…')),
      );
    }
    return _PlaybackStateSelector<
      ({bool isCompleted, bool isInitialized, bool isBuffering, bool isPlaying, String? error})
    >(
      controller: controller,
      selector: (snapshot) => (
        isCompleted: snapshot.isCompleted,
        isInitialized: snapshot.isInitialized,
        isBuffering: snapshot.isBuffering,
        isPlaying: snapshot.isPlaying,
        error: widget.viewModel.currentErrorMessage ?? snapshot.errorMessage,
      ),
      builder: (context, state) {
        if (state.error != null) {
          return const KeyedSubtree(key: ValueKey('中央反馈-隐藏'), child: SizedBox.shrink());
        }
        // 结束态必须高于缓冲态。浏览器可能在 ended 前后留下最后一次 waiting，
        // 即使收到组合状态，也只绘制重播入口，不能再创建缓冲反馈层。
        if (state.isCompleted) {
          return Center(
            child: KeyedSubtree(
              key: const ValueKey('中央反馈-重播'),
              child: _PlaybackFeedbackButton(isReplay: true, onTap: _togglePlayback),
            ),
          );
        }
        if (!state.isInitialized || state.isBuffering) {
          return Center(
            child: KeyedSubtree(
              key: ValueKey(
                !state.isInitialized
                    ? '中央反馈-准备'
                    : _isBufferingSlow
                    ? '中央反馈-慢缓冲'
                    : '中央反馈-缓冲',
              ),
              child: _LoadingFeedback(
                message: !state.isInitialized
                    ? '正在准备视频…'
                    : _isBufferingSlow
                    ? '网络有点慢，仍在努力加载'
                    : '正在缓冲，请稍候',
                onRetry: state.isBuffering && _isBufferingSlow
                    ? widget.viewModel.retryCurrent
                    : null,
              ),
            ),
          );
        }
        if (widget.viewModel.isAutoPlayPending ||
            (state.isPlaying && !widget.viewModel.requiresUserPlay)) {
          return const KeyedSubtree(key: ValueKey('中央反馈-隐藏'), child: SizedBox.shrink());
        }
        return Center(
          child: KeyedSubtree(
            key: const ValueKey('中央反馈-播放'),
            child: _PlaybackFeedbackButton(isReplay: false, onTap: _togglePlayback),
          ),
        );
      },
    );
  }

  String _formatDuration(Duration duration) {
    final totalSeconds = duration.inSeconds.clamp(0, 359999);
    final hours = totalSeconds ~/ 3600;
    final minutes = (totalSeconds % 3600) ~/ 60;
    final seconds = totalSeconds % 60;
    if (hours > 0) {
      return '$hours:${minutes.toString().padLeft(2, '0')}:${seconds.toString().padLeft(2, '0')}';
    }
    return '$minutes:${seconds.toString().padLeft(2, '0')}';
  }
}

class _VideoPage extends StatelessWidget {
  const _VideoPage({
    required this.video,
    required this.controller,
    required this.errorMessage,
    required this.borderRadius,
    required this.padding,
    required this.onTap,
    required this.onRetry,
  });
  final VideoItem video;
  final PlaybackController? controller;
  final String? errorMessage;
  final double borderRadius;
  final EdgeInsets padding;
  final VoidCallback onTap;
  final Future<void> Function()? onRetry;

  @override
  Widget build(BuildContext context) => GestureDetector(
    behavior: HitTestBehavior.opaque,
    onTap: onTap,
    child: Padding(
      padding: padding,
      child: Center(
        child: ConstrainedBox(
          constraints: const BoxConstraints(maxWidth: 1440),
          child: controller == null
              ? (errorMessage != null
                    ? _VideoError(message: errorMessage!, onRetry: onRetry)
                    : _cover())
              : _PlaybackStateSelector<({bool isInitialized, double aspectRatio, String? error})>(
                  controller: controller!,
                  selector: (snapshot) => (
                    isInitialized: snapshot.isInitialized,
                    aspectRatio: snapshot.aspectRatio,
                    error: errorMessage ?? snapshot.errorMessage,
                  ),
                  builder: (context, state) {
                    if (state.error != null) {
                      return _VideoError(message: state.error!, onRetry: onRetry);
                    }
                    if (!state.isInitialized) {
                      return _cover();
                    }
                    return Center(
                      child: AspectRatio(
                        key: Key('视频画面-${video.id}'),
                        aspectRatio: state.aspectRatio,
                        child: ClipRRect(
                          borderRadius: BorderRadius.circular(borderRadius),
                          child: ColoredBox(color: Colors.black, child: controller!.buildVideo()),
                        ),
                      ),
                    );
                  },
                ),
        ),
      ),
    ),
  );

  Widget _cover() => Image.network(
    video.coverUri.toString(),
    headers: video.httpHeaders,
    fit: BoxFit.contain,
    errorBuilder: (_, _, _) => const SizedBox.expand(),
  );
}

class _PlaybackStateSelector<T> extends StatefulWidget {
  const _PlaybackStateSelector({
    required this.controller,
    required this.selector,
    required this.builder,
  });

  final PlaybackController controller;
  final T Function(PlaybackSnapshot snapshot) selector;
  final Widget Function(BuildContext context, T value) builder;

  @override
  State<_PlaybackStateSelector<T>> createState() => _PlaybackStateSelectorState<T>();
}

class _PlaybackStateSelectorState<T> extends State<_PlaybackStateSelector<T>> {
  late T _value;

  @override
  void initState() {
    super.initState();
    _value = widget.selector(widget.controller.snapshot);
    widget.controller.addListener(_handleChanged);
  }

  @override
  void didUpdateWidget(covariant _PlaybackStateSelector<T> oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (!identical(oldWidget.controller, widget.controller)) {
      oldWidget.controller.removeListener(_handleChanged);
      widget.controller.addListener(_handleChanged);
    }
    _value = widget.selector(widget.controller.snapshot);
  }

  @override
  void dispose() {
    widget.controller.removeListener(_handleChanged);
    super.dispose();
  }

  void _handleChanged() {
    final next = widget.selector(widget.controller.snapshot);
    if (next == _value || !mounted) {
      return;
    }
    setState(() => _value = next);
  }

  @override
  Widget build(BuildContext context) => widget.builder(context, _value);
}

class _TimeLabel extends StatelessWidget {
  const _TimeLabel(this.text);
  final String text;

  @override
  Widget build(BuildContext context) => Text(
    text,
    style: const TextStyle(
      color: Colors.white60,
      fontSize: 11,
      fontWeight: FontWeight.w500,
      fontFeatures: [FontFeature.tabularFigures()],
    ),
  );
}

class _LoadingFeedback extends StatelessWidget {
  const _LoadingFeedback({required this.message, this.onRetry});
  final String message;
  final Future<void> Function()? onRetry;

  @override
  Widget build(BuildContext context) => Container(
    constraints: const BoxConstraints(maxWidth: 300),
    margin: const EdgeInsets.symmetric(horizontal: 24),
    padding: const EdgeInsets.symmetric(horizontal: 22, vertical: 18),
    decoration: BoxDecoration(
      color: const Color(0xD91A1D21),
      borderRadius: BorderRadius.circular(18),
      border: Border.all(color: Colors.white.withValues(alpha: 0.1)),
    ),
    child: Column(
      mainAxisSize: MainAxisSize.min,
      children: [
        const SizedBox.square(
          dimension: 24,
          child: CircularProgressIndicator(color: Colors.white70, strokeWidth: 2),
        ),
        const SizedBox(height: 12),
        Text(
          message,
          textAlign: TextAlign.center,
          style: const TextStyle(color: Colors.white70, fontSize: 13, height: 1.5),
        ),
        if (onRetry != null) ...[
          const SizedBox(height: 8),
          TextButton.icon(
            key: const Key('缓冲重新加载按钮'),
            onPressed: onRetry,
            style: TextButton.styleFrom(foregroundColor: Colors.white),
            icon: const Icon(Icons.refresh_rounded, size: 18),
            label: const Text('重新加载'),
          ),
        ],
      ],
    ),
  );
}

class _PlaybackFeedbackButton extends StatelessWidget {
  const _PlaybackFeedbackButton({required this.isReplay, required this.onTap});

  final bool isReplay;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) => Semantics(
    button: true,
    label: isReplay ? '重新播放' : '播放视频',
    child: Material(
      color: Colors.black.withValues(alpha: 0.42),
      shape: CircleBorder(side: BorderSide(color: Colors.white.withValues(alpha: 0.24))),
      child: InkWell(
        key: const Key('中央播放按钮'),
        customBorder: const CircleBorder(),
        onTap: onTap,
        child: SizedBox.square(
          dimension: 72,
          child: Icon(
            isReplay ? Icons.replay_rounded : Icons.play_arrow_rounded,
            color: Colors.white,
            size: 36,
          ),
        ),
      ),
    ),
  );
}

class _VideoError extends StatelessWidget {
  const _VideoError({required this.message, required this.onRetry});
  final String message;
  final Future<void> Function()? onRetry;

  @override
  Widget build(BuildContext context) => Center(
    child: SingleChildScrollView(
      child: Container(
        constraints: const BoxConstraints(maxWidth: 340),
        margin: const EdgeInsets.all(20),
        padding: const EdgeInsets.all(24),
        decoration: BoxDecoration(
          color: const Color(0xD91A1D21),
          borderRadius: BorderRadius.circular(18),
          border: Border.all(color: Colors.white.withValues(alpha: 0.1)),
        ),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            const Icon(Icons.videocam_off_outlined, color: Colors.white54, size: 32),
            const SizedBox(height: 16),
            Text(
              message,
              textAlign: TextAlign.center,
              style: const TextStyle(color: Colors.white70, fontSize: 14, height: 1.6),
            ),
            const SizedBox(height: 16),
            TextButton.icon(
              key: const Key('视频错误重试按钮'),
              onPressed: onRetry,
              style: TextButton.styleFrom(foregroundColor: Colors.white),
              icon: const Icon(Icons.refresh_rounded, size: 18),
              label: const Text('重新加载'),
            ),
          ],
        ),
      ),
    ),
  );
}
