import 'dart:async';
import 'dart:convert';

import 'package:bobo_learning/domain/models/auth_session.dart';
import 'package:http/http.dart' as http;

class AuthApiException implements Exception {
  const AuthApiException(this.message, {this.statusCode});

  final String message;
  final int? statusCode;

  @override
  String toString() => message;
}

/// 用户登录、会话确认与退出接口。
class AuthApiService {
  const AuthApiService({required this.client, required this.apiBaseUri});

  final http.Client client;
  final Uri apiBaseUri;

  Future<AuthSession> login({required String username, required String password}) async {
    try {
      final response = await client
          .post(
            apiBaseUri.resolve('auth/login'),
            headers: const {'Accept': 'application/json', 'Content-Type': 'application/json'},
            body: jsonEncode({'username': username, 'password': password}),
          )
          .timeout(const Duration(seconds: 15));
      if (response.statusCode != 200) {
        throw AuthApiException(_extractErrorMessage(response));
      }
      final decoded = _decodeObject(response);
      final token = decoded['accessToken'];
      final expiresAt = decoded['expiresAt'];
      if (token is! String || token.isEmpty || expiresAt is! int) {
        throw const FormatException('登录响应缺少有效会话');
      }
      return AuthSession(
        accessToken: token,
        expiresAt: DateTime.fromMillisecondsSinceEpoch(expiresAt * 1000, isUtc: true),
        user: _decodeUser(decoded['user']),
      );
    } on TimeoutException {
      throw const AuthApiException('登录超时啦，请检查网络后再试');
    } on http.ClientException {
      throw const AuthApiException('暂时连接不到登录服务，请稍后再试');
    } on FormatException catch (error) {
      throw AuthApiException('登录数据解析失败：${error.message}');
    }
  }

  Future<AuthUser?> currentSession([String? token]) async {
    try {
      final headers = <String, String>{'Accept': 'application/json'};
      if (token != null && token.isNotEmpty) {
        headers['Authorization'] = 'Bearer $token';
      }
      final response = await client
          .get(apiBaseUri.resolve('auth/session'), headers: headers)
          .timeout(const Duration(seconds: 10));
      if (response.statusCode == 401) {
        return null;
      }
      if (response.statusCode != 200) {
        throw AuthApiException(_extractErrorMessage(response));
      }
      return _decodeUser(_decodeObject(response)['user']);
    } on TimeoutException {
      throw const AuthApiException('确认登录状态超时，请检查网络后重试');
    } on http.ClientException {
      throw const AuthApiException('暂时连接不到登录服务，请稍后再试');
    } on FormatException catch (error) {
      throw AuthApiException('登录状态解析失败：${error.message}');
    }
  }

  Future<AuthUser> updateNickname(String nickname, [String? token]) async {
    try {
      final response = await client
          .post(
            apiBaseUri.resolve('auth/profile'),
            headers: {
              'Accept': 'application/json',
              'Content-Type': 'application/json',
              if (token != null && token.isNotEmpty) 'Authorization': 'Bearer $token',
            },
            body: jsonEncode({'nickname': nickname.trim()}),
          )
          .timeout(const Duration(seconds: 15));
      if (response.statusCode != 200) {
        throw AuthApiException(_extractErrorMessage(response), statusCode: response.statusCode);
      }
      return _decodeUser(_decodeObject(response)['user']);
    } on TimeoutException {
      throw const AuthApiException('保存昵称超时，请检查网络后重试');
    } on http.ClientException {
      throw const AuthApiException('暂时无法保存昵称，请检查网络后重试');
    } on FormatException {
      throw const AuthApiException('昵称响应解析失败，请稍后重试');
    }
  }

  Future<void> logout([String? token]) async {
    try {
      final headers = <String, String>{};
      if (token != null && token.isNotEmpty) {
        headers['Authorization'] = 'Bearer $token';
      }
      final response = await client
          .post(apiBaseUri.resolve('auth/logout'), headers: headers)
          .timeout(const Duration(seconds: 8));
      if (response.statusCode != 204 && response.statusCode != 401) {
        throw AuthApiException(_extractErrorMessage(response));
      }
    } on TimeoutException {
      throw const AuthApiException('退出登录超时，请稍后再试');
    } on http.ClientException {
      throw const AuthApiException('暂时连接不到登录服务，请稍后再试');
    }
  }

  Map<String, dynamic> _decodeObject(http.Response response) {
    final decoded = jsonDecode(utf8.decode(response.bodyBytes));
    if (decoded is! Map<String, dynamic>) {
      throw const FormatException('响应不是对象');
    }
    return decoded;
  }

  AuthUser _decodeUser(Object? value) {
    if (value is! Map<String, dynamic>) {
      throw const FormatException('响应缺少用户信息');
    }
    final id = value['id'];
    final username = value['username'];
    if (id is! int || username is! String || username.isEmpty) {
      throw const FormatException('用户信息格式不正确');
    }
    final nickname = value['nickname'];
    return AuthUser(
      id: id,
      username: username,
      nickname: nickname is String && nickname.trim().isNotEmpty ? nickname : username,
    );
  }

  String _extractErrorMessage(http.Response response) {
    try {
      final decoded = jsonDecode(utf8.decode(response.bodyBytes));
      if (decoded is Map<String, dynamic>) {
        final error = decoded['error'];
        if (error is Map<String, dynamic>) {
          final message = error['message'];
          if (message is String && message.trim().isNotEmpty) {
            return message;
          }
        }
      }
    } on FormatException {
      // 非 JSON 错误响应使用统一中文提示。
    }
    return '登录服务开小差了（${response.statusCode}）';
  }
}
