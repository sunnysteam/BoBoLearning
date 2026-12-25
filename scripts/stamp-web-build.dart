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

  final stampedMainName = _stampMainArtifact(
    buildDirectory: buildDirectory,
    buildTimestamp: buildTimestamp,
    suffix: 'dart.js',
    requiredArtifact: true,
  )!;
  final stampedWasmName = _stampMainArtifact(
    buildDirectory: buildDirectory,
    buildTimestamp: buildTimestamp,
    suffix: 'dart.wasm',
    requiredArtifact: false,
  );
  final stampedMjsName = _stampMainArtifact(
    buildDirectory: buildDirectory,
    buildTimestamp: buildTimestamp,
    suffix: 'dart.mjs',
    requiredArtifact: false,
  );
  if ((stampedWasmName == null) != (stampedMjsName == null)) {
    _fail('WebAssembly 构建产物必须同时包含 main.dart.wasm 与 main.dart.mjs');
  }
  final stampedMainArtifacts = <String, String>{
    'dart.js': stampedMainName,
    if (stampedWasmName != null) 'dart.wasm': stampedWasmName,
    if (stampedMjsName != null) 'dart.mjs': stampedMjsName,
  };

  final stampedIndex = indexFile.readAsStringSync().replaceFirst(
    RegExp(r'flutter_bootstrap\.js(?:\?v=\d{14})?'),
    'flutter_bootstrap.js?v=$buildTimestamp',
  );
  var stampedBootstrap = bootstrapFile.readAsStringSync().replaceFirst(
    RegExp(r'"mainJsPath":"main(?:\.\d{14})?\.dart\.js(?:\?v=\d{14})?"'),
    '"mainJsPath":"$stampedMainName"',
  );
  if (stampedWasmName != null && stampedMjsName != null) {
    stampedBootstrap = stampedBootstrap
        .replaceFirst(
          RegExp(r'"mainWasmPath":"main(?:\.\d{14})?\.dart\.wasm"'),
          '"mainWasmPath":"$stampedWasmName"',
        )
        .replaceFirst(
          RegExp(r'"jsSupportRuntimePath":"main(?:\.\d{14})?\.dart\.mjs"'),
          '"jsSupportRuntimePath":"$stampedMjsName"',
        );
  }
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
  var serviceWorkerReferencesMain = false;
  var stampedServiceWorker = originalServiceWorker;
  for (final artifact in stampedMainArtifacts.entries) {
    final pattern = RegExp(
      'main(?:\\.\\d{14})?\\.${RegExp.escape(artifact.key)}',
    );
    serviceWorkerReferencesMain |= pattern.hasMatch(originalServiceWorker);
    stampedServiceWorker = stampedServiceWorker.replaceAll(
      pattern,
      artifact.value,
    );
  }
  stampedServiceWorker = stampedServiceWorker.replaceAllMapped(
    RegExp(r'''(["'])(?:build-assets/\d{14}/)?assets/'''),
    (match) => '${match[1]}${assetBase}assets/',
  );

  if (!stampedIndex.contains('flutter_bootstrap.js?v=$buildTimestamp')) {
    _fail('未能在 index.html 中写入启动脚本时间戳');
  }
  if (!stampedBootstrap.contains('"mainJsPath":"$stampedMainName"')) {
    _fail('未能在 flutter_bootstrap.js 中写入带时间戳的主程序文件名');
  }
  if (stampedWasmName != null &&
      (!stampedBootstrap.contains('"mainWasmPath":"$stampedWasmName"') ||
          !stampedBootstrap.contains(
            '"jsSupportRuntimePath":"$stampedMjsName"',
          ))) {
    _fail('未能在 flutter_bootstrap.js 中写入带时间戳的 Wasm 主程序');
  }
  if (!stampedBootstrap.contains('config: { assetBase: "$assetBase" }')) {
    _fail('未能在 flutter_bootstrap.js 中写入版本化静态资源地址');
  }
  if (serviceWorkerReferencesMain &&
      !stampedMainArtifacts.values.any(stampedServiceWorker.contains)) {
    _fail('未能同步 flutter_service_worker.js 中的主程序文件名');
  }
  for (final artifact in stampedMainArtifacts.entries) {
    if (stampedServiceWorker.contains('main.${artifact.key}')) {
      _fail('flutter_service_worker.js 仍引用固定名 main.${artifact.key}');
    }
    final stampedFile = File(
      '${buildDirectory.path}${Platform.pathSeparator}${artifact.value}',
    );
    final fixedFile = File(
      '${buildDirectory.path}${Platform.pathSeparator}main.${artifact.key}',
    );
    if (!stampedFile.existsSync() || fixedFile.existsSync()) {
      _fail('主程序文件未正确重命名为 ${artifact.value}');
    }
  }

  _copyAssets(
    sourceAssets,
    Directory('${buildDirectory.path}/${assetBase}assets'),
  );
  indexFile.writeAsStringSync(stampedIndex);
  bootstrapFile.writeAsStringSync(stampedBootstrap);
  serviceWorkerFile.writeAsStringSync(stampedServiceWorker);
  final compressedCount = _precompressStaticArtifacts(
    buildDirectory,
    stampedMainArtifacts.values,
  );
  stdout.writeln('Web 构建版本文件生成完成：${stampedMainArtifacts.values.join(', ')}');
  stdout.writeln('Flutter 静态资源版本目录：${assetBase}assets/');
  stdout.writeln('已生成预压缩 .gz 静态文件：$compressedCount 个');
}

