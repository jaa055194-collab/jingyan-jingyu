import 'dart:convert';
import 'dart:io';

import 'package:client_flutter/app/runtime.dart';
import 'package:flutter/services.dart';
import 'package:flutter/widgets.dart' show AppLifecycleState;
import 'package:flutter_test/flutter_test.dart';
import 'package:jingyu_protocol/jingyu_protocol.dart';

/// R3/N2 runtime wiring: push channel port, neutral snapshot publishing,
/// four-timepoint receipts (hint / received / displayed), offline queue,
/// account isolation and WorkManager compensation hand-off.
const _direct = 'direct-ai';
const _other = 'group-second';
const _platform = 'jingyu/platform';
const _push = 'jingyu/push';
const _platformChannel = MethodChannel(_platform);
const _pushChannel = MethodChannel(_push);

const _aliceToken = 'access-alice';
const _bobToken = 'access-bob';
const _fcmToken1 = 'fcm-token-one-1111';
const _fcmToken2 = 'fcm-token-two-2222';

Future<void> _sendHint(String ref, {Map<String, Object?>? extra}) async {
  final data = const StandardMethodCodec().encodeMethodCall(
    MethodCall('hint', {'v': '1', 'kind': 'sync', 'ref': ref, ...?extra}),
  );
  await TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
      .handlePlatformMessage(_push, data, (_) {});
}

Future<void> _waitFor(
  bool Function() condition, {
  String? reason,
  Duration timeout = const Duration(seconds: 10),
}) async {
  final deadline = DateTime.now().add(timeout);
  while (!condition()) {
    if (DateTime.now().isAfter(deadline)) {
      fail('Timed out waiting${reason == null ? '' : ' for $reason'}');
    }
    await Future<void>.delayed(const Duration(milliseconds: 10));
  }
}

Map<String, Object?> _textRow({
  required int seq,
  required String text,
  String conversationId = _direct,
  String sender = 'ai-1',
  String source = 's2',
  int revision = 0,
}) => {
  'conversationId': conversationId,
  'messageId': '$conversationId-$seq',
  'seq': seq,
  'senderId': sender,
  'kind': 'text',
  'body': {'text': text, 'source': source},
  'sentAt': '2026-12-21T00:00:00Z',
  if (revision > 0) 'revision': revision,
};

Map<String, Object?> _timeline({
  required String ref,
  required String account,
  required String conversationId,
  required int seq,
  String messageId = '',
}) => {
  // Host-side only: the fake server checks ownership and strips this before
  // replying; it is not part of the delivery timeline wire shape.
  'account': account,
  'deliveryId': ref,
  'intentKey': 'msg:$account:$conversationId:$seq',
  'revision': 0,
  'channel': 'normal',
  'operation': 'message',
  'provider': 'fcm',
  'state': 'accepted',
  'conversationId': conversationId,
  'messageId': messageId.isEmpty ? '$conversationId-$seq' : messageId,
  'seq': seq,
  'attempts': 1,
  'acceptedAt': '2026-12-21T00:00:00.000Z',
  'hintReceivedAt': null,
  'receivedAt': null,
  'displayedAt': null,
  'readAt': null,
  'cancelledAt': null,
  'createdAt': '2026-12-21T00:00:00.000Z',
  'updatedAt': '2026-12-21T00:00:00.000Z',
};

class _Host {
  _Host(this.root, this.server);

  final Directory root;
  final HttpServer server;
  final platformCalls = <MethodCall>[];
  final pushCalls = <MethodCall>[];
  final pushPublishes = <Map<String, Object?>>[];
  int pushCleared = 0;

  final rows = <Map<String, Object?>>[];
  final revisions = <Map<String, Object?>>[];
  final _sockets = <WebSocket>[];
  final syncRequests = <(String, int, int)>[];
  final putBindings = <Map<String, Object?>>[];
  final deleteBindings = <(String, Map<String, Object?>)>[];
  final bindingGenerations = <String, int>{};
  final receiptPosts = <List<Map<String, Object?>>>[];
  final receiptFacts = <String, Map<String, Object?>>{};
  final deliveries = <String, Map<String, Object?>>{};
  final deliveryRequests = <String>[];

  /// Pending native worker state (simulated `PushReceiptStore`/hint store).
  final nativePendingReceipts = <Map<String, Object?>>[];
  final nativePendingHints = <Map<String, Object?>>[];
  bool nativeNeedsSync = false;

  String? secure;
  String currentAccount = 'alice';
  bool notificationPermission = true;
  bool verifiedUnsupported = false;
  String verifiedStatus = 'posted';
  bool legacyShowResult = true;
  bool channelAvailable = false;
  String channelToken = _fcmToken1;
  bool syncUnavailable = false;
  bool receiptsUnavailable = false;
  int pageSize = 0;
  bool _closed = false;

