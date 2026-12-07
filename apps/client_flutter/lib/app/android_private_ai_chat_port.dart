import 'package:flutter/foundation.dart';

typedef PrivateAiExchange = ({String user, String assistant, int? seq});

/// Android 私聊的会话级模式（内存态）。
///
/// `chat` 是默认且唯一可回退的模式；`work`/`development` 的附加提示由插件
/// 声明并只在发送快照中临时追加，不写入人格或本机记录。
enum PrivateAiChatMode { chat, work, development }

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
