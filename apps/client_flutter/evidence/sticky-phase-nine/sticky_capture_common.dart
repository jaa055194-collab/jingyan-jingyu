// CR-12 便利贴 Before/After 证据的共享合成 fixture 与捕获工具。
//
// 本文件只 import 基线（e0ba51d）也存在的客户端公开 API，因此同一份文件
// 可被 Before 驱动（在 baseline-main worktree 中运行）和 After 驱动共同使用。
// 所有会话、消息、账号与便利贴正文均为合成值；不连接真实宿主、不读取本机
// 用户数据、不发声。

import 'dart:convert';
import 'dart:io';
import 'dart:ui' as ui;

import 'package:client_flutter/app/runtime.dart';
import 'package:client_flutter/app/shell_view_model.dart';
import 'package:client_flutter/net/host_connection.dart';
import 'package:flutter/rendering.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:jingyu_client_kit/jingyu_client_kit.dart';
import 'package:jingyu_protocol/jingyu_protocol.dart';
import 'package:material_ui/material_ui.dart';

const captureOwnerId = 'fixture-owner';
const captureAiId = 'fixture-ai';
const captureAiName = '小鲸';
const captureConversationId = 'canonical-owner-ai-direct';
const captureConversationTitle = '小鲸';
const captureNoteId = 'sticky-1';
const captureNoteText = '周五交报告';
const captureNoteQuote = '这周把报告交了吧，别忘了。';
const captureNoteDue = '2026-12-05T02:00:00.000Z';

const captureMessages = <ShellMessage>[
  ShellMessage(
    id: 'message-1',
    text: captureNoteQuote,
    outgoing: true,
    status: '已发送',
    copyText: captureNoteQuote,
  ),
  ShellMessage(
    id: 'message-2',
    text: '好，我会在周五前提醒你。',
    status: '已发送',
    copyText: '好，我会在周五前提醒你。',
    senderOwnedAi: true,
  ),
];

const captureConversations = <ShellConversation>[
  ShellConversation(
    id: captureConversationId,
    title: captureConversationTitle,
    preview: '好，我会在周五前提醒你。',
    kind: 'direct',
    ownerAccountId: captureOwnerId,
  ),
];

/// Exact 18-field JSON accepted by the After-only `StickyNote.fromJson` parser.
Map<String, Object?> captureNoteJson({
  String id = captureNoteId,
  String text = captureNoteText,
  String kind = 'todo',
  String? quote = captureNoteQuote,
  String? dueAt = captureNoteDue,
  int? utcOffsetMinutes = 480,
  int revision = 2,
  int boardRevision = 3,
  String? reminderDeliveredAt,
}) => <String, Object?>{
  'id': id,
  'aiAccountId': captureAiId,
  'conversationId': captureConversationId,
  'kind': kind,
  'text': text,
  'quote': quote,
  'sourceMessageIds': <String>['message-1'],
  'status': 'confirmed',
  'revision': revision,
  'boardRevision': boardRevision,
  'dueAt': dueAt,
  'utcOffsetMinutes': utcOffsetMinutes,
  'createdAt': '2026-11-29T02:00:00.000Z',
  'updatedAt': '2026-11-29T02:00:00.000Z',
  'decidedAt': '2026-11-29T02:00:00.000Z',
  'proposalExpiresAt': null,
  'upgradedCommitmentId': null,
  'reminderDeliveredAt': reminderDeliveredAt,
};

/// Before keeps only the three pre-CR-12 inbox types. After adds the
/// `sticky_candidate` at the head, so the new card is visible without changing
/// the fixture or scrolling; the three old rows are byte-for-byte identical.
Map<String, Object?> captureInboxJson({required bool includeSticky}) {
  final items = <Map<String, Object?>>[
    if (includeSticky)
      <String, Object?>{
        'itemId': 'sticky_candidate:$captureNoteId',
        'type': 'sticky_candidate',
        'title': '她提议生成便利贴：$captureNoteText',
        'aiAccountId': captureAiId,
        'detail': 'todo',
        'expiresAt': '2026-12-29T02:00:00.000Z',
        'createdAt': '2026-11-29T02:00:00.000Z',
        'metadata': <String, Object?>{
          'noteId': captureNoteId,
          'kind': 'todo',
          'revision': 1,
          'dueAt': null,
        },
      },
    <String, Object?>{
      'itemId': 'about_me:proposal-1',
      'type': 'about_me',
      'title': '她想更新「关于我」档案',
      'aiAccountId': captureAiId,
      'detail': '她注意到你更喜欢被这样叫。',
      'expiresAt': '2026-12-29T02:00:00.000Z',
      'createdAt': '2026-11-29T02:00:00.000Z',
      'metadata': <String, Object?>{
        'proposalId': 'proposal-1',
        'baseRevision': 1,
        'fields': <String>['addressTerm'],
      },
    },
    <String, Object?>{
      'itemId': 'diary_share:offer-1',
      'type': 'diary_share',
      'title': '她想让你看她写的日记',
      'aiAccountId': captureAiId,
      'detail': '2026-11-29',
      'expiresAt': '2026-12-06T02:00:00.000Z',
      'createdAt': '2026-11-29T02:00:00.000Z',
      'metadata': <String, Object?>{'offerId': 'offer-1', 'day': '2026-11-29'},
    },
    <String, Object?>{
      'itemId': 'commitment_candidate:commitment-2',
      'type': 'commitment_candidate',
      'title': '她提议一个约定：周六下午一起整理房间',
      'aiAccountId': captureAiId,
      'detail': '2026-12-06T06:00:00.000Z',
      'expiresAt': '2026-12-09T02:00:00.000Z',
      'createdAt': '2026-11-29T02:00:00.000Z',
      'metadata': <String, Object?>{
        'commitmentId': 'commitment-2',
        'startsAt': '2026-12-06T06:00:00.000Z',
        'evidenceLevel': 'model_claim',
        'confidence': 55,
      },
    },
  ];
  final counts = <String, Object?>{
    'about_me': 1,
    'diary_share': 1,
    'commitment_candidate': 1,
    if (includeSticky) 'sticky_candidate': 1,
  };
  return <String, Object?>{'items': items, 'counts': counts};
}

