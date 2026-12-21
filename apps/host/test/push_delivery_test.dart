@Timeout(Duration(minutes: 5))
library;

import 'dart:convert';
import 'dart:io';

import 'package:jingyu_core/jingyu_core.dart';
import 'package:jingyu_host/jingyu_host.dart';
import 'package:jingyu_host/src/accounts/password_hasher.dart';
import 'package:jingyu_host/src/messages/accepted_message_dispatcher.dart';
import 'package:jingyu_host/src/messages/message_dispatch.dart';
import 'package:jingyu_host/src/messages/sqlite_message_store.dart';
import 'package:jingyu_host/src/storage/database.dart';
import 'package:jingyu_host_kit/jingyu_host_kit.dart';
import 'package:jingyu_protocol/jingyu_protocol.dart';
import 'package:test/test.dart';

// Full-host boots on a loaded Windows dev box are slower than CI; the generous
// per-test timeout covers boot while individual assertions stay tight.
const _secret = 'Test-pass-2026!';

/// Fast PBKDF2 stand-in so per-test account setup does not spend minutes in
/// 600k-round password hashing. Mirrors the real hasher's contract.
class _FastHasher extends PasswordHasher {
  @override
  Future<String> hashAsync(String password) async => 'test:$password';

  @override
  Future<bool> verifyAsync(String password, String encodedHash) async =>
      encodedHash == 'test:$password';
}

class _RecordingGateway implements PushGateway {
  @override
  PushProviderKind get provider => PushProviderKind.fcm;

  final List<PushGatewayRequest> sent = <PushGatewayRequest>[];
  final List<PushGatewayResult Function()> _script =
      <PushGatewayResult Function()>[];

  void enqueue(PushGatewayResult result) => _script.add(() => result);

  void reset() {
    sent.clear();
    _script.clear();
  }

  @override
  Future<PushGatewayResult> send(PushGatewayRequest request) async {
    sent.add(request);
    if (_script.isNotEmpty) return _script.removeAt(0)();
    return const PushGatewayResult.accepted();
  }
}

class _Shared {
  _Shared({
    required this.dir,
    required this.clock,
    required this.host,
    required this.gateway,
    required this.ownerId,
  });

  final Directory dir;
  final FakeClock clock;
  final Host host;
  final _RecordingGateway gateway;
  final String ownerId;
  int _seq = 0;

  String nextId(String prefix) => '$prefix-${++_seq}';

  Database get db => host.registry.services.get<Database>();

  Future<void> dispose() async {
    await host.shutdown();
    await dir.delete(recursive: true);
  }
}

class _Fixture {
  _Fixture({
    required this.shared,
    required this.directId,
    required this.groupId,
    required this.ownerBearer,
    required this.ownerDeviceId,
    required this.peerId,
    required this.peerBearer,
    required this.peerDeviceId,
    required this.peerTabletBearer,
    required this.peerTabletDeviceId,
    required this.thirdId,
    required this.thirdBearer,
    required this.thirdDeviceId,
  });

  final _Shared shared;
  final String directId;
  final String groupId;
  final String ownerBearer;
  final String ownerDeviceId;
  final String peerId;
  final String peerBearer;
  final String peerDeviceId;
  final String peerTabletBearer;
  final String peerTabletDeviceId;
  final String thirdId;
  final String thirdBearer;
  final String thirdDeviceId;

  String get ownerId => shared.ownerId;
  FakeClock get clock => shared.clock;
  Host get host => shared.host;
  _RecordingGateway get gateway => shared.gateway;
  Directory get dir => shared.dir;
  PushService get push => host.registry.services.get<PushService>();
  AcceptedMessageDispatcher get dispatcher =>
      host.registry.services.get<AcceptedMessageDispatcher>();
  SqliteMessageStore get store =>
      host.registry.services.get<MessageStore>() as SqliteMessageStore;
  Database get db => host.registry.services.get<Database>();

  static const ownerToken = 'fcm-owner-phone-token';
  static const peerToken = 'fcm-peer-phone-token';
  static const peerTabletToken = 'fcm-peer-tablet-token';
  static const thirdToken = 'fcm-third-phone-token';

  Future<HostResponse> call(
    String method,
    String path, {
    String? bearer,
    Object? body,
    Map<String, String> query = const {},
  }) => host.pipeline.handle(
    HostRequest(
      method: method,
      path: path,
      query: query,
      headers: {if (bearer != null) 'authorization': 'Bearer $bearer'},
      body: body,
    ),
  );

  Future<HostResponse> putBinding(
    String bearer,
    String token, {
    String provider = 'fcm',
  }) => call(
    'PUT',
    Routes.pushDeviceCurrent,
    bearer: bearer,
    body: {
      'provider': provider,
      'token': token,
      'platform': 'android',
      'appVersion': '1.2.3',
    },
  );

  Future<HostResponse> deleteBinding(String bearer) =>
      call('DELETE', Routes.pushDeviceCurrent, bearer: bearer);

  Future<HostResponse> postReceipts(
    String bearer,
    List<Map<String, Object?>> receipts,
  ) => call(
    'POST',
    Routes.pushReceipts,
    bearer: bearer,
    body: {'receipts': receipts},
  );

  Future<HostResponse> getDelivery(String bearer, String deliveryId) => call(
    'GET',
    Routes.pushDelivery.replaceFirst('{deliveryId}', deliveryId),
    bearer: bearer,
  );

  Future<Map<String, Object?>> sendMessage(
    String bearer,
    String conversationId,
    String text, {
    required String clientMsgId,
  }) async {
    final response = await call(
      'POST',
      Routes.messages.replaceFirst('{conversationId}', conversationId),
      bearer: bearer,
      body: {
        'clientMsgId': clientMsgId,
        'kind': 'text',
        'body': {'text': text},
      },
    );
    expect(response.status, 200, reason: 'send failed: ${response.json}');
    return (response.json! as Map).cast<String, Object?>();
  }

  Future<void> settle() async {
    await dispatcher.waitForIdle(timeout: const Duration(seconds: 20));
    for (var i = 0; i < 12; i++) {
      final processed = await push.executeDue();
      if (processed == 0) break;
    }
  }

  Future<StoredMessage> append({
    required String senderId,
    required String clientMsgId,
    required String text,
    required String origin,
    String? conversationId,
    Map<String, Object?>? body,
    bool withOrigin = true,
  }) async {
    final result = await db.transaction(
      (tx) => store.appendInTransaction(
        tx,
        conversationId: conversationId ?? directId,
        senderId: senderId,
        clientMsgId: clientMsgId,
        kind: MessageKind.text,
        body: body ?? {'text': text},
        origin: withOrigin ? origin : null,
      ),
    );
    expect(result.isOk, isTrue, reason: 'append failed: ${result.failureOrNull}');
    return result.value.message;
  }
}

Future<_Shared> _bootShared() async {
  final dir = await Directory.systemTemp.createTemp('push-n2-');
  final clock = FakeClock(DateTime.utc(2026, 12, 21, 8));
  final gateway = _RecordingGateway();
  final gateways = PushGatewayRegistry(
    gateways: {PushProviderKind.fcm: gateway},
  );
  final config = HostConfig(dataDir: dir.path);
  final host = await buildHost(
    config: config,
    clock: clock,
    modules: defaultModules(
      config,
      clock,
      pushGateways: gateways,
      pushExecutorInterval: const Duration(hours: 1),
      passwordHasher: _FastHasher(),
    ),
  );
  final ownerId = (await host.auth.bootstrapAdmin(
    displayName: 'owner',
    password: _secret,
  )).value;
  return _Shared(
    dir: dir,
    clock: clock,
    host: host,
    gateway: gateway,
    ownerId: ownerId.value,
  );
}

int _loginSeq = 0;

Future<({String bearer, String deviceId})> _login(
  _Shared shared,
  String accountId,
  String deviceName,
) async {
  final session = (await shared.host.auth.login(
    AccountId.parse(accountId),
    _secret,
    deviceName: deviceName,
  )).value;
  // Distinct lastUsedAt values keep the two-device eviction order deterministic
  // under the fake clock.
  shared.clock.advance(Duration(seconds: ++_loginSeq));
  return (bearer: session.accessToken, deviceId: session.deviceId.value);
}

