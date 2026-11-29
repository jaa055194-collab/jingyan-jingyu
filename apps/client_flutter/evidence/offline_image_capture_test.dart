import 'dart:convert';
import 'dart:io';
import 'dart:ui' as ui;

import 'package:client_flutter/app/runtime.dart';
import 'package:client_flutter/app/shell_app.dart';
import 'package:client_flutter/platform/native_platform.dart';
import 'package:flutter/rendering.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:jingyu_protocol/jingyu_protocol.dart';
import 'package:material_ui/material_ui.dart';

import '../test/runtime_auth_test.dart' show Fixture;

const _group = 'offline-image-group';
const _imageBytes = <int>[0x89, 0x50, 0x4e, 0x47, 0x0d, 0x0a, 0x1a, 0x0a];

/// Captures one chat after an offline image send attempt. On the baseline the
/// send is refused before it reaches the local queue; on this branch the image
/// is staged and shown as waiting for the next connection.
class _OfflineImageFixture {
  _OfflineImageFixture(this.host);
  final Fixture host;
  ClientRuntime? runtime;
  bool offline = false;
  File? picked;

  static Future<_OfflineImageFixture> create() async {
    final fixture = _OfflineImageFixture(await Fixture.create());
    final host = fixture.host;
    await File('${host.root.path}/settings.json')
        .writeAsString('{"preferences":{"theme":"light","fontScale":1}}');
    host.secure = jsonEncode(host.session());
    host.serve = fixture._serve;
    fixture.picked = File('${host.root.path}/photo.png');
    await fixture.picked!.writeAsBytes(_imageBytes);
    final messenger =
        TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
    messenger.setMockMethodCallHandler(NativePlatform.channel, (call) async {
      if (call.method == 'pickAttachment') {
        return {
          'path': fixture.picked!.path,
          'name': 'photo.png',
          'temporary': true,
        };
      }
      return switch (call.method) {
        'initialize' => <String, Object?>{},
        'getDataDirectory' => host.root.path,
        'readSession' => host.secure,
        'storeSession' => null,
        'hasPin' => false,
        'clearSession' => null,
        _ => null,
      };
    });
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
    if (offline) return host.reply(request, const {}, status: 503);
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
        return host.reply(request, {'conversations': []});
      case '/api/v1/conversations/$_group/sync':
        return host.reply(request, {'messages': [], 'hasMore': false});
    }
    return host.reply(request, const {}, status: 404);
  }

  Future<void> prepare() async {
    final first = ClientRuntime();
    await first.initialize();
    first.reconnect?.cancel();
    await first.refreshConversations();
    expect(first.authenticated, isTrue);
    await first.selectConversation(_group);
    await first.setAiConsent(true);
    offline = true;
    await first.refreshConversations();
    expect(first.online, isFalse);
    await first.attachFile('image');
    await first.sendSelectedAttachment();
    runtime = first;
  }

  Future<void> close() async {
    runtime?.dispose();
    await host.cleanup();
  }
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  HttpOverrides.global = null;

  testWidgets('capture the chat after an offline image send attempt', (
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

    final fixture = (await tester.runAsync(_OfflineImageFixture.create))!;
    try {
      await tester.runAsync(fixture.prepare);
      final boundary = GlobalKey();
      await tester.pumpWidget(
        RepaintBoundary(
          key: boundary,
          child: WhaleChatApp(model: fixture.runtime!),
        ),
      );
      await tester.pumpAndSettle(const Duration(milliseconds: 100));
      await tester.tap(find.text('Synthetic group').last);
      await tester.pump();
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
