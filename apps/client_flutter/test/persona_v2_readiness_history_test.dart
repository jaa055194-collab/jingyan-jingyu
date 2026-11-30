import 'package:client_flutter/net/host_connection.dart';
import 'package:client_flutter/net/owner_ai_direct_api.dart';
import 'package:client_flutter/net/owner_ai_readiness_api.dart';
import 'package:client_flutter/net/persona_history_api.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:jingyu_core/jingyu_core.dart';

const _profilePath = '/api/v1/ai-profiles/profile';
const _personaPath = '/api/v1/ai-profiles/profile/persona';
const _historyPath = '/api/v1/ai-profiles/profile/persona/history';

Map<String, Object?> sample(int index) => {
  'user': '用户 $index',
  'ai': '她 $index',
};

Map<String, Object?> v2Json({
  int samples = 5,
  int closeness = 3,
  String policy = 'judge',
}) => {
  'version': 2,
  'voice': {
    'samples': [for (var i = 0; i < samples; i++) sample(i)],
    'habits': ['句尾带“嗯”'],
    'avoid': ['作为一个 AI'],
  },
  'life': {
    'routine': '07:30–08:30 起床',
    'hobbies': [
      {'name': '养多肉', 'unit': '株'},
    ],
    'places': ['咖啡馆'],
    'small_things': ['猫又来了'],
  },
  'proactive': {'closeness': closeness, 'remember_when': ['下雨天']},
  'reply': {'policy': policy, 'force_after_skips': true},
};

Map<String, Object?> personaJson({Map<String, Object?>? v2}) {
  final layerMap = layers(v2: v2);
  return {
    'aiId': 'profile',
    'version': 3,
    'locked': true,
    'layers': layerMap,
  };
}

Map<String, Object?> layers({Map<String, Object?>? v2}) {
  final layerMap = <String, Object?>{
    'p0': {'name': 'Nora'},
    'p1': {'tone': 'gentle'},
    'p2': {'mood': 'calm'},
  };
  if (v2 != null) layerMap['v2'] = v2;
  return layerMap;
}

Map<String, Object?> historyRow({Map<String, Object?>? v2}) {
  final diffMap = <String, Object?>{
    'p0': <String, Object?>{},
    'p1': <String, Object?>{},
    'p2': <String, Object?>{},
  };
  if (v2 != null) diffMap['v2'] = v2;
  return {
    'id': 'change-2',
    'version': 2,
    'kind': 'edit',
    'actorAccountId': 'owner',
    'before': layers(v2: v2),
    'after': layers(v2: v2),
    'diff': diffMap,
    'reason': '更新人格卡 v2',
    'evidenceIds': <String>[],
    'at': '2026-11-30T02:00:00.000Z',
    'lockedBefore': true,
    'lockedAfter': true,
    'revertsChangeId': null,
  };
}

class _FakeConnection extends HostConnection {
  _FakeConnection() : super(Uri.parse('http://persona.invalid'), 'synthetic');

  Map<String, Object?> persona = personaJson(v2: v2Json());
  Map<String, Object?> history = {
    'changes': [historyRow(v2: v2Json())],
    'nextAfterVersion': null,
  };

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
    if (path == _profilePath) {
      return {
        'profileId': 'profile',
        'accountId': 'ai-account',
        'ownerAccountId': 'owner',
      };
    }
    if (path == _personaPath) return persona;
    throw HostRequestException(
      Failure(FailureCode.notFound, 'synthetic'),
    );
  }

  @override
  Future<Map<String, Object?>> getBoundedJsonWithQuery(
    String path, {
    required Map<String, String> query,
    required int maxResponseBytes,
    HostReadCancellation? cancellation,
  }) async {
    expect(path, _historyPath);
    return history;
  }
}

