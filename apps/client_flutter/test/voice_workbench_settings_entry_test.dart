import 'package:client_flutter/app/shell_view_model.dart';
import 'package:client_flutter/features/voice/voice_workbench_launcher.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';

class _MinimalShellModel extends ShellViewModel {
  @override
  bool ready = true;
  @override
  bool busy = false;
  @override
  bool onboarded = true;
  @override
  bool chatEntered = false;
  @override
  bool locked = false;
  @override
  bool online = false;
  @override
  String? error;
  @override
  String? get selectedConversationId => null;
  @override
  List<ShellConversation> get conversations => const [];
  @override
  List<ShellMessage> get messages => const [];
  @override
  int get queuedCount => 0;
  @override
  String get draft => '';
  @override
  bool get aiConsentGranted => false;
  @override
  bool get appLockEnabled => false;
  @override
  bool get hideNotificationBody => false;
  @override
  bool get autoStart => false;
  @override
  bool get canAddMembersToSelectedGroup => false;
  @override
  bool get canMentionAi => false;
  @override
  bool get allowInsecureHttp => false;
  @override
  String? get roomPreview => null;
  @override
  ThemeMode get themeMode => ThemeMode.system;
  @override
  double get fontScale => 1;

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

void main() {
  testWidgets('settings entry opens the first-class voice workbench launcher', (
    tester,
  ) async {
    await tester.pumpWidget(
      MaterialApp(
        home: Scaffold(
          body: VoiceWorkbenchSettingsEntry(model: _MinimalShellModel()),
        ),
      ),
    );

    expect(find.text('音色工作台'), findsOneWidget);
    await tester.tap(find.byKey(const Key('settings-voice-workbench')));
    await tester.pumpAndSettle();

    expect(find.byType(VoiceWorkbenchLauncherScreen), findsOneWidget);
    expect(find.text('本人 AI'), findsOneWidget);
    expect(
      find.byKey(const Key('voice-workbench-launcher-empty')),
      findsOneWidget,
    );
  });
}
