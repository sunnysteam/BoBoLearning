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
}
