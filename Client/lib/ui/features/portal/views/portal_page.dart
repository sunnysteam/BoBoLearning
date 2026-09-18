import 'package:bobo_learning/ui/core/app_theme.dart';
import 'package:bobo_learning/ui/core/playful_backdrop.dart';
import 'package:bobo_learning/ui/features/portal/services/android_download_launcher.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';

/// 菠萝系列内容的总入口。
class PortalPage extends StatelessWidget {
  const PortalPage({
    required this.earlyLearningPageBuilder,
    required this.videoPageBuilder,
    required this.albumPageBuilder,
    this.userCenterPageBuilder,
    this.showAndroidDownload = kIsWeb,
    this.onOpenAndroidDownload,
    super.key,
  });

  final WidgetBuilder earlyLearningPageBuilder;
  final WidgetBuilder videoPageBuilder;
  final WidgetBuilder albumPageBuilder;
  final WidgetBuilder? userCenterPageBuilder;
  final bool showAndroidDownload;
  final VoidCallback? onOpenAndroidDownload;

  Future<void> _openSection(BuildContext context, _PortalSection section) {
    final WidgetBuilder pageBuilder = switch (section.kind) {
      _PortalSectionKind.earlyLearning => earlyLearningPageBuilder,
      _PortalSectionKind.videos => videoPageBuilder,
      _PortalSectionKind.albums => albumPageBuilder,
    };

    return Navigator.of(context).push<void>(
      MaterialPageRoute<void>(
        settings: RouteSettings(name: section.routeName),
        builder: pageBuilder,
      ),
    );
  }