  static Future<_Host> start({
    bool notificationPermission = true,
    bool channelAvailable = false,
  }) async {
    final root = await Directory.systemTemp.createTemp('notify-n2-');
    final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    final host = _Host(root, server)
      ..notificationPermission = notificationPermission
      ..channelAvailable = channelAvailable;
    final origin = 'http://127.0.0.1:${server.port}';
    host.secure = jsonEncode({
      'host': origin,
      'accountId': 'alice',
      'deviceId': 'phone',
      'accessToken': _aliceToken,
      'refreshToken': 'refresh-alice',
      'onboarded': true,
    });
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(_platformChannel, (call) async {
      host.platformCalls.add(call);
      switch (call.method) {
        case 'initialize':
          return <String, Object?>{
            'platform': 'android',
            'notificationPermission': host.notificationPermission,
            'notificationConversationId': null,
          };
        case 'getDataDirectory':
          return root.path;
        case 'getAppVersion':
          return <String, Object?>{'versionName': '1.2.3', 'versionCode': 7};
        case 'readSession':
          return host.secure;
        case 'hasPin':
          return false;
        case 'storeSession':
          host.secure = (call.arguments as Map)['json'] as String;
          return null;
        case 'clearSession':
          host.secure = null;
          return null;
        case 'setForegroundService':
          return true;
        case 'showMessageNotificationVerified':
          if (host.verifiedUnsupported) return null;
          final args = (call.arguments as Map).cast<String, Object?>();
          return <String, Object?>{
            'status': host.verifiedStatus,
            'conversationId': args['conversationId'],
            'intentKey': args['intentKey'],
            'revision': args['revision'],
          };
        case 'showMessageNotification':
          return host.legacyShowResult;
        case 'cancelMessageNotifications':
          return null;
        case 'listActiveMessageNotifications':
          return <String>[];
        default:
          return null;
      }
    });
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(_pushChannel, (call) async {
      host.pushCalls.add(call);
      switch (call.method) {
        case 'channelState':
        case 'refreshToken':
          return host.channelAvailable
              ? <String, Object?>{
                  'available': true,
                  'provider': 'fcm',
                  'token': host.channelToken,
                  'reason': 'available',
                }
              : <String, Object?>{
                  'available': false,
                  'provider': null,
                  'token': null,
                  'reason': 'vendor_sdk_not_integrated',
                };
        case 'publish':
          final decoded =
              jsonDecode(jsonEncode(call.arguments)) as Map<String, Object?>;
          host.pushPublishes.add(decoded);
          return true;
        case 'clear':
          host.pushCleared++;
          host.nativePendingReceipts.clear();
          host.nativePendingHints.clear();
          host.nativeNeedsSync = false;
          return null;
        case 'consumePending':
          final accountId =
              ((call.arguments as Map)['accountId'] as String?) ?? '';
          final receipts = [
            for (final item in host.nativePendingReceipts)
              if (item['accountId'] == accountId)
                Map<String, Object?>.of(item)..remove('accountId'),
          ];
          final hints = [
            for (final item in host.nativePendingHints)
              if (item['accountId'] == accountId)
                {'ref': item['ref'], 'hintReceivedAt': item['hintReceivedAt']},
          ];
          final needsSync = host.nativeNeedsSync;
          host.nativePendingReceipts.clear();
          host.nativePendingHints.clear();
          host.nativeNeedsSync = false;
          return <String, Object?>{
            'receipts': receipts,
            'hints': hints,
            'needsSync': needsSync,
          };
        default:
          return null;
      }
    });
    server.listen(host._serve);
    return host;
  }

  String get origin => 'http://127.0.0.1:${server.port}';

  Future<ClientRuntime> open({bool paused = false}) async {
    final runtime = ClientRuntime();
    await runtime.initialize();
    if (paused) {
      runtime.didChangeAppLifecycleState(AppLifecycleState.paused);
    }
    runtime.reconnect?.cancel();
    await runtime.refreshConversations();
    expect(runtime.authenticated, isTrue);
    return runtime;
  }

  List<MethodCall> callsOf(String method) =>
      platformCalls.where((call) => call.method == method).toList();

  List<Map<String, Object?>> factsOf(String kind) => [
    for (final fact in receiptFacts.values)
      if (fact['kind'] == kind) fact,
  ];

  File get queueFile =>
      File('${root.path}${Platform.pathSeparator}push_receipts.json');

  List<Map<String, Object?>> get queueFacts {
    if (!queueFile.existsSync()) return const [];
    try {
      // The ledger writes the file asynchronously; a poll may observe a
      // truncated in-progress write, which simply means "not ready yet".
      final raw = queueFile.readAsStringSync();
      if (raw.isEmpty) return const [];
      final decoded = jsonDecode(raw) as Map<String, Object?>;
      return [
        for (final entry in (decoded['receipts'] as List? ?? const []))
          ((entry as Map)['fact'] as Map).cast<String, Object?>(),
      ];
    } on Object {
      return const [];
    }
  }

  Map<String, Object?> lastBindings() {
    for (final publish in pushPublishes.reversed) {
      final binding = publish['binding'];
      if (binding is Map) return binding.cast<String, Object?>();
    }
    return const {};
  }

  Map<String, Object?>? lastPublishFor(String account) {
    for (final publish in pushPublishes.reversed) {
      final snapshot = publish['snapshot'] as Map?;
      if (snapshot != null && snapshot['accountId'] == account) {
        return publish;
      }
    }
    return null;
  }

  void appendText({
    required int seq,
    String text = 'hello',
    String conversationId = _direct,
    String sender = 'ai-1',
    String source = 's2',
  }) {
    rows.add(
      _textRow(
        seq: seq,
        text: text,
        conversationId: conversationId,
        sender: sender,
        source: source,
      ),
    );
  }

  void sendStreamEvent(Map<String, Object?> row) {
    final raw = jsonEncode({
      'v': protocolVersion,
      'type': 'message.event',
      'id': 'event-${row['conversationId']}-${row['seq']}',
      'at': '2026-12-21T00:00:00.000Z',
      'payload': row,
    });
    for (final socket in _sockets) {
      socket.add(raw);
    }
  }

  Future<void> close() async {
    if (_closed) return;
    _closed = true;
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(_platformChannel, null);
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(_pushChannel, null);
    for (final socket in _sockets) {
      await socket.close();
    }
    _sockets.clear();
    await server.close(force: true);
    // Windows may still hold an in-flight durable write; retry shortly and
    // never fail a test on temp-directory cleanup.
    for (var attempt = 0; attempt < 20; attempt++) {
      try {
        if (await root.exists()) await root.delete(recursive: true);
        return;
      } on FileSystemException {
        await Future<void>.delayed(const Duration(milliseconds: 100));
      }
    }
  }

  String accountFor(HttpRequest request) {
    final header = request.headers.value(HttpHeaders.authorizationHeader);
    if (header == 'Bearer $_aliceToken') return 'alice';
    if (header == 'Bearer $_bobToken') return 'bob';
    return '';
  }

