import 'package:bobo_learning/data/services/auth_api_service.dart';
import 'package:bobo_learning/ui/core/app_theme.dart';
import 'package:bobo_learning/ui/features/auth/view_models/auth_view_model.dart';
import 'package:bobo_learning/ui/features/profile/views/favorites_page.dart';
import 'package:bobo_learning/ui/features/profile/views/profile_scaffold.dart';
import 'package:flutter/material.dart';

/// 当前账号的个人资料与常用功能。
class UserCenterPage extends StatelessWidget {
  const UserCenterPage({required this.viewModel, super.key});
  final AuthViewModel viewModel;

  Future<void> _editNickname(BuildContext context) async {
    final saved = await showDialog<bool>(
      context: context,
      builder: (_) => _NicknameDialog(viewModel: viewModel),
    );
    if (saved == true && context.mounted) {
      ScaffoldMessenger.of(context).showSnackBar(const SnackBar(content: Text('昵称已更新')));
    }
  }

  @override
  Widget build(BuildContext context) {
    return ListenableBuilder(
      listenable: viewModel,
      builder: (context, _) {
        final user = viewModel.user;
        return ProfileScaffold(
          title: '用户中心',
          subtitle: '属于你的小天地',
          backTooltip: '返回菠萝首页',
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              Container(
                padding: const EdgeInsets.all(28),
                decoration: BoxDecoration(
                  gradient: const LinearGradient(
                    colors: [AppColors.mintMist, AppColors.paper],
                    begin: Alignment.topLeft,
                    end: Alignment.bottomRight,
                  ),
                  borderRadius: BorderRadius.circular(32),
                  border: Border.all(color: AppColors.teal.withValues(alpha: 0.2)),
                ),
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Container(
                      width: 72,
                      height: 72,
                      decoration: BoxDecoration(
                        color: AppColors.paper,
                        borderRadius: BorderRadius.circular(24),
                      ),
                      child: const Icon(Icons.person_rounded, size: 40, color: AppColors.tealDark),
                    ),
                    const SizedBox(height: 20),
                    Text(
                      user?.nickname ?? '',
                      key: const Key('用户昵称'),
                      style: Theme.of(context).textTheme.headlineMedium,
                    ),
                    const SizedBox(height: 8),
                    Text(
                      '登录账号：${user?.username ?? ''}',
                      style: const TextStyle(color: AppColors.mutedInk),
                    ),
                  ],
                ),
              ),
              const SizedBox(height: 24),
              _ActionTile(
                title: '更改昵称',
                subtitle: '换一个喜欢的名字',
                icon: Icons.edit_rounded,
                color: AppColors.tealDark,
                background: AppColors.mintMist,
                onTap: () => _editNickname(context),
              ),
              const SizedBox(height: 12),
              _ActionTile(
                title: '我的收藏',
                subtitle: '收好每一份喜欢',
                icon: Icons.bookmarks_rounded,
                color: AppColors.lavender,
                background: AppColors.skyMist,
                onTap: () => Navigator.of(context).push<void>(
                  MaterialPageRoute<void>(
                    settings: const RouteSettings(name: '/user-center/favorites'),
                    builder: (_) => const FavoritesPage(),
                  ),
                ),
              ),
              const SizedBox(height: 24),
              _ActionTile(
                title: '退出登录',
                subtitle: '下次再来，快乐还在',
                icon: Icons.logout_rounded,
                color: Theme.of(context).colorScheme.error,
                background: AppColors.peachMist,
                onTap: viewModel.logout,
              ),
            ],
          ),
        );
      },
    );
  }
}

