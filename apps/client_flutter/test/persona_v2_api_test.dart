import 'dart:convert';

import 'package:client_flutter/features/ai_config/persona_card_v2.dart';
import 'package:client_flutter/net/host_connection.dart';
import 'package:client_flutter/net/persona_v2_api.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:jingyu_core/jingyu_core.dart';

const _profile = 'profile-a';
const _path = '/api/v1/ai-profiles/profile-a/persona';

Map<String, Object?> sample(int index) => {
  'user': '用户 $index',
  'ai': '她 $index',
};

Map<String, Object?> v2Json({String policy = 'judge', int closeness = 3}) => {
  'version': 2,
  'voice': {
    'samples': [for (var i = 0; i < 5; i++) sample(i)],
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
  'proactive': {
    'closeness': closeness,
    'remember_when': ['下雨天'],
  },
  'reply': {'policy': policy, 'force_after_skips': true},
};

Map<String, Object?> cardJson({int version = 3, Map<String, Object?>? v2}) {
  final layerMap = <String, Object?>{
    'p0': {'name': 'Nora'},
    'p1': {'tone': 'gentle'},
    'p2': {'mood': 'calm'},
  };
  if (v2 != null) layerMap['v2'] = v2;
  return {
    'aiId': _profile,
    'version': version,
    'locked': false,
    'layers': layerMap,
  };
}

class _FakeConnection extends HostConnection {
  _FakeConnection()
    : super(Uri.parse('http://persona-v2.invalid'), 'synthetic');

  Map<String, Object?> card = cardJson(v2: v2Json());
  int getStatus = 200;
  int patchStatus = 200;
  final calls = <(String method, String path, Map<String, Object?>? body)>[];
  Map<String, Object?> Function(Map<String, Object?> body)? patchReply;

  Never _throw(int code) => throw HostRequestException(
    Failure(switch (code) {
      400 => FailureCode.invalidArgument,
      401 => FailureCode.unauthenticated,
      403 => FailureCode.forbidden,
      404 => FailureCode.notFound,
      409 => FailureCode.conflict,
      _ => FailureCode.unavailable,
    }, 'synthetic'),
  );

  @override
  Future<Map<String, Object?>> request(
    String method,
    String path, {
    Map<String, Object?>? body,
    Map<String, String>? query,
    bool retryAuthentication = true,
    bool allowEmptySuccess = false,
  }) async {
    calls.add((method, path, body));
    expect(retryAuthentication, isFalse);
    if (method == 'GET') {
      if (getStatus != 200) _throw(getStatus);
      return card;
    }
    if (method == 'PATCH') {
      if (patchStatus != 200) _throw(patchStatus);
      final reply = patchReply;
      if (reply != null) return reply(body!);
      final diff = body!['diff']! as Map<String, Object?>;
      return cardJson(
        version: (card['version']! as int) + 1,
        v2: diff['v2'] as Map<String, Object?>,
      );
    }
    throw HostRequestException(
      const Failure(FailureCode.invalidArgument, 'synthetic'),
    );
  }
}

void main() {
  late _FakeConnection host;
  late PersonaV2Api api;
  setUp(() {
    host = _FakeConnection();
    api = PersonaV2Api(host);
  });
  tearDown(() async {
    await host.close();
  });

  test('loads layers.v2 and returns null for legacy cards', () async {
    final v2 = await api.loadV2(_profile);
    expect(v2, isNotNull);
    expect((v2!['voice']! as Map<String, Object?>)['samples'], hasLength(5));
    expect(host.calls.single.$1, 'GET');
    expect(host.calls.single.$2, _path);

    host.card = cardJson();
    expect(await api.loadV2(_profile), isNull);
  });

  test('loadCard preserves a legacy card for display instead of treating it as absent', () async {
    host.card = cardJson();
    final raw = await api.loadCard(_profile);
    expect(raw, isNotNull);
    final document = PersonaCardV2Document.parseText(raw);
    expect(document.legacy, isNotNull);
    expect(document.hasV2, isFalse);
    expect(host.calls.single.$2, _path);
  });

  test('load maps missing persona, invalid v2 and malformed cards', () async {
    host.getStatus = 404;
    await expectLater(
      api.loadV2(_profile),
      throwsA(
        isA<PersonaV2Exception>().having(
          (error) => error.problem,
          'problem',
          PersonaV2Problem.personaMissing,
        ),
      ),
    );

    host.getStatus = 200;
    host.card = cardJson(v2: v2Json(closeness: 9));
    await expectLater(
      api.loadV2(_profile),
      throwsA(
        isA<PersonaV2Exception>().having(
          (error) => error.problem,
          'problem',
          PersonaV2Problem.unknown,
        ),
      ),
    );

    host.card = {...cardJson(v2: v2Json()), 'extra': true};
    await expectLater(api.loadV2(_profile), throwsA(isA<PersonaV2Exception>()));
  });

  test('saves via CAS edit diff and validates the receipt', () async {
    final next = v2Json(policy: 'always');
    host.card = cardJson(version: 3, v2: v2Json());
    await api.saveV2(_profile, next);
    expect(host.calls, hasLength(2));
    expect(host.calls.first.$1, 'GET');
    expect(host.calls.last.$1, 'PATCH');
    expect(host.calls.last.$2, _path);
    final body = host.calls.last.$3!;
    expect(body['expectedVersion'], 3);
    expect(body['reason'], '人格卡 v2 编辑');
    expect(body['diff'], {'v2': PersonaCardV2.fromJson(next).toJson()});
  });

  test(
    'saving identical v2 content is idempotent and sends no PATCH',
    () async {
      host.card = cardJson(version: 5, v2: v2Json());
      await api.saveV2(_profile, v2Json());
      expect(host.calls, hasLength(1));
      expect(host.calls.single.$1, 'GET');
    },
  );

  test('saving onto a legacy card writes the whole v2 block', () async {
    host.card = cardJson(version: 2);
    await api.saveV2(_profile, v2Json());
    expect(host.calls.last.$1, 'PATCH');
    expect(host.calls.last.$3!['expectedVersion'], 2);
    expect((host.calls.last.$3!['diff']! as Map)['v2'], isNotNull);
  });

  test('conflict and mismatched receipts are classified', () async {
    host.card = cardJson(version: 4, v2: v2Json(policy: 'always'));
    host.patchStatus = 409;
    await expectLater(
      api.saveV2(_profile, v2Json()),
      throwsA(
        isA<PersonaV2Exception>().having(
          (error) => error.problem,
          'problem',
          PersonaV2Problem.conflict,
        ),
      ),
    );

    host.patchStatus = 200;
    host.patchReply = (body) => cardJson(version: 4, v2: v2Json());
    await expectLater(
      api.saveV2(_profile, v2Json()),
      throwsA(
        isA<PersonaV2Exception>().having(
          (error) => error.problem,
          'problem',
          PersonaV2Problem.unknown,
        ),
      ),
    );
  });

  test('local invalid v2 is refused before any request', () async {
    await expectLater(
      api.saveV2(_profile, v2Json(closeness: 0)),
      throwsA(
        isA<PersonaV2Exception>().having(
          (error) => error.problem,
          'problem',
          PersonaV2Problem.refused,
        ),
      ),
    );
    expect(host.calls, isEmpty);
  });

  test('host cards with line breaks in legacy values read and save', () async {
    host.card = {
      ...cardJson(v2: v2Json()),
      'layers': {
        'p0': {'name': 'Nora'},
        'p1': {'tone': 'gentle'},
        'p2': {'mood': '今天有点累\n想早点睡'},
        'v2': v2Json(),
      },
    };
    expect(await api.loadV2(_profile), isNotNull);
    final raw = await api.loadCard(_profile);
    expect(raw, contains('想早点睡'));
    await api.saveV2(_profile, v2Json(policy: 'always'));
    expect(host.calls.last.$1, 'PATCH');
    expect((host.calls.last.$3!['diff']! as Map).keys, ['v2']);
  });

  test('legacy cards above import limits stay readable', () async {
    host.card = {
      ...cardJson(),
      'layers': {
        'p0': {for (var i = 0; i < 33; i++) 'k$i': 'v$i'},
        'p1': {'tone': 'gentle'},
        'p2': {'mood': 'calm'},
      },
    };
    expect(await api.loadV2(_profile), isNull);
    final raw = await api.loadCard(_profile);
    final document = PersonaCardV2Document.parseHostText(raw);
    expect(document.legacy, isNull);
    expect(document.hostLayers, isNotNull);
    expect(document.hasLegacy, isTrue);
    expect(document.summary, contains('P0 33 项'));
  });

  test('host layers that the host itself would reject still fail', () async {
    host.card = {
      ...cardJson(),
      'layers': {
        'p0': {'name': 'Nora'},
        'p1': {'tone': 'gentle'},
        'p2': {'mood': 42},
      },
    };
    await expectLater(
      api.loadCard(_profile),
      throwsA(
        isA<PersonaV2Exception>().having(
          (error) => error.problem,
          'problem',
          PersonaV2Problem.unknown,
        ),
      ),
    );
  });

  test('API and card readers accept and reject the same host layers', () async {
    Map<String, Object?> layers(Map<String, Object?> p2) => {
      'p0': {'name': 'Nora'},
      'p1': {'tone': 'gentle'},
      'p2': p2,
    };
    // Host-stored values may carry tabs / line breaks / CR.
    for (final p2 in <Map<String, Object?>>[
      {'mood': '今天有点累\n想早点睡'},
      {'mood': 'tab\there'},
      {'mood': 'cr\rhere'},
    ]) {
      host.card = {...cardJson(), 'layers': layers(p2)};
      final raw = await api.loadCard(_profile);
      expect(PersonaCardV2Document.parseHostText(raw).hasLegacy, isTrue);
    }
    // But not control characters, blank values or non-string values.
    for (final p2 in <Map<String, Object?>>[
      {'bad\u0001key': 'x'},
      {'mood': 'x\u0001y'},
      {'mood': ''},
      {'mood': 42},
    ]) {
      host.card = {...cardJson(), 'layers': layers(p2)};
      await expectLater(
        api.loadCard(_profile),
        throwsA(isA<PersonaV2Exception>()),
      );
      expect(
        () => PersonaCardV2Document.parseHostText(jsonEncode(layers(p2))),
        throwsFormatException,
      );
    }
  });
}
