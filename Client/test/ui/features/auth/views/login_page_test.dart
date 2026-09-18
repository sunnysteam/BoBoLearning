import 'package:bobo_learning/data/services/auth_api_service.dart';
import 'package:bobo_learning/data/services/auth_session_store.dart';
import 'package:bobo_learning/ui/core/app_theme.dart';
import 'package:bobo_learning/ui/features/auth/view_models/auth_view_model.dart';
import 'package:bobo_learning/ui/features/auth/views/login_page.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';

void main() {
  testWidgets('登录页校验输入并展示后端中文错误', (tester) async {
    final viewModel = AuthViewModel(
      apiService: AuthApiService(
        client: MockClient(
          (_) async => http.Response(
            '{"error":{"code":"authentication_required","message":"账号或密码不正确"}}',
            401,
            headers: {'content-type': 'application/json; charset=utf-8'},
          ),
        ),
        apiBaseUri: Uri.parse('https://service.test/api/v1/'),
      ),
      sessionStore: _MemoryAuthSessionStore(),
    );
    await tester.pumpWidget(
      MaterialApp(
        theme: AppTheme.light,
        home: LoginPage(viewModel: viewModel),
      ),
    );

    expect(find.text('欢迎回到菠萝乐园'), findsOneWidget);
    final usernameField = tester.widget<TextFormField>(find.byKey(const Key('登录账号输入框')));
    expect(usernameField.controller?.text, isEmpty);
    await tester.tap(find.byKey(const Key('登录按钮')));
    await tester.pump();
    expect(find.text('请输入账号'), findsOneWidget);
    expect(find.text('请输入密码'), findsOneWidget);

    await tester.enterText(find.byKey(const Key('登录账号输入框')), 'yxb');
    await tester.enterText(find.byKey(const Key('登录密码输入框')), 'wrong');
    await tester.tap(find.byKey(const Key('登录按钮')));
    await tester.pumpAndSettle();
    expect(find.text('账号或密码不正确'), findsOneWidget);
    expect(find.text('wrong'), findsNothing);
  });
}

class _MemoryAuthSessionStore implements AuthSessionStore {
  @override
  Future<void> clearToken() async {}

  @override
  Future<String?> readToken() async => null;

  @override
  Future<void> writeToken(String token) async {}
}