  Future<void> _serve(HttpRequest request) async {
    if (WebSocketTransformer.isUpgradeRequest(request) &&
        request.uri.path == Routes.stream) {
      final socket = await WebSocketTransformer.upgrade(request);
      _sockets.add(socket);
      socket.listen((raw) {
        if (raw is! String) return;
        final Map<String, Object?> frame;
        try {
          frame = Map<String, Object?>.from(jsonDecode(raw) as Map);
        } on Object {
          return;
        }
        if (frame['type'] == 'hello') {
          socket.add(
            encodeFrame(
              ReadyFrame(
                id: frame['id'] as String,
                at: DateTime.utc(2026, 12, 21),
                serverTime: DateTime.utc(2026, 12, 21),
                hostVersion: 'test',
              ),
            ),
          );
        }
      });
      return;
    }
    final text = await utf8.decoder.bind(request).join();
    final Map<String, Object?> body;
    try {
      body = text.isEmpty
          ? const <String, Object?>{}
          : Map<String, Object?>.from(jsonDecode(text) as Map);
    } on Object {
      return _reply(request, {'error': 'invalid_argument'}, status: 400);
    }
    final path = request.uri.path;
    final method = request.method;

    // Auth login for in-runtime account switch tests.
    if (method == 'POST' && path == Routes.authLogin) {
      final account = (body['accountId'] as String?) ?? 'alice';
      return _reply(request, {
        'deviceId': 'phone',
        'accessToken': account == 'bob' ? _bobToken : _aliceToken,
        'refreshToken': 'refresh-$account',
      });
    }
    if (method == 'GET' && path == Routes.hostInfo) {
      return _reply(request, {'error': 'forbidden'}, status: 403);
    }

    final account = accountFor(request);
    if (account.isEmpty) {
      return _reply(request, {'error': 'unauthenticated'}, status: 401);
    }

    // -- push routes ---------------------------------------------------------
    if (path == Routes.pushDeviceCurrent && method == 'PUT') {
      final token = body['token'];
      final provider = body['provider'];
      if (token is! String ||
          token.isEmpty ||
          provider is! String ||
          !const {'fcm', 'huawei', 'xiaomi', 'oppo', 'vivo', 'honor'}
              .contains(provider)) {
        return _reply(request, {'error': 'invalid_argument'}, status: 400);
      }
      putBindings.add({...body, 'account': account});
      final generation = (bindingGenerations[account] ?? 0) + 1;
      bindingGenerations[account] = generation;
      return _reply(request, {
        'binding': {
          'accountId': account,
          'deviceId': 'phone',
          'provider': provider,
          'generation': generation,
          'state': 'active',
          'platform': 'android',
          'appVersion': body['appVersion'] ?? '',
          'registeredAt': '2026-12-21T00:00:00.000Z',
          'updatedAt': '2026-12-21T00:00:00.000Z',
        },
      });
    }
    if (path == Routes.pushDeviceCurrent && method == 'DELETE') {
      deleteBindings.add((account, body));
      bindingGenerations.remove(account);
      return _reply(request, {
        'binding': {
          'accountId': account,
          'deviceId': 'phone',
          'provider': 'fcm',
          'generation': 0,
          'state': 'unregistered',
          'invalidatedAt': '2026-12-21T00:10:00.000Z',
        },
      });
    }
    if (path == Routes.pushReceipts && method == 'POST') {
      final rawReceipts = body['receipts'];
      if (rawReceipts is! List ||
          rawReceipts.isEmpty ||
          rawReceipts.length > 50 ||
          rawReceipts.any((item) => item is! Map)) {
        return _reply(request, {'error': 'invalid_argument'}, status: 400);
      }
      final receipts = [
        for (final item in rawReceipts) (item as Map).cast<String, Object?>(),
      ];
      receiptPosts.add(receipts);
      if (receiptsUnavailable) {
        return _reply(request, {'error': 'unavailable'}, status: 503);
      }
      final results = <Map<String, Object?>>[];
      for (var i = 0; i < receipts.length; i++) {
        final receipt = receipts[i];
        final key = receipt['deliveryId'] != null
            ? '${receipt['kind']}|${receipt['deliveryId']}'
            : '${receipt['kind']}|${receipt['intentKey']}';
        final duplicate = receiptFacts.containsKey(key);
        if (!duplicate) receiptFacts[key] = receipt;
        results.add({
          'index': i,
          'status': duplicate ? 'duplicate' : 'recorded',
          'deliveryId': receipt['deliveryId'],
          'kind': receipt['kind'],
          'state': receipt['kind'] == 'hint' ? 'accepted' : 'received',
        });
      }
      return _reply(request, {'results': results});
    }
    if (path.startsWith('/api/v1/push/deliveries/') && method == 'GET') {
      final ref = Uri.decodeComponent(path.split('/').last);
      deliveryRequests.add(ref);
      final delivery = deliveries[ref];
      if (delivery == null || delivery['account'] != account) {
        return _reply(request, {'error': 'not_found'}, status: 404);
      }
      return _reply(request, {
        ...delivery,
      }..remove('account'));
    }

    if (syncUnavailable) {
      return _reply(request, {'error': 'unavailable'}, status: 503);
    }

    // -- shell routes --------------------------------------------------------
    switch ((method, path)) {
      case ('GET', Routes.conversations):
        return _reply(request, {
          'conversations': [
            {'id': _direct, 'name': '私聊'},
            {'id': _other, 'name': '另一个会话'},
          ],
        });
      case ('GET', Routes.directConversations):
        return _reply(request, {
          'conversations': [
            {'id': _direct, 'accountLow': 'ai-1', 'accountHigh': account},
          ],
        });
      case ('GET', '/api/v1/conversations/$_direct/sync'):
      case ('GET', '/api/v1/conversations/$_other/sync'):
        final conversationId = request.uri.pathSegments[3];
        final after = int.parse(request.uri.queryParameters['afterSeq'] ?? '0');
        final afterRevision = int.parse(
          request.uri.queryParameters['afterRevision'] ?? '0',
        );
        syncRequests.add((conversationId, after, afterRevision));
        final pending = [
          for (final row in rows)
            if (row['conversationId'] == conversationId &&
                (row['seq']! as int) > after)
              row,
        ]..sort((a, b) => (a['seq']! as int).compareTo(b['seq']! as int));
        final pageRows = pageSize > 0
            ? pending.take(pageSize).toList()
            : pending;
        final more = pageRows.length < pending.length;
        final lastSeq = pageRows.isEmpty
            ? after
            : pageRows.last['seq']! as int;
        final pendingRevisions = [
          for (final row in revisions)
            if (row['conversationId'] == conversationId &&
                ((row['revision'] as int?) ?? 0) > afterRevision)
              row,
        ]..sort(
            (a, b) => (a['revision']! as int).compareTo(b['revision']! as int),
          );
        return _reply(request, {
          'messages': pageRows,
          'hasMore': more,
          'nextAfterSeq': lastSeq,
          if (!more) 'revisions': pendingRevisions,
        });
      case ('POST', '/api/v1/conversations/$_direct/ack'):
      case ('POST', '/api/v1/conversations/$_other/ack'):
        return _reply(request, {});
      default:
        return _reply(request, {'error': 'not_found'}, status: 404);
    }
  }

