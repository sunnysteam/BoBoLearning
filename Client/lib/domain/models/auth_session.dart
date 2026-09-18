/// 当前登录用户。
class AuthUser {
  const AuthUser({required this.id, required this.username, String? nickname})
    : nickname = nickname ?? username;

  final int id;
  final String username;
  final String nickname;
}

/// 后端签发的用户会话。
class AuthSession {
  const AuthSession({required this.accessToken, required this.expiresAt, required this.user});

  final String accessToken;
  final DateTime expiresAt;
  final AuthUser user;
}