  void _openAndroidDownload() {
    final callback = onOpenAndroidDownload;
    if (callback != null) {
      callback();
      return;
    }
    openAndroidDownloadPage();
  }

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      body: PlayfulBackdrop(
        child: SafeArea(
          bottom: false,
          child: LayoutBuilder(
            builder: (context, constraints) {
              final compact = constraints.maxWidth < 680;
              final sidePadding = constraints.maxWidth > 1240
                  ? (constraints.maxWidth - 1160) / 2
                  : constraints.maxWidth >= 760
                  ? 40.0
                  : 20.0;

              return CustomScrollView(
                key: const Key('菠萝首页滚动区域'),
                physics: const BouncingScrollPhysics(),
                slivers: [
                  SliverPadding(
                    padding: EdgeInsets.fromLTRB(
                      sidePadding,
                      compact ? 20 : 34,
                      sidePadding,
                      compact ? 28 : 42,
                    ),
                    sliver: SliverToBoxAdapter(
                      child: _PortalHeader(
                        compact: compact,
                        showWelcomePill: !showAndroidDownload || constraints.maxWidth >= 1080,
                        showAndroidDownload: showAndroidDownload,
                        onOpenAndroidDownload: _openAndroidDownload,
                        onOpenUserCenter: userCenterPageBuilder == null
                            ? null
                            : () => Navigator.of(context).push<void>(
                                MaterialPageRoute<void>(
                                  settings: const RouteSettings(name: '/user-center'),
                                  builder: userCenterPageBuilder!,
                                ),
                              ),
                      ),
                    ),
                  ),
                  SliverPadding(
                    padding: EdgeInsets.fromLTRB(sidePadding, 0, sidePadding, 18),
                    sliver: SliverToBoxAdapter(
                      child: Text(
                        '今天想去哪里玩？',
                        key: const Key('菠萝首页主标题'),
                        style: Theme.of(context).textTheme.bodyLarge
                            ?.copyWith(color: AppColors.ink),
                      ),
                    ),
                  ),
                  SliverPadding(
                    padding: EdgeInsets.fromLTRB(sidePadding, 6, sidePadding, compact ? 28 : 48),
                    sliver: SliverToBoxAdapter(
                      child: LayoutBuilder(
                        builder: (context, cardConstraints) {
                          final availableWidth = cardConstraints.maxWidth;
                          final columns = availableWidth >= 980
                              ? 3
                              : availableWidth >= 640
                              ? 2
                              : 1;
                          final spacing = compact ? 14.0 : 20.0;
                          final cardWidth = (availableWidth - spacing * (columns - 1)) / columns;
                          final textScale = MediaQuery.textScalerOf(context).scale(1);
                          final scaleGrowth = (textScale - 1).clamp(0.0, 1.0);
                          final cardHeight = compact
                              ? 184.0 + 160.0 * scaleGrowth
                              : 304.0 + 160.0 * scaleGrowth;

                          return FocusTraversalGroup(
                            child: Wrap(
                              key: const Key('菠萝首页分类区域'),
                              alignment: WrapAlignment.center,
                              spacing: spacing,
                              runSpacing: spacing,
                              children: [
                                for (final section in _sections)
                                  SizedBox(
                                    width: cardWidth,
                                    height: cardHeight,
                                    child: _PortalCategoryCard(
                                      section: section,
                                      compact: compact,
                                      onTap: () => _openSection(context, section),
                                    ),
                                  ),
                              ],
                            ),
                          );
                        },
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
}

class _PortalHeader extends StatelessWidget {
  const _PortalHeader({
    required this.compact,
    required this.showWelcomePill,
    required this.showAndroidDownload,
    required this.onOpenAndroidDownload,
    this.onOpenUserCenter,
  });

  final bool compact;
  final bool showWelcomePill;
  final bool showAndroidDownload;
  final VoidCallback onOpenAndroidDownload;
  final VoidCallback? onOpenUserCenter;

  @override
  Widget build(BuildContext context) {
    final brand = Row(
      mainAxisSize: MainAxisSize.min,
      children: [
        Semantics(
          label: '菠萝乐园标志',
          child: DecoratedBox(
            decoration: BoxDecoration(
              color: Colors.white,
              borderRadius: BorderRadius.circular(22),
              border: Border.all(color: AppColors.sunshine.withValues(alpha: 0.36)),
              boxShadow: [
                BoxShadow(
                  color: AppColors.sunshine.withValues(alpha: 0.22),
                  blurRadius: 20,
                  offset: const Offset(0, 9),
                ),
              ],
            ),
            child: ClipRRect(
              borderRadius: BorderRadius.circular(21),
              child: Image.asset(
                'assets/branding/pineapple_icon.png',
                key: const Key('菠萝首页品牌图标'),
                width: compact ? 64 : 72,
                height: compact ? 64 : 72,
                fit: BoxFit.cover,
                filterQuality: FilterQuality.high,
                excludeFromSemantics: true,
              ),
            ),
          ),
        ),
        const SizedBox(width: 16),
        Flexible(
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Text(
                '菠萝乐园',
                style: Theme.of(context).textTheme.headlineMedium
                    ?.copyWith(fontSize: compact ? 27 : 32, fontWeight: FontWeight.w900),
              ),
              const SizedBox(height: 3),
              Text(
                '每一天，都有新的小惊喜',
                style: Theme.of(context).textTheme.bodyMedium?.copyWith(fontSize: 15),
              ),
            ],
          ),
        ),
      ],
    );

    final welcomePill = DecoratedBox(
      decoration: BoxDecoration(
        color: AppColors.paper.withValues(alpha: 0.88),
        borderRadius: BorderRadius.circular(999),
        border: Border.all(color: AppColors.teal.withValues(alpha: 0.16)),
      ),
      child: Padding(
        padding: const EdgeInsets.symmetric(horizontal: 18, vertical: 12),
        child: Row(
          mainAxisSize: MainAxisSize.min,
          children: [
            const Icon(Icons.auto_awesome_rounded, size: 20, color: AppColors.coral),
            const SizedBox(width: 8),
            Text(
              '三个小世界，等你来发现',
              style: Theme.of(context).textTheme.labelLarge?.copyWith(color: AppColors.tealDark),
            ),
          ],
        ),
      ),
    );

    if (compact) {
      return Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Row(
            children: [
              Expanded(child: brand),
              if (onOpenUserCenter != null) ...[
                const SizedBox(width: 8),
                _AccountButton(onTap: onOpenUserCenter!),
              ],
            ],
          ),
          if (showAndroidDownload) ...[
            const SizedBox(height: 16),
            _AndroidDownloadButton(onTap: onOpenAndroidDownload),
          ],
        ],
      );
    }
    return Row(
      children: [
        Expanded(child: brand),
        if (showWelcomePill) ...[const SizedBox(width: 24), welcomePill],
        if (showAndroidDownload) ...[
          const SizedBox(width: 12),
          _AndroidDownloadButton(onTap: onOpenAndroidDownload),
        ],
        if (onOpenUserCenter != null) ...[
          const SizedBox(width: 12),
          _AccountButton(onTap: onOpenUserCenter!),
        ],
      ],
    );
  }
}

class _AndroidDownloadButton extends StatelessWidget {
  const _AndroidDownloadButton({required this.onTap});

  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    return Tooltip(
      message: '打开 Android APK 下载与安装说明',
      child: Semantics(
        button: true,
        label: '下载菠萝乐园 Android 版',
        hint: '打开 APK 下载与安装说明',
        child: ExcludeSemantics(
          child: Material(
            color: AppColors.paper.withValues(alpha: 0.94),
            elevation: 2,
            shadowColor: AppColors.teal.withValues(alpha: 0.14),
            shape: StadiumBorder(side: BorderSide(color: AppColors.teal.withValues(alpha: 0.2))),
            clipBehavior: Clip.antiAlias,
            child: InkWell(
              key: const Key('菠萝首页Android下载入口'),
              onTap: onTap,
              customBorder: const StadiumBorder(),
              overlayColor: WidgetStatePropertyAll(AppColors.teal.withValues(alpha: 0.09)),
              child: ConstrainedBox(
                constraints: const BoxConstraints(minHeight: 48),
                child: Padding(
                  padding: const EdgeInsets.symmetric(horizontal: 16),
                  child: Row(
                    mainAxisSize: MainAxisSize.min,
                    children: [
                      const Icon(Icons.download_rounded, color: AppColors.tealDark, size: 22),
                      const SizedBox(width: 8),
                      Flexible(
                        child: Text(
                          '下载 Android 版',
                          maxLines: 2,
                          style: Theme.of(context).textTheme.labelLarge
                              ?.copyWith(color: AppColors.tealDark, fontWeight: FontWeight.w800),
                        ),
                      ),
                      const SizedBox(width: 4),
                      const Icon(Icons.chevron_right_rounded, color: AppColors.tealDark, size: 20),
                    ],
                  ),
                ),
              ),
            ),
          ),
        ),
      ),
    );
  }
}

class _AccountButton extends StatelessWidget {
  const _AccountButton({required this.onTap});

  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    return Material(
      color: AppColors.paper.withValues(alpha: 0.94),
      shape: CircleBorder(side: BorderSide(color: AppColors.teal.withValues(alpha: 0.18))),
      elevation: 2,
      shadowColor: AppColors.teal.withValues(alpha: 0.14),
      clipBehavior: Clip.antiAlias,
      child: IconButton(
        key: const Key('用户中心入口'),
        tooltip: '用户中心',
        onPressed: onTap,
        style: IconButton.styleFrom(minimumSize: const Size.square(48)),
        icon: const Icon(Icons.person_rounded, color: AppColors.tealDark),
      ),
    );
  }
}

class _PortalCategoryCard extends StatefulWidget {
  const _PortalCategoryCard({required this.section, required this.compact, required this.onTap});

  final _PortalSection section;
  final bool compact;
  final VoidCallback onTap;

  @override
  State<_PortalCategoryCard> createState() => _PortalCategoryCardState();
}

class _PortalCategoryCardState extends State<_PortalCategoryCard> {
  bool _hovered = false;

  @override
  Widget build(BuildContext context) {
    final section = widget.section;
    final borderRadius = BorderRadius.circular(widget.compact ? 26 : 32);

    return Semantics(
      button: true,
      label: '进入${section.title}',
      hint: section.description,
      child: ExcludeSemantics(
        child: MouseRegion(
          cursor: SystemMouseCursors.click,
          onEnter: (_) => setState(() => _hovered = true),
          onExit: (_) => setState(() => _hovered = false),
          child: AnimatedContainer(
            duration: const Duration(milliseconds: 180),
            curve: Curves.easeOutCubic,
            decoration: BoxDecoration(
              borderRadius: borderRadius,
              boxShadow: [
                BoxShadow(
                  color: section.accent.withValues(alpha: _hovered ? 0.22 : 0.12),
                  blurRadius: _hovered ? 28 : 18,
                  offset: Offset(0, _hovered ? 12 : 8),
                ),
              ],
            ),
            child: Material(
              color: section.surface,
              shape: RoundedRectangleBorder(
                borderRadius: borderRadius,
                side: BorderSide(color: section.accent.withValues(alpha: 0.18)),
              ),
              clipBehavior: Clip.antiAlias,
              child: InkWell(
                key: Key('菠萝首页分类-${section.title}'),
                onTap: widget.onTap,
                borderRadius: borderRadius,
                overlayColor: WidgetStatePropertyAll(section.accent.withValues(alpha: 0.09)),
                child: Stack(
                  children: [
                    Positioned(
                      right: widget.compact ? -24 : -30,
                      top: widget.compact ? -34 : -42,
                      child: DecoratedBox(
                        decoration: BoxDecoration(
                          color: Colors.white.withValues(alpha: 0.45),
                          shape: BoxShape.circle,
                        ),
                        child: SizedBox.square(dimension: widget.compact ? 112 : 154),
                      ),
                    ),
                    Positioned(
                      left: widget.compact ? 114 : 24,
                      bottom: widget.compact ? -30 : -46,
                      child: DecoratedBox(
                        decoration: BoxDecoration(
                          color: section.accent.withValues(alpha: 0.08),
                          shape: BoxShape.circle,
                        ),
                        child: SizedBox.square(dimension: widget.compact ? 84 : 124),
                      ),
                    ),
                    Padding(
                      padding: EdgeInsets.all(widget.compact ? 18 : 24),
                      child: widget.compact
                          ? _CompactCategoryContent(section: section)
                          : _ExpandedCategoryContent(section: section),
                    ),
                  ],
                ),
              ),
            ),
          ),
        ),
      ),
    );
  }
}

class _CompactCategoryContent extends StatelessWidget {
  const _CompactCategoryContent({required this.section});

  final _PortalSection section;

  @override
  Widget build(BuildContext context) {
    return Row(
      children: [
        _CategoryIllustration(section: section, size: 116),
        const SizedBox(width: 18),
        Expanded(
          child: Column(
            mainAxisAlignment: MainAxisAlignment.center,
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Text(
                section.title,
                style: Theme.of(context).textTheme.titleLarge
                    ?.copyWith(fontSize: 23, fontWeight: FontWeight.w900),
              ),
              const SizedBox(height: 7),
              Text(
                section.description,
                maxLines: 2,
                overflow: TextOverflow.ellipsis,
                style: Theme.of(context).textTheme.bodyMedium
                    ?.copyWith(color: AppColors.ink.withValues(alpha: 0.76), fontSize: 15),
              ),
              const SizedBox(height: 10),
              _ExploreLabel(accent: section.accent),
            ],
          ),
        ),
      ],
    );
  }
}

class _ExpandedCategoryContent extends StatelessWidget {
  const _ExpandedCategoryContent({required this.section});

  final _PortalSection section;

  @override
  Widget build(BuildContext context) {
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        _CategoryIllustration(section: section, size: 134),
        const Spacer(),
        Text(
          section.title,
          style: Theme.of(context).textTheme.headlineMedium
              ?.copyWith(fontSize: 27, fontWeight: FontWeight.w900),
        ),
        const SizedBox(height: 7),
        Text(
          section.description,
          maxLines: 2,
          overflow: TextOverflow.ellipsis,
          style: Theme.of(context).textTheme.bodyMedium
              ?.copyWith(color: AppColors.ink.withValues(alpha: 0.76), fontSize: 15),
        ),
        const SizedBox(height: 14),
        _ExploreLabel(accent: section.accent),
      ],
    );
  }
}