  Future<void> _reply(
    HttpRequest request,
    Map<String, Object?> body, {
    int status = 200,
  }) async {
    request.response.statusCode = status;
    request.response.headers.contentType = ContentType.json;
    request.response.write(jsonEncode(body));
    await request.response.close();
  }
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  HttpOverrides.global = null;

  test('offline multi-page reconnect confirms every received message once', () async {
    final host = await _Host.start();
    final runtime = await host.open();
    try {
      // The app is backgrounded before going offline; messages pile up while
      // the host is unreachable. Own and recalled rows must never become
      // `received` facts.
      runtime.didChangeAppLifecycleState(AppLifecycleState.paused);
      await _waitFor(() => host.pushPublishes.isNotEmpty, reason: 'initial publish');
      host.syncUnavailable = true;
      host.pageSize = 2;
      host.rows.addAll([
        _textRow(seq: 1, text: 'one'),
        _textRow(seq: 2, text: 'own', sender: 'alice'),
        _textRow(seq: 3, text: 'three'),
        _textRow(seq: 4, text: 'recalled'),
        _textRow(seq: 5, text: 'five'),
        _textRow(seq: 6, text: 'six'),
      ]);
      // A recall that arrives on a later page of the same sync round: the row
      // was persisted as plaintext on page 2, then superseded by the tombstone.
      host.revisions.add({
        ..._textRow(seq: 4, text: 'recalled', revision: 2),
        'body': {'recalled': true},
      });
      await runtime.refreshConversations();
      expect(host.factsOf('received'), isEmpty, reason: 'offline: nothing was received');

      host.pageSize = 2;
      host.syncUnavailable = false;
      await runtime.refreshConversations();
      await _waitFor(
        () => host.factsOf('received').length == 4,
        reason: 'four received facts after reconnect',
      );
      // Pages converged with both cursors: afterSeq 0 → 2 → 4, then a later
      // refresh resumes at 4 and receives nothing new.
      expect(
        host.syncRequests.where((entry) => entry.$1 == _direct).map((entry) => entry.$2),
        containsAllInOrder([0, 2, 4]),
      );
      await runtime.refreshConversations();
      await Future<void>.delayed(const Duration(milliseconds: 100));
      final received = host.factsOf('received');
      expect(received, hasLength(4));
      expect(
        received.map((fact) => fact['seq']).toSet(),
        {1, 3, 5, 6},
        reason: 'every effective foreign row once; own and recalled rows skipped',
      );
      for (final fact in received) {
        expect(fact['intentKey'], 'msg:alice:$_direct:${fact['seq']}');
        expect(fact['conversationId'], _direct);
        expect(fact['messageId'], '$_direct-${fact['seq']}');
        expect(fact['revision'], 0);
        expect(fact.containsKey('deliveryId'), isFalse);
      }
      // N1 surfaces one row per conversation: the newest effective message
      // (seq 6) is the one notification, while every effective message is
      // confirmed as received.
      await _waitFor(() => host.factsOf('displayed').length == 1, reason: 'one notification');
      expect(host.factsOf('displayed').single['seq'], 6);
      expect(host.factsOf('received').map((fact) => fact['seq']).toSet(), {1, 3, 5, 6});
      expect(
        host.callsOf('showMessageNotificationVerified')
            .where((call) => (call.arguments as Map)['conversationId'] == _direct)
            .length,
        1,
        reason: 'one valid reminder per conversation row despite stream/sync overlap',
      );
      // A hint was never involved: received stands on the persisted rows alone.
      expect(host.factsOf('hint'), isEmpty);
      for (final batch in host.receiptPosts) {
        expect(batch.length, lessThanOrEqualTo(50));
        for (final fact in batch) {
          expect(fact.keys, isNot(contains('text')));
          expect(fact.keys, isNot(contains('body')));
        }
      }
    } finally {
      runtime.dispose();
      await host.close();
    }
  });

