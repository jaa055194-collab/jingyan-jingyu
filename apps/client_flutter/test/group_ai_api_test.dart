import 'dart:async';
import 'dart:io';

import 'package:client_flutter/net/group_ai_api.dart';
import 'package:client_flutter/net/host_connection.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:jingyu_core/jingyu_core.dart';

const _group = 'group-1';
const _ai = 'ai-1';
const _settingsPath = '/api/v1/conversations/group-1/ai-settings';
const _intervalPath = '/api/v1/conversations/group-1/ai/ai-1/interval';
const _mutePath = '/api/v1/conversations/group-1/ai/ai-1/mute';

Map<String, Object?> settingsJson({
  int dailyCap = 10,
  int maxPerRound = 1,
  int minIntervalSeconds = 30,
  bool autonomousInterjection = false,
  int interjectionGapSeconds = 600,
  bool hosting = false,
}) => {
  'dailyCap': dailyCap,
  'maxPerRound': maxPerRound,
  'minIntervalSeconds': minIntervalSeconds,
  'autonomousInterjection': autonomousInterjection,
  'interjectionGapSeconds': interjectionGapSeconds,
  'hosting': hosting,
};

GroupAiSettings settings({
  int dailyCap = 10,
  int maxPerRound = 1,
  int minIntervalSeconds = 30,
  bool autonomousInterjection = false,
  int interjectionGapSeconds = 600,
  bool hosting = false,
}) => GroupAiSettings(
  dailyCap: dailyCap,
  maxPerRound: maxPerRound,
  minIntervalSeconds: minIntervalSeconds,
  autonomousInterjection: autonomousInterjection,
  interjectionGapSeconds: interjectionGapSeconds,
  hosting: hosting,
);

HostRequestException hostFailure(FailureCode code) =>
    HostRequestException(Failure(code, 'synthetic private detail'));

class _FakeConnection extends HostConnection {
  _FakeConnection() : super(Uri.parse('http://group-ai.invalid'), 'synthetic');

  final calls = <(String method, String path, Map<String, Object?>? body)>[];
  Map<String, Object?> current = settingsJson();
  int getStatus = 200;
  int putStatus = 200;
  bool failReadback = false;
  int reads = 0;
  int puts = 0;

  Never _throwStatus(int code) => throw hostFailure(switch (code) {
    400 => FailureCode.invalidArgument,
    401 => FailureCode.unauthenticated,
    403 => FailureCode.forbidden,
    404 => FailureCode.notFound,
    409 => FailureCode.conflict,
    500 => FailureCode.internal,
    _ => FailureCode.unavailable,
  });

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
      reads++;
      if (failReadback && reads >= 2) throw const SocketException('readback');
      if (getStatus != 200) _throwStatus(getStatus);
      return Map<String, Object?>.of(current);
    }
    expect(method, 'PUT');
    expect(allowEmptySuccess, isTrue);
    puts++;
    if (putStatus != 200) _throwStatus(putStatus);
    if (path == _settingsPath) {
      current = {
        ...current,
        ...body!,
        'autonomousInterjection':
            body['hosting'] == true || body['autonomousInterjection'] == true,
      };
    }
    return const <String, Object?>{};
  }
}

