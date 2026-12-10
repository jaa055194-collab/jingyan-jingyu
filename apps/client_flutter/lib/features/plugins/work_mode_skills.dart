import 'dart:convert';

import '../../app/android_private_ai_chat_port.dart';
import 'plugin_controller.dart';

/// 工作/开发模式技能插件包的 bundleId。
const String workModesBundleId = 'jingyu.work_modes';

/// 单条模式提示的上限：32768。与私聊文本校验同一约定，字符数与 UTF-8 字节
/// 数都不得超过该值，避免把超长外部提示塞进每一轮模型请求。
const int maxWorkModePromptBytes = 32768;

/// Decodes one user-selected Markdown skill as untrusted prompt text.
///
/// No front matter, script or linked resource is executed. The caller still
/// saves through the normal schema boundary and [workModePromptFor] enforces
/// the same size limits again when a mode is used.
String decodeWorkModeSkill(String name, List<int> bytes) {
  if (!name.toLowerCase().endsWith('.md')) {
    throw const FormatException('请选择 Markdown（.md）技能文件。');
  }
  if (bytes.isEmpty || bytes.length > maxWorkModePromptBytes) {
    throw const FormatException('技能文件必须为 1 至 32768 字节。');
  }
  final String content;
  try {
    content = utf8.decode(bytes);
  } on FormatException {
    throw const FormatException('技能文件不是有效的 UTF-8 文本。');
  }
  if (content.trim().isEmpty || content.length > maxWorkModePromptBytes) {
    throw const FormatException('技能内容为空或超过 32768 字符。');
  }
  return content;
}

/// 解析某会话模式需要追加到人格之后的提示。
///
/// - `chat`：返回空字符串，发送链路与未接入插件时逐字节一致。
/// - `work`/`development`：仅当工作模式插件已安装且已启用，并且
///   `configDefaults` 与 `configFor` 合并（用户配置优先）后的
///   `workPrompt`/`developmentPrompt` 是非空（trim 后）、不超过
///   [maxWorkModePromptBytes]（字符与 UTF-8 字节双口径）的字符串时返回该提示；
///   其余情况（没有插件控制器、bundle 未安装/停用、提示缺失或失效）返回
///   null，调用方必须按对话模式处理，绝不拼接过期提示。
String? workModePromptFor(PluginController? plugins, PrivateAiChatMode mode) {
  switch (mode) {
    case PrivateAiChatMode.chat:
      return '';
    case PrivateAiChatMode.work:
    case PrivateAiChatMode.development:
      break;
  }
  if (plugins == null) return null;
  final bundle = plugins.installedBundle(workModesBundleId);
  if (bundle == null || !bundle.enabled) return null;
  final merged = <String, Object?>{
    ...plugins.configDefaults(workModesBundleId),
    ...plugins.configFor(workModesBundleId),
  };
  final key = mode == PrivateAiChatMode.work
      ? 'workPrompt'
      : 'developmentPrompt';
  final value = merged[key];
  if (value is! String) return null;
  if (value.trim().isEmpty) return null;
  if (value.length > maxWorkModePromptBytes) return null;
  if (utf8.encode(value).length > maxWorkModePromptBytes) return null;
  return value;
}