  test('channel unavailable: no binding, generation-0 snapshot, receipts still upload', () async {
    final host = await _Host.start(channelAvailable: false);
    final runtime = await host.open();
    try {
      runtime.didChangeAppLifecycleState(AppLifecycleState.paused);
      host.appendText(seq: 1, text: 'secret body');
      await runtime.refreshConversations();
      await _waitFor(
        () => host.factsOf('received').length == 1 && host.factsOf('displayed').length == 1,
        reason: 'sync-path receipts without a vendor channel',
      );
      expect(host.putBindings, isEmpty, reason: 'an unavailable channel never registers');
      expect(host.factsOf('received').single['intentKey'], 'msg:alice:$_direct:1');
      expect(host.factsOf('displayed').single['intentKey'], 'msg:alice:$_direct:1');

      // The native snapshot is still published for local worker compensation,
      // with generation 0 and no binding, and contains neutral metadata only.
      await _waitFor(
        () => host.lastPublishFor('alice') != null &&
            ((host.lastPublishFor('alice')!['snapshot'] as Map)['rows'] as List).isNotEmpty,
        reason: 'neutral snapshot published',
      );
      final publish = host.lastPublishFor('alice')!;
      expect(publish['binding'], isNull);
      final snapshot = publish['snapshot']! as Map<String, Object?>;
      expect(snapshot['accountId'], 'alice');
      expect(snapshot['generation'], 0);
      final rows = snapshot['rows']! as List;
      expect(rows, hasLength(1));
      final row = (rows.single as Map).cast<String, Object?>();
      expect(row.keys.toSet(), {
        'intentKey',
        'revision',
        'channel',
        'conversationId',
        'messageId',
        'seq',
        'unread',
        'accountId',
        'expiresAtMs',
      });
      expect(row['intentKey'], 'msg:alice:$_direct:1');
      expect(row['conversationId'], _direct);
      expect(row['messageId'], '$_direct-1');
      expect(row['seq'], 1);
      expect(row['accountId'], 'alice');
      expect(row['channel'], 'normal');
      final encoded = jsonEncode(snapshot);
      expect(encoded.contains('secret body'), isFalse);
      expect(encoded.contains('私聊'), isFalse);
      // The native verified bridge was the one that carried the display.
      expect(
        host.callsOf('showMessageNotificationVerified'),
        hasLength(1),
        reason: 'the new verified method is preferred over the legacy boolean',
      );
      expect(host.callsOf('showMessageNotification'), isEmpty);
    } finally {
      runtime.dispose();
      await host.close();
    }
  });

  test('available channel registers the binding, publishes its generation and rotates on token refresh', () async {
    final host = await _Host.start(channelAvailable: true);
    final runtime = await host.open();
    try {
      await _waitFor(() => host.putBindings.length == 1, reason: 'first binding');
      expect(host.putBindings.single['account'], 'alice');
      expect(host.putBindings.single['provider'], 'fcm');
      expect(host.putBindings.single['token'], _fcmToken1);
      expect(host.putBindings.single['platform'], 'android');
      expect(host.putBindings.single['appVersion'], '1.2.3');
      await _waitFor(
        () => host.lastBindings()['generation'] == 1,
        reason: 'binding published to native',
      );
      final firstPublish = host.lastPublishFor('alice')!;
      final firstBinding = (firstPublish['binding']! as Map).cast<String, Object?>();
      expect(firstBinding['accountId'], 'alice');
      expect(firstBinding['generation'], 1);
      expect(
        (firstPublish['snapshot']! as Map)['generation'],
        1,
        reason: 'snapshot generation follows the active binding generation',
      );

      // A rotated vendor token produces a new binding generation and a fresh
      // snapshot under that generation.
      host.channelToken = _fcmToken2;
      await runtime.refreshConversations();
      await _waitFor(() => host.putBindings.length == 2, reason: 'rotated binding');
      expect(host.putBindings.last['token'], _fcmToken2);
      expect(host.putBindings.last['account'], 'alice');
      await _waitFor(
        () => host.lastBindings()['generation'] == 2,
        reason: 'rotated generation published',
      );
      final secondPublish = host.lastPublishFor('alice')!;
      expect((secondPublish['binding']! as Map)['generation'], 2);
      expect((secondPublish['snapshot']! as Map)['generation'], 2);
      expect(host.factsOf('received'), isEmpty);
    } finally {
      runtime.dispose();
      await host.close();
    }
  });

  test('denied, submitted and duplicate outcomes record no displayed receipt; restore never replays', () async {
    final host = await _Host.start(notificationPermission: true);
    final runtime = await host.open();
    try {
      runtime.didChangeAppLifecycleState(AppLifecycleState.paused);
      await _waitFor(() => host.pushPublishes.isNotEmpty, reason: 'initial publish');

      host.verifiedStatus = 'denied';
      host.appendText(seq: 1, text: 'denied one');
      await runtime.refreshConversations();
      await _waitFor(
        () => host.callsOf('showMessageNotificationVerified').isNotEmpty,
        reason: 'verified call for seq 1',
      );
      await Future<void>.delayed(const Duration(milliseconds: 100));
      expect(host.factsOf('received'), hasLength(1));
      expect(host.factsOf('displayed'), isEmpty, reason: 'denied is not displayed');

      // Permission restored: the old reminder is not replayed, a new message is.
      host.verifiedStatus = 'posted';
      await runtime.refreshConversations();
      await Future<void>.delayed(const Duration(milliseconds: 100));
      expect(
        host.callsOf('showMessageNotificationVerified')
            .where((call) => (call.arguments as Map)['seq'] == 1)
            .length,
        1,
        reason: 'an already-adjudicated row is never replayed',
      );
      host.appendText(seq: 2, text: 'allowed two');
      await runtime.refreshConversations();
      await _waitFor(
        () => host.factsOf('displayed').length == 1,
        reason: 'displayed for the new message only',
      );
      expect(host.factsOf('displayed').single['seq'], 2);
      expect(host.factsOf('received').map((fact) => fact['seq']).toSet(), {1, 2});

      // `submitted` (no active-row evidence) and `duplicate` never become displayed.
      host.verifiedStatus = 'submitted';
      host.appendText(seq: 3, text: 'submitted three');
      await runtime.refreshConversations();
      await _waitFor(
        () => host.callsOf('showMessageNotificationVerified')
            .any((call) => (call.arguments as Map)['seq'] == 3),
        reason: 'verified call for seq 3',
      );
      await Future<void>.delayed(const Duration(milliseconds: 100));
      expect(host.factsOf('displayed').map((fact) => fact['seq']).toSet(), {2});

      host.verifiedStatus = 'duplicate';
      host.appendText(seq: 4, text: 'duplicate four');
      await runtime.refreshConversations();
      await _waitFor(
        () => host.callsOf('showMessageNotificationVerified')
            .any((call) => (call.arguments as Map)['seq'] == 4),
        reason: 'verified call for seq 4',
      );
      await Future<void>.delayed(const Duration(milliseconds: 100));
      expect(host.factsOf('displayed').map((fact) => fact['seq']).toSet(), {2});
      expect(host.factsOf('received').map((fact) => fact['seq']).toSet(), {1, 2, 3, 4});
    } finally {
      runtime.dispose();
      await host.close();
    }
  });

