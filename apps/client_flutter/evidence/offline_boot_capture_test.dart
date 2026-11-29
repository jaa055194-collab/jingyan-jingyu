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

import '../test/runtime_auth_test.dart' show Fixture;

const _group = 'offline-group';
const _direct = 'offline-direct';

/// Headless capture of the real app runtime against a synthetic loopback host.
///
/// The same driver is copied into the baseline checkout (where the runtime does
/// not cache the conversation list) and into this branch. Both runs use the same
/// synthetic host, device snapshot, viewport and theme. The only difference is
/// the application source under test.
class _OfflineBootFixture {
  _OfflineBootFixture(this.host);
  final Fixture host;
  ClientRuntime? runtime;
  bool offline = false;
  final rows = <String, List<Map<String, Object?>>>{
    _group: [
      {
        'conversationId': _group,
        'seq': 1,
        'messageId': '$_group-1',
        'senderId': 'friend',
        'kind': 'text',
        'body': const {'text': 'Synthetic offline message'},
        'sentAt': '2026-11-21T00:00:00Z',
      },
    ],
    _direct: const [],
  };

  static Future<_OfflineBootFixture> create() async {
    final fixture = _OfflineBootFixture(await Fixture.create());
    final host = fixture.host;
    await File('${host.root.path}/settings.json')
        .writeAsString('{"preferences":{"theme":"light","fontScale":1}}');
    host.secure = jsonEncode(host.session());
    host.serve = fixture._serve;
    return fixture;
  }

  Future<void> _serve(HttpRequest request) async {
    if (request.method == 'POST') {
      final body = jsonDecode(await utf8.decoder.bind(request).join());
      if (request.uri.path.endsWith('/ack')) {
        final seq = (body as Map)['seq'];
        return host.reply(request, {'acknowledgedSeq': seq is int ? seq : 0});
      }
      return host.reply(request, const {}, status: 400);
    }
    await request.drain<void>();
    if (offline) {
      return host.reply(request, const {}, status: 503);
    }
    switch (request.uri.path) {
      case Routes.hostInfo:
        return host.reply(request, {'isHostMachine': false});
      case Routes.conversations:
        return host.reply(request, {
          'conversations': [
            {
              'id': _group,
              'name': 'Synthetic group',
              'ownerAccountId': 'alice',
            },
          ],
        });
      case Routes.directConversations:
        return host.reply(request, {
          'conversations': [
            {'id': _direct, 'name': ''},
          ],
        });
    }
    for (final entry in rows.entries) {
      if (request.uri.path == '/api/v1/conversations/${entry.key}/sync') {
        final after = int.parse(request.uri.queryParameters['afterSeq']!);
        return host.reply(request, {
          'messages': [
            for (final row in entry.value)
              if ((row['seq']! as int) > after) row,
          ],
          'hasMore': false,
        });
      }
    }
    return host.reply(request, const {}, status: 404);
  }

  /// Opens the account online once so the device snapshot gets the real
  /// conversation rows and message history, then reopens the same snapshot
  /// while the host answers 503.
  Future<void> prepareOffline() async {
    final first = ClientRuntime();
    await first.initialize();
    first.reconnect?.cancel();
    await first.refreshConversations();
    expect(first.authenticated, isTrue);
    expect(first.online, isTrue);
    expect(first.conversations, isNotEmpty);
    first.dispose();

    offline = true;
    final second = ClientRuntime();
    await second.initialize();
    second.reconnect?.cancel();
    await second.refreshConversations();
    expect(second.authenticated, isTrue);
    expect(second.online, isFalse);
    runtime = second;
  }

  Future<void> close() async {
    runtime?.dispose();
    await host.cleanup();
  }
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  HttpOverrides.global = null;

  testWidgets('capture the Android launch state while the host is offline', (
    tester,
  ) async {
    const output = String.fromEnvironment('CAPTURE_PATH');
    const cjk = String.fromEnvironment('CAPTURE_CJK_FONT');
    const icons = String.fromEnvironment('CAPTURE_ICON_FONT');
    expect(output, isNotEmpty);
    for (final (family, path) in [
      ('Ahem', cjk),
      ('Roboto', cjk),
      ('MaterialIcons', icons),
    ]) {
      await (FontLoader(family)..addFont(
            Future.value(ByteData.sublistView(File(path).readAsBytesSync())),
          ))
          .load();
    }
    tester.view.physicalSize = const Size(412, 915);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);

    final fixture = (await tester.runAsync(_OfflineBootFixture.create))!;
    try {
      await tester.runAsync(fixture.prepareOffline);
      final boundary = GlobalKey();
      await tester.pumpWidget(
        RepaintBoundary(
          key: boundary,
          child: WhaleChatApp(model: fixture.runtime!),
        ),
      );
      await tester.pumpAndSettle(const Duration(milliseconds: 100));
      expect(tester.takeException(), isNull);
      final painter =
          boundary.currentContext!.findRenderObject()! as RenderRepaintBoundary;
      final bytes = await tester.runAsync(() async {
        final image = await painter.toImage();
        try {
          expect((image.width, image.height), (412, 915));
          return await image.toByteData(format: ui.ImageByteFormat.png);
        } finally {
          image.dispose();
        }
      });
      File(output).writeAsBytesSync(
        bytes!.buffer.asUint8List(bytes.offsetInBytes, bytes.lengthInBytes),
      );
    } finally {
      await tester.pumpWidget(const SizedBox.shrink());
      await tester.runAsync(fixture.close);
    }
  });
}
