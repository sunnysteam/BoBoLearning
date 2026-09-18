import 'dart:io';

void main(List<String> arguments) {
  if (arguments.isEmpty || arguments.length > 2) {
    _fail('用法：dart stamp-web-build.dart <Web 构建目录> [14 位构建时间戳]');
  }

  final buildDirectory = Directory(arguments.first);
  if (!buildDirectory.existsSync()) {
    _fail('Web 构建目录不存在：${buildDirectory.path}');
  }

  final buildTimestamp = arguments.length == 2 && arguments[1].trim().isNotEmpty
      ? arguments[1].trim()
      : _formatTimestamp(DateTime.now());
  if (!RegExp(r'^\d{14}$').hasMatch(buildTimestamp)) {
    _fail('构建时间戳必须是 yyyyMMddHHmmss 格式的 14 位数字');
  }

  final indexFile = File(
    '${buildDirectory.path}${Platform.pathSeparator}index.html',
  );
  final bootstrapFile = File(
    '${buildDirectory.path}${Platform.pathSeparator}flutter_bootstrap.js',
  );
  final serviceWorkerFile = File(
    '${buildDirectory.path}${Platform.pathSeparator}flutter_service_worker.js',
  );
  if (!indexFile.existsSync() ||
      !bootstrapFile.existsSync() ||
      !serviceWorkerFile.existsSync()) {
    _fail(
      'Web 构建产物缺少 index.html、flutter_bootstrap.js 或 '
      'flutter_service_worker.js',
    );
  }

  final sourceAssets = Directory('${buildDirectory.path}/assets');
  if (!sourceAssets.existsSync()) {
    _fail('Web 构建产物缺少 assets 静态资源目录');
  }

  final stampedMainName = 'main.$buildTimestamp.dart.js';
  final fixedMainFile = File(
    '${buildDirectory.path}${Platform.pathSeparator}main.dart.js',
  );
  final existingStampedMainFiles = buildDirectory
      .listSync()
      .whereType<File>()
      .where(
        (file) =>
            RegExp(r'^main\.\d{14}\.dart\.js$')
                .hasMatch(file.uri.pathSegments.last),
      )
      .toList();
  final stampedMainFile = File(
    '${buildDirectory.path}${Platform.pathSeparator}$stampedMainName',
  );

  File sourceMainFile;
  if (fixedMainFile.existsSync()) {
    sourceMainFile = fixedMainFile;
  } else if (existingStampedMainFiles.length == 1) {
    sourceMainFile = existingStampedMainFiles.single;
  } else {
    _fail('Web 构建产物缺少唯一可识别的 main.dart.js 主程序');
  }

  for (final file in existingStampedMainFiles) {
    if (file.path != sourceMainFile.path && file.existsSync()) {
      file.deleteSync();
    }
  }
  if (sourceMainFile.path != stampedMainFile.path) {
    if (stampedMainFile.existsSync()) {
      stampedMainFile.deleteSync();
    }
    sourceMainFile.renameSync(stampedMainFile.path);
  }

  final stampedIndex = indexFile.readAsStringSync().replaceFirst(
    RegExp(r'flutter_bootstrap\.js(?:\?v=\d{14})?'),
    'flutter_bootstrap.js?v=$buildTimestamp',
  );
  var stampedBootstrap = bootstrapFile.readAsStringSync().replaceFirst(
    RegExp(r'"mainJsPath":"main(?:\.\d{14})?\.dart\.js(?:\?v=\d{14})?"'),
    '"mainJsPath":"$stampedMainName"',
  );
  // 主程序更新后不能复用旧字体子集或着色器，所有 Flutter 资源使用同一版本目录。
  // 保留原 assets 目录供独立 APK 下载页等静态页面使用。
  final assetBase = 'build-assets/$buildTimestamp/';
  stampedBootstrap = stampedBootstrap
      .replaceAll(
        RegExp(r'\s*config:\s*\{\s*assetBase:\s*"build-assets/\d{14}/"\s*\},'),
        '',
      )
      .replaceFirst(
        '_flutter.loader.load({',
        '_flutter.loader.load({\n  config: { assetBase: "$assetBase" },',
      );
  final originalServiceWorker = serviceWorkerFile.readAsStringSync();
  final serviceWorkerMainPattern = RegExp(r'main(?:\.\d{14})?\.dart\.js');
  final serviceWorkerReferencesMain = serviceWorkerMainPattern.hasMatch(
    originalServiceWorker,
  );
  final stampedServiceWorker = originalServiceWorker
      .replaceAll(serviceWorkerMainPattern, stampedMainName)
      .replaceAllMapped(
        RegExp(r'''(["'])(?:build-assets/\d{14}/)?assets/'''),
        (match) => '${match[1]}${assetBase}assets/',
      );

  if (!stampedIndex.contains('flutter_bootstrap.js?v=$buildTimestamp')) {
    _fail('未能在 index.html 中写入启动脚本时间戳');
  }
  if (!stampedBootstrap.contains('"mainJsPath":"$stampedMainName"')) {
    _fail('未能在 flutter_bootstrap.js 中写入带时间戳的主程序文件名');
  }
  if (!stampedBootstrap.contains('config: { assetBase: "$assetBase" }')) {
    _fail('未能在 flutter_bootstrap.js 中写入版本化静态资源地址');
  }
  if (serviceWorkerReferencesMain &&
      !stampedServiceWorker.contains(stampedMainName)) {
    _fail('未能同步 flutter_service_worker.js 中的主程序文件名');
  }
  if (stampedServiceWorker.contains('main.dart.js')) {
    _fail('flutter_service_worker.js 仍引用固定名 main.dart.js');
  }
  if (!stampedMainFile.existsSync() || fixedMainFile.existsSync()) {
    _fail('主程序文件未正确重命名为 $stampedMainName');
  }

  _copyAssets(
    sourceAssets,
    Directory('${buildDirectory.path}/${assetBase}assets'),
  );
  indexFile.writeAsStringSync(stampedIndex);
  bootstrapFile.writeAsStringSync(stampedBootstrap);
  serviceWorkerFile.writeAsStringSync(stampedServiceWorker);
  stdout.writeln('Web 构建版本文件生成完成：$stampedMainName');
  stdout.writeln('Flutter 静态资源版本目录：${assetBase}assets/');
}

void _copyAssets(Directory source, Directory target) {
  target.createSync(recursive: true);
  for (final entry in source.listSync(followLinks: false)) {
    final name = entry.uri.pathSegments.where((part) => part.isNotEmpty).last;
    final destination = '${target.path}/$name';
    if (entry is Directory) {
      _copyAssets(entry, Directory(destination));
    } else if (entry is File) {
      entry.copySync(destination);
    } else {
      _fail('静态资源中存在不支持的链接：${entry.path}');
    }
  }
}

String _formatTimestamp(DateTime value) {
  String twoDigits(int number) => number.toString().padLeft(2, '0');
  return '${value.year.toString().padLeft(4, '0')}'
      '${twoDigits(value.month)}'
      '${twoDigits(value.day)}'
      '${twoDigits(value.hour)}'
      '${twoDigits(value.minute)}'
      '${twoDigits(value.second)}';
}

Never _fail(String message) {
  stderr.writeln(message);
  exit(1);
}
