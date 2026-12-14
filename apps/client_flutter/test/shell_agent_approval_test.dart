import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:ui' as ui;

import 'package:client_flutter/app/runtime.dart';
import 'package:client_flutter/app/shell_app.dart';
import 'package:flutter/rendering.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:jingyu_protocol/jingyu_protocol.dart';
import 'package:material_ui/material_ui.dart';

import 'runtime_auth_test.dart' show Fixture, initializeAndSettleRefresh;

const _owner = 'alice'; // Matches the synthetic session in Fixture.
const _ai = 'demo-ai-account';
const _profile = 'demo-ai-profile';
const _chat = 'demo-owner-chat';
const _friend = 'demo-friend-chat';
const _run = 'demo-run';
const _approval = 'demo-approval';
const _runsPath = '/api/v1/agent-runs';
const _preview = '周五下午讨论展览计划。';
const _capture = String.fromEnvironment('AGENT_CHAT_CAPTURE');
const _font = String.fromEnvironment('AGENT_CHAT_FONT');
const _icons = String.fromEnvironment('AGENT_CHAT_ICONS');
const _directory = '../../docs/evidence/agent-chat-approval';

// A scripted loopback host; the shell, runtime, wire client, SSE parser and
// approval UI are all production code. Every account, message and tool payload
// is invented for the test. The pending event predates chat entry (lastSeq: 3).
class _Host {
  _Host(this.fixture);

  final Fixture fixture;
  final agentRequests = <(String, String, Map<String, String>, Object?)>[];
  final events = <Map<String, Object?>>[];
  final streams = <HttpResponse>[];
  String status = 'awaiting_approval';
  bool discovered = true;
  final expiresAt = DateTime.now().toUtc().add(const Duration(minutes: 10));

  /// The client keeps a cancelled stream's socket until its HTTP client closes,
  /// so the server cannot observe a release through the open response. These
  /// counters observe what the client asks for instead.
  int listReads = 0;
  int eventsOpened = 0;

  static Future<_Host> start() async {
    final fixture = await Fixture.create();
    final host = _Host(fixture);
    fixture.secure = jsonEncode(fixture.session());
    fixture.serve = host.serve;
    host.events.addAll([
      {'type': 'run_started'},
      {
        'type': 'tool_requested',
        'toolCallId': 'demo-tool',
        'toolName': 'write_memory',
        'tier': 'write',
        'argumentsSummary': '一条新记忆',
      },
      {
        'type': 'approval_requested',
        'approvalId': _approval,
        'toolCallId': 'demo-tool',
        'toolName': 'write_memory',
        'tier': 'write',
        'argumentsSummary': '一条新记忆',
        'reason': '写入前需要本人确认',
        'expiresAt': host.expiresAt.toIso8601String(),
        'preview': _preview,
      },
    ]);
    return host;
  }

  Map<String, Object?> _summary({
    String run = _run,
    String conversation = _chat,
    String ai = _profile,
  }) => {
    'runId': run,
    'conversationId': conversation,
    'aiId': ai,
    'status': status,
    'policyRevision': 1,
    'toolsExecuted': 0,
    'createdAt': '2026-01-02T02:00:00.000Z',
    'updatedAt': '2026-01-02T02:00:01.000Z',
  };

  Future<void> _send(HttpResponse response, int index) async {
    response.write(
      'data: ${jsonEncode({'runId': _run, 'seq': index + 1, 'at': '2026-01-02T02:00:00.000Z', ...events[index]})}\n\n',
    );
    await response.flush();
  }

  int _inFlight = 0;

  Future<void> serve(HttpRequest request) async {
    _inFlight++;
    try {
      await _serve(request);
    } finally {
      _inFlight--;
    }
  }

  /// Ends every open event stream from the server side. A client that closes
  /// its HTTP client while a response is still streaming reports that
  /// cancellation as a test failure, which would hide what the scenario
  /// actually asserted.
  Future<void> endStreams() async {
    for (final response in streams.toList()) {
      try {
        await response.close();
      } on Object {
        streams.remove(response);
      }
    }
  }

  Future<void> close() async {
    await endStreams();
    // The runtime's final background reads must finish before the loopback
    // socket is force-closed; otherwise the test reports their cancellation.
    final deadline = DateTime.now().add(const Duration(seconds: 3));
    while (_inFlight > 0 && DateTime.now().isBefore(deadline)) {
      await Future<void>.delayed(const Duration(milliseconds: 20));
    }
    try {
      await fixture.cleanup();
    } on Object {
      // A temp-directory unlink can still race the closing HTTP client on
      // Windows; the server and session handler are already released.
    }
  }