/// Creates a fresh owner/peer/third account set on the shared host, with a
/// direct conversation (friendship established) and a three-member group, then
/// logs in owner phone + peer phone + peer tablet + third phone and registers
/// all four FCM bindings.
Future<_Fixture> _open(_Shared shared, {bool tablet = true}) async {
  final ownerLogin = await _login(shared, shared.ownerId, 'owner-admin-device');
  final admin = (await shared.host.auth.scope(ownerLogin.bearer)).value;
  final peerId = (await admin.accounts.createHuman(
    displayName: 'peer',
    password: _secret,
  )).value;
  final thirdId = (await admin.accounts.createHuman(
    displayName: 'third',
    password: _secret,
  )).value;
  final owner = await _login(shared, shared.ownerId, 'owner-phone');
  final peer = await _login(shared, peerId.value, 'peer-phone');
  final peerTablet = tablet
      ? await _login(shared, peerId.value, 'peer-tablet')
      : null;
  final third = await _login(shared, thirdId.value, 'third-phone');

  final directId = shared.nextId('direct-push');
  final groupId = shared.nextId('group-push');
  final db = shared.db;
  final low = shared.ownerId.compareTo(peerId.value) < 0
      ? shared.ownerId
      : peerId.value;
  final high = shared.ownerId.compareTo(peerId.value) < 0
      ? peerId.value
      : shared.ownerId;
  await db.execute(
    'INSERT INTO direct_conversations(id,account_low,account_high,created_at) '
    'VALUES(?,?,?,?)',
    [directId, low, high, 0],
  );
  await db.execute(
    'INSERT INTO social_conversations(id,owner_account_id,name,'
    "history_visibility,created_at) VALUES(?,?,?,'all',0)",
    [groupId, shared.ownerId, 'push group'],
  );
  for (final member in [shared.ownerId, peerId.value, thirdId.value]) {
    await db.execute(
      'INSERT INTO social_members(conversation_id,account_id,joined_at,'
      'first_visible_seq) VALUES(?,?,0,1)',
      [groupId, member],
    );
  }

  final fixture = _Fixture(
    shared: shared,
    directId: directId,
    groupId: groupId,
    ownerBearer: owner.bearer,
    ownerDeviceId: owner.deviceId,
    peerId: peerId.value,
    peerBearer: peer.bearer,
    peerDeviceId: peer.deviceId,
    peerTabletBearer: peerTablet?.bearer ?? '',
    peerTabletDeviceId: peerTablet?.deviceId ?? '',
    thirdId: thirdId.value,
    thirdBearer: third.bearer,
    thirdDeviceId: third.deviceId,
  );

  // Direct posting requires an active mutual friendship.
  final request = await fixture.call(
    'POST',
    Routes.friendRequest.replaceFirst('{accountId}', fixture.peerId),
    bearer: fixture.ownerBearer,
  );
  expect(request.status, 200, reason: 'friend request: ${request.json}');
  final accept = await fixture.call(
    'POST',
    Routes.friendAccept.replaceFirst('{accountId}', fixture.ownerId),
    bearer: fixture.peerBearer,
  );
  expect(accept.status, 200, reason: 'friend accept: ${accept.json}');

  for (final (bearer, token) in [
    (fixture.ownerBearer, _Fixture.ownerToken),
    (fixture.peerBearer, _Fixture.peerToken),
    if (peerTablet != null)
      (fixture.peerTabletBearer, _Fixture.peerTabletToken),
    (fixture.thirdBearer, _Fixture.thirdToken),
  ]) {
    final response = await fixture.putBinding(bearer, token);
    expect(response.status, 200, reason: 'binding: ${response.json}');
  }
  shared.gateway.reset();
  return fixture;
}

Future<List<PushDeliveryTimeline>> _deliveriesOf(
  _Fixture f,
  String accountId,
  String messageId,
) async {
  final all = await f.push.listDeliveries(accountId);
  return [for (final d in all) if (d.messageId == messageId) d];
}

List<Map<String, Object?>> _results(HostResponse response) => [
  for (final item in (response.json! as Map)['results'] as List)
    (item as Map).cast<String, Object?>(),
];

String _singleStatus(HostResponse response) =>
    _results(response).single['status']! as String;

String _messageId(Map<String, Object?> sent) =>
    (sent['message']! as Map)['messageId']! as String;

int _messageSeq(Map<String, Object?> sent) =>
    (sent['message']! as Map)['seq']! as int;

