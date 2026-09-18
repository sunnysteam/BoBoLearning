import 'package:bobo_learning/data/services/auth_api_service.dart';
import 'package:bobo_learning/data/services/auth_session_store.dart';
import 'package:bobo_learning/ui/features/auth/view_models/auth_view_model.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';

void main() {
  test('正确账号登录后保存会话并恢复用户', () async {
    final store = _MemoryAuthSessionStore();
    final client = MockClient((request) async {
      if (request.url.path.endsWith('/auth/login')) {
        expect(request.method, 'POST');
        expect(request.body, contains('"username":"yxb"'));
        return http.Response(
          '{"accessToken":"token-1","expiresAt":2000000000,"user":{"id":1,"username":"yxb"}}',
          200,
          headers: {'content-type': 'application/json'},
        );
      }
      expect(request.headers['Authorization'], 'Bearer token-1');
      return http.Response('{"user":{"id":1,"username":"yxb"}}', 200);
    });
    final service = AuthApiService(
      client: client,
      apiBaseUri: Uri.parse('https://service.test/api/v1/'),
    );
    final viewModel = AuthViewModel(apiService: service, sessionStore: store);

    expect(await viewModel.login(username: 'yxb', password: 'secret'), isTrue);
    expect(viewModel.state, AuthState.signedIn);
    expect(viewModel.user?.username, 'yxb');
    expect(store.token, 'token-1');
    expect(viewModel.authorizationHeaders, {'Authorization': 'Bearer token-1'});

    final restored = AuthViewModel(apiService: service, sessionStore: store);
    await restored.initialize();
    expect(restored.state, AuthState.signedIn);
    expect(restored.user?.username, 'yxb');
  });

  test('失效会话会清除本地令牌并回到登录状态', () async {
    final store = _MemoryAuthSessionStore()..token = 'expired-token';
    final service = AuthApiService(
      client: MockClient((_) async => http.Response('', 401)),
      apiBaseUri: Uri.parse('https://service.test/api/v1/'),
    );
    final viewModel = AuthViewModel(apiService: service, sessionStore: store);

    await viewModel.initialize();

    expect(viewModel.state, AuthState.signedOut);
    expect(viewModel.accessToken, isNull);
    expect(store.token, isNull);
  });

  test('Web 模式不持久化令牌并可通过 Cookie 恢复会话', () async {
    final store = _MemoryAuthSessionStore();
    var sessionRequestCount = 0;
    final service = AuthApiService(
      client: MockClient((request) async {
        if (request.url.path.endsWith('/auth/login')) {
          return http.Response(
            '{"accessToken":"web-token","expiresAt":2000000000,"user":{"id":1,"username":"yxb"}}',
            200,
          );
        }
        if (request.url.path.endsWith('/auth/session')) {
          sessionRequestCount += 1;
          expect(request.headers['Authorization'], isNull);
          return http.Response('{"user":{"id":1,"username":"yxb"}}', 200);
        }
        expect(request.url.path, endsWith('/auth/logout'));
        expect(request.headers['Authorization'], isNull);
        return http.Response('', 204);
      }),
      apiBaseUri: Uri.parse('https://service.test/api/v1/'),
    );
    final viewModel = AuthViewModel(
      apiService: service,
      sessionStore: store,
      persistAccessToken: false,
      restoreCookieSessionWhenTokenMissing: true,
    );

    expect(await viewModel.login(username: 'yxb', password: 'secret'), isTrue);
    expect(viewModel.accessToken, isNull);
    expect(store.token, isNull);

    final restored = AuthViewModel(
      apiService: service,
      sessionStore: store,
      persistAccessToken: false,
      restoreCookieSessionWhenTokenMissing: true,
    );
    await restored.initialize();
    expect(restored.state, AuthState.signedIn);
    expect(sessionRequestCount, 1);

    await restored.logout();
    expect(restored.state, AuthState.signedOut);
  });
}

class _MemoryAuthSessionStore implements AuthSessionStore {
  String? token;

  @override
  Future<void> clearToken() async => token = null;

  @override
  Future<String?> readToken() async => token;

  @override
  Future<void> writeToken(String token) async => this.token = token;
}