class _ActionTile extends StatelessWidget {
  const _ActionTile({
    required this.title,
    required this.subtitle,
    required this.icon,
    required this.color,
    required this.background,
    required this.onTap,
  });
  final String title;
  final String subtitle;
  final IconData icon;
  final Color color;
  final Color background;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) => Material(
    color: AppColors.paper,
    clipBehavior: Clip.antiAlias,
    shape: RoundedRectangleBorder(
      borderRadius: BorderRadius.circular(24),
      side: BorderSide(color: color.withValues(alpha: 0.14)),
    ),
    child: InkWell(
      onTap: onTap,
      child: Padding(
        padding: const EdgeInsets.all(20),
        child: Row(
          children: [
            Container(
              width: 48,
              height: 48,
              decoration: BoxDecoration(color: background, borderRadius: BorderRadius.circular(16)),
              child: Icon(icon, color: color),
            ),
            const SizedBox(width: 16),
            Expanded(
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Text(title, style: Theme.of(context).textTheme.titleMedium),
                  const SizedBox(height: 4),
                  Text(subtitle, style: Theme.of(context).textTheme.bodyMedium),
                ],
              ),
            ),
            const SizedBox(width: 8),
            Icon(Icons.chevron_right_rounded, color: color),
          ],
        ),
      ),
    ),
  );
}

class _NicknameDialog extends StatefulWidget {
  const _NicknameDialog({required this.viewModel});
  final AuthViewModel viewModel;
  @override
  State<_NicknameDialog> createState() => _NicknameDialogState();
}

class _NicknameDialogState extends State<_NicknameDialog> {
  late final _controller = TextEditingController(text: widget.viewModel.user?.nickname);
  final _formKey = GlobalKey<FormState>();
  bool _saving = false;
  String? _error;

  @override
  void dispose() {
    _controller.dispose();
    super.dispose();
  }

  Future<void> _save() async {
    if (_saving || !_formKey.currentState!.validate()) return;
    setState(() {
      _saving = true;
      _error = null;
    });
    try {
      await widget.viewModel.updateNickname(_controller.text);
      if (mounted) Navigator.of(context).pop(true);
    } on Object catch (error) {
      if (mounted) {
        setState(() {
          _error = error is AuthApiException ? error.message : '昵称暂时无法保存，请稍后再试';
          _saving = false;
        });
      }
    }
  }

  @override
  Widget build(BuildContext context) => PopScope(
    canPop: !_saving,
    child: AlertDialog(
      backgroundColor: AppColors.paper,
      surfaceTintColor: Colors.transparent,
      shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(28)),
      scrollable: true,
      title: Text('更改昵称', style: Theme.of(context).textTheme.titleLarge),
      content: SizedBox(
        width: 360,
        child: Form(
          key: _formKey,
          child: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              const Text('昵称默认是用户名，修改后不会影响登录账号。'),
              const SizedBox(height: 20),
              TextFormField(
                key: const Key('昵称输入框'),
                controller: _controller,
                autofocus: true,
                enabled: !_saving,
                textInputAction: TextInputAction.done,
                onFieldSubmitted: (_) => _save(),
                decoration: const InputDecoration(
                  labelText: '昵称',
                  helperText: '1–24 个字符',
                  prefixIcon: Icon(Icons.edit_rounded),
                  errorMaxLines: 3,
                ),
                validator: (value) {
                  final text = (value ?? '').trim();
                  if (text.isEmpty) return '请输入昵称';
                  if (text.runes.length > 24) return '昵称不能超过 24 个字符';
                  if (RegExp(r'[\x00-\x1F\x7F-\x9F]').hasMatch(text)) return '昵称不能包含换行或控制字符';
                  return null;
                },
              ),
              if (_error != null)
                Padding(
                  padding: const EdgeInsets.only(top: 12),
                  child: Semantics(
                    liveRegion: true,
                    child: Text(
                      _error!,
                      style: TextStyle(color: Theme.of(context).colorScheme.error),
                    ),
                  ),
                ),
            ],
          ),
        ),
      ),
      actionsPadding: const EdgeInsets.fromLTRB(24, 0, 24, 20),
      actions: [
        TextButton(
          onPressed: _saving ? null : () => Navigator.of(context).pop(false),
          style: TextButton.styleFrom(minimumSize: const Size(72, 48)),
          child: const Text('取消'),
        ),
        FilledButton(
          onPressed: _saving ? null : _save,
          style: FilledButton.styleFrom(minimumSize: const Size(96, 48)),
          child: _saving
              ? const SizedBox.square(
                  dimension: 20,
                  child: CircularProgressIndicator(strokeWidth: 2),
                )
              : const Text('保存昵称'),
        ),
      ],
    ),
  );
}