String? _stampMainArtifact({
  required Directory buildDirectory,
  required String buildTimestamp,
  required String suffix,
  required bool requiredArtifact,
}) {
  final fixedName = 'main.$suffix';
  final stampedName = 'main.$buildTimestamp.$suffix';
  final fixedFile = File(
    '${buildDirectory.path}${Platform.pathSeparator}$fixedName',
  );
  final existingStampedFiles = buildDirectory
      .listSync()
      .whereType<File>()
      .where(
        (file) =>
            RegExp('^main\\.\\d{14}\\.${RegExp.escape(suffix)}\$')
                .hasMatch(file.uri.pathSegments.last),
      )
      .toList();

  File? sourceFile;
  if (fixedFile.existsSync()) {
    sourceFile = fixedFile;
  } else if (existingStampedFiles.length == 1) {
    sourceFile = existingStampedFiles.single;
  } else if (existingStampedFiles.isNotEmpty || requiredArtifact) {
    _fail('Web 构建产物缺少唯一可识别的 $fixedName 主程序');
  } else {
    return null;
  }

  final stampedFile = File(
    '${buildDirectory.path}${Platform.pathSeparator}$stampedName',
  );
  for (final file in existingStampedFiles) {
    if (file.path != sourceFile.path && file.existsSync()) {
      file.deleteSync();
      final gz = File('${file.path}.gz');
      if (gz.existsSync()) {
        gz.deleteSync();
      }
    }
  }
  if (sourceFile.path != stampedFile.path) {
    if (stampedFile.existsSync()) {
      stampedFile.deleteSync();
    }
    sourceFile.renameSync(stampedFile.path);
    final oldGz = File('${sourceFile.path}.gz');
    if (oldGz.existsSync()) {
      oldGz.deleteSync();
    }
  }
  return stampedName;
}

int _precompressStaticArtifacts(
  Directory buildDirectory,
  Iterable<String> stampedMainNames,
) {
  final codec = GZipCodec(level: 9);
  final candidates = <File>[
    for (final name in stampedMainNames)
      File('${buildDirectory.path}${Platform.pathSeparator}$name'),
    File('${buildDirectory.path}${Platform.pathSeparator}flutter_bootstrap.js'),
  ];
  final canvasKitDir = Directory(
    '${buildDirectory.path}${Platform.pathSeparator}canvaskit',
  );
  if (canvasKitDir.existsSync()) {
    for (final entity in canvasKitDir.listSync(recursive: true)) {
      if (entity is! File) continue;
      final lower = entity.path.toLowerCase();
      if (lower.endsWith('.wasm') || lower.endsWith('.js') || lower.endsWith('.mjs')) {
        candidates.add(entity);
      }
    }
  }
  var count = 0;
  for (final file in candidates) {
    if (!file.existsSync()) continue;
    final raw = file.readAsBytesSync();
    if (raw.length < 1024) continue;
    final compressed = codec.encode(raw);
    if (compressed.length < raw.length) {
      File('${file.path}.gz').writeAsBytesSync(compressed, flush: true);
      count += 1;
    }
  }
  return count;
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