  test('legacy boolean native bridge falls back to showMessageNotification and records displayed only on true', () async {
    final host = await _Host.start();
    host.verifiedUnsupported = true;
    final runtime = await host.open();
    try {
      runtime.didChangeAppLifecycleState(AppLifecycleState.paused);
      await _waitFor(() => host.pushPublishes.isNotEmpty, reason: 'initial publish');
      host.appendText(seq: 1, text: 'legacy true');
      await runtime.refreshConversations();
      await _waitFor(
        () => host.callsOf('showMessageNotification').isNotEmpty,
        reason: 'legacy call',
      );
      await _waitFor(() => host.factsOf('displayed').length == 1, reason: 'displayed seq 1');
      expect(host.factsOf('displayed').single['seq'], 1);
      expect(host.callsOf('showMessageNotificationVerified'), isNotEmpty);

      host.legacyShowResult = false;
      host.appendText(seq: 2, text: 'legacy false');
      await runtime.refreshConversations();
      await _waitFor(
        () => host.callsOf('showMessageNotification')
            .any((call) => (call.arguments as Map)['seq'] == 2),
        reason: 'second legacy call',
      );
      await Future<void>.delayed(const Duration(milliseconds: 100));
      expect(host.factsOf('displayed').map((fact) => fact['seq']).toSet(), {1});
      expect(host.factsOf('received').map((fact) => fact['seq']).toSet(), {1, 2});
    } finally {
      runtime.dispose();
      await host.close();
    }
  });

  test('a hint records hint only after timeline lookup and the diff sync produces received separately', () async {
    final host = await _Host.start(channelAvailable: true);
    const ref = 'pd_hint_ref_0001';
    host.deliveries[ref] = _timeline(
      ref: ref,
      account: 'alice',
      conversationId: _direct,
      seq: 1,
    );
    final runtime = await host.open();
    try {
      await _waitFor(() => host.putBindings.isNotEmpty, reason: 'registration');
      host.appendText(seq: 1, text: 'hinted message');
      await _waitFor(() => host.pushPublishes.any((p) => p['binding'] is Map), reason: 'attached');

      // The hint arrives but the sync is still failing: the hint fact exists and
      // no received/displayed fact is fabricated from it.
      host.syncUnavailable = true;
      await _sendHint(ref);
      await _waitFor(() => host.factsOf('hint').length == 1, reason: 'hint receipt');
      expect(host.factsOf('hint').single['deliveryId'], ref);
      expect(host.deliveryRequests, contains(ref));
      await Future<void>.delayed(const Duration(milliseconds: 150));
      expect(host.factsOf('received'), isEmpty, reason: 'a hint is not business delivery');
      expect(host.factsOf('displayed'), isEmpty);

      // Once sync succeeds the persisted row becomes the received fact; the
      // hint receipt is not duplicated and the timeline is not fetched twice.
      host.syncUnavailable = false;
      await runtime.refreshConversations();
      await _waitFor(() => host.factsOf('received').length == 1, reason: 'received after sync');
      expect(host.factsOf('received').single['intentKey'], 'msg:alice:$_direct:1');
      expect(host.factsOf('hint'), hasLength(1));
      expect(host.deliveryRequests.where((entry) => entry == ref), hasLength(1));

      // An unknown / old-account hint is ignored: no hint fact, no new lookup loop.
      final hintCountBefore = host.factsOf('hint').length;
      await _sendHint('pd_unknown_ref_9999');
      await _waitFor(
        () => host.deliveryRequests.contains('pd_unknown_ref_9999'),
        reason: 'lookup attempted for unknown ref',
      );
      await Future<void>.delayed(const Duration(milliseconds: 150));
      expect(host.factsOf('hint'), hasLength(hintCountBefore));
    } finally {
      runtime.dispose();
      await host.close();
    }
  });