  Future<void> _serve(HttpRequest request) async {
    final text = await utf8.decoder.bind(request).join();
    final uri = request.uri;
    final path = uri.path;
    final body = text.isEmpty ? null : jsonDecode(text);
    Future<void> reply(Object? value, {int status = 200}) async {
      request.response.statusCode = status;
      request.response.headers.contentType = ContentType.json;
      request.response.write(jsonEncode(value));
      await request.response.close();
    }

    if (path.startsWith(_runsPath)) {
      agentRequests.add((request.method, path, uri.queryParameters, body));
      if (request.headers.value(HttpHeaders.authorizationHeader) !=
          'Bearer old-access') {
        return reply({'error': 'unauthenticated'}, status: 401);
      }
      switch ((request.method, path)) {
        case ('GET', _runsPath):
          listReads++;
          return reply({
            'runs': [
              // Newer history from a different chat must never be opened here.
              _summary(run: 'other-run', conversation: 'other-chat'),
              if (discovered) _summary(),
            ],
          });
        case ('GET', '$_runsPath/$_run'):
          return reply({
            'runId': _run,
            'status': status,
            'lastSeq': events.length,
          });
        case ('GET', '$_runsPath/$_run/events'):
          eventsOpened++;
          final after = int.parse(uri.queryParameters['after']!);
          final response = request.response;
          response.headers.contentType = ContentType(
            'text',
            'event-stream',
            charset: 'utf-8',
          );
          response.bufferOutput = false;
          response.write(': fixture\n\n');
          await response.flush();
          for (var i = after; i < events.length; i++) {
            await _send(response, i);
          }
          streams.add(response);
          unawaited(
            response.done.then<void>(
              (_) {
                streams.remove(response);
              },
              onError: (_) {
                streams.remove(response);
              },
            ),
          );
          return;
        case ('POST', '$_runsPath/$_run/approvals/$_approval'):
          final decision = (body as Map)['decision'];
          if (status != 'awaiting_approval' ||
              (decision != 'once' && decision != 'deny')) {
            return reply({'error': 'conflict'}, status: 409);
          }
          events.add({
            'type': 'approval_resolved',
            'approvalId': _approval,
            'decision': decision,
          });
          status = 'running';
          for (final response in streams.toList()) {
            try {
              await _send(response, events.length - 1);
            } on Object {
              streams.remove(response);
            }
          }
          return reply({'approvalId': _approval, 'decision': decision});
        default:
          return reply({'error': 'not_found'}, status: 404);
      }
    }
    if (path == Routes.hostInfo) {
      return reply({'error': 'forbidden'}, status: 403);
    }
    if (path == Routes.conversations) return reply({'conversations': []});
    if (path == Routes.directConversations) {
      return reply({
        'conversations': [
          for (final (id, peer) in [(_chat, _ai), (_friend, 'demo-friend')])
            {
              'id': id,
              'kind': 'direct',
              'accountLow': _owner,
              'accountHigh': peer,
              'createdAt': '2026-01-02T02:00:00.000Z',
            },
        ],
      });
    }
    if (path == Routes.friends) {
      return reply([
        {'accountId': 'demo-friend', 'displayName': '示例好友', 'state': 'friends'},
      ]);
    }
    if (path == Routes.ownAiAccounts) {
      return reply([
        {'accountId': _ai, 'displayName': '小鲸', 'disabled': false},
      ]);
    }
    if (path == Routes.aiProfileRegister) {
      return reply({
        'profileId': _profile,
        'accountId': _ai,
        'ownerAccountId': _owner,
      });
    }
    if (path == '/api/v1/ai-profiles/$_profile/persona') {
      return reply({
        'aiId': _profile,
        'version': 1,
        'locked': false,
        'layers': {
          'p0': {'name': '小鲸', 'role': '朋友'},
        },
      });
    }
    if (path.endsWith('/direct-conversation')) {
      return reply({
        'scope': 'ownerTextOnly',
        'aiProfileId': _profile,
        'aiAccountId': _ai,
        'conversationId': _chat,
        'revision': 1,
        'enabled': true,
      });
    }
    if (path.endsWith('/sync')) {
      return reply({
        'messages': [
          if (path.contains(_chat))
            for (final (seq, sender, text) in [
              (1, _ai, '你好，今天有什么想记下的？'),
              (2, _owner, '帮我记一下周五的展览讨论。'),
            ])
              if (seq > int.parse(uri.queryParameters['afterSeq'] ?? '0'))
                {
                  'conversationId': _chat,
                  'messageId': 'demo-message-$seq',
                  'seq': seq,
                  'senderId': sender,
                  'kind': 'text',
                  'body': {'text': text},
                  'sentAt': '2026-01-02T02:0$seq:00.000Z',
                },
        ],
        'hasMore': false,
      });
    }
    if (path.endsWith('/ack')) return reply({});
    return reply({'error': 'not_found'}, status: 404);
  }
}

