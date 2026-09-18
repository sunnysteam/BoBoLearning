import 'package:bobo_learning/ui/core/app_theme.dart';
import 'package:bobo_learning/ui/core/playful_backdrop.dart';
import 'package:bobo_learning/ui/features/auth/view_models/auth_view_model.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

/// 菠萝乐园私有用户登录页。
class LoginPage extends StatefulWidget {
  const LoginPage({required this.viewModel, super.key});

  final AuthViewModel viewModel;

  @override
  State<LoginPage> createState() => _LoginPageState();
}

class _LoginPageState extends State<LoginPage> {
  final _formKey = GlobalKey<FormState>();
  late final TextEditingController _username = TextEditingController();
  late final TextEditingController _password = TextEditingController();
  final FocusNode _passwordFocus = FocusNode();
  bool _passwordVisible = false;

  @override
  void dispose() {
    _username.dispose();
    _password.dispose();
    _passwordFocus.dispose();
    super.dispose();
  }

  Future<void> _submit() async {
    if (!(_formKey.currentState?.validate() ?? false)) {
      return;
    }
    await widget.viewModel.login(username: _username.text, password: _password.text);
    if (mounted && widget.viewModel.state != AuthState.signedIn) {
      _password
        ..clear()
        ..selection = const TextSelection.collapsed(offset: 0);
      _passwordFocus.requestFocus();
    }
  }

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      body: PlayfulBackdrop(
        child: SafeArea(
          child: Center(
            child: SingleChildScrollView(
              padding: const EdgeInsets.all(24),
              child: ConstrainedBox(
                constraints: const BoxConstraints(maxWidth: 460),
                child: Material(
                  key: const Key('登录卡片'),
                  color: AppColors.paper.withValues(alpha: 0.96),
                  elevation: 0,
                  borderRadius: BorderRadius.circular(32),
                  clipBehavior: Clip.antiAlias,
                  child: DecoratedBox(
                    decoration: BoxDecoration(
                      border: Border.all(color: AppColors.teal.withValues(alpha: 0.13)),
                      borderRadius: BorderRadius.circular(32),
                      boxShadow: [
                        BoxShadow(
                          color: AppColors.ink.withValues(alpha: 0.08),
                          blurRadius: 36,
                          offset: const Offset(0, 16),
                        ),
                      ],
                    ),
                    child: Padding(
                      padding: const EdgeInsets.fromLTRB(34, 34, 34, 38),
                      child: AutofillGroup(
                        child: Form(
                          key: _formKey,
                          child: Column(
                            mainAxisSize: MainAxisSize.min,
                            children: [
                              DecoratedBox(
                                decoration: BoxDecoration(
                                  color: Colors.white,
                                  borderRadius: BorderRadius.circular(24),
                                  boxShadow: [
                                    BoxShadow(
                                      color: AppColors.sunshine.withValues(alpha: 0.25),
                                      blurRadius: 22,
                                      offset: const Offset(0, 8),
                                    ),
                                  ],
                                ),
                                child: ClipRRect(
                                  borderRadius: BorderRadius.circular(23),
                                  child: Image.asset(
                                    'assets/branding/pineapple_icon.png',
                                    width: 82,
                                    height: 82,
                                    fit: BoxFit.cover,
                                  ),
                                ),
                              ),
                              const SizedBox(height: 22),
                              Text('欢迎回到菠萝乐园', style: Theme.of(context).textTheme.headlineMedium),
                              const SizedBox(height: 8),
                              Text(
                                '登录后就可以查看照片和播放视频啦',
                                textAlign: TextAlign.center,
                                style: Theme.of(
                                  context,
                                ).textTheme.bodyLarge?.copyWith(color: AppColors.mutedInk),
                              ),
                              const SizedBox(height: 28),
                              TextFormField(
                                key: const Key('登录账号输入框'),
                                controller: _username,
                                textInputAction: TextInputAction.next,
                                autofillHints: const [AutofillHints.username],
                                decoration: _inputDecoration(
                                  label: '账号',
                                  icon: Icons.person_rounded,
                                ),
                                validator: (value) =>
                                    value == null || value.trim().isEmpty ? '请输入账号' : null,
                                onFieldSubmitted: (_) => _passwordFocus.requestFocus(),
                              ),
                              const SizedBox(height: 16),
                              TextFormField(
                                key: const Key('登录密码输入框'),
                                controller: _password,
                                focusNode: _passwordFocus,
                                obscureText: !_passwordVisible,
                                textInputAction: TextInputAction.done,
                                autofillHints: const [AutofillHints.password],
                                inputFormatters: [LengthLimitingTextInputFormatter(256)],
                                decoration: _inputDecoration(label: '密码', icon: Icons.lock_rounded)
                                    .copyWith(
                                      suffixIcon: IconButton(
                                        key: const Key('切换密码可见'),
                                        tooltip: _passwordVisible ? '隐藏密码' : '显示密码',
                                        onPressed: () =>
                                            setState(() => _passwordVisible = !_passwordVisible),
                                        icon: Icon(
                                          _passwordVisible
                                              ? Icons.visibility_off_rounded
                                              : Icons.visibility_rounded,
                                        ),
                                      ),
                                    ),
                                validator: (value) =>
                                    value == null || value.isEmpty ? '请输入密码' : null,
                                onFieldSubmitted: (_) => _submit(),
                              ),
                              ListenableBuilder(
                                listenable: widget.viewModel,
                                builder: (context, _) {
                                  final error = widget.viewModel.errorMessage;
                                  return Column(
                                    children: [
                                      if (error != null) ...[
                                        const SizedBox(height: 16),
                                        Semantics(
                                          liveRegion: true,
                                          child: DecoratedBox(
                                            decoration: BoxDecoration(
                                              color: Theme.of(
                                                context,
                                              ).colorScheme.error.withValues(alpha: 0.08),
                                              borderRadius: BorderRadius.circular(14),
                                            ),
                                            child: Padding(
                                              padding: const EdgeInsets.symmetric(
                                                horizontal: 14,
                                                vertical: 12,
                                              ),
                                              child: Row(
                                                children: [
                                                  Icon(
                                                    Icons.info_outline_rounded,
                                                    size: 20,
                                                    color: Theme.of(context).colorScheme.error,
                                                  ),
                                                  const SizedBox(width: 10),
                                                  Expanded(
                                                    child: Text(
                                                      error,
                                                      key: const Key('登录错误提示'),
                                                      style: Theme.of(context).textTheme.bodyMedium
                                                          ?.copyWith(
                                                            color: Theme.of(
                                                              context,
                                                            ).colorScheme.error,
                                                            fontWeight: FontWeight.w700,
                                                          ),
                                                    ),
                                                  ),
                                                ],
                                              ),
                                            ),
                                          ),
                                        ),
                                      ],
                                      const SizedBox(height: 22),
                                      SizedBox(
                                        width: double.infinity,
                                        child: FilledButton.icon(
                                          key: const Key('登录按钮'),
                                          onPressed: widget.viewModel.isSubmitting ? null : _submit,
                                          icon: widget.viewModel.isSubmitting
                                              ? const SizedBox.square(
                                                  dimension: 20,
                                                  child: CircularProgressIndicator(
                                                    strokeWidth: 2.5,
                                                    color: Colors.white,
                                                  ),
                                                )
                                              : const Icon(Icons.login_rounded),
                                          label: Text(
                                            widget.viewModel.isSubmitting ? '正在登录…' : '进入乐园',
                                          ),
                                        ),
                                      ),
                                    ],
                                  );
                                },
                              ),
                            ],
                          ),
                        ),
                      ),
                    ),
                  ),
                ),
              ),
            ),
          ),
        ),
      ),
    );
  }

  InputDecoration _inputDecoration({required String label, required IconData icon}) {
    return InputDecoration(
      labelText: label,
      prefixIcon: Icon(icon),
      filled: true,
      fillColor: Colors.white,
      border: OutlineInputBorder(
        borderRadius: BorderRadius.circular(17),
        borderSide: BorderSide(color: AppColors.teal.withValues(alpha: 0.2)),
      ),
      enabledBorder: OutlineInputBorder(
        borderRadius: BorderRadius.circular(17),
        borderSide: BorderSide(color: AppColors.teal.withValues(alpha: 0.16)),
      ),
      focusedBorder: OutlineInputBorder(
        borderRadius: BorderRadius.circular(17),
        borderSide: const BorderSide(color: AppColors.teal, width: 2),
      ),
    );
  }
}

/// 应用启动时的会话确认状态。
class AuthLoadingPage extends StatelessWidget {
  const AuthLoadingPage({super.key});

  @override
  Widget build(BuildContext context) {
    return const Scaffold(
      body: PlayfulBackdrop(
        child: Center(
          child: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              CircularProgressIndicator(color: AppColors.teal),
              SizedBox(height: 18),
              Text('正在打开菠萝乐园…'),
            ],
          ),
        ),
      ),
    );
  }
}
