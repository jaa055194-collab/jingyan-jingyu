import 'dart:convert';
import 'dart:io';

import 'package:jingyu_client_kit/jingyu_client_kit.dart';
import 'package:jingyu_plugin_runtime/jingyu_plugin_runtime.dart';

Future<void> main(List<String> args) async {
  try {
    if (args.isEmpty || (args[0] != 'check' && args[0] != 'pack')) {
      throw const FormatException(
        '用法：check <plugin-dir> [platform]；pack <plugin-dir> <output.jingyu-plugin> [platform]',
      );
    }
    if (args[0] == 'check' && (args.length < 2 || args.length > 3) ||
        args[0] == 'pack' && (args.length < 3 || args.length > 4)) {
      throw const FormatException('参数数量不正确');
    }
    final directory = Directory(args[1]);
    if (!directory.existsSync()) {
      throw FormatException('插件目录不存在：${directory.path}');
    }
    final platform = args[0] == 'check'
        ? (args.length == 3 ? args[2] : 'android')
        : (args.length == 4 ? args[3] : 'android');
    if (platform != 'android' && platform != 'windows') {
      throw FormatException('未知平台：$platform');
    }
    final output = args[0] == 'pack' ? File(args[2]).absolute : null;
    if (output != null && output.existsSync()) {
      throw FormatException('输出文件已存在，未覆盖：${output.path}');
    }
    final built = _build(directory, exclude: output);
    final validation = _validate(built, platform);
    if (validation.issues.isNotEmpty) {
      throw FormatException(validation.issues.join('\n'));
    }
    stdout.writeln(
      'CHECK_OK entries=${validation.entries} sha256=${built.sha256Hex}',
    );
    if (output != null) {
      await output.parent.create(recursive: true);
      final temporary = File('${output.path}.tmp');
      try {
        await temporary.writeAsBytes(built.bytes, flush: true);
        await temporary.rename(output.path);
      } finally {
        if (temporary.existsSync()) temporary.deleteSync();
      }
      stdout.writeln(
        'PACK_OK path=${output.path} bytes=${built.bytes.length} sha256=${built.sha256Hex}',
      );
    }
  } on Object catch (error) {
    stderr.writeln('CHECK_FAILED $error');
    exitCode = 1;
  }
}

BuiltPluginPackage _build(Directory directory, {File? exclude}) {
  final manifestFile = File(
    '${directory.path}${Platform.pathSeparator}plugin.json',
  );
  if (!manifestFile.existsSync()) {
    throw const FormatException('缺少 plugin.json');
  }
  final Object? decoded = jsonDecode(manifestFile.readAsStringSync());
  if (decoded is! Map<String, Object?>) {
    throw const FormatException('plugin.json 顶层必须是对象');
  }
  final files = <String, List<int>>{};
  final excluded = exclude == null ? null : _canonical(exclude.path);
  for (final entity in directory.listSync(
    recursive: true,
    followLinks: false,
  )) {
    final type = FileSystemEntity.typeSync(entity.path, followLinks: false);
    if (type == FileSystemEntityType.link) {
      throw FormatException('不允许符号链接：${entity.path}');
    }
    if (type != FileSystemEntityType.file) continue;
    if (_canonical(entity.path) == _canonical(manifestFile.path)) continue;
    if (excluded != null && _canonical(entity.path) == excluded) continue;
    final file = File(entity.path);
    if (file.lengthSync() >
        const PluginPackageLimits().maxTotalUncompressedBytes) {
      throw FormatException('文件过大：${entity.path}');
    }
    var relative = file.absolute.path.substring(directory.absolute.path.length);
    if (relative.startsWith(Platform.pathSeparator)) {
      relative = relative.substring(1);
    }
    relative = relative.replaceAll(Platform.pathSeparator, '/');
    files[relative] = file.readAsBytesSync();
  }
  return buildPluginPackage(manifest: decoded, files: files);
}

({List<String> issues, int entries}) _validate(
  BuiltPluginPackage built,
  String platform,
) {
  final result = loadPluginBundle(built.bytes, platform: platform);
  if (!result.ok) {
    return (
      issues: result.issues.map((issue) => '$issue').toList(),
      entries: 0,
    );
  }
  final bundle = result.bundle!;
  final issues = <String>[];
  final schemas = <PluginConfigSchema>[];
  for (final entry in bundle.entries) {
    for (final slot in entry.slots) {
      if (!PluginSlotRegistry.isSupportedSlot(slot)) {
        issues.add('${entry.id}: slot $slot 当前不可渲染');
      }
    }
    final schema = entry.configSchemaJson;
    if (schema != null) schemas.add(validatePluginConfigSchema(schema));
  }
  try {
    PluginConfigSchema.combine(schemas);
  } on PluginConfigSchemaException catch (error) {
    issues.add('$error');
  }
  return (issues: issues, entries: bundle.entries.length);
}

String _canonical(String path) => File(path).absolute.path.toLowerCase();
