import 'dart:async';
import 'dart:io';

import 'package:client_flutter/net/group_ai_api.dart';
import 'package:client_flutter/net/host_connection.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:jingyu_core/jingyu_core.dart';

const _group = 'group-1';
const _ai = 'ai-1';
const _settingsPath = '/api/v1/conversations/group-1/ai-settings';
const _statsPath = '/api/v1/conversations/group-1/ai-stats';
const _intervalPath = '/api/v1/conversations/group-1/ai/ai-1/interval';
const _mutePath = '/api/v1/conversations/group-1/ai/ai-1/mute';

Map<String, Object?> memberStatsJson({
  String accountId = 'ai-1',
  int usedToday = 1,
  bool muted = false,
  int effectiveIntervalSeconds = 30,
  Object? nextAllowedAt = '2026-11-13T12:00:30.000Z',
}) => {
  'accountId': accountId,
  'usedToday': usedToday,
  'muted': muted,
  'effectiveIntervalSeconds': effectiveIntervalSeconds,
  'nextAllowedAt': nextAllowedAt,
};

Map<String, Object?> visibleCostJson({
  int modelCalls = 3,
  int settled = 2,
  int pendingReview = 0,
  int noCharge = 1,
  bool costKnown = true,
}) => {
  'visible': true,
  'modelCalls': modelCalls,
  'settled': settled,
  'pendingReview': pendingReview,
  'noCharge': noCharge,
  'costKnown': costKnown,
};

