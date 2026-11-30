// 阶段六：群工具 / 闪照 / 语音转写 —— After 证据驱动（仅候选分支可编译）。
//
// 全部为真实 Flutter widget 渲染（Windows widget harness，Android Material 平台），
// 390×844 logical、DPR 1、浅色主题、font scale 1.0；数据全部为合成数据，不连宿主。
// Before 侧只存在于基线 fa83b0a 的既有界面（见 group_tools_capture_test.dart）；
// 本文件里的纯新增界面在基线不可达，证据 README 会如实说明。
//
// 运行（在 apps/client_flutter 下）：
//   flutter test --no-pub evidence/group-tools/group_tools_after_capture_test.dart `
//     --dart-define=CAPTURE_OUT=<输出目录> `
//     --dart-define=CAPTURE_CJK_FONT=C:\Windows\Fonts\simhei.ttf `
//     --dart-define=CAPTURE_ICON_FONT=<Flutter>\bin\cache\artifacts\material_fonts\materialicons-regular.otf
import 'dart:io';
import 'dart:ui' as ui;

import 'package:client_flutter/app/app_theme.dart';
import 'package:client_flutter/app/shell_app.dart';
import 'package:client_flutter/app/shell_view_model.dart';
import 'package:client_flutter/features/chat/flash_photo_view.dart';
import 'package:client_flutter/features/chat/voice_recorder_control.dart';
import 'package:client_flutter/features/chat/voice_transcription_control.dart';
import 'package:client_flutter/features/group_tools/group_album_screen.dart';
import 'package:client_flutter/features/group_tools/group_calendar_screen.dart';
import 'package:client_flutter/features/group_tools/group_chains_screen.dart';
import 'package:client_flutter/features/group_tools/group_files_screen.dart';
import 'package:client_flutter/features/group_tools/group_polls_screen.dart';
import 'package:client_flutter/features/group_tools/group_todos_screen.dart';
import 'package:client_flutter/features/group_tools/group_tools_hub.dart';
import 'package:client_flutter/net/group_calendar_api.dart';
import 'package:client_flutter/net/group_collab_api.dart';
import 'package:client_flutter/net/group_media_api.dart';
import 'package:flutter/rendering.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';

import '../../test/ui_test.dart' show TestShellModel;

const _cid = 'conv-phase6-smoke';
const _me = 'account-phase6-owner';
const _peer = 'account-phase6-member';
final DateTime _now = DateTime.utc(2026, 11, 30, 4, 0);

class _AfterChatModel extends TestShellModel {
  @override
  bool get supportsFlashPhoto => true;
  @override
  bool get supportsVoiceRecording => true;
  @override
  bool get supportsVoicePlayback => true;
  @override
  Future<void> sendFlashPhoto() async {}
  @override
  Future<void> startVoiceRecording() async {}
  @override
  Future<void> stopVoiceRecording() async {}
  @override
  Future<void> cancelVoiceRecording() async {}
  @override
  Future<String?> transcribeVoice(
    String messageId, {
    required bool Function() viewIsCurrent,
  }) async => null;

  @override
  Future<void> selectConversation(String id) async {
    selectedConversationId = id;
    messages = [
      ShellMessage(
        id: 'm-flash-in',
        text: '闪照 · 点击查看一次',
        viewOnce: true,
        sentAt: _now.subtract(const Duration(minutes: 4)),
      ),
      ShellMessage(
        id: 'm-flash-out',
        text: '闪照已发送',
        outgoing: true,
        viewOnce: true,
        sentAt: _now.subtract(const Duration(minutes: 3)),
      ),
      ShellMessage(
        id: 'm-voice',
        text: '语音消息',
        voiceAttachment: true,
        attachmentId: 'attachment-voice-1',
        sentAt: _now.subtract(const Duration(minutes: 2)),
      ),
      ShellMessage(
        id: 'm-voice-transcript',
        text: '语音消息',
        voiceAttachment: true,
        attachmentId: 'attachment-voice-2',
        transcript: '这是宿主转写返回的合成文本，仅保存在本机内存。',
        sentAt: _now.subtract(const Duration(minutes: 1)),
      ),
    ];
    notifyListeners();
  }
}