/// Read-only fixture connection. It serves exactly the two routes used by the
/// companion home and the proposal inbox; anything else fails loudly instead
/// of fabricating a network success.
class CaptureConnection extends HostConnection {
  CaptureConnection({required this.includeSticky})
    : super(Uri.parse('http://fixture.invalid'), 'fixture');

  final bool includeSticky;

  @override
  Future<List<Object?>> requestList(
    String method,
    String path, {
    Map<String, Object?>? body,
    Map<String, String>? query,
    bool retryAuthentication = true,
  }) async {
    expect(method, 'GET');
    if (path == Routes.ownAiAccounts) {
      return const <Object?>[
        <String, Object?>{
          'accountId': captureAiId,
          'displayName': captureAiName,
          'disabled': false,
        },
      ];
    }
    throw StateError('unexpected list $method $path');
  }

  @override
  Future<Map<String, Object?>> request(
    String method,
    String path, {
    Map<String, Object?>? body,
    Map<String, String>? query,
    bool retryAuthentication = true,
    bool allowEmptySuccess = false,
  }) async {
    expect(method, 'GET');
    if (path == '/api/v1/ai-profiles/$captureAiId/proposal-inbox') {
      return captureInboxJson(includeSticky: includeSticky);
    }
    throw StateError('unexpected request $method $path');
  }
}

/// In-memory `ClientPersistence` for the fixture account. It stores a deep
/// JSON copy so no fixture map is mutated across reads.
class CaptureMemoryPersistence implements ClientPersistence {
  Map<String, Object?>? value;

  @override
  Future<Map<String, Object?>?> read() async => value == null
      ? null
      : jsonDecode(jsonEncode(value)) as Map<String, Object?>;

  @override
  Future<void> write(Map<String, Object?> snapshot) async {
    value = jsonDecode(jsonEncode(snapshot)) as Map<String, Object?>;
  }
}

/// App-level runtime double used by the Before and After shell drivers.
///
/// It is a real `ClientRuntime` subtype so the production shell (including the
/// After-only canonical-chat banner resolution) receives the runtime path.
/// Every displayed value is synthetic and deterministic; no real host is used.
class CaptureRuntime extends ClientRuntime {
  CaptureRuntime({
    required HostConnection fixture,
    ClientPersistence? persistence,
  }) {
    connection = fixture;
    storage = persistence ?? CaptureMemoryPersistence();
  }

  @override
  bool ready = true;
  @override
  bool busy = false;
  @override
  bool onboarded = true;
  @override
  bool chatEntered = true;
  @override
  bool locked = false;
  @override
  bool online = true;
  @override
  String? error;
  @override
  String? selectedConversationId;
  @override
  List<ShellConversation> conversations = captureConversations;
  @override
  List<ShellMessage> messages = captureMessages;
  @override
  int queuedCount = 0;
  @override
  String get draft => '';
  @override
  bool aiConsentGranted = true;
  @override
  bool appLockEnabled = false;
  @override
  bool hideNotificationBody = true;
  @override
  bool autoStart = false;
  @override
  ThemeMode themeMode = ThemeMode.light;
  @override
  double fontScale = 1;
  @override
  bool reduceMotion = false;
  @override
  String? roomPreview;
  @override
  String? get connectedAccountId => captureOwnerId;
  @override
  String? get ownAiNotice => null;
  @override
  Object? get ownAiSessionContext => captureOwnerId;
  @override
  bool get ownAiLoaded => true;
  @override
  List<ShellOwnedAi> get ownAiAccounts => const <ShellOwnedAi>[
    ShellOwnedAi(
      accountId: captureAiId,
      displayName: captureAiName,
      disabled: false,
    ),
  ];
  @override
  ShellOwnAiDirectState ownAiDirectState(String aiAccountId) =>
      aiAccountId == captureAiId
      ? const ShellOwnAiDirectState(
          phase: ShellOwnAiDirectPhase.ready,
          enabled: true,
          conversationId: captureConversationId,
        )
      : const ShellOwnAiDirectState();