Finder get _timeline => find.byKey(const Key('agent-run-timeline'));
Finder _decision(String decision) =>
    find.byKey(Key('agent-approval-$decision-$_approval'));

Future<void> _until(
  WidgetTester tester,
  bool Function() ready, {
  Duration timeout = const Duration(seconds: 3),
}) async {
  final timer = Stopwatch()..start();
  do {
    await tester.pump();
    if (ready()) return;
    await Future<void>.delayed(const Duration(milliseconds: 20));
  } while (timer.elapsed < timeout);
  await tester.pump();
}

Future<void> _withShell(
  WidgetTester tester,
  Size viewport,
  Future<void> Function(_Host, ClientRuntime, GlobalKey) exercise,
) async {
  tester.view.physicalSize = viewport;
  tester.view.devicePixelRatio = 1;
  addTearDown(tester.view.resetPhysicalSize);
  addTearDown(tester.view.resetDevicePixelRatio);
  // Run the loopback server, file I/O, and widget interaction in the same
  // real-time zone. Teardown unmounts the shell before closing the transport.
  await tester.runAsync(() async {
    final host = await _Host.start();
    final runtime = ClientRuntime();
    try {
      await initializeAndSettleRefresh(runtime);
      runtime.reconnect?.cancel();
      await runtime.loadOwnAi();
      await runtime.refreshConversations();
      expect(runtime.stickyAiForConversation(_chat), _ai);
      final boundary = GlobalKey();
      await tester.pumpWidget(
        RepaintBoundary(
          key: boundary,
          child: WhaleChatApp(model: runtime),
        ),
      );
      await tester.pumpAndSettle();
      await exercise(host, runtime, boundary);
      expect(tester.takeException(), isNull);
    } finally {
      await tester.pumpWidget(const SizedBox.shrink());
      // Release the run attachment exactly as a hidden chat does, so its event
      // stream is closed before the transport and the loopback host go away.
      runtime.agentRunFor('', active: false);
      await tester.pump();
      await host.endStreams();
      await Future<void>.delayed(const Duration(milliseconds: 150));
      runtime.dispose();
      await host.close();
    }
  });
}

Future<void> _open(WidgetTester tester, String name) async {
  await tester.tap(find.text(name).first);
  await _until(
    tester,
    () => find.byKey(const Key('chat-title')).evaluate().isNotEmpty,
  );
  // A pending approval starts a one-second visible-TTL ticker, so settling
  // without a bound can wait forever once the run panel has attached.
  await tester.pump(const Duration(milliseconds: 16));
}

