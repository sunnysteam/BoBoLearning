import 'package:bobo_learning/ui/core/app_theme.dart';
import 'package:bobo_learning/ui/core/playful_backdrop.dart';
import 'package:bobo_learning/ui/core/split_glass_header.dart';
import 'package:flutter/material.dart';

/// 用户子页面共用的玻璃导航和安全区布局。
class ProfileScaffold extends StatelessWidget {
  const ProfileScaffold({
    required this.title,
    required this.subtitle,
    required this.child,
    this.backTooltip = '返回用户中心',
    this.scrollBody = true,
    this.belowHeader,
    this.onRefresh,
    this.isRefreshing = false,
    this.maxWidth = 800,
    super.key,
  });

  final String title;
  final String subtitle;
  final String backTooltip;
  final Widget child;
  final bool scrollBody;
  final Widget? belowHeader;
  final VoidCallback? onRefresh;
  final bool isRefreshing;
  final double maxWidth;

  @override
  Widget build(BuildContext context) {
    final scale = MediaQuery.textScalerOf(context).scale(1);
    return Scaffold(
      body: PlayfulBackdrop(
        child: Stack(
          children: [
            const GlassHeaderLightField(accent: AppColors.teal),
            SafeArea(
              child: Center(
                child: ConstrainedBox(
                  constraints: BoxConstraints(maxWidth: maxWidth),
                  child: Column(
                    children: [
                      Padding(
                        padding: const EdgeInsets.fromLTRB(20, 16, 20, 20),
                        child: SplitGlassHeader(
                          title: title,
                          subtitle: subtitle,
                          accent: AppColors.teal,
                          isRefreshing: isRefreshing,
                          showRefresh: onRefresh != null,
                          titleHeight: 64 + (scale - 1).clamp(0.0, 3.0) * 52,
                          backTooltip: backTooltip,
                          onBack: () => Navigator.of(context).pop(),
                          onRefresh: onRefresh ?? () {},
                        ),
                      ),
                      ?belowHeader,
                      Expanded(
                        child: !scrollBody
                            ? child
                            : SingleChildScrollView(
                                key: Key('$title滚动区域'),
                                padding: const EdgeInsets.fromLTRB(20, 8, 20, 32),
                                child: SizedBox(width: double.infinity, child: child),
                              ),
                      ),
                    ],
                  ),
                ),
              ),
            ),
          ],
        ),
      ),
    );
  }
}
