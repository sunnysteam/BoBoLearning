import 'package:http/browser_client.dart';
import 'package:http/http.dart' as http;

/// Web 开发跨端口访问时允许浏览器接收并携带 HttpOnly 会话 Cookie。
http.Client createHttpClient() => BrowserClient()..withCredentials = true;