void main() {
  late _Shared shared;

  setUpAll(() async {
    shared = await _bootShared();
  });

  tearDownAll(() async {
    await shared.dispose();
  });

  group('push delivery timeline (full host, real SQLite + auth HTTP)', () {
    test('N2-01/N2-02: committed message registers one push delivery per '
        'recipient device; rollback registers nothing; duplicates stay single',
        () async {
      final f = await _open(shared);
      final sent = await f.sendMessage(
        f.ownerBearer,
        f.directId,
        '你好 peer',
        clientMsgId: 'human-1',
      );
      final messageId = _messageId(sent);
      expect(_messageSeq(sent), 1);
      await f.dispatcher.waitForIdle();
      // The M1 push lane only registers deliveries; no gateway call yet.
      expect(f.gateway.sent, isEmpty);

      final peerRows = await _deliveriesOf(f, f.peerId, messageId);
      expect(peerRows, hasLength(2));
      expect(peerRows.every((d) => d.state == PushDeliveryState.pending), isTrue);
      expect(peerRows.map((d) => d.provider).toSet(), {'fcm'});
      expect(peerRows.map((d) => d.revision).toSet(), {0});
      expect(peerRows.map((d) => d.channel).toSet(), {'normal'});
      expect(peerRows.every((d) => d.acceptedAt == null), isTrue);
      // Sender never gets a delivery for its own message.
      expect(await _deliveriesOf(f, f.ownerId, messageId), isEmpty);

      // Duplicate HTTP send is idempotent: same message, no new deliveries.
      final duplicate = await f.sendMessage(
        f.ownerBearer,
        f.directId,
        '你好 peer',
        clientMsgId: 'human-1',
      );
      expect(duplicate['duplicate'], isTrue);
      await f.dispatcher.waitForIdle();
      expect(await _deliveriesOf(f, f.peerId, messageId), hasLength(2));

      // Rolled-back transaction registers neither message nor push delivery.
      await expectLater(
        f.db.transaction((tx) async {
          await f.store.appendInTransaction(
            tx,
            conversationId: f.directId,
            senderId: f.ownerId,
            clientMsgId: 'rolled-back',
            kind: MessageKind.text,
            body: const {'text': 'never'},
            origin: MessageOrigin.ownerAiReply,
          );
          throw StateError('rollback');
        }),
        throwsStateError,
      );
      await f.dispatcher.waitForIdle();
      expect(await f.push.listDeliveries(f.peerId), hasLength(2));

      // Executor sends exactly one neutral request per device.
      await f.settle();
      expect(f.gateway.sent, hasLength(2));
      expect(f.gateway.sent.map((r) => r.token).toSet(), {
        _Fixture.peerToken,
        _Fixture.peerTabletToken,
      });
      expect(f.gateway.sent.every((r) => r.deliveryId.startsWith('pd_')), isTrue);
      final accepted = await _deliveriesOf(f, f.peerId, messageId);
      expect(accepted.every((d) => d.state == PushDeliveryState.accepted), isTrue);
      expect(accepted.every((d) => d.acceptedAt != null), isTrue);
      expect(accepted.every((d) => d.attempts == 1), isTrue);
    });

    test('N2-02: every message source reaches the push lane with the N1 '
        'channel classification and no source is skipped', () async {
      final f = await _open(shared, tablet: false);
      // owner_ai_reply (peer acts as the AI account) → owner normal channel.
      final aiReply = await f.append(
        senderId: f.peerId,
        clientMsgId: 'ai-reply-1',
        text: 'AI 正式回复',
        origin: MessageOrigin.ownerAiReply,
        body: const {
          'text': 'AI 正式回复',
          'source': 's2',
          'activityRefs': <String>[],
        },
      );
      final greeting = await f.append(
        senderId: f.peerId,
        clientMsgId: 'greeting-1',
        text: '早上好',
        origin: MessageOrigin.ruleGreeting,
        body: const {'text': '早上好', 'source': 'owner_rule_greeting'},
      );
      final proactive = await f.append(
        senderId: f.peerId,
        clientMsgId: 'proactive-1',
        text: '想你了',
        origin: MessageOrigin.modelProactive,
        body: const {'text': '想你了', 'source': 'owner_model_proactive'},
      );
      final scheduled = await f.append(
        senderId: f.ownerId,
        clientMsgId: 'scheduled-1',
        text: '定时通知',
        origin: MessageOrigin.scheduled,
        body: const {'text': '定时通知', 'source': 'scheduled'},
        conversationId: f.groupId,
      );
      final groupAi = await f.append(
        senderId: f.peerId,
        clientMsgId: 'group-ai-1',
        text: '群里回复',
        origin: MessageOrigin.groupAi,
        body: const {
          'text': '群里回复',
          'source': 's2',
          'activityRefs': <String>[],
        },
        conversationId: f.groupId,
      );
      final agent = await f.append(
        senderId: f.peerId,
        clientMsgId: 'agent-1',
        text: '任务完成',
        origin: MessageOrigin.agent,
        body: const {
          'text': '任务完成',
          'source': 'agent',
          'activityRefs': <String>[],
        },
      );
      await f.settle();

      final ownerRows = await f.push.listDeliveries(f.ownerId);
      PushDeliveryTimeline oneOf(String messageId) =>
          ownerRows.singleWhere((d) => d.messageId == messageId);
      expect(oneOf(aiReply.messageId).channel, 'normal');
      expect(oneOf(aiReply.messageId).state, PushDeliveryState.accepted);
      expect(oneOf(greeting.messageId).channel, 'proactive');
      expect(oneOf(proactive.messageId).channel, 'proactive');
      expect(oneOf(groupAi.messageId).channel, 'normal');
      expect(oneOf(agent.messageId).channel, 'task');

      final peerRows = await f.push.listDeliveries(f.peerId);
      final scheduledPeer = peerRows.singleWhere(
        (d) => d.messageId == scheduled.messageId,
      );
      expect(scheduledPeer.channel, 'task');
      expect(scheduledPeer.state, PushDeliveryState.accepted);
      final thirdRows = await f.push.listDeliveries(f.thirdId);
      expect(
        thirdRows.where((d) => d.messageId == scheduled.messageId),
        hasLength(1),
      );
      expect(
        thirdRows.where((d) => d.messageId == groupAi.messageId),
        hasLength(1),
      );
      // Agent write-back reached only the owner.
      expect(peerRows.where((d) => d.messageId == agent.messageId), isEmpty);
      // Each accepted message produced exactly one message row (M1 dedupe).
      final counts = await f.db.query(
        'SELECT message_id, COUNT(*) AS n FROM messages GROUP BY message_id',
      );
      expect(counts.every((row) => row['n'] == 1), isTrue);
      expect(counts.length, greaterThanOrEqualTo(6));
    });

    test('N2-03: token rotation increments generation, cancels old pending '
        'deliveries and isolates old-token invalidation from the new binding',
        () async {
      final f = await _open(shared, tablet: false);
      // The fixture registered token T0 as generation 1; rotating to a new
      // token increments the generation.
      final first = await f.putBinding(f.peerBearer, 'token-generation-1');
      expect(first.status, 200);
      final gen1 = (first.json! as Map)['binding'] as Map;
      expect(gen1['generation'], 2);
      expect(gen1['state'], 'active');

      // Pending delivery under generation 2.
      final m1 = await f.sendMessage(
        f.ownerBearer,
        f.directId,
        '第一条',
        clientMsgId: 'rot-1',
      );
      final m1Id = _messageId(m1);
      await f.dispatcher.waitForIdle();
      var rows = await _deliveriesOf(f, f.peerId, m1Id);
      expect(rows, hasLength(1));
      expect(rows.single.state, PushDeliveryState.pending);

      // Rotate token again: generation 3; pending old-generation row cancelled.
      final rotated = await f.putBinding(f.peerBearer, 'token-generation-2');
      final gen2 = (rotated.json! as Map)['binding'] as Map;
      expect(gen2['generation'], 3);
      expect(gen2['state'], 'active');
      rows = await _deliveriesOf(f, f.peerId, m1Id);
      expect(rows.single.state, PushDeliveryState.cancelled);
      await f.settle();
      expect(f.gateway.sent, isEmpty);

      // Same provider + same token is idempotent and keeps the generation.
      final again = await f.putBinding(f.peerBearer, 'token-generation-2');
      expect(((again.json! as Map)['binding'] as Map)['generation'], 3);

      // A late invalidation callback for the OLD token touches zero rows and
      // leaves the new binding active.
      final invalidated = await f.push.invalidateBindingByToken(
        provider: PushProviderKind.fcm,
        token: 'token-generation-1',
      );
      expect(invalidated, 0);
      final binding = await f.push.currentBinding(f.peerId, f.peerDeviceId);
      expect(binding!.state, 'active');
      expect(binding.generation, 3);

      // New messages go out with the new token under generation 3.
      final m2 = await f.sendMessage(
        f.ownerBearer,
        f.directId,
        '第二条',
        clientMsgId: 'rot-2',
      );
      final m2Id = _messageId(m2);
      await f.settle();
      expect(f.gateway.sent, hasLength(1));
      expect(f.gateway.sent.single.token, 'token-generation-2');
      expect(
        (await _deliveriesOf(f, f.peerId, m2Id)).single.state,
        PushDeliveryState.accepted,
      );
    });

    test('N2-03: an invalid-token gateway result invalidates only the binding '
        'generation it was sent to and cancels its pending rows', () async {
      final f = await _open(shared, tablet: false);
      await f.putBinding(f.peerBearer, 'bad-token');
      final m1 = await f.sendMessage(
        f.ownerBearer,
        f.directId,
        '会失效的令牌',
        clientMsgId: 'inv-1',
      );
      final m1Id = _messageId(m1);
      await f.dispatcher.waitForIdle();
      f.gateway.enqueue(
        const PushGatewayResult.failed(
          PushGatewayFailure.invalidToken,
          detail: 'UNREGISTERED',
        ),
      );
      await f.settle();

      final rows = await _deliveriesOf(f, f.peerId, m1Id);
      expect(rows.single.state, PushDeliveryState.failed);
      expect(rows.single.lastError, 'invalid_token');
      expect(rows.single.acceptedAt, isNull);
      final binding = await f.push.currentBinding(f.peerId, f.peerDeviceId);
      expect(binding!.state, 'invalidated');
      expect(binding.invalidReason, 'invalid_token');

      // A new registration re-activates the binding with a new generation and
      // the next message is pushed again.
      final re = await f.putBinding(f.peerBearer, 'fresh-token');
      final reBinding = (re.json! as Map)['binding'] as Map;
      expect(reBinding['state'], 'active');
      expect(reBinding['generation'], 3);
      final m2 = await f.sendMessage(
        f.ownerBearer,
        f.directId,
        '重新登记后',
        clientMsgId: 'inv-2',
      );
      final m2Id = _messageId(m2);
      await f.settle();
      expect(f.gateway.sent.map((r) => r.token), ['bad-token', 'fresh-token']);
      expect(
        (await _deliveriesOf(f, f.peerId, m2Id)).single.state,
        PushDeliveryState.accepted,
      );
    });

    test('N2-04/N2-05: A→B switch isolates receipts, timeline and bindings; '
        'unregister/re-login cleans the old registration', () async {
      final f = await _open(shared);
      final m1 = await f.sendMessage(
        f.peerBearer,
        f.groupId,
        'peer 在群里说话',
        clientMsgId: 'switch-1',
      );
      final m1Id = _messageId(m1);
      await f.settle();
      // Recipients: owner + third (not peer itself).
      final ownerRows = await _deliveriesOf(f, f.ownerId, m1Id);
      expect(ownerRows, hasLength(1));
      final ownerDelivery = ownerRows.single;
      final thirdRows = await _deliveriesOf(f, f.thirdId, m1Id);
      expect(thirdRows, hasLength(1));
      final thirdDelivery = thirdRows.single;
      expect(thirdDelivery.state, PushDeliveryState.accepted);

      // A receipt from another account cannot touch the owner's delivery.
      final crossAccount = await f.postReceipts(f.thirdBearer, [
        {
          'kind': 'hint',
          'occurredAt': '2026-12-21T08:00:01.000Z',
          'deliveryId': ownerDelivery.deliveryId,
        },
      ]);
      expect(crossAccount.status, 200);
      expect(
        _singleStatus(crossAccount),
        'rejected',
        reason: 'third account must not touch the owner delivery',
      );
      // Same account from the peer's tablet cannot touch the peer phone row.
      final peerMsg = await f.sendMessage(
        f.ownerBearer,
        f.directId,
        '只给 peer 手机看',
        clientMsgId: 'switch-1b',
      );
      final peerMsgId = _messageId(peerMsg);
      await f.settle();
      final peerRows = await _deliveriesOf(f, f.peerId, peerMsgId);
      final phoneDelivery = peerRows.singleWhere(
        (d) => d.deviceId == f.peerDeviceId,
      );
      final wrongDevice = await f.postReceipts(f.peerTabletBearer, [
        {
          'kind': 'hint',
          'occurredAt': '2026-12-21T08:00:01.000Z',
          'deliveryId': phoneDelivery.deliveryId,
        },
      ]);
      expect(_singleStatus(wrongDevice), 'rejected');
      // Peer cannot read the owner's delivery timeline.
      final foreignTimeline = await f.getDelivery(
        f.peerBearer,
        ownerDelivery.deliveryId,
      );
      expect(foreignTimeline.status, 404);

      // Third's own hint receipt works and records hint separately from the
      // business stage.
      final ownHint = await f.postReceipts(f.thirdBearer, [
        {
          'kind': 'hint',
          'occurredAt': '2026-12-21T08:00:02.000Z',
          'deliveryId': thirdDelivery.deliveryId,
        },
      ]);
      expect(_singleStatus(ownHint), 'recorded');
      final timeline = await f.getDelivery(
        f.thirdBearer,
        thirdDelivery.deliveryId,
      );
      expect(timeline.status, 200);
      final json = timeline.json! as Map;
      expect(json['hintReceivedAt'], '2026-12-21T08:00:02.000Z');
      expect(json['receivedAt'], isNull);
      expect(json['state'], 'accepted');
      expect(jsonEncode(json), isNot(contains('peer 在群里说话')));
      expect(jsonEncode(json), isNot(contains('token')));

      // Peer logs out: pending rows for the current binding generation are
      // cancelled and the binding becomes unregistered (idempotent).
      final pendingBefore = await f.sendMessage(
        f.peerBearer,
        f.groupId,
        '登出前还没推',
        clientMsgId: 'switch-2',
      );
      final pendingId = _messageId(pendingBefore);
      await f.dispatcher.waitForIdle();
      expect(
        (await _deliveriesOf(f, f.ownerId, pendingId)).single.state,
        PushDeliveryState.pending,
      );
      final logout = await f.deleteBinding(f.peerBearer);
      expect(logout.status, 200);
      expect(((logout.json! as Map)['binding'] as Map)['state'], 'unregistered');
      expect(
        await f.push.currentBinding(f.peerId, f.peerDeviceId).then((b) => b!.state),
        'unregistered',
      );
      final logoutAgain = await f.deleteBinding(f.peerBearer);
      expect(logoutAgain.status, 200);
      expect(
        ((logoutAgain.json! as Map)['binding'] as Map)['state'],
        'unregistered',
      );

      // Re-login: the phone gets a fresh device row and a fresh active binding;
      // the old unregistered binding is gone and never used again.
      final relogin = await _login(shared, f.peerId, 'peer-phone');
      final reRegister = await f.putBinding(relogin.bearer, _Fixture.peerToken);
      expect(reRegister.status, 200);
      final rebinding = (reRegister.json! as Map)['binding'] as Map;
      expect(rebinding['state'], 'active');
      expect(rebinding['generation'], 1);
      expect(rebinding['deviceId'], relogin.deviceId);
      expect(
        await f.push.currentBinding(f.peerId, f.peerDeviceId),
        isNull,
        reason: 'old device row was evicted, so its binding is gone',
      );
      final sentBefore = f.gateway.sent.length;
      final after = await f.sendMessage(
        f.ownerBearer,
        f.directId,
        '重新登录后',
        clientMsgId: 'switch-3',
      );
      await f.settle();
      final afterId = _messageId(after);
      final afterRows = await _deliveriesOf(f, f.peerId, afterId);
      // peer-phone (re-login) + peer-tablet both receive; the evicted old
      // device does not.
      expect(afterRows, hasLength(2));
      expect(afterRows.map((d) => d.deviceId).toSet(), {
        relogin.deviceId,
        f.peerTabletDeviceId,
      });
      expect(afterRows.every((d) => d.state == PushDeliveryState.accepted), isTrue);
      // +2 pushes for switch-2's pending owner/third rows and +2 for switch-3's
      // new peer devices; the evicted old peer-phone is never pushed.
      expect(f.gateway.sent.length, sentBefore + 4);
      final afterSwitch = f.gateway.sent.sublist(sentBefore);
      expect(
        afterSwitch.where((r) => r.token == _Fixture.peerToken),
        hasLength(1),
        reason: 'the re-login phone binding is pushed once',
      );
      expect(
        afterSwitch.where((r) => r.token == _Fixture.peerTabletToken),
        hasLength(1),
        reason: 'the surviving tablet binding is pushed once',
      );
    });

    test('N2-06: evicted device loses push capability; surviving device keeps '
        'receiving', () async {
      final f = await _open(shared);
      // Log in a third device for peer: accounts keeps at most two devices and
      // evicts the oldest (peer-phone), deleting its device row; the push
      // binding cascades with it.
      final extra = await _login(shared, f.peerId, 'peer-laptop');
      expect(extra.deviceId, isNot(f.peerDeviceId));
      expect(await f.push.currentBinding(f.peerId, f.peerDeviceId), isNull);

      final m1 = await f.sendMessage(
        f.ownerBearer,
        f.directId,
        '只发给还在的设备',
        clientMsgId: 'evict-1',
      );
      final m1Id = _messageId(m1);
      await f.settle();
      final rows = await _deliveriesOf(f, f.peerId, m1Id);
      // Only the surviving peer-tablet binding gets a delivery.
      expect(rows, hasLength(1));
      expect(rows.single.deviceId, f.peerTabletDeviceId);
      expect(f.gateway.sent.map((r) => r.token), [_Fixture.peerTabletToken]);
    });

    test('N2-05: registering the same vendor token under another account '
        'invalidates a stale offline-logout binding and cancels its pending '
        'rows', () async {
      final f = await _open(shared, tablet: false);
      // Peer leaves offline without DELETE: its binding stays active and a
      // delivery for it is still pending.
      final pendingMsg = await f.sendMessage(
        f.ownerBearer,
        f.directId,
        '离线登出前',
        clientMsgId: 'reassign-1',
      );
      final pendingId = _messageId(pendingMsg);
      await f.dispatcher.waitForIdle();
      expect(
        (await _deliveriesOf(f, f.peerId, pendingId)).single.state,
        PushDeliveryState.pending,
      );

      // Account B (third) signs in on the same phone and registers the same
      // FCM token. A vendor token belongs to one installation: peer's stale
      // binding is invalidated and its pending row cancelled; B's binding is
      // active and unaffected by peer's deliveries.
      final reassigned = await f.putBinding(f.thirdBearer, _Fixture.peerToken);
      expect(reassigned.status, 200);
      final thirdBinding = (reassigned.json! as Map)['binding'] as Map;
      expect(thirdBinding['accountId'], f.thirdId);
      expect(thirdBinding['deviceId'], f.thirdDeviceId);
      expect(thirdBinding['state'], 'active');
      expect(thirdBinding['generation'], 2);

      final stale = await f.push.currentBinding(f.peerId, f.peerDeviceId);
      expect(stale!.state, 'invalidated');
      expect(stale.invalidReason, 'token_reassigned');
      expect(
        (await _deliveriesOf(f, f.peerId, pendingId)).single.state,
        PushDeliveryState.cancelled,
      );
      await f.settle();
      expect(f.gateway.sent, isEmpty, reason: 'the stale delivery is cancelled');
      final activeThird = await f.push.currentBinding(f.thirdId, f.thirdDeviceId);
      expect(activeThird!.state, 'active');

      // Peer signs back in with a fresh token: its new binding generation works
      // again and the new message is pushed to it.
      final relogin = await _login(shared, f.peerId, 'peer-phone');
      final back = await f.putBinding(relogin.bearer, 'peer-phone-token');
      expect(back.status, 200);
      expect(((back.json! as Map)['binding'] as Map)['state'], 'active');
      final msg2 = await f.sendMessage(
        f.ownerBearer,
        f.directId,
        '重新登记',
        clientMsgId: 'reassign-2',
      );
      await f.settle();
      expect(f.gateway.sent.map((r) => r.token), ['peer-phone-token']);
      final rows = await _deliveriesOf(f, f.peerId, _messageId(msg2));
      expect(rows, hasLength(1));
      expect(rows.single.deviceId, relogin.deviceId);
      expect(rows.single.state, PushDeliveryState.accepted);
    });

    test('N2-07: no push delivery is registered for a seq the recipient has '
        'already read', () async {
      final f = await _open(shared);
      final m1 = await f.sendMessage(
        f.ownerBearer,
        f.directId,
        '第一条',
        clientMsgId: 'read-1',
      );
      final m1Id = _messageId(m1);
      final m1Seq = _messageSeq(m1);
      await f.settle();
      expect(f.gateway.sent, hasLength(2));

      // Peer reads seq 1 on the phone → account merged read bound advances.
      final ack = await f.call(
        'POST',
        Routes.messageAck.replaceFirst('{conversationId}', f.directId),
        bearer: f.peerBearer,
        body: {'seq': m1Seq},
      );
      expect(ack.status, 200, reason: '${ack.json}');

      // A late append push for an already-covered seq registers no delivery.
      await f.push.onMessageDispatch(
        PushDispatchEvent(
          messageId: m1Id,
          conversationId: f.directId,
          operation: MessageOperation.append,
          origin: MessageOrigin.human,
          revision: 0,
          senderId: f.ownerId,
          seq: m1Seq,
          kindWire: 'text',
        ),
      );
      await f.settle();
      expect(await _deliveriesOf(f, f.peerId, m1Id), hasLength(2));
      expect(f.gateway.sent, hasLength(2));
    });

    test('N2-08: recall before delivery cancels pending rows and never pushes; '
        'edit supersedes pending and pushes the newest revision once', () async {
      final f = await _open(shared);

      // Recall before the executor ran: pending rows are cancelled, no wake
      // (nothing was ever exposed) and the gateway is never called.
      final m1 = await f.sendMessage(
        f.ownerBearer,
        f.directId,
        '马上撤回',
        clientMsgId: 'recall-1',
      );
      final m1Id = _messageId(m1);
      await f.dispatcher.waitForIdle();
      final recall = await f.store.recall(
        conversationId: f.directId,
        messageId: m1Id,
        senderId: f.ownerId,
      );
      expect(recall.isOk, isTrue);
      await f.settle();
      final m1Rows = await _deliveriesOf(f, f.peerId, m1Id);
      expect(m1Rows, hasLength(2));
      expect(m1Rows.every((d) => d.state == PushDeliveryState.cancelled), isTrue);
      expect(f.gateway.sent, isEmpty);

      // Edit before delivery: rev 0 pending rows are superseded; only the new
      // revision is pushed once.
      final m2 = await f.sendMessage(
        f.ownerBearer,
        f.directId,
        '原文',
        clientMsgId: 'edit-1',
      );
      final m2Id = _messageId(m2);
      await f.dispatcher.waitForIdle();
      final edited = await f.store.edit(
        conversationId: f.directId,
        messageId: m2Id,
        senderId: f.ownerId,
        body: const {'text': '改稿'},
      );
      expect(edited.isOk, isTrue);
      final editRev = edited.value.message.revision;
      expect(editRev, greaterThan(0));
      await f.settle();
      final m2Rows = await _deliveriesOf(f, f.peerId, m2Id);
      expect(m2Rows, hasLength(4));
      final rev0 = m2Rows.where((d) => d.revision == 0).toList();
      final rev1 = m2Rows.where((d) => d.revision == editRev).toList();
      expect(rev0.every((d) => d.state == PushDeliveryState.superseded), isTrue);
      expect(rev1, hasLength(2));
      expect(rev1.every((d) => d.state == PushDeliveryState.accepted), isTrue);
      expect(rev1.every((d) => d.operation == 'edit'), isTrue);
      expect(f.gateway.sent, hasLength(2));

      // Recall after delivery: delivered rows keep their facts; one recall
      // wake per exposed device is pushed and pending rows are cancelled.
      final recall2 = await f.store.recall(
        conversationId: f.directId,
        messageId: m2Id,
        senderId: f.ownerId,
      );
      expect(recall2.isOk, isTrue);
      final recallRev = recall2.value.message.revision;
      await f.settle();
      final afterRecall = await _deliveriesOf(f, f.peerId, m2Id);
      final recallRows = afterRecall
          .where((d) => d.operation == 'recall')
          .toList();
      expect(recallRows, hasLength(2));
      expect(
        recallRows.every((d) => d.state == PushDeliveryState.accepted),
        isTrue,
      );
      expect(recallRows.every((d) => d.revision == recallRev), isTrue);
      // Delivered edit rows keep accepted_at (never overwritten).
      expect(
        afterRecall
            .where((d) => d.revision == editRev)
            .every((d) => d.acceptedAt != null),
        isTrue,
      );
      expect(f.gateway.sent, hasLength(4));
    });

    test('N2-10/N2-11: permission denial keeps received without displayed; '
        'read on one device does not read another device', () async {
      final f = await _open(shared);
      final m1 = await f.sendMessage(
        f.ownerBearer,
        f.directId,
        '两条都要收',
        clientMsgId: 'ack-1',
      );
      final m1Id = _messageId(m1);
      await f.settle();
      final rows = await _deliveriesOf(f, f.peerId, m1Id);
      expect(rows, hasLength(2));
      final phone = rows.singleWhere((d) => d.deviceId == f.peerDeviceId);
      final tablet = rows.singleWhere(
        (d) => d.deviceId == f.peerTabletDeviceId,
      );

      // Phone reports received + displayed; a denied notification permission
      // is represented by the absence of displayed while received stays.
      final receipts = await f.postReceipts(f.peerBearer, [
        {
          'kind': 'received',
          'occurredAt': '2026-12-21T08:00:05.000Z',
          'intentKey': 'msg:${f.peerId}:${f.directId}:1',
          'revision': 0,
          'conversationId': f.directId,
          'messageId': m1Id,
          'seq': 1,
        },
        {
          'kind': 'displayed',
          'occurredAt': '2026-12-21T08:00:06.000Z',
          'deliveryId': phone.deliveryId,
        },
      ]);
      expect(receipts.status, 200);
      expect(_results(receipts).map((r) => r['status']).toList(), [
        'recorded',
        'recorded',
      ]);
      final phoneJson =
          (await f.getDelivery(f.peerBearer, phone.deliveryId)).json! as Map;
      expect(phoneJson['state'], 'displayed');
      expect(phoneJson['acceptedAt'], isNotNull);
      expect(phoneJson['receivedAt'], '2026-12-21T08:00:05.000Z');
      expect(phoneJson['displayedAt'], '2026-12-21T08:00:06.000Z');
      expect(phoneJson['readAt'], isNull);
      // Tablet received nothing yet.
      expect(
        ((await f.getDelivery(f.peerTabletBearer, tablet.deliveryId)).json!
            as Map)['receivedAt'],
        isNull,
      );

      // Phone reads the conversation: only the phone delivery gains read_at.
      final ack = await f.call(
        'POST',
        Routes.messageAck.replaceFirst('{conversationId}', f.directId),
        bearer: f.peerBearer,
        body: {'seq': 1},
      );
      expect(ack.status, 200);
      final phoneRead =
          (await f.getDelivery(f.peerBearer, phone.deliveryId)).json! as Map;
      expect(phoneRead['state'], 'read');
      expect(phoneRead['readAt'], isNotNull);
      final tabletAfter =
          (await f.getDelivery(f.peerTabletBearer, tablet.deliveryId)).json!
              as Map;
      expect(tabletAfter['readAt'], isNull);
      expect(tabletAfter['state'], 'accepted');

      // Tablet reads later: its own read time is recorded; the phone's first
      // read time is never overwritten.
      final ackTablet = await f.call(
        'POST',
        Routes.messageAck.replaceFirst('{conversationId}', f.directId),
        bearer: f.peerTabletBearer,
        body: {'seq': 1},
      );
      expect(ackTablet.status, 200);
      final tabletRead =
          (await f.getDelivery(f.peerTabletBearer, tablet.deliveryId)).json!
              as Map;
      expect(tabletRead['state'], 'read');
      expect(tabletRead['readAt'], isNotNull);
      final phoneAgain =
          (await f.getDelivery(f.peerBearer, phone.deliveryId)).json! as Map;
      expect(phoneAgain['readAt'], phoneRead['readAt']);
      final receiptRows = await f.db.query(
        "SELECT delivery_id, kind, occurred_at, received_at "
        "FROM notification_receipts WHERE kind='read' AND delivery_id IN (?,?) "
        'ORDER BY delivery_id',
        [phone.deliveryId, tablet.deliveryId],
      );
      expect(receiptRows, hasLength(2));
    });

    test('N2-12: duplicate and reordered receipts are idempotent; first fact '
        'wins; foreign/forged references are rejected', () async {
      final f = await _open(shared);
      final m1 = await f.sendMessage(
        f.ownerBearer,
        f.directId,
        '回执乱序',
        clientMsgId: 'receipt-1',
      );
      final m1Id = _messageId(m1);
      await f.settle();
      final row = (await _deliveriesOf(f, f.peerId, m1Id)).singleWhere(
        (d) => d.deviceId == f.peerDeviceId,
      );

      // displayed arrives before received; both are recorded independently.
      final first = await f.postReceipts(f.peerBearer, [
        {
          'kind': 'displayed',
          'occurredAt': '2026-12-21T08:01:00.000Z',
          'deliveryId': row.deliveryId,
        },
        {
          'kind': 'received',
          'occurredAt': '2026-12-21T08:00:50.000Z',
          'deliveryId': row.deliveryId,
        },
      ]);
      expect(_results(first).map((r) => r['status']).toList(), [
        'recorded',
        'recorded',
      ]);
      final afterFirst =
          (await f.getDelivery(f.peerBearer, row.deliveryId)).json! as Map;
      expect(afterFirst['state'], 'displayed');
      expect(afterFirst['receivedAt'], '2026-12-21T08:00:50.000Z');
      expect(afterFirst['displayedAt'], '2026-12-21T08:01:00.000Z');

      // Replay with a different timestamp: duplicate, first fact is preserved.
      final replay = await f.postReceipts(f.peerBearer, [
        {
          'kind': 'displayed',
          'occurredAt': '2026-12-21T09:00:00.000Z',
          'deliveryId': row.deliveryId,
        },
      ]);
      expect(_singleStatus(replay), 'duplicate');
      final afterReplay =
          (await f.getDelivery(f.peerBearer, row.deliveryId)).json! as Map;
      expect(afterReplay['displayedAt'], '2026-12-21T08:01:00.000Z');

      // Forged/unauthorised business references are rejected.
      final forged = await f.postReceipts(f.thirdBearer, [
        {
          'kind': 'received',
          'occurredAt': '2026-12-21T08:02:00.000Z',
          'intentKey': 'msg:${f.peerId}:${f.directId}:1',
          'revision': 0,
          'conversationId': f.directId,
          'messageId': m1Id,
          'seq': 1,
        },
        {
          'kind': 'received',
          'occurredAt': '2026-12-21T08:02:00.000Z',
          'intentKey': 'msg:${f.thirdId}:${f.directId}:1',
          'revision': 0,
          'conversationId': f.directId,
          'messageId': 'does-not-exist',
          'seq': 1,
        },
      ]);
      expect(forged.status, 200);
      expect(_results(forged).map((r) => r['status']).toList(), [
        'rejected',
        'rejected',
      ]);
      // Sender cannot create a recipient delivery for its own message.
      final ownMessage = await f.postReceipts(f.ownerBearer, [
        {
          'kind': 'received',
          'occurredAt': '2026-12-21T08:02:00.000Z',
          'intentKey': 'msg:${f.ownerId}:${f.directId}:1',
          'revision': 0,
          'conversationId': f.directId,
          'messageId': m1Id,
          'seq': 1,
        },
      ]);
      expect(_singleStatus(ownMessage), 'rejected');
    });

    test('N2-12/N2-15: a sync receipt that wins the race creates the delivery, '
        'the late dispatch job skips the push, and read stops retries', () async {
      final f = await _open(shared, tablet: false);
      // Message committed without an origin (no dispatch job yet) simulates
      // the event-stream/sync path arriving before M1 push dispatch.
      final msg = await f.append(
        senderId: f.ownerId,
        clientMsgId: 'race-1',
        text: '先收到后分发',
        origin: MessageOrigin.human,
        withOrigin: false,
      );
      // Device received it via sync and reports a business-reference receipt.
      final receipt = await f.postReceipts(f.peerBearer, [
        {
          'kind': 'received',
          'occurredAt': '2026-12-21T08:03:00.000Z',
          'intentKey': 'msg:${f.peerId}:${f.directId}:${msg.seq}',
          'revision': 0,
          'conversationId': f.directId,
          'messageId': msg.messageId,
          'seq': msg.seq,
        },
      ]);
      expect(receipt.status, 200);
      expect(_singleStatus(receipt), 'recorded');
      final createdRows = await _deliveriesOf(f, f.peerId, msg.messageId);
      // Single-device peer: the sync receipt creates the delivery row under
      // the current binding generation.
      expect(createdRows, hasLength(1));
      final deliveryId = createdRows.single.deliveryId;
      expect(createdRows.single.state, PushDeliveryState.received);
      expect(createdRows.single.acceptedAt, isNull);

      // The delayed M1 push lane now runs for the same message/revision: it
      // must merge into the existing delivery and send nothing.
      await f.push.onMessageDispatch(
        PushDispatchEvent(
          messageId: msg.messageId,
          conversationId: f.directId,
          operation: MessageOperation.append,
          origin: MessageOrigin.human,
          revision: 0,
          senderId: f.ownerId,
          seq: msg.seq,
          kindWire: 'text',
        ),
      );
      await f.settle();
      expect(f.gateway.sent, isEmpty);
      final merged = await _deliveriesOf(f, f.peerId, msg.messageId);
      expect(merged, hasLength(1));
      expect(merged.single.deliveryId, deliveryId);
      expect(merged.single.state, PushDeliveryState.received);

      // A late read receipt on a delivery still pending cancels its push: the
      // message is already read, so no wake hint is needed.
      final m2 = await f.sendMessage(
        f.ownerBearer,
        f.directId,
        '读了就别推',
        clientMsgId: 'race-2',
      );
      final m2Id = _messageId(m2);
      final m2Seq = _messageSeq(m2);
      await f.dispatcher.waitForIdle();
      final pending = await _deliveriesOf(f, f.peerId, m2Id);
      expect(pending, hasLength(1));
      expect(pending.single.state, PushDeliveryState.pending);
      final read = await f.postReceipts(f.peerBearer, [
        {
          'kind': 'read',
          'occurredAt': '2026-12-21T08:04:00.000Z',
          'intentKey': 'msg:${f.peerId}:${f.directId}:$m2Seq',
          'revision': 0,
          'conversationId': f.directId,
          'messageId': m2Id,
          'seq': m2Seq,
        },
      ]);
      expect(_singleStatus(read), 'recorded');
      await f.settle();
      // The pending row is already read: no wake hint is pushed.
      expect(f.gateway.sent, isEmpty);
      final phoneRow = (await _deliveriesOf(f, f.peerId, m2Id)).single;
      expect(phoneRow.state, PushDeliveryState.read);
      expect(phoneRow.readAt, DateTime.utc(2026, 12, 21, 8, 4).millisecondsSinceEpoch);
      expect(phoneRow.acceptedAt, isNull);
      final phoneJson =
          (await f.getDelivery(f.peerBearer, phoneRow.deliveryId)).json! as Map;
      expect(phoneJson['readAt'], '2026-12-21T08:04:00.000Z');
    });

    test('N2-13: transient and rate-limited failures retry with bounded '
        'backoff; timeout stays unknown; exhausting attempts fails', () async {
      final f = await _open(shared, tablet: false);
      // Only the phone binding exists: one delivery per message, so retry
      // attempts are deterministic.

      // Transient → retry after 30s; rate limit with retry-after 45s; accepted.
      final m1 = await f.sendMessage(
        f.ownerBearer,
        f.directId,
        '重试',
        clientMsgId: 'retry-1',
      );
      final m1Id = _messageId(m1);
      await f.dispatcher.waitForIdle();
      f.gateway
        ..enqueue(const PushGatewayResult.failed(PushGatewayFailure.transient))
        ..enqueue(
          const PushGatewayResult.failed(
            PushGatewayFailure.rateLimited,
            retryAfter: Duration(seconds: 45),
          ),
        );
      await f.settle();
      var row = (await _deliveriesOf(f, f.peerId, m1Id)).single;
      expect(row.state, PushDeliveryState.retry);
      expect(row.attempts, 1);
      expect(row.lastError, 'transient');
      // Not due yet: advancing 29s still does not call the gateway.
      f.clock.advance(const Duration(seconds: 29));
      expect(await f.push.executeDue(), 0);
      expect(f.gateway.sent, hasLength(1));
      f.clock.advance(const Duration(seconds: 2));
      expect(await f.push.executeDue(), 1);
      row = (await _deliveriesOf(f, f.peerId, m1Id)).single;
      expect(row.state, PushDeliveryState.retry);
      expect(row.attempts, 2);
      expect(row.lastError, 'rate_limited');
      expect(f.gateway.sent, hasLength(2));
      // Vendor retry-after (45s) is honoured ahead of the 60s backoff.
      f.clock.advance(const Duration(seconds: 44));
      expect(await f.push.executeDue(), 0);
      f.clock.advance(const Duration(seconds: 1));
      expect(await f.push.executeDue(), 1);
      row = (await _deliveriesOf(f, f.peerId, m1Id)).single;
      expect(row.state, PushDeliveryState.accepted);
      expect(row.attempts, 3);
      expect(row.acceptedAt, isNotNull);
      expect(f.gateway.sent, hasLength(3));

      // Timeout → unknown, never blind-retried even after time passes.
      final m2 = await f.sendMessage(
        f.ownerBearer,
        f.directId,
        '未知结果',
        clientMsgId: 'retry-2',
      );
      final m2Id = _messageId(m2);
      await f.dispatcher.waitForIdle();
      f.gateway.enqueue(
        const PushGatewayResult.failed(
          PushGatewayFailure.unknown,
          detail: 'timeout',
        ),
      );
      await f.settle();
      row = (await _deliveriesOf(f, f.peerId, m2Id)).single;
      expect(row.state, PushDeliveryState.unknown);
      expect(row.acceptedAt, isNull);
      final callsBefore = f.gateway.sent.length;
      // Advance past the longest retry backoff while keeping the 1h access
      // token valid for the following HTTP send.
      f.clock.advance(const Duration(minutes: 31));
      expect(await f.push.executeDue(), 0);
      expect(f.gateway.sent, hasLength(callsBefore));

      // Exhausting the attempt bound fails the delivery permanently.
      final m3 = await f.sendMessage(
        f.ownerBearer,
        f.directId,
        '一直失败',
        clientMsgId: 'retry-3',
      );
      final m3Id = _messageId(m3);
      await f.dispatcher.waitForIdle();
      for (var i = 0; i < pushMaxAttempts; i++) {
        f.gateway.enqueue(
          const PushGatewayResult.failed(PushGatewayFailure.transient),
        );
      }
      for (var i = 0; i < pushMaxAttempts; i++) {
        await f.push.executeDue();
        f.clock.advance(const Duration(minutes: 31));
      }
      row = (await _deliveriesOf(f, f.peerId, m3Id)).single;
      expect(row.state, PushDeliveryState.failed);
      expect(row.attempts, pushMaxAttempts);
      expect(await f.push.executeDue(), 0);
    });

    test('N2-14: timeline and pending state survive a host restart; accepted '
        'deliveries are never pushed twice', () async {
      final dir = await Directory.systemTemp.createTemp('push-n2-restart-');
      final clock = FakeClock(DateTime.utc(2026, 12, 21, 8));
      final gateway = _RecordingGateway();
      final gateways = PushGatewayRegistry(
        gateways: {PushProviderKind.fcm: gateway},
      );
      Future<Host> boot() async {
        final config = HostConfig(dataDir: dir.path);
        return buildHost(
          config: config,
          clock: clock,
          modules: defaultModules(
            config,
            clock,
            pushGateways: gateways,
            pushExecutorInterval: const Duration(hours: 1),
            passwordHasher: _FastHasher(),
          ),
        );
      }

      var host = await boot();
      try {
        final ownerId = (await host.auth.bootstrapAdmin(
          displayName: 'owner',
          password: _secret,
        )).value;
        final adminToken = (await host.auth.login(
          ownerId,
          _secret,
          deviceName: 'admin-device',
        )).value.accessToken;
        final admin = (await host.auth.scope(adminToken)).value;
        final peerId = (await admin.accounts.createHuman(
          displayName: 'peer',
          password: _secret,
        )).value;
        final owner = (await host.auth.login(
          ownerId,
          _secret,
          deviceName: 'owner-phone',
        )).value;
        final peer = (await host.auth.login(
          peerId,
          _secret,
          deviceName: 'peer-phone',
        )).value;
        const conversation = 'direct-restart';
        // Direct posting requires an active mutual friendship.
        final request = await host.pipeline.handle(
          HostRequest(
            method: 'POST',
            path: Routes.friendRequest.replaceFirst('{accountId}', peerId.value),
            headers: {'authorization': 'Bearer ${owner.accessToken}'},
          ),
        );
        expect(request.status, 200, reason: '${request.json}');
        final accept = await host.pipeline.handle(
          HostRequest(
            method: 'POST',
            path: Routes.friendAccept.replaceFirst('{accountId}', ownerId.value),
            headers: {'authorization': 'Bearer ${peer.accessToken}'},
          ),
        );
        expect(accept.status, 200, reason: '${accept.json}');
        final db = host.registry.services.get<Database>();
        final low = ownerId.value.compareTo(peerId.value) < 0
            ? ownerId.value
            : peerId.value;
        final high = ownerId.value.compareTo(peerId.value) < 0
            ? peerId.value
            : ownerId.value;
        await db.execute(
          'INSERT INTO direct_conversations(id,account_low,account_high,'
          'created_at) VALUES(?,?,?,0)',
          [conversation, low, high],
        );
        final put = await host.pipeline.handle(
          HostRequest(
            method: 'PUT',
            path: Routes.pushDeviceCurrent,
            headers: {'authorization': 'Bearer ${peer.accessToken}'},
            body: const {'provider': 'fcm', 'token': 'restart-token'},
          ),
        );
        expect(put.status, 200);
        Future<String> send(String clientMsgId, String text) async {
          final response = await host.pipeline.handle(
            HostRequest(
              method: 'POST',
              path: Routes.messages.replaceFirst(
                '{conversationId}',
                conversation,
              ),
              headers: {'authorization': 'Bearer ${owner.accessToken}'},
              body: {
                'clientMsgId': clientMsgId,
                'kind': 'text',
                'body': {'text': text},
              },
            ),
          );
          expect(response.status, 200, reason: '${response.json}');
          return ((response.json! as Map)['message'] as Map)['messageId']
              as String;
        }

        final messageId = await send('restart-1', '重启前');
        final dispatcher =
            host.registry.services.get<AcceptedMessageDispatcher>();
        await dispatcher.waitForIdle();
        final push = host.registry.services.get<PushService>();
        // First message accepted before the restart.
        expect(await push.executeDue(), 1);
        final accepted = (await push.listDeliveries(peerId.value)).single;
        expect(accepted.state, PushDeliveryState.accepted);

        // Second message fails transiently: its retry state must survive.
        gateway.enqueue(
          const PushGatewayResult.failed(PushGatewayFailure.transient),
        );
        final message2 = await send('restart-2', '重启后重试');
        await dispatcher.waitForIdle();
        expect(await push.executeDue(), 1);
        final retryRow = (await push.listDeliveries(peerId.value)).singleWhere(
          (d) => d.messageId == message2,
        );
        expect(retryRow.state, PushDeliveryState.retry);
        expect(retryRow.attempts, 1);

        await host.shutdown();
        host = await boot();
        final push2 = host.registry.services.get<PushService>();
        final dispatcher2 =
            host.registry.services.get<AcceptedMessageDispatcher>();
        await dispatcher2.waitForIdle();
        clock.advance(const Duration(minutes: 31));
        var processed = 0;
        for (var i = 0; i < 6; i++) {
          final n = await push2.executeDue();
          processed += n;
          if (n == 0) break;
        }
        expect(processed, 1, reason: 'only the pending retry is sent');
        // One request per accepted delivery (restart-1 once, restart-2 twice:
        // transient then accepted). The accepted restart-1 row is never re-sent.
        expect(gateway.sent.map((r) => r.token), [
          'restart-token',
          'restart-token',
          'restart-token',
        ]);
        final after = await push2.listDeliveries(peerId.value);
        final acceptedAfter = after.singleWhere(
          (d) => d.messageId == messageId,
        );
        expect(acceptedAfter.state, PushDeliveryState.accepted);
        expect(acceptedAfter.attempts, 1);
        expect(acceptedAfter.acceptedAt, accepted.acceptedAt);
        final retried = after.singleWhere((d) => d.messageId == message2);
        expect(retried.state, PushDeliveryState.accepted);
        expect(retried.attempts, 2);
        // The timeline is queryable after the restart via HTTP.
        final timeline = await host.pipeline.handle(
          HostRequest(
            method: 'GET',
            path: Routes.pushDelivery.replaceFirst(
              '{deliveryId}',
              accepted.deliveryId,
            ),
            headers: {'authorization': 'Bearer ${peer.accessToken}'},
          ),
        );
        expect(timeline.status, 200);
        expect((timeline.json! as Map)['state'], 'accepted');
      } finally {
        await host.shutdown();
        await dir.delete(recursive: true);
      }
    });
  });

  group('push channel unavailable (default host, no gateway composed)', () {
    test('records accepted=null and stops retrying; sync-path receipts still '
        'record evidence without a vendor channel', () async {
      final dir = await Directory.systemTemp.createTemp('push-n2-unavailable-');
      final clock = FakeClock(DateTime.utc(2026, 12, 21, 8));
      final config = HostConfig(dataDir: dir.path);
      // No gateways composed: every provider resolves to Unavailable.
      final host = await buildHost(
        config: config,
        clock: clock,
        modules: defaultModules(
          config,
          clock,
          pushExecutorInterval: const Duration(hours: 1),
          passwordHasher: _FastHasher(),
        ),
      );
      addTearDown(() async {
        await host.shutdown();
        await dir.delete(recursive: true);
      });

      final ownerId = (await host.auth.bootstrapAdmin(
        displayName: 'owner',
        password: _secret,
      )).value;
      final adminToken = (await host.auth.login(
        ownerId,
        _secret,
        deviceName: 'admin-device',
      )).value.accessToken;
      final admin = (await host.auth.scope(adminToken)).value;
      final peerId = (await admin.accounts.createHuman(
        displayName: 'peer',
        password: _secret,
      )).value;
      final owner = (await host.auth.login(
        ownerId,
        _secret,
        deviceName: 'owner-phone',
      )).value;
      final peer = (await host.auth.login(
        peerId,
        _secret,
        deviceName: 'peer-phone',
      )).value;
      const direct = 'direct-unavailable';
      final db = host.registry.services.get<Database>();
      final low = ownerId.value.compareTo(peerId.value) < 0
          ? ownerId.value
          : peerId.value;
      final high = ownerId.value.compareTo(peerId.value) < 0
          ? peerId.value
          : ownerId.value;
      await db.execute(
        'INSERT INTO direct_conversations(id,account_low,account_high,'
        'created_at) VALUES(?,?,?,0)',
        [direct, low, high],
      );
      // Direct posting requires an active mutual friendship.
      final friendRequest = await host.pipeline.handle(
        HostRequest(
          method: 'POST',
          path: Routes.friendRequest.replaceFirst('{accountId}', peerId.value),
          headers: {'authorization': 'Bearer ${owner.accessToken}'},
        ),
      );
      expect(friendRequest.status, 200, reason: '${friendRequest.json}');
      final friendAccept = await host.pipeline.handle(
        HostRequest(
          method: 'POST',
          path: Routes.friendAccept.replaceFirst('{accountId}', ownerId.value),
          headers: {'authorization': 'Bearer ${peer.accessToken}'},
        ),
      );
      expect(friendAccept.status, 200, reason: '${friendAccept.json}');
      final push = host.registry.services.get<PushService>();
      final dispatcher = host.registry.services.get<AcceptedMessageDispatcher>();

      Future<HostResponse> call(
        String method,
        String path,
        String bearer,
        Object? body,
      ) => host.pipeline.handle(
        HostRequest(
          method: method,
          path: path,
          headers: {'authorization': 'Bearer $bearer'},
          body: body,
        ),
      );

      final send = await call(
        'POST',
        Routes.messages.replaceFirst('{conversationId}', direct),
        owner.accessToken,
        {
          'clientMsgId': 'unavail-1',
          'kind': 'text',
          'body': {'text': '没有推送通道'},
        },
      );
      expect(send.status, 200);
      final messageId =
          ((send.json! as Map)['message'] as Map)['messageId'] as String;
      await dispatcher.waitForIdle();
      // Peer registers a binding even though no gateway is configured.
      final put = await call(
        'PUT',
        Routes.pushDeviceCurrent,
        peer.accessToken,
        const {'provider': 'fcm', 'token': 'peer-token-no-gateway'},
      );
      expect(put.status, 200);
      // A second message triggers the unavailable executor path.
      final send2 = await call(
        'POST',
        Routes.messages.replaceFirst('{conversationId}', direct),
        owner.accessToken,
        {
          'clientMsgId': 'unavail-2',
          'kind': 'text',
          'body': {'text': '第二条'},
        },
      );
      final message2 =
          ((send2.json! as Map)['message'] as Map)['messageId'] as String;
      await dispatcher.waitForIdle();
      for (var i = 0; i < 6; i++) {
        if (await push.executeDue() == 0) break;
      }
      var rows = await push.listDeliveries(peerId.value);
      final second = rows.singleWhere((d) => d.messageId == message2);
      expect(second.state, PushDeliveryState.unavailable);
      expect(second.acceptedAt, isNull);
      expect(second.lastError, 'channel_unavailable');
      // No retry later (advance past the max backoff while keeping the 1h
      // access token valid for the following HTTP receipt).
      clock.advance(const Duration(minutes: 31));
      expect(await push.executeDue(), 0);

      // A business-reference receipt records sync-path evidence for the first
      // message (no push was ever accepted).
      final receipt = await call(
        'POST',
        Routes.pushReceipts,
        peer.accessToken,
        {
          'receipts': [
            {
              'kind': 'received',
              'occurredAt': '2026-12-21T08:10:00.000Z',
              'intentKey': 'msg:${peerId.value}:$direct:1',
              'revision': 0,
              'conversationId': direct,
              'messageId': messageId,
              'seq': 1,
            },
          ],
        },
      );
      expect(receipt.status, 200);
      expect(_singleStatus(receipt), 'recorded');
      rows = await push.listDeliveries(peerId.value);
      final first = rows.singleWhere((d) => d.messageId == messageId);
      expect(first.state, PushDeliveryState.received);
      expect(first.acceptedAt, isNull);
      expect(
        first.receivedAt,
        DateTime.utc(2026, 12, 21, 8, 10).millisecondsSinceEpoch,
      );
    });
  });

  group('push HTTP API boundaries', () {
    test('device binding: auth, validation, idempotency, no token echo/storage',
        () async {
      final f = await _open(shared);
      final anon = await f.call(
        'PUT',
        Routes.pushDeviceCurrent,
        body: const {'provider': 'fcm', 'token': 't'},
      );
      expect(anon.status, 401);
      final anonDelete = await f.call('DELETE', Routes.pushDeviceCurrent);
      expect(anonDelete.status, 401);

      for (final bad in [
        {'provider': 'apns', 'token': 't'},
        {'provider': 'fcm', 'token': ''},
        {'provider': 'fcm', 'token': 'has space'},
        {'provider': 'fcm', 'token': 't', 'extra': 1},
        {'provider': 'fcm'},
        {'token': 't'},
        'not-a-map',
      ]) {
        final response = await f.call(
          'PUT',
          Routes.pushDeviceCurrent,
          bearer: f.peerBearer,
          body: bad,
        );
        expect(response.status, 400, reason: 'bad registration $bad');
      }
      final withQuery = await f.call(
        'PUT',
        Routes.pushDeviceCurrent,
        bearer: f.peerBearer,
        query: {'accountId': f.thirdId},
        body: const {'provider': 'fcm', 'token': 't'},
      );
      expect(withQuery.status, 400);

      final ok = await f.putBinding(f.peerBearer, 'api-boundary-token');
      expect(ok.status, 200);
      expect(((ok.json! as Map)['binding'] as Map)['generation'], 2);
      final json = jsonEncode(ok.json);
      expect(json, isNot(contains('api-boundary-token')));
      expect(json, isNot(contains('token')));
      expect(json, contains('generation'));

      // The vendor token is never stored in clear on disk (sealed column only).
      final bindingRow = (await f.db.query(
        'SELECT * FROM push_device_bindings WHERE account_id=? AND device_id=?',
        [f.peerId, f.peerDeviceId],
      )).single;
      expect(bindingRow['token_sealed'], isNot(contains('api-boundary-token')));
      for (final entity in f.dir.listSync(recursive: true)) {
        if (entity is! File) continue;
        final bytes = entity.readAsBytesSync();
        final latin = latin1.decode(bytes, allowInvalid: true);
        expect(
          latin.contains('api-boundary-token'),
          isFalse,
          reason: 'vendor token leaked into ${entity.path}',
        );
      }

      final deleted = await f.deleteBinding(f.peerBearer);
      expect(deleted.status, 200);
      expect(((deleted.json! as Map)['binding'] as Map)['state'], 'unregistered');
      final again = await f.deleteBinding(f.peerBearer);
      expect(again.status, 200);
      expect(((again.json! as Map)['binding'] as Map)['state'], 'unregistered');
      final deletedBody = await f.call(
        'DELETE',
        Routes.pushDeviceCurrent,
        bearer: f.peerBearer,
        body: const {'x': 1},
      );
      expect(deletedBody.status, 400);
    });

    test('receipts and timeline: batch shape, unknown fields, anonymous calls, '
        'cross-account 404 and empty-device delete', () async {
      final f = await _open(shared);
      final anonReceipts = await f.call(
        'POST',
        Routes.pushReceipts,
        body: const {
          'receipts': [
            {
              'kind': 'hint',
              'occurredAt': '2026-12-21T08:00:00Z',
              'deliveryId': 'pd_0123456789abcdef01234567',
            },
          ],
        },
      );
      expect(anonReceipts.status, 401);
      expect(
        (await f.call(
          'GET',
          Routes.pushDelivery.replaceFirst(
            '{deliveryId}',
            'pd_0123456789abcdef01234567',
          ),
        )).status,
        401,
      );
      for (final bad in [
        null,
        <String, Object?>{},
        {'receipts': <Object?>[]},
        {
          'receipts': [
            {
              'kind': 'nope',
              'occurredAt': '2026-12-21T08:00:00Z',
              'deliveryId': 'pd_0123456789abcdef01234567',
            },
          ],
        },
        {
          'receipts': [
            {'kind': 'hint', 'occurredAt': '2026-12-21T08:00:00Z'},
          ],
        },
        {
          'receipts': [
            {
              'kind': 'hint',
              'occurredAt': '2026-12-21T08:00:00Z',
              'deliveryId': 'pd_0123456789abcdef01234567',
              'title': 'x',
            },
          ],
        },
        {
          'receipts': [
            {
              'kind': 'hint',
              'occurredAt': '2026-12-21T08:00:00Z',
              'deliveryId': 'pd_0123456789abcdef01234567',
            },
          ],
          'extra': true,
        },
      ]) {
        final response = await f.call(
          'POST',
          Routes.pushReceipts,
          bearer: f.peerBearer,
          body: bad,
        );
        expect(response.status, 400, reason: 'bad batch $bad');
      }
      // Unknown delivery id → rejected (not an oracle for other accounts).
      final unknown = await f.postReceipts(f.peerBearer, [
        {
          'kind': 'hint',
          'occurredAt': '2026-12-21T08:00:00Z',
          'deliveryId': 'pd_ffffffffffffffffffffffff',
        },
      ]);
      expect(unknown.status, 200);
      expect(_singleStatus(unknown), 'rejected');
      // Unknown timeline → 404; malformed id → 404.
      expect(
        (await f.getDelivery(f.peerBearer, 'pd_ffffffffffffffffffffffff')).status,
        404,
      );
      expect((await f.getDelivery(f.peerBearer, 'not-a-ref')).status, 404);
      // Query/body on GET is rejected.
      expect(
        (await f.call(
          'GET',
          Routes.pushDelivery.replaceFirst(
            '{deliveryId}',
            'pd_0123456789abcdef01234567',
          ),
          bearer: f.peerBearer,
          query: {'x': '1'},
        )).status,
        400,
      );
    });

    test('a fresh device without any binding can delete idempotently and gets '
        'a null view', () async {
      final f = await _open(shared);
      final fresh = await _login(shared, f.thirdId, 'third-fresh');
      final emptyDelete = await f.deleteBinding(fresh.bearer);
      expect(emptyDelete.status, 200);
      expect((emptyDelete.json! as Map)['binding'], isNull);
    });
  });

  group('message dispatch plan (R3/N2)', () {
    test('push is an independent destination for every append source and '
        'revision; owner_ai_reply never re-enters observers', () {
      for (final origin in [
        MessageOrigin.human,
        MessageOrigin.ownerAiReply,
        MessageOrigin.ruleGreeting,
        MessageOrigin.modelProactive,
        MessageOrigin.scheduled,
        MessageOrigin.groupAi,
        MessageOrigin.agent,
      ]) {
        final plan = dispatchPlanFor(origin, MessageOperation.append);
        expect(plan.push, isTrue, reason: 'append origin $origin must push');
      }
      expect(
        dispatchPlanFor(
          MessageOrigin.ownerAiReply,
          MessageOperation.append,
        ).observers,
        isFalse,
      );
      expect(
        dispatchPlanFor(MessageOrigin.human, MessageOperation.append).observers,
        isTrue,
      );
      expect(
        dispatchPlanFor(
          MessageOrigin.scheduled,
          MessageOperation.append,
        ).observers,
        isFalse,
      );
      for (final operation in [
        MessageOperation.edit,
        MessageOperation.recall,
        MessageOperation.delete,
      ]) {
        final plan = dispatchPlanFor(MessageOrigin.revision, operation);
        expect(plan.push, isTrue, reason: '$operation must reach push');
        expect(plan.observers, isFalse);
      }
      final unknown = dispatchPlanFor('who_knows', MessageOperation.append);
      expect(unknown.push, isFalse);
      expect(unknown.index, isFalse);
      expect(unknown.event, isFalse);
      expect(unknown.observers, isFalse);
    });
  });
}