  test('worker displayed receipts and hints are consumed after a Dart restart and needsSync refreshes', () async {
    final host = await _Host.start(channelAvailable: true);
    const ref = 'pd_worker_hint_0001';
    host.deliveries[ref] = _timeline(
      ref: ref,
      account: 'alice',
      conversationId: _direct,
      seq: 2,
    );
    host.appendText(seq: 1, text: 'one');
    final runtime = await host.open(paused: true);
    try {
      await _waitFor(() => host.putBindings.isNotEmpty, reason: 'registration');
      await _waitFor(
        () => host.factsOf('received').length == 1 && host.factsOf('displayed').length == 1,
        reason: 'initial sync facts',
      );
      runtime.dispose();

      // While Dart is stopped the worker posted a neutral row for seq 2 and the
      // native payload handler retained a hint; the next session consumes both.
      host.nativePendingReceipts.add({
        'kind': 'displayed',
        'occurredAt': '2026-12-21T01:00:00.000Z',
        'intentKey': 'msg:alice:$_direct:2',
        'revision': 0,
        'conversationId': _direct,
        'messageId': '$_direct-2',
        'seq': 2,
        'accountId': 'alice',
      });
      host.nativePendingHints.add({
        'ref': ref,
        'hintReceivedAt': '2026-12-21T01:01:00.000Z',
        'accountId': 'alice',
      });
      host.nativeNeedsSync = true;
      host.appendText(seq: 2, text: 'two');
      final before = host.syncRequests.length;

      final restored = await host.open(paused: true);
      try {
        await _waitFor(
          () => host.factsOf('hint').length == 1 &&
              host.factsOf('received').length == 2 &&
              host.factsOf('displayed').length == 2,
          reason: 'pending hint/worker receipt consumed and sync triggered',
        );
        expect(host.factsOf('hint').single['deliveryId'], ref);
        expect(
          host.syncRequests.length,
          greaterThan(before),
          reason: 'needsSync / pending hint asks for a refresh',
        );
        // The worker receipt is uploaded as a plain displayed fact (business
        // reference, no deliveryId, no copy) and dedupes with the live path.
        expect(host.factsOf('displayed').map((fact) => fact['seq']).toSet(), {1, 2});
        expect(host.factsOf('displayed').every((fact) => fact['kind'] == 'displayed'), isTrue);
        expect(host.factsOf('displayed').every((fact) => !fact.containsKey('body')), isTrue);
        expect(host.nativePendingReceipts, isEmpty);
        expect(host.nativePendingHints, isEmpty);
        expect(host.nativeNeedsSync, isFalse);
        // Sync found seq 2 through the diff and reported it as received.
        expect(host.factsOf('received').map((fact) => fact['seq']).toSet(), {1, 2});
      } finally {
        restored.dispose();
      }
    } finally {
      await host.close();
    }
  });

  test('offline receipt queue persists across a restart and resends exactly once', () async {
    final host = await _Host.start();
    final runtime = await host.open();
    try {
      runtime.didChangeAppLifecycleState(AppLifecycleState.paused);
      await _waitFor(() => host.pushPublishes.isNotEmpty, reason: 'initial publish');
      host.receiptsUnavailable = true;
      host.appendText(seq: 1, text: 'queued');
      await runtime.refreshConversations();
      await _waitFor(
        () => host.queueFacts.length == 2,
        reason: 'received + displayed persisted offline',
      );
      expect(host.queueFacts.map((fact) => fact['kind']).toSet(), {'received', 'displayed'});
      expect(host.factsOf('received'), isEmpty, reason: 'the host refused the upload');
      final postsBefore = host.receiptPosts.length;
      runtime.dispose();

      // Restart: the durable queue is adopted and the forced flush resends both
      // facts; the host now records them.
      host.receiptsUnavailable = false;
      final restored = await host.open();
      try {
        await _waitFor(
          () => host.factsOf('received').length == 1 && host.factsOf('displayed').length == 1,
          reason: 'offline queue uploaded after restart',
        );
        expect(host.factsOf('received').single['intentKey'], 'msg:alice:$_direct:1');
        expect(host.factsOf('displayed').single['intentKey'], 'msg:alice:$_direct:1');
        expect(host.queueFacts, isEmpty);
        expect(host.receiptPosts.length, greaterThan(postsBefore));
      } finally {
        restored.dispose();
      }

      // A third session has nothing left to send.
      final postsAfter = host.receiptPosts.length;
      final again = await host.open();
      try {
        await Future<void>.delayed(const Duration(milliseconds: 150));
        expect(host.receiptPosts.length, postsAfter, reason: 'no duplicate resend after success');
        expect(host.factsOf('received'), hasLength(1));
        expect(host.factsOf('displayed'), hasLength(1));
      } finally {
        again.dispose();
      }
    } finally {
      await host.close();
    }
  });

  test('logout unregisters on the old connection, clears local push state and isolates the next account', () async {
    final host = await _Host.start(channelAvailable: true);
    final runtime = await host.open();
    try {
      runtime.didChangeAppLifecycleState(AppLifecycleState.paused);
      await _waitFor(() => host.putBindings.length == 1, reason: 'alice binding');
      host.receiptsUnavailable = true;
      host.appendText(seq: 1, text: 'alice queued');
      await runtime.refreshConversations();
      await _waitFor(() => host.queueFacts.length == 2, reason: 'alice queue persisted');
      await _waitFor(() => host.callsOf('showMessageNotificationVerified').isNotEmpty);

      await runtime.logout();
      expect(runtime.authenticated, isFalse);
      expect(host.deleteBindings.map((entry) => entry.$1), contains('alice'));
      expect(host.pushCleared, greaterThanOrEqualTo(1));
      expect(await host.queueFile.exists(), isFalse, reason: 'logout clears the durable queue');
      expect(
        host.pushPublishes.where((publish) => publish['binding'] is Map).isNotEmpty,
        isTrue,
      );
      for (final publish in host.pushPublishes) {
        final snapshot = publish['snapshot'] as Map?;
        final binding = publish['binding'];
        if (snapshot == null) continue;
        if (binding is Map) {
          expect(binding['accountId'], snapshot['accountId']);
        }
      }

      // Account B logs in as a fresh session. Old-account worker receipts and
      // hints left in native state must not reach B or be uploaded as B's.
      host.nativePendingReceipts.add({
        'kind': 'displayed',
        'occurredAt': '2026-12-21T02:00:00.000Z',
        'intentKey': 'msg:alice:$_direct:1',
        'revision': 0,
        'conversationId': _direct,
        'messageId': '$_direct-1',
        'seq': 1,
        'accountId': 'alice',
      });
      host.nativePendingHints.add({
        'ref': 'pd_alice_old_hint_1',
        'hintReceivedAt': '2026-12-21T02:01:00.000Z',
        'accountId': 'alice',
      });
      host.deliveries['pd_alice_old_hint_2'] = _timeline(
        ref: 'pd_alice_old_hint_2',
        account: 'alice',
        conversationId: _direct,
        seq: 1,
      );
      host.receiptFacts.clear();
      host.receiptPosts.clear();
      host.receiptsUnavailable = false;
      host.rows.clear();
      host.secure = jsonEncode({
        'host': host.origin,
        'accountId': 'bob',
        'deviceId': 'phone',
        'accessToken': _bobToken,
        'refreshToken': 'refresh-bob',
        'onboarded': true,
      });

      final bob = await host.open();
      try {
        await _waitFor(() => host.putBindings.any((body) => body['account'] == 'bob'), reason: 'bob binding');
        await _waitFor(() => host.pushPublishes.any((p) => p['binding'] is Map && (p['binding'] as Map)['accountId'] == 'bob'), reason: 'bob attached');
        // A late hint for alice is looked up on bob's connection → 404 → ignored.
        await _sendHint('pd_alice_old_hint_2');
        await _waitFor(() => host.deliveryRequests.contains('pd_alice_old_hint_2'), reason: 'late hint lookup');
        bob.didChangeAppLifecycleState(AppLifecycleState.paused);
        // Add bob's first message only once the app is backgrounded, so the N1
        // foreground rule doesn't swallow the notification before it can post.
        host.rows.add(_textRow(seq: 1, text: 'bob message', sender: 'ai-bob'));
        await bob.refreshConversations();
        await _waitFor(() => host.factsOf('received').isNotEmpty, reason: 'bob facts');
        await Future<void>.delayed(const Duration(milliseconds: 150));

        expect(host.factsOf('hint'), isEmpty, reason: 'an old-account hint never becomes a receipt');
        for (final fact in host.receiptFacts.values) {
          final intentKey = fact['intentKey'];
          if (intentKey is String) {
            expect(intentKey.startsWith('msg:bob:'), isTrue, reason: 'no alice fact uploaded as bob');
          }
        }
        expect(host.factsOf('displayed'), hasLength(1));
        expect(host.factsOf('received'), hasLength(1));
        expect(host.factsOf('received').single['intentKey'], 'msg:bob:$_direct:1');
        expect(host.nativePendingReceipts, isEmpty);
        expect(host.nativePendingHints, isEmpty);
        expect(bob.connectedAccountId, 'bob');
      } finally {
        bob.dispose();
      }
    } finally {
      runtime.dispose();
      await host.close();
    }
  });