Future<void> _loadFonts() async {
  Future<void> load(String family, String path) async {
    final bytes = File(path).readAsBytesSync();
    await (FontLoader(
      family,
    )..addFont(Future.value(ByteData.sublistView(bytes)))).load();
  }

  for (final family in ['Ahem', 'Roboto']) {
    await load(family, _font);
  }
  await load('MaterialIcons', _icons);
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  HttpOverrides.global = null; // Only the ephemeral loopback fixture is used.
  const layouts = {'narrow': Size(390, 844), 'wide': Size(1280, 900)};

  if (_capture.isNotEmpty) {
    setUpAll(_loadFonts);
    for (final (name, viewport) in layouts.entries.map(
      (e) => (e.key, e.value),
    )) {
      testWidgets('capture $_capture $name production shell', (tester) async {
        await _withShell(tester, viewport, (host, runtime, boundary) async {
          await _open(tester, '小鲸');
          expect(runtime.selectedConversationId, _chat);
          expect(find.text('帮我记一下周五的展览讨论。'), findsOneWidget);
          if (_capture == 'after') {
            await _until(tester, () => _decision('once').evaluate().isNotEmpty);
            // The approval card sits below the fold of the run panel; the
            // captured frame must show the controls the owner has to press.
            await tester.ensureVisible(_decision('once'));
            await tester.pump();
            expect(_decision('once').hitTestable(), findsOneWidget);
            expect(_decision('deny').hitTestable(), findsOneWidget);
          } else {
            expect(_capture, 'before');
            expect(_timeline, findsNothing);
          }
          // The pending approval's one-second TTL ticker keeps scheduling
          // frames, so an unbounded settle would never finish this capture.
          await tester.pump(const Duration(milliseconds: 16));
          final render =
              boundary.currentContext!.findRenderObject()!
                  as RenderRepaintBoundary;
          final image = await render.toImage();
          try {
            expect(
              (image.width, image.height),
              (viewport.width, viewport.height),
            );
            final png = (await image.toByteData(
              format: ui.ImageByteFormat.png,
            ))!;
            final file = File('$_directory/$_capture-$name.png');
            file.parent.createSync(recursive: true);
            file.writeAsBytesSync(
              png.buffer.asUint8List(png.offsetInBytes, png.lengthInBytes),
            );
          } finally {
            image.dispose();
          }
        });
      });
    }
    return;
  }

  for (final (layout, decision) in [('narrow', 'once'), ('wide', 'deny')]) {
    testWidgets(
      '$layout shell lets the owner submit $decision for an already-pending run',
      (tester) async {
        await _withShell(tester, layouts[layout]!, (host, runtime, _) async {
          await _open(tester, '小鲸');
          expect(runtime.selectedConversationId, _chat);
          await _until(tester, () => _decision(decision).evaluate().isNotEmpty);
          expect(_timeline, findsOneWidget);
          expect(find.text(_preview), findsOneWidget);
          expect(_decision('always'), findsNothing);
          await tester.ensureVisible(_decision(decision));
          await tester.pumpAndSettle();
          await tester.tap(_decision(decision));
          final resolution = decision == 'once' ? '已处理：允许一次' : '已处理：拒绝';
          await _until(
            tester,
            () => find.text(resolution).evaluate().isNotEmpty,
          );
          final posts = host.agentRequests.where((r) => r.$1 == 'POST').toList();
          expect(posts, hasLength(1));
          expect(posts.single.$2, '$_runsPath/$_run/approvals/$_approval');
          expect(posts.single.$3, isEmpty);
          expect(posts.single.$4, {'decision': decision});
          expect(find.text(resolution), findsOneWidget);
          expect(_decision(decision), findsNothing);
        });
      },
    );
  }

  testWidgets('friend and group chats never open the owner Agent surface', (
    tester,
  ) async {
    await _withShell(tester, layouts['wide']!, (host, runtime, _) async {
      await _open(tester, '示例好友');
      expect(runtime.selectedConversationId, _friend);
      expect(_timeline, findsNothing);
      expect(
        host.agentRequests,
        isEmpty,
        reason: 'a friend conversation must not list or attach the owner run',
      );

      await tester.tap(find.text('小鲸').first);
      await tester.pumpAndSettle();
      expect(runtime.selectedConversationId, _chat);
      await _until(tester, () => _timeline.evaluate().isNotEmpty);
      expect(_timeline, findsOneWidget);
    });
  });

  testWidgets(
    'leaving the private chat releases the run and reattaches on return',
    (tester) async {
      await _withShell(tester, layouts['wide']!, (host, runtime, _) async {
        await _open(tester, '小鲸');
        await _until(tester, () => host.eventsOpened == 1);
        await _until(tester, () => _decision('once').evaluate().isNotEmpty);
        expect(_timeline, findsOneWidget);
        expect(_decision('once'), findsOneWidget);

        await tester.tap(find.text('示例好友').first);
        await tester.pumpAndSettle();
        expect(runtime.selectedConversationId, _friend);
        expect(_timeline, findsNothing);
        final readsWhileHidden = host.listReads;
        // Discovery ticks every 5 s. Staying longer than one tick on a chat the
        // owner does not own must neither read the run history again nor open a
        // second event stream: the attachment was released with the surface.
        await Future<void>.delayed(const Duration(seconds: 6));
        expect(host.listReads, readsWhileHidden);
        expect(host.eventsOpened, 1);

        await tester.tap(find.text('小鲸').first);
        await tester.pumpAndSettle();
        expect(runtime.selectedConversationId, _chat);
        await _until(tester, () => host.eventsOpened == 2);
        await _until(tester, () => _decision('once').evaluate().isNotEmpty);
        expect(_timeline, findsOneWidget);
        expect(_decision('once'), findsOneWidget);
      });
    },
  );
}
