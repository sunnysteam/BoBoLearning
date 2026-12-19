import 'dart:convert';

import 'package:bobo_learning/app.dart';
import 'package:bobo_learning/config/app_config.dart';
import 'package:bobo_learning/data/services/auth_session_store.dart';
import 'package:bobo_learning/domain/models/app_update.dart';
import 'package:bobo_learning/ui/features/update/services/app_update_platform.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';

void main() {
  testWidgets('用户中心修改昵称并同步展示，收藏空页可返回，退出清理路由', (tester) async {
    final harness = _Harness();
    await _openProfile(tester, harness);
    expect(find.text('yxb'), findsOneWidget);
    expect(find.text('登录账号：yxb'), findsOneWidget);
    await tester.ensureVisible(find.byKey(const Key('主动检查更新')));
    expect(find.text('检查更新'), findsOneWidget);
    expect(find.text('网页版随服务端自动保持最新'), findsOneWidget);
    await tester.tap(find.byKey(const Key('主动检查更新')));
    await tester.pumpAndSettle();
    expect(find.text('网页版会随服务端自动保持最新'), findsOneWidget);
    await tester.ensureVisible(find.text('更改昵称'));
    await tester.tap(find.text('更改昵称'));
    await tester.pumpAndSettle();
    await tester.enterText(find.byKey(const Key('昵称输入框')), ' ');
    await tester.tap(find.text('保存昵称'));
    await tester.pumpAndSettle();
    expect(find.text('请输入昵称'), findsOneWidget);
    expect(harness.saves, 0);
    await tester.enterText(find.byKey(const Key('昵称输入框')), ' 小菠萝 ');
    await tester.tap(find.text('保存昵称'));
    await tester.pumpAndSettle();
    expect(harness.nickname, '小菠萝');
    expect(find.text('小菠萝'), findsOneWidget);
    expect(find.text('登录账号：yxb'), findsOneWidget);
    await tester.tap(find.text('我的收藏'));
    await tester.pumpAndSettle();
    expect(find.text('这里还没有收藏'), findsOneWidget);
    await tester.tap(find.text('返回用户中心'));
    await tester.pumpAndSettle();
    expect(find.text('小菠萝'), findsOneWidget);
    await tester.pump(const Duration(seconds: 4));
    await tester.pumpAndSettle();
    await tester.ensureVisible(find.text('退出登录'));
    await tester.tap(find.text('退出登录'));
    await tester.pumpAndSettle();
    expect(harness.loggedOut, isTrue);
    expect(harness.store.token, isNull);
    expect(find.text('进入乐园'), findsOneWidget);
    expect(find.text('用户中心'), findsNothing);
    expect(tester.takeException(), isNull);
  });

  testWidgets('Android 显示当前版本并可主动检查更新', (tester) async {
    final harness = _Harness();
    final platform = _ProfileUpdatePlatform();
    await _openProfile(tester, harness, appUpdatePlatform: platform);

    await tester.ensureVisible(find.byKey(const Key('主动检查更新')));
    expect(find.textContaining('当前版本 0.3.15（构建 31）'), findsOneWidget);
    expect(harness.updateChecks, 1);

    await tester.tap(find.byKey(const Key('主动检查更新')));
    await tester.pumpAndSettle();

    expect(harness.updateChecks, 2);
    expect(find.text('当前已是最新版本'), findsOneWidget);
    expect(tester.takeException(), isNull);
  });

  testWidgets('昵称保存失败保留输入并可重试，取消不修改昵称', (tester) async {
    final harness = _Harness()..failSave = true;
    await _openProfile(tester, harness);
    await tester.tap(find.text('更改昵称'));
    await tester.pumpAndSettle();
    await tester.enterText(find.byKey(const Key('昵称输入框')), '新昵称');
    await tester.tap(find.text('保存昵称'));
    await tester.pumpAndSettle();
    expect(find.text('暂时无法保存'), findsOneWidget);
    expect(find.text('新昵称'), findsOneWidget);
    expect(find.text('yxb'), findsOneWidget);
    harness.failSave = false;
    await tester.tap(find.text('保存昵称'));
    await tester.pumpAndSettle();
    expect(find.text('新昵称'), findsOneWidget);
    await tester.tap(find.text('更改昵称'));
    await tester.pumpAndSettle();
    await tester.enterText(find.byKey(const Key('昵称输入框')), '取消的昵称');
    await tester.tap(find.text('取消'));
    await tester.pumpAndSettle();
    expect(find.text('新昵称'), findsOneWidget);
    expect(harness.saves, 2);
  });

  testWidgets('修改昵称时会话失效返回登录页，不残留弹窗', (tester) async {
    final harness = _Harness()..unauthorized = true;
    await _openProfile(tester, harness);
    await tester.tap(find.text('更改昵称'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('保存昵称'));
    await tester.pumpAndSettle();
    expect(find.text('进入乐园'), findsOneWidget);
    expect(find.byType(AlertDialog), findsNothing);
    expect(tester.takeException(), isNull);
  });

  for (final size in [const Size(320, 568), const Size(844, 390), const Size(1912, 914)]) {
    testWidgets('用户中心和收藏页在 $size 大字体下无溢出且导航常驻', (tester) async {
      tester.view.physicalSize = size;
      tester.view.devicePixelRatio = 1;
      tester.platformDispatcher.textScaleFactorTestValue = 1.8;
      addTearDown(tester.view.resetPhysicalSize);
      addTearDown(tester.view.resetDevicePixelRatio);
      addTearDown(tester.platformDispatcher.clearTextScaleFactorTestValue);
      await _openProfile(tester, _Harness());
      await tester.ensureVisible(find.text('我的收藏'));
      expect(find.byTooltip('返回菠萝首页').hitTestable(), findsOneWidget);
      await tester.tap(find.text('我的收藏'));
      await tester.pumpAndSettle();
      expect(find.text('这里还没有收藏'), findsOneWidget);
      expect(tester.takeException(), isNull);
    });
  }
}

Future<void> _openProfile(
  WidgetTester tester,
  _Harness harness, {
  AppUpdatePlatform? appUpdatePlatform,
}) async {
  await tester.pumpWidget(
    BoBoLearningApp(
      config: AppConfig(apiBaseUri: Uri.parse('https://service.test/api/v1/')),
      httpClient: harness.client,
      authSessionStore: harness.store,
      appUpdatePlatform: appUpdatePlatform ?? _UnsupportedUpdatePlatform(),
    ),
  );
  await tester.pumpAndSettle();
  await tester.tap(find.byKey(const Key('用户中心入口')));
  await tester.pumpAndSettle();
}

class _Harness {
  final store = _Store();
  String nickname = 'yxb';
  int saves = 0;
  bool failSave = false;
  bool unauthorized = false;
  bool loggedOut = false;
  int updateChecks = 0;
  late final client = MockClient((request) async {
    if (request.url.path.endsWith('/app-updates/latest')) {
      updateChecks++;
      return http.Response('', 204);
    }
    if (request.url.path.endsWith('/favorites')) {
      return http.Response('{"items":[]}', 200, headers: {'content-type': 'application/json'});
    }
    if (request.url.path.endsWith('/auth/profile')) {
      expect(request.method, 'POST');
      expect(request.headers['Authorization'], 'Bearer test-token');
      saves++;
      if (unauthorized) return http.Response('', 401);
      if (failSave) {
        return http.Response(
          jsonEncode({
            'error': {'message': '暂时无法保存'},
          }),
          503,
          headers: {'content-type': 'application/json; charset=utf-8'},
        );
      }
      nickname = (jsonDecode(request.body) as Map<String, dynamic>)['nickname'] as String;
    }
    if (request.url.path.endsWith('/auth/logout')) {
      loggedOut = true;
      return http.Response('', 204);
    }
    return http.Response(
      jsonEncode({
        'user': {'id': 1, 'username': 'yxb', 'nickname': nickname},
      }),
      200,
      headers: {'content-type': 'application/json; charset=utf-8'},
    );
  });
}

class _ProfileUpdatePlatform implements AppUpdatePlatform {
  @override
  Future<AppPlatformInfo> getPlatformInfo() async =>
      const AppPlatformInfo(supported: true, versionName: '0.3.15', versionCode: 31);

  @override
  Future<UpdateDownloadSnapshot> getDownloadStatus() async =>
      const UpdateDownloadSnapshot.notFound();

  @override
  Future<UpdateInstallResult> installDownloadedUpdate() async => UpdateInstallResult.opened;

  @override
  Future<void> startDownload(AppUpdate update) async {}
}

class _UnsupportedUpdatePlatform implements AppUpdatePlatform {
  @override
  Future<AppPlatformInfo> getPlatformInfo() async => const AppPlatformInfo.unsupported();

  @override
  Future<UpdateDownloadSnapshot> getDownloadStatus() async =>
      const UpdateDownloadSnapshot.notFound();

  @override
  Future<UpdateInstallResult> installDownloadedUpdate() async => UpdateInstallResult.opened;

  @override
  Future<void> startDownload(AppUpdate update) async {}
}

class _Store implements AuthSessionStore {
  String? token = 'test-token';
  @override
  Future<String?> readToken() async => token;
  @override
  Future<void> clearToken() async => token = null;
  @override
  Future<void> writeToken(String token) async => this.token = token;
}