void main() {
  late _FakeConnection host;
  late GroupAiApi api;

  setUp(() {
    host = _FakeConnection();
    api = GroupAiApi(host);
  });

  tearDown(() async {
    await host.close();
  });

  group('readSettings', () {
    test('reads the exact host fields and path', () async {
      host.current = settingsJson(
        dailyCap: 12,
        maxPerRound: 3,
        minIntervalSeconds: 45,
        autonomousInterjection: true,
        interjectionGapSeconds: 900,
        hosting: true,
      );
      final result = await api.readSettings(_group);
      expect(result, isA<GroupAiSettingsLoaded>());
      final loaded = (result as GroupAiSettingsLoaded).settings;
      expect(
        (
          loaded.dailyCap,
          loaded.maxPerRound,
          loaded.minIntervalSeconds,
          loaded.autonomousInterjection,
          loaded.interjectionGapSeconds,
          loaded.hosting,
        ),
        (12, 3, 45, true, 900, true),
      );
      expect(host.calls.single.$1, 'GET');
      expect(host.calls.single.$2, _settingsPath);
    });

    test(
      'malformed responses fail closed instead of partially decoding',
      () async {
        for (final invalid in <Map<String, Object?>>[
          settingsJson()..remove('dailyCap'),
          settingsJson()..remove('minIntervalSeconds'),
          {...settingsJson(), 'updatedAt': 1},
          settingsJson(dailyCap: -1),
          settingsJson(maxPerRound: 0),
          settingsJson(minIntervalSeconds: -1),
          settingsJson(interjectionGapSeconds: -1),
          settingsJson(interjectionGapSeconds: 9223372036855),
          settingsJson()..['hosting'] = 1,
          settingsJson()..['autonomousInterjection'] = 'false',
          settingsJson()..['dailyCap'] = 1.0,
        ]) {
          host.current = invalid;
          final result = await api.readSettings(_group);
          expect(result, isA<GroupAiReadFailure>(), reason: '$invalid');
          expect(
            (result as GroupAiReadFailure).problem,
            GroupAiProblem.malformed,
            reason: '$invalid',
          );
        }
      },
    );

    test('HTTP and transport failures stay distinct', () async {
      for (final (status, problem) in <(int, GroupAiProblem)>[
        (400, GroupAiProblem.invalidArgument),
        (401, GroupAiProblem.denied),
        (403, GroupAiProblem.denied),
        (404, GroupAiProblem.notFound),
        (409, GroupAiProblem.conflict),
        (500, GroupAiProblem.unavailable),
        (503, GroupAiProblem.unavailable),
      ]) {
        host.getStatus = status;
        final result = await api.readSettings(_group);
        expect(
          (result as GroupAiReadFailure).problem,
          problem,
          reason: 'HTTP $status',
        );
      }
      host.getStatus = 200;
      final timeout = await GroupAiApi(_TimeoutConnection())
          .readSettings(_group);
      expect(
        (timeout as GroupAiReadFailure).problem,
        GroupAiProblem.unavailable,
      );
    });

    test('invalid group ids are refused before any request', () async {
      final result = await api.readSettings('bad id');
      expect(
        (result as GroupAiReadFailure).problem,
        GroupAiProblem.invalidArgument,
      );
      expect(host.calls, isEmpty);
    });
  });

  group('saveSettings', () {
    test(
      'preflights, sends only editable host fields, and returns readback',
      () async {
        final baseline = settings();
        host.current = Map<String, Object?>.of(settingsJson());
        final result = await api.saveSettings(
          _group,
          baseline: baseline,
          draft: const GroupAiSettingsDraft(
            dailyCap: 20,
            maxPerRound: 2,
            autonomousInterjection: false,
            interjectionGapSeconds: 300,
            hosting: true,
          ),
        );
        expect(result, isA<GroupAiSettingsSaved>());
        final saved = (result as GroupAiSettingsSaved).settings;
        expect(saved.dailyCap, 20);
        expect(saved.maxPerRound, 2);
        expect(saved.interjectionGapSeconds, 300);
        expect(saved.hosting, isTrue);
        // The host links hosting to autonomous interjection; the client shows
        // the host readback rather than echoing the request.
        expect(saved.autonomousInterjection, isTrue);
        expect(host.calls.map((call) => call.$1), ['GET', 'PUT', 'GET']);
        expect(host.calls[1].$2, _settingsPath);
        expect(host.calls[1].$3, {
          'dailyCap': 20,
          'maxPerRound': 2,
          'autonomousInterjection': false,
          'interjectionGapSeconds': 300,
          'hosting': true,
        });
      },
    );

    test(
      'a changed host snapshot is a conflict and never overwrites',
      () async {
        final baseline = settings(dailyCap: 10);
        host.current = settingsJson(dailyCap: 11);
        final result = await api.saveSettings(
          _group,
          baseline: baseline,
          draft: const GroupAiSettingsDraft(
            dailyCap: 20,
            maxPerRound: 1,
            autonomousInterjection: false,
            interjectionGapSeconds: 600,
            hosting: false,
          ),
        );
        expect(result, isA<GroupAiSaveFailure>());
        expect((result as GroupAiSaveFailure).problem, GroupAiProblem.conflict);
        expect(host.puts, 0);
        expect(host.calls.map((call) => call.$1), ['GET']);
      },
    );

    test('a host 409 remains a conflict, not a generic failure', () async {
      host.putStatus = 409;
      final result = await api.saveSettings(
        _group,
        baseline: settings(),
        draft: const GroupAiSettingsDraft(
          dailyCap: 20,
          maxPerRound: 1,
          autonomousInterjection: false,
          interjectionGapSeconds: 600,
          hosting: false,
        ),
      );
      expect((result as GroupAiSaveFailure).problem, GroupAiProblem.conflict);
    });

    test(
      'HTTP failures map truthfully and invalid drafts never hit the host',
      () async {
        const draft = GroupAiSettingsDraft(
          dailyCap: 20,
          maxPerRound: 1,
          autonomousInterjection: false,
          interjectionGapSeconds: 600,
          hosting: false,
        );
        for (final (status, problem) in <(int, GroupAiProblem)>[
          (400, GroupAiProblem.invalidArgument),
          (401, GroupAiProblem.denied),
          (403, GroupAiProblem.denied),
          (404, GroupAiProblem.notFound),
          (500, GroupAiProblem.unavailable),
        ]) {
          host.putStatus = status;
          final result = await api.saveSettings(
            _group,
            baseline: settings(),
            draft: draft,
          );
          expect(
            (result as GroupAiSaveFailure).problem,
            problem,
            reason: 'HTTP $status',
          );
        }
        host.putStatus = 200;
        host.calls.clear();
        for (final invalid in const [
          GroupAiSettingsDraft(
            dailyCap: -1,
            maxPerRound: 1,
            autonomousInterjection: false,
            interjectionGapSeconds: 600,
            hosting: false,
          ),
          GroupAiSettingsDraft(
            dailyCap: 1,
            maxPerRound: 0,
            autonomousInterjection: false,
            interjectionGapSeconds: 600,
            hosting: false,
          ),
          GroupAiSettingsDraft(
            dailyCap: 1,
            maxPerRound: 1,
            autonomousInterjection: false,
            interjectionGapSeconds: -1,
            hosting: false,
          ),
        ]) {
          final result = await api.saveSettings(
            _group,
            baseline: settings(),
            draft: invalid,
          );
          expect(
            (result as GroupAiSaveFailure).problem,
            GroupAiProblem.invalidArgument,
          );
        }
        expect(host.calls, isEmpty);
      },
    );

    test(
      'an accepted write with failed readback is explicitly unconfirmed',
      () async {
        host.failReadback = true;
        final result = await api.saveSettings(
          _group,
          baseline: settings(),
          draft: const GroupAiSettingsDraft(
            dailyCap: 20,
            maxPerRound: 1,
            autonomousInterjection: false,
            interjectionGapSeconds: 600,
            hosting: false,
          ),
        );
        expect(result, isA<GroupAiSaveUnconfirmed>());
        expect(
          (result as GroupAiSaveUnconfirmed).problem,
          GroupAiProblem.unavailable,
        );
        expect(host.puts, 1);
      },
    );

    test('first configuration skips the baseline preflight', () async {
      host.current = settingsJson(dailyCap: 5);
      final result = await api.saveSettings(
        _group,
        baseline: null,
        draft: const GroupAiSettingsDraft(
          dailyCap: 5,
          maxPerRound: 1,
          autonomousInterjection: false,
          interjectionGapSeconds: 600,
          hosting: false,
        ),
      );
      expect(result, isA<GroupAiSettingsSaved>());
      expect(host.calls.map((call) => call.$1), ['PUT', 'GET']);
    });
  });

  group('per-AI writes', () {
    test('mute sends the exact route and body', () async {
      final result = await api.setMuted(_group, _ai, muted: true);
      expect(result, isA<GroupAiMutationAccepted>());
      expect(host.calls.single.$1, 'PUT');
      expect(host.calls.single.$2, _mutePath);
      expect(host.calls.single.$3, {'muted': true});
    });

    test('interval sends the exact route and body, preserving zero', () async {
      final result = await api.setInterval(_group, _ai, seconds: 0);
      expect(result, isA<GroupAiMutationAccepted>());
      expect(host.calls.single.$1, 'PUT');
      expect(host.calls.single.$2, _intervalPath);
      expect(host.calls.single.$3, {'seconds': 0});
    });

    test(
      'invalid identifiers and unsafe seconds are refused locally',
      () async {
        expect(
          (await api.setMuted(
            'bad id',
            _ai,
            muted: true,
          ) as GroupAiMutationFailure).problem,
          GroupAiProblem.invalidArgument,
        );
        expect(
          (await api.setInterval(
            _group,
            'bad id',
            seconds: 1,
          ) as GroupAiMutationFailure).problem,
          GroupAiProblem.invalidArgument,
        );
        for (final seconds in [-1, 9223372036855]) {
          expect(
            (await api.setInterval(
              _group,
              _ai,
              seconds: seconds,
            ) as GroupAiMutationFailure).problem,
            GroupAiProblem.invalidArgument,
          );
        }
        expect(host.calls, isEmpty);
      },
    );

    test('per-AI HTTP failures map truthfully', () async {
      for (final (status, problem) in <(int, GroupAiProblem)>[
        (400, GroupAiProblem.invalidArgument),
        (403, GroupAiProblem.denied),
        (404, GroupAiProblem.notFound),
        (409, GroupAiProblem.conflict),
        (500, GroupAiProblem.unavailable),
      ]) {
        host.putStatus = status;
        final result = await api.setMuted(_group, _ai, muted: false);
        expect(
          (result as GroupAiMutationFailure).problem,
          problem,
          reason: 'HTTP $status',
        );
      }
    });
  });
}

class _TimeoutConnection extends HostConnection {
  _TimeoutConnection()
    : super(Uri.parse('http://group-ai.invalid'), 'synthetic');

  @override
  Future<Map<String, Object?>> request(
    String method,
    String path, {
    Map<String, Object?>? body,
    Map<String, String>? query,
    bool retryAuthentication = true,
    bool allowEmptySuccess = false,
  }) =>
      Future<Map<String, Object?>>.error(TimeoutException('synthetic timeout'));
}
