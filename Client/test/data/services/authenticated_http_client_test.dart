import 'dart:async';

import 'package:bobo_learning/data/services/authenticated_http_client.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';

void main() {
  test('自动附加 Bearer Token 并通知会话失效', () async {
    var unauthorizedCount = 0;
    final client = AuthenticatedHttpClient(
      inner: MockClient((request) async {
        expect(request.headers['Authorization'], 'Bearer test-token');
        return http.Response('', 401);
      }),
      accessTokenProvider: () => 'test-token',
      onUnauthorized: () => unauthorizedCount += 1,
    );

    final response = await client.get(Uri.parse('https://service.test/api/v1/videos'));

    expect(response.statusCode, 401);
    expect(unauthorizedCount, 1);
  });

  test('切账号后旧请求返回 401 不会误注销当前会话', () async {
    var currentToken = 'token-a';
    var sessionEpoch = 1;
    var unauthorizedCount = 0;
    final responseCompleter = Completer<http.Response>();

    final client = AuthenticatedHttpClient(
      inner: MockClient((request) => responseCompleter.future),
      accessTokenProvider: () => currentToken,
      sessionEpochProvider: () => sessionEpoch,
      onUnauthorized: () => unauthorizedCount += 1,
    );

    final pending = client.get(Uri.parse('https://service.test/api/v1/cloud/videos'));
    currentToken = 'token-b';
    sessionEpoch = 2;
    responseCompleter.complete(http.Response('', 401));

    final response = await pending;
    expect(response.statusCode, 401);
    expect(unauthorizedCount, 0);
  });

  test('Web Cookie 模式（无 Bearer Token）切换会话代次后旧 401 同样不误注销', () async {
    var sessionEpoch = 1;
    var unauthorizedCount = 0;
    final responseCompleter = Completer<http.Response>();

    final client = AuthenticatedHttpClient(
      inner: MockClient((request) => responseCompleter.future),
      accessTokenProvider: () => null,
      sessionEpochProvider: () => sessionEpoch,
      onUnauthorized: () => unauthorizedCount += 1,
    );

    final pending = client.get(Uri.parse('https://service.test/api/v1/cloud/videos'));
    sessionEpoch = 2;
    responseCompleter.complete(http.Response('', 401));

    final response = await pending;
    expect(response.statusCode, 401);
    expect(unauthorizedCount, 0);
  });
}
