// CR-04 情绪天气客户端 API 的严格解析、标识/时区/天气校验、错误映射与
// 「不自动重试」契约。
//
// 宿主契约（apps/host/lib/src/creative/mood/mood_service.dart）：
// - GET  /api/v1/ai-profiles/{aiId}/mood/today?utcOffsetMinutes=N
//   → {enabled, dayKey, owner, ai}，entry={subject,weather,source,dayKey,updatedAt}
// - PUT  同路径，body 恰好 {weather, utcOffsetMinutes} → owner entry
// - GET  /api/v1/ai-profiles/{aiId}/mood/settings → {enabled,allowInferred,allowCare}
// - PUT  同路径，body 至少一个 bool 字段 → 完整 settings

import 'dart:async';
import 'dart:io';

import 'package:client_flutter/net/host_connection.dart';
import 'package:client_flutter/net/mood_api.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:jingyu_core/jingyu_core.dart';

const _aiId = 'ai-account-1';
const _todayPath = '/api/v1/ai-profiles/$_aiId/mood/today';
const _settingsPath = '/api/v1/ai-profiles/$_aiId/mood/settings';
const _dayKey = '2026-12-02';

Map<String, Object?> entryJson({
  String subject = 'owner',
  String weather = 'sunny',
  String source = 'manual',
  String? dayKey = _dayKey,
  String updatedAt = '2026-12-02T01:02:03.000Z',
}) => <String, Object?>{
  'subject': subject,
  'weather': weather,
  'source': source,
  'dayKey': dayKey ?? _dayKey,
  'updatedAt': updatedAt,
};

Map<String, Object?> todayJson({
  bool enabled = true,
  Object? owner = const _EntryMarker(),
  Object? ai = const _EntryMarker(),
}) => <String, Object?>{
  'enabled': enabled,
  'dayKey': _dayKey,
  'owner': identical(owner, const _EntryMarker())
      ? entryJson(subject: 'owner', weather: 'sunny', source: 'manual')
      : owner,
  'ai': identical(ai, const _EntryMarker())
      ? entryJson(subject: 'ai', weather: 'rainy', source: 'life_engine')
      : ai,
};

class _EntryMarker {
  const _EntryMarker();
}

Map<String, Object?> settingsJson({
  bool enabled = true,
  bool allowInferred = false,
  bool allowCare = false,
}) => <String, Object?>{
  'enabled': enabled,
  'allowInferred': allowInferred,
  'allowCare': allowCare,
};

class _Call {
  _Call(
    this.method,
    this.path,
    this.body,
    this.query,
    this.retryAuthentication,
  );
  final String method;
  final String path;
  final Map<String, Object?> body;
  final Map<String, String> query;
  final bool retryAuthentication;
}

/// Fake transport only: it never opens a socket and never retries. Each call is
/// recorded so the tests can assert one explicit request per operation.
class _FakeMoodConnection extends HostConnection {
  _FakeMoodConnection() : super(Uri.parse('http://mood.invalid'), 'test-token');

  final List<_Call> calls = <_Call>[];
  Future<Map<String, Object?>> Function(_Call call)? handler;

  void reply(Map<String, Object?> json) {
    handler = (_) async => json;
  }

  void fail(Object error) {
    handler = (_) async => throw error;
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
    final call = _Call(
      method,
      path,
      Map<String, Object?>.unmodifiable(body ?? const <String, Object?>{}),
      Map<String, String>.unmodifiable(query ?? const <String, String>{}),
      retryAuthentication,
    );
    calls.add(call);
    final handler = this.handler;
    if (handler == null) throw StateError('no fake response configured');
    return handler(call);
  }
}

MoodApi _api(_FakeMoodConnection connection) => MoodApi(connection);

