/// 插件 UI 共用文案/格式化工具（全部中文展示）。
library;

import 'package:jingyu_client_kit/jingyu_client_kit.dart' show PluginRuntime;
import 'package:jingyu_plugin_runtime/jingyu_plugin_runtime.dart';

/// 运行档位中文标签。
String pluginRuntimeLabel(PluginRuntime runtime) => switch (runtime) {
  PluginRuntime.webview => 'WebView',
  PluginRuntime.dart => 'Dart 进程内',
  PluginRuntime.declarative => '声明式',
};

/// 安装来源中文标签。
String pluginInstallSourceLabel(PluginInstallSource source) => switch (source) {
  PluginInstallSource.bundled => '随应用内置',
  PluginInstallSource.imported => '本地导入',
  PluginInstallSource.market => '私有市场',
  PluginInstallSource.generated => '生成',
};

/// 人类可读的字节大小。
String formatPluginBytes(int bytes) {
  if (bytes < 1024) return '$bytes B';
  if (bytes < 1024 * 1024) {
    return '${(bytes / 1024).toStringAsFixed(1)} KiB';
  }
  return '${(bytes / (1024 * 1024)).toStringAsFixed(1)} MiB';
}

/// 本地时间显示（到分钟）。
String formatPluginDateTime(DateTime time) {
  final local = time.toLocal();
  String two(int value) => value.toString().padLeft(2, '0');
  return '${local.year}-${two(local.month)}-${two(local.day)} '
      '${two(local.hour)}:${two(local.minute)}';
}
