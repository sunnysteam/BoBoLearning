import 'dart:async';

import 'package:http/http.dart' as http;

typedef AccessTokenProvider = String? Function();
typedef UnauthorizedCallback = FutureOr<void> Function();

/// 为普通 API 请求附加登录会话，并在会话失效时通知应用回到登录页。
class AuthenticatedHttpClient extends http.BaseClient {
  AuthenticatedHttpClient({
    required http.Client inner,
    required AccessTokenProvider accessTokenProvider,
    required UnauthorizedCallback onUnauthorized,
  }) : this._(inner, accessTokenProvider, onUnauthorized);

  AuthenticatedHttpClient._(this._inner, this._accessTokenProvider, this._onUnauthorized);

  final http.Client _inner;
  final AccessTokenProvider _accessTokenProvider;
  final UnauthorizedCallback _onUnauthorized;

  @override
  Future<http.StreamedResponse> send(http.BaseRequest request) async {
    final token = _accessTokenProvider();
    if (token != null && token.isNotEmpty && !request.headers.containsKey('Authorization')) {
      request.headers['Authorization'] = 'Bearer $token';
    }
    final response = await _inner.send(request);
    if (response.statusCode == 401) {
      await _onUnauthorized();
    }
    return response;
  }

  @override
  void close() {
    // 底层 Client 由应用根节点统一管理。
  }
}