  @override
  Future<void> selectConversation(String id) async {
    selectedConversationId = id;
    notifyListeners();
  }

  @override
  Future<void> refreshConversations() async {}
  @override
  Future<void> loadOwnAi() async {}
  @override
  void clearError() {}
  @override
  Future<void> setThemeMode(ThemeMode value) async {
    themeMode = value;
    notifyListeners();
  }

  @override
  Future<void> setFontScale(double value) async {
    fontScale = value;
    notifyListeners();
  }

  @override
  Future<void> setReduceMotion(bool value) async {
    reduceMotion = value;
    notifyListeners();
  }

  @override
  void updateDraft(String value) {}
  @override
  Future<void> sendMessage() async {}
  @override
  Future<void> setAiConsent(bool allowed) async {
    aiConsentGranted = allowed;
    notifyListeners();
  }
}

/// Loads simhei as every text family and MaterialIcons for deterministic glyphs.
/// Both revisions use the exact same font files.
Future<void> loadCaptureFonts({
  required String cjkPath,
  required String iconPath,
}) async {
  for (final (family, path) in <(String, String)>[
    ('Roboto', cjkPath),
    ('Ahem', cjkPath),
    ('FlutterTest', cjkPath),
    ('MaterialIcons', iconPath),
  ]) {
    final bytes = File(path).readAsBytesSync();
    await (FontLoader(
      family,
    )..addFont(Future.value(ByteData.sublistView(bytes)))).load();
  }
}

void useCaptureViewport(WidgetTester tester) {
  tester.view.physicalSize = const Size(390, 844);
  tester.view.devicePixelRatio = 1;
  addTearDown(tester.view.resetPhysicalSize);
  addTearDown(tester.view.resetDevicePixelRatio);
}

/// Captures the real Flutter render tree under `RepaintBoundary` to a PNG and
/// asserts the logical size before writing. It also re-decodes the bytes once
/// to prove the file is a non-empty, non-uniform image.
Future<void> captureBoundary(
  WidgetTester tester,
  GlobalKey boundary,
  String directory,
  String fileName,
) async {
  expect(
    tester.takeException(),
    isNull,
    reason: 'no exception before $fileName',
  );
  final painter =
      boundary.currentContext!.findRenderObject()! as RenderRepaintBoundary;
  final png = await tester.runAsync(() async {
    final image = await painter.toImage();
    try {
      expect((image.width, image.height), (390, 844));
      final data = await image.toByteData(format: ui.ImageByteFormat.png);
      expect(data, isNotNull);
      return data!;
    } finally {
      image.dispose();
    }
  });
  final bytes = png!.buffer.asUint8List(png.offsetInBytes, png.lengthInBytes);
  expect(bytes.length, greaterThan(5000), reason: '$fileName looks empty');
  final decoded = await tester.runAsync(() async {
    final codec = await ui.instantiateImageCodec(bytes);
    try {
      final frame = await codec.getNextFrame();
      final data = await frame.image.toByteData(
        format: ui.ImageByteFormat.rawRgba,
      );
      try {
        expect(data, isNotNull);
        final raw = data!.buffer.asUint8List(
          data.offsetInBytes,
          data.lengthInBytes,
        );
        final first = raw.sublist(0, 4);
        var varied = false;
        for (var offset = 4; offset + 4 <= raw.length; offset += 4) {
          if (raw[offset] != first[0] ||
              raw[offset + 1] != first[1] ||
              raw[offset + 2] != first[2]) {
            varied = true;
            break;
          }
        }
        expect(varied, isTrue, reason: '$fileName is a flat/black frame');
        return true;
      } finally {
        frame.image.dispose();
      }
    } finally {
      codec.dispose();
    }
  });
  expect(decoded, isTrue);
  final directoryFile = Directory(directory)..createSync(recursive: true);
  final file = File('${directoryFile.path}/$fileName');
  file.writeAsBytesSync(bytes);
  // ignore: avoid_print
  print('CAPTURE_PNG ${file.path} ${bytes.length} bytes');
}

/// Pins the first Scrollable under [root] to its top (offset 0), the same
/// anchor for Before and After when the baseline page has no scroll extent.
Future<ScrollPosition> scrollToTop(WidgetTester tester, Finder root) async {
  final scrollable = find
      .descendant(of: root, matching: find.byType(Scrollable))
      .first;
  final position = tester.state<ScrollableState>(scrollable).position;
  position.jumpTo(0);
  await tester.pumpAndSettle();
  return position;
}

/// Scrolls the first Scrollable under [root] to its maximum extent, matching a
/// user who pulls the page up to the new entry rather than resizing it.
Future<void> scrollToEnd(WidgetTester tester, Finder root) async {
  final scrollable = find
      .descendant(of: root, matching: find.byType(Scrollable))
      .first;
  final position = tester.state<ScrollableState>(scrollable).position;
  var rounds = 0;
  while ((position.pixels - position.maxScrollExtent).abs() >= 1 &&
      rounds < 12) {
    position.jumpTo(position.maxScrollExtent);
    await tester.pumpAndSettle();
    rounds++;
  }
  expect((position.pixels - position.maxScrollExtent).abs(), lessThan(1));
}