class _CategoryIllustration extends StatelessWidget {
  const _CategoryIllustration({required this.section, required this.size});

  final _PortalSection section;
  final double size;

  @override
  Widget build(BuildContext context) {
    return SizedBox.square(
      dimension: size,
      child: Stack(
        children: [
          Positioned.fill(
            child: DecoratedBox(
              decoration: BoxDecoration(
                color: Colors.white.withValues(alpha: 0.78),
                borderRadius: BorderRadius.circular(size * 0.28),
                border: Border.all(color: section.accent.withValues(alpha: 0.14)),
              ),
            ),
          ),
          Align(
            alignment: Alignment.center,
            child: DecoratedBox(
              decoration: BoxDecoration(
                color: section.accent,
                borderRadius: BorderRadius.circular(size * 0.22),
                boxShadow: [
                  BoxShadow(
                    color: section.accent.withValues(alpha: 0.24),
                    blurRadius: 16,
                    offset: const Offset(0, 7),
                  ),
                ],
              ),
              child: SizedBox.square(
                dimension: size * 0.62,
                child: switch (section.kind) {
                  _PortalSectionKind.earlyLearning => Icon(
                    Icons.auto_stories_rounded,
                    key: Key('菠萝首页分类图标-${section.title}'),
                    color: Colors.white,
                    size: size * 0.34,
                  ),
                  _PortalSectionKind.videos => Icon(
                    Icons.smart_display_rounded,
                    key: Key('菠萝首页分类图标-${section.title}'),
                    color: Colors.white,
                    size: size * 0.34,
                  ),
                  _PortalSectionKind.albums => Icon(
                    Icons.photo_library_rounded,
                    key: Key('菠萝首页分类图标-${section.title}'),
                    color: Colors.white,
                    size: size * 0.34,
                  ),
                },
              ),
            ),
          ),
          Positioned(
            top: size * 0.08,
            right: size * 0.08,
            child: Icon(Icons.star_rounded, color: AppColors.sunshine, size: size * 0.2),
          ),
          Positioned(
            left: size * 0.08,
            bottom: size * 0.1,
            child: DecoratedBox(
              decoration: BoxDecoration(color: AppColors.coral, shape: BoxShape.circle),
              child: SizedBox.square(dimension: size * 0.11),
            ),
          ),
        ],
      ),
    );
  }
}

