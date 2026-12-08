import 'package:flutter/foundation.dart';

typedef PrivateAiExchange = ({String user, String assistant, int? seq});

/// Android 私聊的会话级模式（内存态）。
///
/// `chat` 是默认且唯一可回退的模式；`work`/`development` 的附加提示由插件
/// 声明并只在发送快照中临时追加，不写入人格或本机记录。
enum PrivateAiChatMode { chat, work, development }

/// Result of reading the host-side chat model metadata for one owner AI.
///
/// This is a read-only projection for the offline direct-chat settings. It
/// never contains a credential: [baseUrl] is the stored provider address, not
/// the key, and [phoneEndpoint] is only a URL shape the phone may dial.
enum PrivateAiHostChatStatus { configured, notConfigured, unavailable }

class PrivateAiHostChatConfig {
  const PrivateAiHostChatConfig({
    required this.status,
    this.providerName,
    this.model,
    this.baseUrl,
    this.phoneEndpoint,
    this.notice,
  });

  const PrivateAiHostChatConfig.notConfigured(String this.notice)
    : status = PrivateAiHostChatStatus.notConfigured,
      providerName = null,
      model = null,
      baseUrl = null,
      phoneEndpoint = null;

  const PrivateAiHostChatConfig.unavailable(String this.notice)
    : status = PrivateAiHostChatStatus.unavailable,
      providerName = null,
      model = null,
      baseUrl = null,
      phoneEndpoint = null;

  final PrivateAiHostChatStatus status;
  final String? providerName;
  final String? model;
  final String? baseUrl;

  /// A full HTTPS `/chat/completions` URL derived from [baseUrl] when this
  /// phone can dial it directly; null when it must be entered by hand.
  final String? phoneEndpoint;

  /// Why the host configuration is incomplete or could not be read. Always
  /// present for [PrivateAiHostChatStatus.notConfigured] and
  /// [PrivateAiHostChatStatus.unavailable]; never silent.
  final String? notice;

  bool get isConfigured => status == PrivateAiHostChatStatus.configured;

  bool get isInsecureHttp {
    final url = baseUrl;
    return url != null && Uri.tryParse(url)?.scheme.toLowerCase() == 'http';
  }

  /// The explicit reason the host address cannot seed the phone direct-chat
  /// form. Null when the configuration is not loaded or is dialable.
  String? get phoneDirectHint {
    if (!isConfigured || phoneEndpoint != null) return null;
    return isInsecureHttp
        ? '宿主地址为 http，手机直连需 https，请手动填写'
        : '宿主地址无法用于手机直连，请手动填写 HTTPS 地址';
  }
}

/// Android private-chat UI port. In particular, no credential is readable from
/// the view model. Lifecycle and storage are owned by its route.
abstract class AndroidPrivateAiChatPort extends ChangeNotifier {
  String get aiName;
  bool get isCurrent;
  bool get busy;
  bool get online;
  bool get initialized;
  bool get localConfigured => false;
  String? get model;
  String? get endpoint;
  String? get personaName;
  String? get personaText;
  int? get personaVersion;
  String? get behaviorSnapshot => null;
  String? get notice;
  bool get keyConfigured;
  bool get syncEnabled;

  /// 流式回答：开 = 模型边生成边显示，关 = 等整段生成后一次显示。默认关闭。
  bool get streamEnabled => false;

  /// 发送给模型的上下文轮数设定（本机按 AI 持久化）：0 = 不限制（仍受模型
  /// 协议硬上限与内容预算约束），正整数 = 只发送最近 N 轮。默认 0；旧实现或
  /// 假端口未接入该设定时按 0 处理。
  int get contextTurns => 0;

  /// 保存上下文轮数设定。返回 false 表示未保存（本端口不支持持久化，或输入
  /// 未通过校验）。旧实现/假端口默认不支持保存。
  Future<bool> setContextTurns(int turns) async => false;

  /// 最近一次发送因协议上限收敛上下文窗口的如实说明；null 表示未发生收敛。
  /// UI 必须据此如实提示，不能静默声称发送了“全部”历史。
  String? get lastContextNotice => null;

  /// 当前会话模式（内存态，不持久化）。默认对话模式；当所选模式的附加提示
  /// 已不可用（插件停用、卸载或配置失效）时，读取投影回对话模式。
  PrivateAiChatMode get mode => PrivateAiChatMode.chat;

  /// 切换会话模式（内存态）。对话模式永远可选；非对话模式在当前没有可用
  /// 附加提示时返回 false 并保持原选择（实现可在 [notice] 说明原因）。
  bool setMode(PrivateAiChatMode mode) => mode == PrivateAiChatMode.chat;

  /// The turn currently being generated, shown before it can be persisted.
  /// Null when no send is in flight; the assistant part grows while streaming.
  String? get pendingUserText => null;
  String get pendingAssistantText => '';
  List<PrivateAiExchange> get exchanges;

  /// Legacy/fake ports treat every unsynced row as host-pending, which is the
  /// safe default for records created before local-only retention existed.
  int get hostPendingCount =>
      exchanges.where((turn) => turn.seq == null).length;
  bool localOnlyAt(int index) => false;

  Future<bool> loadHostProfile();
  Future<bool> configure({
    required String endpoint,
    required String model,
    String? apiKey,
  });
  Future<bool> send(String text);
  Future<void> setSyncEnabled(bool enabled);

  /// Legacy/fake ports without the setting simply ignore it.
  Future<void> setStreamEnabled(bool enabled) async {}
  Future<void> sync();
}