// --- 合成图片（用 Canvas 画，避免引入额外依赖） --------------------------

Future<Uint8List> _syntheticPng(ui.Color color) async {
  final recorder = ui.PictureRecorder();
  final canvas = ui.Canvas(recorder);
  final size = const ui.Size(320, 320);
  canvas.drawRect(
    ui.Rect.fromLTWH(0, 0, size.width, size.height),
    ui.Paint()..color = color,
  );
  canvas.drawRect(
    const ui.Rect.fromLTWH(24, 216, 272, 56),
    ui.Paint()..color = const ui.Color(0x44FFFFFF),
  );
  canvas.drawCircle(
    const ui.Offset(160, 120),
    72,
    ui.Paint()..color = const ui.Color(0x55FFFFFF),
  );
  final picture = recorder.endRecording();
  final image = await picture.toImage(320, 320);
  try {
    final data = await image.toByteData(format: ui.ImageByteFormat.png);
    return data!.buffer.asUint8List(data.offsetInBytes, data.lengthInBytes);
  } finally {
    image.dispose();
  }
}

// --- 捕获设施 ------------------------------------------------------------

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  HttpOverrides.global = null;

  testWidgets('capture after surfaces (group tools / flash / voice)', (tester) async {
    const out = String.fromEnvironment('CAPTURE_OUT');
    const cjk = String.fromEnvironment('CAPTURE_CJK_FONT');
    const icons = String.fromEnvironment('CAPTURE_ICON_FONT');
    if (out.isEmpty) {
      return; // 普通全量测试不产出证据。
    }
    expect(cjk, isNotEmpty, reason: 'CAPTURE_CJK_FONT missing');
    expect(icons, isNotEmpty, reason: 'CAPTURE_ICON_FONT missing');
    for (final (family, font) in [
      ('Roboto', cjk),
      ('Ahem', cjk),
      ('MaterialIcons', icons),
    ]) {
      final bytes = File(font).readAsBytesSync();
      await (FontLoader(
        family,
      )..addFont(Future.value(ByteData.sublistView(bytes)))).load();
    }
    tester.view.physicalSize = const Size(390, 844);
    tester.view.devicePixelRatio = 1;
    tester.platformDispatcher.textScaleFactorTestValue = 1;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);
    addTearDown(tester.platformDispatcher.clearTextScaleFactorTestValue);

    final imageBlue = await tester.runAsync(
      () => _syntheticPng(const ui.Color(0xFF4A90D9)),
    );
    final imageWarm = await tester.runAsync(
      () => _syntheticPng(const ui.Color(0xFFD98C4A)),
    );
    expect(imageBlue, isNotNull);
    expect(imageWarm, isNotNull);

    final boundary = GlobalKey();

    Widget app(Widget home) => MaterialApp(
      debugShowCheckedModeBanner: false,
      theme: buildAppTheme(Brightness.light),
      builder: (context, child) =>
          RepaintBoundary(key: boundary, child: child!),
      home: home,
    );

    Future<void> settleImages() async {
      // 让 Image.memory 的真实异步解码完成，再泵一帧。
      await tester.runAsync(
        () => Future<void>.delayed(const Duration(milliseconds: 150)),
      );
      await tester.pumpAndSettle();
    }

    Future<void> capture(String name) async {
      await tester.pump();
      expect(tester.takeException(), isNull);
      final render =
          boundary.currentContext!.findRenderObject()! as RenderRepaintBoundary;
      final png = (await tester.runAsync(() async {
        final image = await render.toImage();
        try {
          expect((image.width, image.height), (390, 844));
          return await image.toByteData(format: ui.ImageByteFormat.png);
        } finally {
          image.dispose();
        }
      }))!;
      final file = File('$out/$name.png');
      file.parent.createSync(recursive: true);
      file.writeAsBytesSync(
        png.buffer.asUint8List(png.offsetInBytes, png.lengthInBytes),
      );
      // ignore: avoid_print
      print('CAPTURE_PNG ${file.uri.pathSegments.last}');
    }

    Future<void> reset() async {
      // 换场景前清空整棵树，避免上一场景的 dialog/bottom sheet 路由残留遮挡点击。
      await tester.pumpWidget(const SizedBox.shrink());
      await tester.pump();
    }

    // 1) 群工具 Hub（底部面板，六个入口） --------------------------------
    await reset();
    await tester.pumpWidget(
      app(
        Scaffold(
          body: Builder(
            builder: (context) => Center(
              child: TextButton(
                onPressed: () => showModalBottomSheet<void>(
                  context: context,
                  showDragHandle: true,
                  isScrollControlled: true,
                  builder: (_) => GroupToolsHubSheet(
                    conversationId: _cid,
                    onOpen: (_) {},
                  ),
                ),
                child: const Text('打开群工具'),
              ),
            ),
          ),
        ),
      ),
    );
    await tester.tap(find.text('打开群工具'));
    await tester.pumpAndSettle();
    expect(find.byKey(const Key('group-tools-polls')), findsOneWidget);
    expect(find.byKey(const Key('group-tools-calendar')), findsOneWidget);
    await capture('after-group-tools-hub-390x844-light');
    await reset();

    // 2) 群投票列表 + 详情 ------------------------------------------------
    final openPoll = PollSummary(
      id: 'poll-open-1',
      conversationId: _cid,
      creatorId: _me,
      question: '周末活动安排',
      options: const ['公园野餐', '博物馆', '桌游'],
      multiSelect: false,
      anonymous: false,
      closesAt: _now.add(const Duration(days: 2)),
      closedAt: null,
      status: 'open',
      createdAt: _now.subtract(const Duration(hours: 3)),
      totalVotes: 5,
      counts: const [3, 1, 1],
      myChoice: const [0],
    );
    final closedPoll = PollSummary(
      id: 'poll-closed-1',
      conversationId: _cid,
      creatorId: _peer,
      question: '下次聚会在哪天？',
      options: const ['周五', '周六'],
      multiSelect: false,
      anonymous: true,
      closesAt: null,
      closedAt: _now.subtract(const Duration(days: 1)),
      status: 'closed',
      createdAt: _now.subtract(const Duration(days: 4)),
      totalVotes: 4,
      counts: const [1, 3],
      myChoice: const [],
    );
    final pollDetail = PollDetail(
      id: openPoll.id,
      conversationId: openPoll.conversationId,
      creatorId: openPoll.creatorId,
      question: openPoll.question,
      options: openPoll.options,
      multiSelect: openPoll.multiSelect,
      anonymous: openPoll.anonymous,
      closesAt: openPoll.closesAt,
      closedAt: openPoll.closedAt,
      status: openPoll.status,
      createdAt: openPoll.createdAt,
      totalVotes: openPoll.totalVotes,
      counts: openPoll.counts,
      myChoice: openPoll.myChoice,
      voters: [
        PollVoter(accountId: _me, choice: const [0], at: _now),
        PollVoter(accountId: _peer, choice: const [0], at: _now),
        PollVoter(
          accountId: 'account-phase6-peer2',
          choice: const [1],
          at: _now,
        ),
      ],
    );
    await tester.pumpWidget(
      app(
        GroupPollsScreen(
          conversationId: _cid,
          currentAccountId: _me,
          sessionCurrent: () => true,
          now: () => _now,
          listPolls: () async => [openPoll, closedPoll],
          readPoll: (_) async => pollDetail,
        ),
      ),
    );
    await tester.pumpAndSettle();
    expect(find.text('周末活动安排'), findsOneWidget);
    await capture('after-group-polls-list-390x844-light');
    await tester.tap(find.text('周末活动安排'));
    await tester.pumpAndSettle();
    expect(find.text('公园野餐'), findsWidgets);
    await capture('after-group-poll-detail-390x844-light');
    await reset();

    // 3) 群接龙列表 + 详情 ------------------------------------------------
    final chainSummary = ChainSummary(
      id: 'chain-1',
      conversationId: _cid,
      creatorId: _me,
      title: '周五团购接龙',
      note: '每人限一份',
      closesAt: _now.add(const Duration(days: 1)),
      closedAt: null,
      status: 'open',
      createdAt: _now.subtract(const Duration(hours: 5)),
      entryCount: 3,
      myEntry: const ChainEntrySummary(id: 'entry-1', text: '张三：一份', position: 1),
    );
    final chainClosed = ChainSummary(
      id: 'chain-2',
      conversationId: _cid,
      creatorId: _peer,
      title: '下周报名',
      note: null,
      closesAt: null,
      closedAt: _now.subtract(const Duration(hours: 2)),
      status: 'closed',
      createdAt: _now.subtract(const Duration(days: 2)),
      entryCount: 8,
      myEntry: null,
    );
    final chainDetail = ChainDetail(
      id: chainSummary.id,
      conversationId: chainSummary.conversationId,
      creatorId: chainSummary.creatorId,
      title: chainSummary.title,
      note: chainSummary.note,
      closesAt: chainSummary.closesAt,
      closedAt: chainSummary.closedAt,
      status: chainSummary.status,
      createdAt: chainSummary.createdAt,
      entryCount: chainSummary.entryCount,
      myEntry: chainSummary.myEntry,
      entries: [
        ChainEntry(
          id: 'entry-1',
          accountId: _me,
          text: '张三：一份',
          position: 1,
          createdAt: _now,
          updatedAt: _now,
        ),
        ChainEntry(
          id: 'entry-2',
          accountId: _peer,
          text: '李四：一份',
          position: 2,
          createdAt: _now,
          updatedAt: _now,
        ),
        ChainEntry(
          id: 'entry-3',
          accountId: 'account-phase6-peer2',
          text: '王五：两份',
          position: 3,
          createdAt: _now,
          updatedAt: _now,
        ),
      ],
    );
    await tester.pumpWidget(
      app(
        GroupChainsScreen(
          conversationId: _cid,
          currentAccountId: _me,
          sessionCurrent: () => true,
          now: () => _now,
          listChains: () async => [chainSummary, chainClosed],
          readChain: (_) async => chainDetail,
        ),
      ),
    );
    await tester.pumpAndSettle();
    expect(find.text('周五团购接龙'), findsOneWidget);
    await capture('after-group-chains-list-390x844-light');
    await tester.tap(find.text('周五团购接龙'));
    await tester.pumpAndSettle();
    expect(find.text('李四：一份'), findsWidgets);
    await capture('after-group-chain-detail-390x844-light');
    await reset();

    // 4) 群待办 ------------------------------------------------------------
    final todos = [
      GroupTodo(
        id: 'todo-1',
        conversationId: _cid,
        creatorId: _me,
        title: '采购水果',
        note: '苹果和香蕉',
        assigneeAccountId: _peer,
        dueAt: _now.add(const Duration(days: 2)),
        status: 'open',
        completedBy: null,
        completedAt: null,
        createdAt: _now.subtract(const Duration(hours: 6)),
        updatedAt: _now.subtract(const Duration(hours: 6)),
      ),
      GroupTodo(
        id: 'todo-2',
        conversationId: _cid,
        creatorId: _peer,
        title: '整理群相册',
        note: null,
        assigneeAccountId: null,
        dueAt: null,
        status: 'open',
        completedBy: null,
        completedAt: null,
        createdAt: _now.subtract(const Duration(days: 1)),
        updatedAt: _now.subtract(const Duration(days: 1)),
      ),
    ];
    await tester.pumpWidget(
      app(
        GroupTodosScreen(
          conversationId: _cid,
          currentAccountId: _me,
          sessionCurrent: () => true,
          now: () => _now,
          listTodos: ({required String status}) async => todos,
        ),
      ),
    );
    await tester.pumpAndSettle();
    expect(find.text('采购水果'), findsOneWidget);
    await capture('after-group-todos-list-390x844-light');
    await reset();

    // 5) 群相册 ------------------------------------------------------------
    final albumItems = [
      GroupAlbumItem(
        id: 'album-1',
        conversationId: _cid,
        uploaderId: _me,
        attachmentId: 'attachment-album-1',
        caption: '合成示例图一',
        createdAt: _now.subtract(const Duration(hours: 2)),
        mime: 'image/png',
        size: imageBlue!.length,
        width: 320,
        height: 320,
      ),
      GroupAlbumItem(
        id: 'album-2',
        conversationId: _cid,
        uploaderId: _peer,
        attachmentId: 'attachment-album-2',
        caption: '合成示例图二',
        createdAt: _now.subtract(const Duration(days: 1)),
        mime: 'image/png',
        size: imageWarm!.length,
        width: 320,
        height: 320,
      ),
    ];
    await tester.pumpWidget(
      app(
        GroupAlbumScreen(
          conversationId: _cid,
          myAccountId: _me,
          canModerate: true,
          sessionContext: () => 'phase6-owner-session',
          sessionChanges: ValueNotifier<int>(0),
          loadItems: () async => albumItems,
          readImage: (itemId) async =>
              itemId == 'album-1' ? imageBlue : imageWarm,
        ),
      ),
    );
    await settleImages();
    // Image.memory 的解码发生在真实异步区；在 runAsync 中预热同一 provider，避免缩略图空白。
    final albumContext = tester.element(find.byType(GroupAlbumScreen));
    await tester.runAsync(() async {
      await precacheImage(MemoryImage(imageBlue), albumContext);
      await precacheImage(MemoryImage(imageWarm), albumContext);
    });
    await tester.pumpAndSettle();
    expect(find.text('合成示例图一'), findsOneWidget);
    await capture('after-group-album-390x844-light');
    await reset();

    // 6) 群文件 ------------------------------------------------------------
    final files = [
      GroupFileItem(
        id: 'file-1',
        conversationId: _cid,
        uploaderId: _me,
        attachmentId: 'attachment-file-1',
        name: '阶段六验收清单.pdf',
        createdAt: _now.subtract(const Duration(hours: 1)),
        mime: 'application/pdf',
        size: 480_000,
      ),
      GroupFileItem(
        id: 'file-2',
        conversationId: _cid,
        uploaderId: _peer,
        attachmentId: 'attachment-file-2',
        name: '群活动预算.xlsx',
        createdAt: _now.subtract(const Duration(days: 1)),
        mime: 'application/vnd.openxmlformats-officedocument.spreadsheetml.sheet',
        size: 86_000,
      ),
      GroupFileItem(
        id: 'file-3',
        conversationId: _cid,
        uploaderId: _me,
        attachmentId: 'attachment-file-3',
        name: '大文件示例.zip',
        createdAt: _now.subtract(const Duration(days: 2)),
        mime: 'application/zip',
        size: 12 * 1024 * 1024,
      ),
    ];
    await tester.pumpWidget(
      app(
        GroupFilesScreen(
          conversationId: _cid,
          myAccountId: _me,
          canModerate: true,
          sessionContext: () => 'phase6-owner-session',
          sessionChanges: ValueNotifier<int>(0),
          loadFiles: () async => files,
        ),
      ),
    );
    await tester.pumpAndSettle();
    expect(find.text('阶段六验收清单.pdf'), findsOneWidget);
    await capture('after-group-files-390x844-light');
    await reset();

    // 7) 群日历 ------------------------------------------------------------
    final calendarEvents = [
      GroupCalendarEvent(
        id: 'event-1',
        conversationId: _cid,
        creatorId: _me,
        title: '阶段六验收会',
        note: '合成示例事件',
        startsAt: DateTime.utc(2026, 12, 2, 6, 0),
        endsAt: DateTime.utc(2026, 12, 2, 7, 0),
        utcOffsetMinutes: 480,
        createdAt: _now,
      ),
      GroupCalendarEvent(
        id: 'event-2',
        conversationId: _cid,
        creatorId: _peer,
        title: '群活动',
        note: null,
        startsAt: DateTime.utc(2026, 12, 12, 2, 0),
        endsAt: null,
        utcOffsetMinutes: 480,
        createdAt: _now,
      ),
      GroupCalendarEvent(
        id: 'event-3',
        conversationId: _cid,
        creatorId: _me,
        title: '下月复盘',
        note: null,
        startsAt: DateTime.utc(2027, 1, 8, 6, 0),
        endsAt: null,
        utcOffsetMinutes: 480,
        createdAt: _now,
      ),
    ];
    await tester.pumpWidget(
      app(
        GroupCalendarScreen(
          conversationId: _cid,
          myAccountId: _me,
          canModerate: true,
          sessionContext: () => 'phase6-owner-session',
          sessionChanges: ValueNotifier<int>(0),
          loadEvents: ({required DateTime from, required DateTime to}) async =>
              calendarEvents,
        ),
      ),
    );
    await tester.pumpAndSettle();
    expect(find.text('阶段六验收会'), findsOneWidget);
    await capture('after-group-calendar-390x844-light');
    await reset();

    // 8) 闪照全屏 dialog ----------------------------------------------------
    await tester.pumpWidget(
      app(
        Scaffold(
          body: Builder(
            builder: (context) => Center(
              child: TextButton(
                onPressed: () => showDialog<void>(
                  context: context,
                  barrierDismissible: false,
                  builder: (_) => FlashPhotoView(
                    provider: MemoryImage(imageBlue),
                    // 长窗口：避免倒计时在截图前自动 pop（真实窗口 5000ms）。
                    expiresInMs: 60000,
                  ),
                ),
                child: const Text('打开闪照'),
              ),
            ),
          ),
        ),
      ),
    );
    await tester.pumpAndSettle();
    final flashContext = tester.element(find.byType(Scaffold));
    await tester.runAsync(() async {
      await precacheImage(MemoryImage(imageBlue), flashContext);
    });
    await tester.tap(find.text('打开闪照'));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 250));
    // 让 MemoryImage 的真实异步解码完成；倒计时窗口用 60s，避免截图前自动 pop。
    await tester.runAsync(
      () => Future<void>.delayed(const Duration(milliseconds: 150)),
    );
    await tester.pump(const Duration(milliseconds: 100));
    expect(find.byKey(const Key('flash-photo-dialog')), findsOneWidget);
    expect(find.byKey(const Key('flash-photo-image')), findsOneWidget);
    await capture('after-flash-photo-dialog-390x844-light');
    await reset();

    // 9) 语音录制控件（空闲 / 录音中） -------------------------------------
    await tester.pumpWidget(
      app(
        Scaffold(
          body: Center(
            child: VoiceRecorderControl(
              recording: false,
              enabled: true,
              onStart: () {},
              onStop: () {},
              onCancel: () {},
            ),
          ),
        ),
      ),
    );
    await tester.pump();
    await capture('after-voice-recorder-idle-390x844-light');
    await tester.pumpWidget(
      app(
        Scaffold(
          body: Center(
            child: VoiceRecorderControl(
              recording: true,
              enabled: true,
              onStart: () {},
              onStop: () {},
              onCancel: () {},
            ),
          ),
        ),
      ),
    );
    await tester.pump();
    await tester.pump(const Duration(seconds: 3));
    expect(find.byKey(const Key('record-voice-timer')), findsOneWidget);
    await capture('after-voice-recorder-recording-390x844-light');
    // 卸掉控件以取消计时器。
    await tester.pumpWidget(const SizedBox.shrink());

    // 10) 语音转写控件（空闲 / 结果 / 失败） -------------------------------
    Widget transcription(VoiceTranscriptionControl control) => app(
      Scaffold(body: Center(child: SizedBox(width: 320, child: control))),
    );
    await tester.pumpWidget(
      transcription(
        const VoiceTranscriptionControl(
          messageId: 'm-voice',
          onTranscribe: _noTranscription,
        ),
      ),
    );
    await tester.pump();
    await capture('after-voice-transcription-idle-390x844-light');

    await tester.pumpWidget(
      transcription(
        const VoiceTranscriptionControl(
          messageId: 'm-voice-transcript',
          transcript: '这是宿主转写返回的合成文本，仅保存在本机内存。',
          onTranscribe: _noTranscription,
        ),
      ),
    );
    await tester.pump();
    await capture('after-voice-transcription-result-390x844-light');

    await tester.pumpWidget(
      transcription(
        const VoiceTranscriptionControl(
          messageId: 'm-voice-fail',
          onTranscribe: _failedTranscription,
        ),
      ),
    );
    await tester.pump();
    await tester.tap(find.byKey(const Key('transcribe-m-voice-fail')));
    await tester.pump();
    await tester.pump();
    expect(
      find.byKey(const Key('transcribe-failure-m-voice-fail')),
      findsOneWidget,
    );
    await capture('after-voice-transcription-failure-390x844-light');

    // 11) 聊天页：composer 新增闪照/录音动作 + 闪照/转写消息气泡 ------------
    final chatModel = _AfterChatModel()
      ..ready = true
      ..onboarded = true
      ..online = true
      ..locked = false
      ..busy = false
      ..themeMode = ThemeMode.light
      ..connectedAccountId = _me
      ..conversations = const [
        ShellConversation(
          id: _cid,
          title: '阶段六冒烟群',
          preview: '闪照与语音转写',
          unread: 2,
          kind: 'group',
          ownerAccountId: _me,
        ),
      ];
    final chatBoundary = GlobalKey();
    await reset();
    await tester.pumpWidget(
      RepaintBoundary(
        key: chatBoundary,
        child: WhaleChatApp(model: chatModel),
      ),
    );
    await tester.pumpAndSettle();
    await tester.tap(find.text('阶段六冒烟群'));
    await tester.pumpAndSettle();
    expect(find.byKey(const Key('send-flash-photo')), findsOneWidget);
    expect(find.byKey(const Key('record-voice')), findsOneWidget);
    expect(find.byKey(const Key('flash-sent-m-flash-out')), findsOneWidget);
    expect(find.byKey(const Key('flash-hint-m-flash-in')), findsOneWidget);
    expect(find.byKey(const Key('open-flash-m-flash-in')), findsOneWidget);
    expect(
      find.byKey(const Key('transcript-m-voice-transcript')),
      findsOneWidget,
    );
    // 聊天页用自己的 RepaintBoundary 截取（模型构建的 MaterialApp 不在 builder 包装内）。
    expect(tester.takeException(), isNull);
    final chatRender =
        chatBoundary.currentContext!.findRenderObject()!
            as RenderRepaintBoundary;
    final chatPng = (await tester.runAsync(() async {
      final image = await chatRender.toImage();
      try {
        expect((image.width, image.height), (390, 844));
        return await image.toByteData(format: ui.ImageByteFormat.png);
      } finally {
        image.dispose();
      }
    }))!;
    final chatFile = File(
      '$out/after-chat-group-flash-voice-390x844-light.png',
    );
    chatFile.parent.createSync(recursive: true);
    chatFile.writeAsBytesSync(
      chatPng.buffer.asUint8List(chatPng.offsetInBytes, chatPng.lengthInBytes),
    );
    // ignore: avoid_print
    print('CAPTURE_PNG ${chatFile.uri.pathSegments.last}');
  });
}

Future<String?> _noTranscription() async => '这是宿主转写返回的合成文本。';

Future<String?> _failedTranscription() async => null;
