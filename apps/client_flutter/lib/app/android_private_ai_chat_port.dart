import 'package:flutter/foundation.dart';

typedef PrivateAiExchange = ({String user, String assistant, int? seq});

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
