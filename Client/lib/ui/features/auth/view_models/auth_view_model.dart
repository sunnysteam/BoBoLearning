import 'package:bobo_learning/data/services/auth_api_service.dart';
import 'package:bobo_learning/data/services/auth_session_store.dart';
import 'package:bobo_learning/domain/models/auth_session.dart';
import 'package:flutter/foundation.dart';

enum AuthState { initializing, signedOut, signedIn }

/// 管理应用级登录状态；本地仅保存服务端会话令牌，不保存密码。
class AuthViewModel extends ChangeNotifier {
  AuthViewModel({
    required AuthApiService apiService,
    required AuthSessionStore sessionStore,
    bool persistAccessToken = !kIsWeb,
    bool restoreCookieSessionWhenTokenMissing = kIsWeb,
  }) : this._(apiService, sessionStore, persistAccessToken, restoreCookieSessionWhenTokenMissing);

  AuthViewModel._(
    this._apiService,
    this._sessionStore,
    this._persistAccessToken,
    this._restoreCookieSessionWhenTokenMissing,
  );

  final AuthApiService _apiService;
  final AuthSessionStore _sessionStore;
  final bool _persistAccessToken;
  final bool _restoreCookieSessionWhenTokenMissing;

  AuthState _state = AuthState.initializing;
  AuthUser? _user;
  String? _accessToken;
  String? _errorMessage;
  bool _isSubmitting = false;
  bool _disposed = false;

  AuthState get state => _state;
  AuthUser? get user => _user;
  String? get accessToken => _accessToken;
  String? get errorMessage => _errorMessage;
  bool get isSubmitting => _isSubmitting;

  Map<String, String> get authorizationHeaders {
    final token = _accessToken;
    return token == null ? const {} : {'Authorization': 'Bearer $token'};
  }

  Future<void> initialize() async {
    try {
      final token = await _sessionStore.readToken();
      if (token == null || token.isEmpty) {
        if (!_restoreCookieSessionWhenTokenMissing) {
          _state = AuthState.signedOut;
          return;
        }
        final user = await _apiService.currentSession();
        if (user == null) {
          _state = AuthState.signedOut;
          return;
        }
        _user = user;
        _state = AuthState.signedIn;
        return;
      }
      final user = await _apiService.currentSession(token);
      if (user == null) {
        await _sessionStore.clearToken();
        _state = AuthState.signedOut;
        return;
      }
      _accessToken = token;
      _user = user;
      _state = AuthState.signedIn;
    } on AuthApiException catch (error) {
      _errorMessage = error.message;
      _state = AuthState.signedOut;
    } on Object {
      _errorMessage = '暂时无法确认登录状态，请重新登录';
      _state = AuthState.signedOut;
    } finally {
      _notify();
    }
  }

  Future<bool> login({required String username, required String password}) async {
    if (_isSubmitting) {
      return false;
    }
    _isSubmitting = true;
    _errorMessage = null;
    _notify();
    try {
      final session = await _apiService.login(username: username.trim(), password: password);
      if (_persistAccessToken) {
        await _sessionStore.writeToken(session.accessToken);
        _accessToken = session.accessToken;
      } else {
        await _sessionStore.clearToken();
        _accessToken = null;
      }
      _user = session.user;
      _state = AuthState.signedIn;
      return true;
    } on AuthApiException catch (error) {
      _errorMessage = error.message;
      return false;
    } on Object {
      _errorMessage = '登录失败啦，请稍后再试';
      return false;
    } finally {
      _isSubmitting = false;
      _notify();
    }
  }

  Future<void> updateNickname(String nickname) async {
    final user = _user;
    final token = _accessToken;
    if (_state != AuthState.signedIn || user == null) {
      throw const AuthApiException('请先登录后再修改昵称');
    }
    try {
      final updated = await _apiService.updateNickname(nickname, token);
      // 等待请求时可能已经退出或切换账号，旧请求不得覆盖新会话。
      if (_disposed ||
          _state != AuthState.signedIn ||
          !identical(_user, user) ||
          token != _accessToken) {
        throw const AuthApiException('登录状态已变化，请重新打开用户中心');
      }
      _user = updated;
      _notify();
    } on AuthApiException catch (error) {
      if (error.statusCode == 401 && identical(_user, user)) {
        await handleUnauthorized();
      }
      rethrow;
    }
  }

  Future<void> logout() async {
    final token = _accessToken;
    _accessToken = null;
    _user = null;
    _errorMessage = null;
    _state = AuthState.signedOut;
    await _sessionStore.clearToken();
    _notify();
    try {
      await _apiService.logout(token);
    } on Object {
      // 本地已退出；远端会话即使暂时无法吊销，也会按有效期自动失效。
    }
  }

  Future<void> handleUnauthorized() async {
    if (_state != AuthState.signedIn && _accessToken == null) {
      return;
    }
    _accessToken = null;
    _user = null;
    _errorMessage = '登录已失效，请重新登录';
    _state = AuthState.signedOut;
    await _sessionStore.clearToken();
    _notify();
  }

  void _notify() {
    if (!_disposed) {
      notifyListeners();
    }
  }

  @override
  void dispose() {
    _disposed = true;
    super.dispose();
  }
}
