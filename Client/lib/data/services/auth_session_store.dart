import 'package:shared_preferences/shared_preferences.dart';

abstract interface class AuthSessionStore {
  Future<String?> readToken();

  Future<void> writeToken(String token);

  Future<void> clearToken();
}

/// 使用各平台偏好存储保留登录会话，不保存用户密码。
class SharedPreferencesAuthSessionStore implements AuthSessionStore {
  SharedPreferencesAuthSessionStore({SharedPreferencesAsync? preferences})
    : _preferences = preferences ?? SharedPreferencesAsync();

  static const _tokenKey = 'bobo_learning_session_token';

  final SharedPreferencesAsync _preferences;

  @override
  Future<String?> readToken() => _preferences.getString(_tokenKey);

  @override
  Future<void> writeToken(String token) => _preferences.setString(_tokenKey, token);

  @override
  Future<void> clearToken() => _preferences.remove(_tokenKey);
}