class _ExploreLabel extends StatelessWidget {
  const _ExploreLabel({required this.accent});

  final Color accent;

  @override
  Widget build(BuildContext context) {
    return Row(
      mainAxisSize: MainAxisSize.min,
      children: [
        Flexible(
          child: Text(
            '一起出发',
            maxLines: 2,
            style: Theme.of(context).textTheme.labelLarge?.copyWith(color: AppColors.ink),
          ),
        ),
        const SizedBox(width: 6),
        DecoratedBox(
          decoration: BoxDecoration(color: accent, shape: BoxShape.circle),
          child: const SizedBox.square(
            dimension: 26,
            child: Icon(Icons.arrow_forward_rounded, color: Colors.white, size: 17),
          ),
        ),
      ],
    );
  }
}

enum _PortalSectionKind { earlyLearning, videos, albums }

class _PortalSection {
  const _PortalSection({
    required this.kind,
    required this.routeName,
    required this.title,
    required this.description,
    required this.surface,
    required this.accent,
  });

  final _PortalSectionKind kind;
  final String routeName;
  final String title;
  final String description;
  final Color surface;
  final Color accent;
}

const _sections = <_PortalSection>[
  _PortalSection(
    kind: _PortalSectionKind.earlyLearning,
    routeName: '/early-learning',
    title: '菠萝早教',
    description: '听故事、学知识，让好奇心快乐长大',
    surface: AppColors.mintMist,
    accent: AppColors.teal,
  ),
  _PortalSection(
    kind: _PortalSectionKind.videos,
    routeName: '/videos',
    title: '菠萝视频',
    description: '打开欢乐小舞台，发现更多有趣画面',
    surface: AppColors.peachMist,
    accent: AppColors.coral,
  ),
  _PortalSection(
    kind: _PortalSectionKind.albums,
    routeName: '/albums',
    title: '菠萝相册',
    description: '收藏闪亮瞬间，把每份快乐好好珍藏',
    surface: AppColors.skyMist,
    accent: AppColors.lavender,
  ),
];
