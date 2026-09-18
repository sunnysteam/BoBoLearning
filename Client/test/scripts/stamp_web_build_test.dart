import 'dart:io';

import 'package:flutter_test/flutter_test.dart';

void main() {
  late Directory root;
  final dart = File(
    '.fvm/flutter_sdk/bin/cache/dart-sdk/bin/${Platform.isWindows ? 'dart.exe' : 'dart'}',
  ).absolute.path;
  final script = File('../scripts/stamp-web-build.dart').absolute.path;

  void fixture() {
    File('${root.path}/index.html')
        .writeAsStringSync('<script src="flutter_bootstrap.js"></script>');
    File('${root.path}/main.dart.js').writeAsStringSync('main');
    File('${root.path}/flutter_bootstrap.js').writeAsStringSync(
      'const config={"mainJsPath":"main.dart.js"};\n_flutter.loader.load({\nserviceWorkerSettings: {}\n});',
    );
    File('${root.path}/flutter_service_worker.js').writeAsStringSync(
      'const RESOURCES = {"main.dart.js":"a","assets/assets/branding/icon.png":"b"};',
    );
    Directory('${root.path}/assets/fonts').createSync(recursive: true);
    Directory('${root.path}/assets/assets/branding').createSync(recursive: true);
    File('${root.path}/assets/fonts/icons.otf').writeAsBytesSync([1, 2, 3]);
    File('${root.path}/assets/assets/branding/icon.png').writeAsBytesSync([4, 5, 6]);
    File('${root.path}/assets/FontManifest.json').writeAsStringSync('[]');
  }

  ProcessResult run(String timestamp) => Process.runSync(dart, [script, root.path, timestamp]);

  setUp(() {
    root = Directory.systemTemp.createTempSync('bobo-stamp-test-');
    fixture();
  });
  tearDown(() => root.deleteSync(recursive: true));

  test('主程序和 Flutter 静态资源共同版本化且保留下载页资源', () {
    final result = run('20260918143000');
    expect(result.exitCode, 0, reason: '${result.stderr}');
    expect(File('${root.path}/main.dart.js').existsSync(), isFalse);
    expect(File('${root.path}/main.20260918143000.dart.js').readAsStringSync(), 'main');
    expect(
      File('${root.path}/build-assets/20260918143000/assets/fonts/icons.otf').readAsBytesSync(),
      [1, 2, 3],
    );
    expect(File('${root.path}/assets/fonts/icons.otf').existsSync(), isTrue);
    expect(
      File('${root.path}/flutter_bootstrap.js').readAsStringSync(),
      contains('config: { assetBase: "build-assets/20260918143000/" }'),
    );
    expect(
      File('${root.path}/flutter_service_worker.js').readAsStringSync(),
      contains('"build-assets/20260918143000/assets/assets/branding/icon.png"'),
    );
  });

  test('重复执行及重新打戳只注入一个配置且不重复资源前缀', () {
    expect(run('20260918143000').exitCode, 0);
    expect(run('20260918143000').exitCode, 0);
    expect(run('20260918144000').exitCode, 0);
    final bootstrap = File('${root.path}/flutter_bootstrap.js').readAsStringSync();
    expect('assetBase'.allMatches(bootstrap).length, 1);
    expect(bootstrap, contains('build-assets/20260918144000/'));
    expect(
      File('${root.path}/flutter_service_worker.js').readAsStringSync(),
      contains('"build-assets/20260918144000/assets/assets/branding/icon.png"'),
    );
    expect(File('${root.path}/main.20260918143000.dart.js').existsSync(), isFalse);
  });

  test('非法时间戳在写入前拒绝，不能越界访问', () {
    expect(run('../outside').exitCode, isNot(0));
    expect(File('${root.path}/main.dart.js').readAsStringSync(), 'main');
  });

  test('资源目录缺失时失败且保留原主程序', () {
    Directory('${root.path}/assets').deleteSync(recursive: true);
    expect(run('20260918143000').exitCode, isNot(0));
    expect(File('${root.path}/main.dart.js').readAsStringSync(), 'main');
  });
}