void main() {
  late _FakeConnection host;
  late OwnerAiReadinessApi readiness;
  late PersonaHistoryApi history;
  late OwnedAiProfileIdentity identity;

  setUp(() {
    host = _FakeConnection();
    readiness = OwnerAiReadinessApi(host);
    history = PersonaHistoryApi(host);
    identity = OwnedAiProfileIdentity.fromJson(
      {'profileId': 'profile', 'accountId': 'ai-account', 'ownerAccountId': 'owner'},
      expectedAccountId: 'ai-account',
      expectedOwnerAccountId: 'owner',
    );
  });
  tearDown(() async {
    await host.close();
  });

  test('persona read exposes layers.v2 as shared model plus raw JSON', () async {
    final result = await readiness.readPersona(identity);
    expect(result.status, ConfigurationReadStatus.configurationPresent);
    final card = result.value!;
    expect(card.v2, isA<PersonaCardV2>());
    expect(card.v2!.voice!.samples, hasLength(5));
    expect(card.v2!.reply.policy, ReplyPolicy.judge);
    expect(card.v2Json, isNotNull);
    expect(() => card.v2Json!['version'] = 9, throwsUnsupportedError);
    expect(card.layers['p0'], {'name': 'Nora'});
  });

  test('old persona responses without v2 still parse', () async {
    host.persona = personaJson();
    final result = await readiness.readPersona(identity);
    expect(result.status, ConfigurationReadStatus.configurationPresent);
    expect(result.value!.v2, isNull);
  });

  test('invalid or oversize v2 in persona read fails closed', () async {
    host.persona = personaJson(v2: v2Json(closeness: 7));
    expect(
      (await readiness.readPersona(identity)).status,
      ConfigurationReadStatus.unknown,
    );

    host.persona = personaJson(
      v2: {
        ...v2Json(),
        'life': {
          'routine': 'x' * (64 * 1024),
          'hobbies': <Object?>[],
          'places': <Object?>[],
          'small_things': <Object?>[],
        },
      },
    );
    expect(
      (await readiness.readPersona(identity)).status,
      ConfigurationReadStatus.unknown,
    );
  });

  test('history passes optional v2 snapshots and diff through', () async {
    final page = await history.read(
      'profile',
      afterVersion: 0,
      cancellation: HostReadCancellation(),
    );
    final entry = page.entries.single;
    expect(entry.beforeV2, isNotNull);
    expect(entry.afterV2, isNotNull);
    expect(entry.diffV2, isNotNull);
    expect(entry.changedFields['v2'], 1);
    expect((entry.beforeV2!['reply']! as Map<String, Object?>)['policy'], 'judge');
  });

  test('history without v2 keeps old projection and counts only p0-p2', () async {
    host.history = {
      'changes': [historyRow()],
      'nextAfterVersion': null,
    };
    final page = await history.read(
      'profile',
      afterVersion: 0,
      cancellation: HostReadCancellation(),
    );
    final entry = page.entries.single;
    expect(entry.beforeV2, isNull);
    expect(entry.afterV2, isNull);
    expect(entry.diffV2, isNull);
    expect(entry.changedFields.keys, unorderedEquals(['p0', 'p1', 'p2']));
  });

  test('history rejects malformed v2 blocks', () async {
    host.history = {
      'changes': [historyRow(v2: v2Json(closeness: 0))],
      'nextAfterVersion': null,
    };
    await expectLater(
      history.read(
        'profile',
        afterVersion: 0,
        cancellation: HostReadCancellation(),
      ),
      throwsFormatException,
    );
  });

  test('history v2 is not echoed in failure messages', () async {
    try {
      host.history = {
        'changes': [
          historyRow(v2: {
            ...v2Json(),
            'proactive': {'closeness': 9, 'remember_when': 'secret-sentinel'},
          }),
        ],
        'nextAfterVersion': null,
      };
      await history.read(
        'profile',
        afterVersion: 0,
        cancellation: HostReadCancellation(),
      );
      fail('expected rejection');
    } on FormatException catch (error) {
      expect(error.message, isNot(contains('secret-sentinel')));
    }
  });
}