void main() {
  group('today', () {
    test('parses the exact host payload and labels weather', () async {
      final connection = _FakeMoodConnection()..reply(todayJson());
      final today = await _api(connection)
          .today(aiAccountId: _aiId, utcOffsetMinutes: 480);

      expect(today.enabled, isTrue);
      expect(today.dayKey, _dayKey);
      expect(today.owner?.subject, 'owner');
      expect(today.owner?.weather, 'sunny');
      expect(today.owner?.weatherLabel, '晴');
      expect(today.owner?.source, 'manual');
      expect(today.owner?.updatedAt, DateTime.utc(2026, 12, 2, 1, 2, 3));
      expect(today.ai?.subject, 'ai');
      expect(today.ai?.weather, 'rainy');
      expect(today.ai?.weatherLabel, '雨');
      expect(today.ai?.source, 'life_engine');
    });

    test(
      'sends one GET with only utcOffsetMinutes and no auth replay',
      () async {
        final connection = _FakeMoodConnection()..reply(todayJson());
        await _api(connection).today(aiAccountId: _aiId, utcOffsetMinutes: 480);

        expect(connection.calls, hasLength(1));
        final call = connection.calls.single;
        expect(call.method, 'GET');
        expect(call.path, _todayPath);
        expect(call.query, {'utcOffsetMinutes': '480'});
        expect(call.body, isEmpty);
        expect(call.retryAuthentication, isFalse);
      },
    );

    test('accepts disabled with both entries null', () async {
      final connection = _FakeMoodConnection()
        ..reply(todayJson(enabled: false, owner: null, ai: null));
      final today = await _api(connection)
          .today(aiAccountId: _aiId, utcOffsetMinutes: 480);
      expect(today.enabled, isFalse);
      expect(today.owner, isNull);
      expect(today.ai, isNull);
    });

    test('accepts enabled while one side has not been recorded', () async {
      final connection = _FakeMoodConnection()..reply(todayJson(ai: null));
      final today = await _api(connection)
          .today(aiAccountId: _aiId, utcOffsetMinutes: 480);
      expect(today.enabled, isTrue);
      expect(today.owner, isNotNull);
      expect(today.ai, isNull);
    });

    test('rejects malformed host payloads without retrying', () async {
      final malformed = <String, Map<String, Object?>>{
        'extra field': {...todayJson(), 'extra': 1},
        'missing ai': () {
          final json = todayJson();
          json.remove('ai');
          return json;
        }(),
        'enabled wrong type': {...todayJson(), 'enabled': 'true'},
        'disabled with owner entry': todayJson(enabled: false),
        'bad dayKey': {...todayJson(), 'dayKey': '2026-2-3'},
        'owner subject mismatch': {
          ...todayJson(),
          'owner': entryJson(subject: 'ai'),
        },
        'entry dayKey mismatch': {
          ...todayJson(),
          'owner': entryJson(dayKey: '2026-12-01'),
        },
        'unknown weather': {
          ...todayJson(),
          'owner': entryJson(weather: 'foggy'),
        },
        'unknown source': {...todayJson(), 'owner': entryJson(source: 'magic')},
        'non-UTC updatedAt': {
          ...todayJson(),
          'owner': entryJson(updatedAt: '2026-12-02T01:02:03+08:00'),
        },
        'entry extra field': {
          ...todayJson(),
          'owner': {...entryJson(), 'note': 'x'},
        },
      };
      for (final MapEntry(key: name, value: json) in malformed.entries) {
        final connection = _FakeMoodConnection()..reply(json);
        await expectLater(
          _api(connection).today(aiAccountId: _aiId, utcOffsetMinutes: 480),
          throwsA(isA<FormatException>()),
          reason: name,
        );
        expect(connection.calls, hasLength(1), reason: '$name must not retry');
      }
    });

    test('validates the account id before any request', () async {
      for (final bad in <String>['', 'bad id', 'bad/id', 'a' * 65, '中文']) {
        final connection = _FakeMoodConnection()..reply(todayJson());
        await expectLater(
          _api(connection).today(aiAccountId: bad, utcOffsetMinutes: 480),
          throwsA(isA<FormatException>()),
          reason: bad,
        );
        expect(connection.calls, isEmpty, reason: bad);
      }
    });

    test('validates the UTC offset range before any request', () async {
      for (final bad in <int>[-721, 841, -2000, 2000]) {
        final connection = _FakeMoodConnection()..reply(todayJson());
        await expectLater(
          _api(connection).today(aiAccountId: _aiId, utcOffsetMinutes: bad),
          throwsA(isA<FormatException>()),
          reason: '$bad',
        );
        expect(connection.calls, isEmpty, reason: '$bad');
      }
      for (final good in <int>[-720, 0, 480, 840]) {
        final connection = _FakeMoodConnection()
          ..reply(todayJson(enabled: false, owner: null, ai: null));
        final today = await _api(connection)
            .today(aiAccountId: _aiId, utcOffsetMinutes: good);
        expect(today.enabled, isFalse, reason: '$good');
      }
    });
  });

  group('setToday', () {
    test(
      'sends exactly weather + utcOffsetMinutes and returns the entry',
      () async {
        final connection = _FakeMoodConnection()
          ..reply(entryJson(weather: 'stormy'));
        final entry = await _api(connection).setToday(
          aiAccountId: _aiId,
          utcOffsetMinutes: 480,
          weather: 'stormy',
        );

        expect(entry.subject, 'owner');
        expect(entry.weather, 'stormy');
        expect(entry.weatherLabel, '暴雨');
        expect(entry.source, 'manual');
        expect(connection.calls, hasLength(1));
        final call = connection.calls.single;
        expect(call.method, 'PUT');
        expect(call.path, _todayPath);
        expect(call.body, {'weather': 'stormy', 'utcOffsetMinutes': 480});
        expect(call.query, isEmpty);
        expect(call.retryAuthentication, isFalse);
      },
    );

    test('rejects invalid weather/offset/id before any request', () async {
      final invalid = <Future<void> Function(MoodApi api)>[
        (api) => api.setToday(
          aiAccountId: _aiId,
          utcOffsetMinutes: 480,
          weather: 'foggy',
        ),
        (api) => api.setToday(
          aiAccountId: _aiId,
          utcOffsetMinutes: 841,
          weather: 'sunny',
        ),
        (api) => api.setToday(
          aiAccountId: 'bad id',
          utcOffsetMinutes: 480,
          weather: 'sunny',
        ),
      ];
      for (final call in invalid) {
        final connection = _FakeMoodConnection()..reply(entryJson());
        await expectLater(
          call(_api(connection)),
          throwsA(isA<FormatException>()),
        );
        expect(connection.calls, isEmpty);
      }
    });

    test('rejects a malformed entry echo without retrying', () async {
      for (final json in <Map<String, Object?>>[
        {...entryJson(), 'extra': 1},
        entryJson(subject: 'ai'),
        entryJson(weather: 'foggy'),
        entryJson(updatedAt: '2026-12-02T01:02:03+08:00'),
      ]) {
        final connection = _FakeMoodConnection()..reply(json);
        await expectLater(
          _api(connection).setToday(
            aiAccountId: _aiId,
            utcOffsetMinutes: 480,
            weather: 'sunny',
          ),
          throwsA(isA<FormatException>()),
        );
        expect(connection.calls, hasLength(1));
      }
    });
  });

  group('settings', () {
    test('parses the exact settings payload', () async {
      final connection = _FakeMoodConnection()
        ..reply(
          settingsJson(enabled: false, allowInferred: true, allowCare: true),
        );
      final settings = await _api(connection).settings(aiAccountId: _aiId);
      expect(settings.enabled, isFalse);
      expect(settings.allowInferred, isTrue);
      expect(settings.allowCare, isTrue);
      expect(connection.calls.single.method, 'GET');
      expect(connection.calls.single.path, _settingsPath);
      expect(connection.calls.single.query, isEmpty);
      expect(connection.calls.single.body, isEmpty);
      expect(connection.calls.single.retryAuthentication, isFalse);
    });

    test('rejects malformed settings without retrying', () async {
      for (final json in <Map<String, Object?>>[
        {...settingsJson(), 'extra': 1},
        {'enabled': true, 'allowInferred': false},
        {...settingsJson(), 'enabled': 1},
        {...settingsJson(), 'allowCare': null},
      ]) {
        final connection = _FakeMoodConnection()..reply(json);
        await expectLater(
          _api(connection).settings(aiAccountId: _aiId),
          throwsA(isA<FormatException>()),
        );
        expect(connection.calls, hasLength(1));
      }
    });
  });

  group('updateSettings', () {
    test('sends only the explicitly provided bool fields', () async {
      final connection = _FakeMoodConnection()
        ..reply(settingsJson(allowCare: true));
      final settings = await _api(connection)
          .updateSettings(aiAccountId: _aiId, allowCare: true);

      expect(settings.allowCare, isTrue);
      expect(connection.calls.single.method, 'PUT');
      expect(connection.calls.single.path, _settingsPath);
      expect(connection.calls.single.body, {'allowCare': true});
      expect(connection.calls.single.retryAuthentication, isFalse);

      final connection2 = _FakeMoodConnection()
        ..reply(settingsJson(enabled: true));
      await _api(connection2).updateSettings(aiAccountId: _aiId, enabled: true);
      expect(connection2.calls.single.body, {'enabled': true});

      final connection3 = _FakeMoodConnection()
        ..reply(settingsJson(enabled: true, allowInferred: true));
      await _api(connection3).updateSettings(
        aiAccountId: _aiId,
        enabled: true,
        allowInferred: true,
        allowCare: false,
      );
      expect(connection3.calls.single.body, {
        'enabled': true,
        'allowInferred': true,
        'allowCare': false,
      });
    });

    test('requires at least one field before any request', () async {
      final connection = _FakeMoodConnection()..reply(settingsJson());
      await expectLater(
        _api(connection).updateSettings(aiAccountId: _aiId),
        throwsA(isA<FormatException>()),
      );
      expect(connection.calls, isEmpty);
    });

    test('rejects a malformed response without retrying', () async {
      final connection = _FakeMoodConnection()
        ..reply({'enabled': true, 'allowInferred': false});
      await expectLater(
        _api(connection).updateSettings(aiAccountId: _aiId, enabled: true),
        throwsA(isA<FormatException>()),
      );
      expect(connection.calls, hasLength(1));
    });
  });

  group('honest error mapping, no automatic retry', () {
    test(
      'socket/http/timeout become one unavailable failure request',
      () async {
        for (final error in <Object>[
          const SocketException('offline'),
          const HttpException('broken'),
          TimeoutException('slow'),
        ]) {
          final connection = _FakeMoodConnection()..fail(error);
          await expectLater(
            _api(connection).today(aiAccountId: _aiId, utcOffsetMinutes: 480),
            throwsA(
              isA<HostRequestException>().having(
                (error) => error.failure.code,
                'code',
                FailureCode.unavailable,
              ),
            ),
            reason: '$error',
          );
          expect(connection.calls, hasLength(1), reason: '$error');
        }
      },
    );

    test('host failures pass through unchanged with one request', () async {
      final failure = HostRequestException(
        const Failure(FailureCode.conflict, 'Mood weather is disabled'),
      );
      final connection = _FakeMoodConnection()..fail(failure);
      await expectLater(
        _api(
          connection,
        ).setToday(aiAccountId: _aiId, utcOffsetMinutes: 480, weather: 'sunny'),
        throwsA(same(failure)),
      );
      expect(connection.calls, hasLength(1));
    });
  });
}