  test('in-runtime A→B switch unregisters the old binding on the old connection and keeps receipts account-scoped', () async {
    final host = await _Host.start(channelAvailable: true);
    final runtime = await host.open();
    try {
      runtime.didChangeAppLifecycleState(AppLifecycleState.paused);
      await _waitFor(() => host.putBindings.length == 1, reason: 'alice binding');
      await _waitFor(() => host.pushPublishes.any((p) => p['binding'] is Map), reason: 'alice attached');
      host.appendText(seq: 1, text: 'alice message');
      await runtime.refreshConversations();
      await _waitFor(
        () => host.factsOf('received').length == 1 && host.factsOf('displayed').length == 1,
        reason: 'alice facts',
      );
      final aliceFacts = Map<String, Object?>.of(host.receiptFacts);
      expect(aliceFacts.keys.every((key) => key.contains('msg:alice:')), isTrue);

      // Worker residue of alice is still pending natively when the switch starts.
      host.nativePendingReceipts.add({
        'kind': 'displayed',
        'occurredAt': '2026-12-21T03:00:00.000Z',
        'intentKey': 'msg:alice:$_direct:1',
        'revision': 0,
        'conversationId': _direct,
        'messageId': '$_direct-1',
        'seq': 1,
        'accountId': 'alice',
      });
      host.deliveries['pd_alice_switch_hint'] = _timeline(
        ref: 'pd_alice_switch_hint',
        account: 'alice',
        conversationId: _direct,
        seq: 1,
      );
      host.rows.clear();

      await runtime.connectHost(
        host.origin,
        '',
        accountId: 'bob',
        deviceName: 'phone',
        password: 'pw',
      );
      expect(runtime.connectedAccountId, 'bob');
      expect(host.deleteBindings.map((entry) => entry.$1), contains('alice'));
      await _waitFor(() => host.putBindings.any((body) => body['account'] == 'bob'), reason: 'bob binding');
      await _waitFor(
        () => host.pushPublishes.any((p) => p['binding'] is Map && (p['binding'] as Map)['accountId'] == 'bob'),
        reason: 'bob attached',
      );
      expect(host.pushCleared, greaterThanOrEqualTo(1), reason: 'old native push state cleared');
      expect(await host.queueFile.exists(), isFalse, reason: 'old local queue cleared');

      runtime.didChangeAppLifecycleState(AppLifecycleState.paused);
      host.rows.add(_textRow(seq: 1, text: 'bob message', sender: 'ai-bob'));
      await runtime.refreshConversations();
      await _waitFor(
        () => host.factsOf('received').any((fact) => fact['intentKey'] == 'msg:bob:$_direct:1') &&
            host.factsOf('displayed').any((fact) => fact['intentKey'] == 'msg:bob:$_direct:1'),
        reason: 'bob facts',
      );
      // Late alice hint under bob's session: timeline 404, no receipt.
      await _sendHint('pd_alice_switch_hint');
      await _waitFor(() => host.deliveryRequests.contains('pd_alice_switch_hint'), reason: 'late hint lookup');
      await Future<void>.delayed(const Duration(milliseconds: 150));
      expect(host.factsOf('hint'), isEmpty);
      // No alice fact or worker receipt was uploaded after the switch started.
      for (final entry in host.receiptFacts.entries) {
        if (aliceFacts.containsKey(entry.key)) continue;
        final intentKey = entry.value['intentKey'];
        expect(
          intentKey is String && intentKey.startsWith('msg:alice:'),
          isFalse,
          reason: 'old-account receipt uploaded after switch: ${entry.key}',
        );
      }
      expect(host.factsOf('displayed').where((fact) => fact['intentKey'] == 'msg:alice:$_direct:1'), hasLength(1));
      expect(host.nativePendingReceipts, isEmpty);
    } finally {
      runtime.dispose();
      await host.close();
    }
  });
}