Map<String, Object?> statsJson({
  int dailyCap = 10,
  int usedToday = 2,
  int? remainingToday,
  String budgetDay = '2026-11-13',
  List<Map<String, Object?>>? perAi,
  Map<String, Object?>? cost,
}) => {
  'dailyCap': dailyCap,
  'usedToday': usedToday,
  'remainingToday':
      remainingToday ?? (dailyCap - usedToday > 0 ? dailyCap - usedToday : 0),
  'budgetDay': budgetDay,
  'perAi': perAi ?? [memberStatsJson()],
  'cost': cost ?? visibleCostJson(),
};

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
  Map<String, Object?> statsCurrent = statsJson();
  int getStatus = 200;
  int statsStatus = 200;
  int putStatus = 200;
  bool failReadback = false;
  int reads = 0;
  int statsReads = 0;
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
    if (path == _statsPath) {
      expect(method, 'GET');
      expect(body, isNull);
      statsReads++;
      if (statsStatus != 200) _throwStatus(statsStatus);
      return Map<String, Object?>.of(statsCurrent);
    }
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
      // R3/M4: a legacy readback is preserved but the effective values follow
      // the new gate (per-round cap always 1; min interval never below 30s).
      expect(loaded.effectiveMaxPerRound, 1);
      expect(loaded.effectiveInterjectionGapSeconds, 900);
      expect(loaded.effectiveMinIntervalSeconds, 45);
      expect(host.calls.single.$1, 'GET');
      expect(host.calls.single.$2, _settingsPath);
    });

    test('legacy loose settings read back normalized effective values', () async {
      host.current = settingsJson(
        maxPerRound: 4,
        minIntervalSeconds: 5,
        interjectionGapSeconds: 120,
      );
      final result = await api.readSettings(_group);
      final loaded = (result as GroupAiSettingsLoaded).settings;
      expect(loaded.maxPerRound, 4, reason: 'raw legacy value is not hidden');
      expect(loaded.effectiveMaxPerRound, 1);
      expect(loaded.effectiveInterjectionGapSeconds, 600);
      expect(loaded.effectiveMinIntervalSeconds, 30);
      // A draft seeded from the legacy snapshot is normalized to valid new
      // write values instead of echoing values the host would reject.
      expect(loaded.draft.maxPerRound, 1);
      expect(loaded.draft.interjectionGapSeconds, 600);
      expect(loaded.draft.valid, isTrue);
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
            maxPerRound: 1,
            autonomousInterjection: false,
            interjectionGapSeconds: 900,
            hosting: true,
          ),
        );
        expect(result, isA<GroupAiSettingsSaved>());
        final saved = (result as GroupAiSettingsSaved).settings;
        expect(saved.dailyCap, 20);
        expect(saved.maxPerRound, 1);
        expect(saved.interjectionGapSeconds, 900);
        expect(saved.hosting, isTrue);
        // The host links hosting to autonomous interjection; the client shows
        // the host readback rather than echoing the request.
        expect(saved.autonomousInterjection, isTrue);
        expect(host.calls.map((call) => call.$1), ['GET', 'PUT', 'GET']);
        expect(host.calls[1].$2, _settingsPath);
        expect(host.calls[1].$3, {
          'dailyCap': 20,
          'maxPerRound': 1,
          'autonomousInterjection': false,
          'interjectionGapSeconds': 900,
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
          // R3/M4 new-write gate: per-round cap above 1 is refused.
          GroupAiSettingsDraft(
            dailyCap: 1,
            maxPerRound: 2,
            autonomousInterjection: false,
            interjectionGapSeconds: 600,
            hosting: false,
          ),
          // R3/M4 new-write gate: an autonomous gap below 600s is refused.
          GroupAiSettingsDraft(
            dailyCap: 1,
            maxPerRound: 1,
            autonomousInterjection: false,
            interjectionGapSeconds: 599,
            hosting: false,
          ),
          GroupAiSettingsDraft(
            dailyCap: 1,
            maxPerRound: 1,
            autonomousInterjection: false,
            interjectionGapSeconds: 0,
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
            reason: '$invalid',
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

  group('readStats', () {
    test('reads the exact path and parses the strict host snapshot', () async {
      host.statsCurrent = statsJson(
        dailyCap: 12,
        usedToday: 5,
        perAi: [
          memberStatsJson(
            accountId: 'ai-1',
            usedToday: 2,
            muted: true,
            effectiveIntervalSeconds: 45,
            nextAllowedAt: '2026-11-13T12:00:30.000Z',
          ),
          memberStatsJson(
            accountId: 'ai-2',
            usedToday: 3,
            muted: false,
            effectiveIntervalSeconds: 30,
            nextAllowedAt: null,
          ),
        ],
        cost: visibleCostJson(
          modelCalls: 5,
          settled: 3,
          pendingReview: 1,
          noCharge: 1,
          costKnown: false,
        ),
      );
      final result = await api.readStats(_group);
      expect(result, isA<GroupAiStatsLoaded>());
      final stats = (result as GroupAiStatsLoaded).stats;
      expect(stats.dailyCap, 12);
      expect(stats.usedToday, 5);
      expect(stats.remainingToday, 7);
      expect(stats.budgetDay, '2026-11-13');
      expect(stats.perAi.map((row) => row.accountId), ['ai-1', 'ai-2']);
      expect(stats.perAi.first.usedToday, 2);
      expect(stats.perAi.first.muted, isTrue);
      expect(stats.perAi.first.effectiveIntervalSeconds, 45);
      expect(
        stats.perAi.first.nextAllowedAt,
        DateTime.utc(2026, 11, 13, 12, 0, 30),
      );
      expect(stats.perAi.last.nextAllowedAt, isNull);
      final cost = stats.cost as GroupAiCostVisible;
      expect(cost.modelCalls, 5);
      expect(cost.settled, 3);
      expect(cost.pendingReview, 1);
      expect(cost.noCharge, 1);
      expect(cost.costKnown, isFalse);
      expect(cost.ruleOnly, isFalse);
      expect(host.calls.single.$1, 'GET');
      expect(host.calls.single.$2, _statsPath);
      expect(host.calls.single.$3, isNull);
      expect(host.statsReads, 1);
    });

    test('rule-only and hidden cost blocks keep their distinct shapes', () async {
      host.statsCurrent = statsJson(
        cost: visibleCostJson(
          modelCalls: 0,
          settled: 0,
          pendingReview: 0,
          noCharge: 0,
        ),
      );
      final ruleOnly =
          (await api.readStats(_group) as GroupAiStatsLoaded).stats.cost
              as GroupAiCostVisible;
      expect(ruleOnly.ruleOnly, isTrue);
      expect(ruleOnly.costKnown, isTrue);

      host.statsCurrent = statsJson(cost: {'visible': false});
      final hidden =
          (await api.readStats(_group) as GroupAiStatsLoaded).stats.cost;
      expect(hidden, isA<GroupAiCostHidden>());
    });

    test('inconsistent or unknown cost numbers fail closed, never zeroed',
        () async {
      for (final invalid in <Map<String, Object?>>[
        {'visible': false, 'modelCalls': 0},
        {'visible': true},
        visibleCostJson()..remove('costKnown'),
        visibleCostJson()..['extra'] = 1,
        visibleCostJson()..['visible'] = 'true',
        visibleCostJson()..['modelCalls'] = -1,
        visibleCostJson()..['settled'] = 1.0,
        // modelCalls must cover every named state (reserved counts too).
        visibleCostJson(
          modelCalls: 2,
          settled: 2,
          pendingReview: 1,
          noCharge: 0,
          costKnown: false,
        ),
        // No attempt at all means nothing can be unknown.
        visibleCostJson(
          modelCalls: 0,
          settled: 0,
          pendingReview: 1,
          noCharge: 0,
          costKnown: false,
        ),
        // Pending review always forces costKnown=false on the host.
        visibleCostJson(
          modelCalls: 3,
          settled: 2,
          pendingReview: 1,
          noCharge: 0,
          costKnown: true,
        ),
      ]) {
        host.statsCurrent = statsJson(cost: invalid);
        final result = await api.readStats(_group);
        expect(
          (result as GroupAiStatsFailure).problem,
          GroupAiProblem.malformed,
          reason: '$invalid',
        );
      }
    });

    test('malformed top-level snapshots fail closed instead of partially '
        'decoding', () async {
      for (final invalid in <Map<String, Object?>>[
        statsJson()..remove('dailyCap'),
        statsJson()..remove('remainingToday'),
        statsJson()..['extra'] = 1,
        statsJson()..['budgetDay'] = 20261113,
        statsJson()..['perAi'] = 'none',
        statsJson()..['cost'] = 'none',
        statsJson()..['dailyCap'] = 10.0,
        statsJson(dailyCap: -1, remainingToday: 0),
        statsJson(usedToday: -1, remainingToday: 11),
        statsJson(dailyCap: 10, usedToday: 2, remainingToday: 9),
        statsJson(usedToday: 20, remainingToday: 1),
        statsJson(budgetDay: '2026-1-3'),
        statsJson(budgetDay: '2026-02-31'),
      ]) {
        host.statsCurrent = invalid;
        final result = await api.readStats(_group);
        expect(
          (result as GroupAiStatsFailure).problem,
          GroupAiProblem.malformed,
          reason: '$invalid',
        );
      }
    });

    test('malformed per-AI rows and ordering fail closed', () async {
      for (final (label, rows) in <(String, List<Map<String, Object?>>)>[
        ('missing key', [memberStatsJson()..remove('muted')]),
        ('extra key', [
          {...memberStatsJson(), 'extra': 1},
        ]),
        ('bad account id', [memberStatsJson(accountId: 'bad id')]),
        ('negative used', [memberStatsJson(usedToday: -1)]),
        ('interval below the 30s floor', [
          memberStatsJson(effectiveIntervalSeconds: 29),
        ]),
        ('muted not bool', [
          {...memberStatsJson(), 'muted': 'false'},
        ]),
        ('next allowed without a UTC zone', [
          memberStatsJson(nextAllowedAt: '2026-11-13T12:00:30'),
        ]),
        ('next allowed not a string', [memberStatsJson(nextAllowedAt: 12)]),
        ('unsorted', [
          memberStatsJson(accountId: 'ai-2'),
          memberStatsJson(accountId: 'ai-1'),
        ]),
        ('duplicate', [
          memberStatsJson(accountId: 'ai-1'),
          memberStatsJson(accountId: 'ai-1'),
        ]),
      ]) {
        host.statsCurrent = statsJson(perAi: rows);
        final result = await api.readStats(_group);
        expect(
          (result as GroupAiStatsFailure).problem,
          GroupAiProblem.malformed,
          reason: label,
        );
      }
    });

    test('HTTP and transport failures stay distinct; a missing route is '
        'notFound (old host)', () async {
      for (final (status, problem) in <(int, GroupAiProblem)>[
        (400, GroupAiProblem.invalidArgument),
        (401, GroupAiProblem.denied),
        (403, GroupAiProblem.denied),
        (404, GroupAiProblem.notFound),
        (409, GroupAiProblem.conflict),
        (500, GroupAiProblem.unavailable),
        (503, GroupAiProblem.unavailable),
      ]) {
        host.statsStatus = status;
        final result = await api.readStats(_group);
        expect(
          (result as GroupAiStatsFailure).problem,
          problem,
          reason: 'HTTP $status',
        );
      }
      host.statsStatus = 200;
      final timeout = await GroupAiApi(
        _TimeoutConnection(),
      ).readStats(_group);
      expect(
        (timeout as GroupAiStatsFailure).problem,
        GroupAiProblem.unavailable,
      );
    });

    test('invalid group ids are refused before any stats request', () async {
      final result = await api.readStats('bad id');
      expect(
        (result as GroupAiStatsFailure).problem,
        GroupAiProblem.invalidArgument,
      );
      expect(host.statsReads, 0);
      expect(host.calls, isEmpty);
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
