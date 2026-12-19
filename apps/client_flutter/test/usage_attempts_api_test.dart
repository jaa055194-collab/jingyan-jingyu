import 'package:client_flutter/net/host_connection.dart';
import 'package:client_flutter/net/model_access_api.dart' show ModelCapability;
import 'package:client_flutter/net/usage_attempts_api.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:jingyu_core/jingyu_core.dart';

/// One host-shaped page. Every field is replaced by tests through [mutate].
Map<String, Object?> _bucket({
  Object? bucketKind = 'dailyTokens',
  Object? scope = 'daily',
  Object? unit = 'token',
  Object? currency,
  Object? limit = '100000',
  Object? settled = '70000',
  Object? held = '20000',
  Object? available = '10000',
  Object? boundState = 'known',
}) => {
  'bucketKind': bucketKind,
  'scope': scope,
  'unit': unit,
  'currency': currency,
  'limit': limit,
  'settled': settled,
  'held': held,
  'available': available,
  'boundState': boundState,
};

Map<String, Object?> _attempt({
  Object? publicId = 'att-1',
  Object? startedAtUtc = '2026-12-19T12:00:00.000Z',
  Object? budgetDay = '2026-12-19',
  Object? capability = 'tts',
  Object? budgetLayer = 'b2DeepChat',
  Object? origin = 'owner',
  Object? executor = 'host',
  Object? backend = 'cloud',
  Object? state = 'pendingReview',
  Object? reason = 'awaitingReceipt',
  Object? measures,
  Object? holds,
  Object? costStatus = 'unknown',
  Object? revision = 3,
}) => {
  'publicId': publicId,
  'startedAtUtc': startedAtUtc,
  'budgetDay': budgetDay,
  'capability': capability,
  'budgetLayer': budgetLayer,
  'origin': origin,
  'executor': executor,
  'backend': backend,
  'state': state,
  'reason': reason,
  'measures':
      measures ??
      [
        {
          'metric': 'characters',
          'unit': 'character',
          'actual': '120',
          'conversionVersion': 'tts-char-v1',
        },
      ],
  'holds':
      holds ??
      [
        {
          'bucketKind': 'dailyTokens',
          'scope': 'daily',
          'unit': 'token',
          'currency': null,
          'initialBound': '20000',
          'remainingHold': '20000',
          'charged': '0',
        },
      ],
  'costStatus': costStatus,
  'revision': revision,
};

Map<String, Object?> _page({
  Object? schemaVersion = usageAttemptsSchemaVersion,
  Object? asOfUtc = '2026-12-19T13:00:00.000Z',
  Object? budgetDay = '2026-12-19',
  Object? zoneRevision = 'zone-7',
  Object? summary,
  Object? outstanding,
  Object? items,
  Object? nextCursor,
}) => {
  'schemaVersion': schemaVersion,
  'asOfUtc': asOfUtc,
  'budgetDay': budgetDay,
  'zoneRevision': zoneRevision,
  'summary':
      summary ??
      {
        'startDay': '2026-12-13',
        'endDay': '2026-12-19',
        'buckets': [_bucket()],
      },
  'outstanding':
      outstanding ??
      {
        'pendingCount': 1,
        'oldestStartedAtUtc': '2026-12-18T01:00:00.000Z',
        'affectedCapabilities': ['tts'],
        'affectedBuckets': [
          {'bucketKind': 'capabilityTokens', 'scope': 'tts'},
        ],
        'outsideWindow': false,
      },
  'items': items ?? [_attempt()],
  'nextCursor': nextCursor,
};

UsageAttemptsPage _parse(
  Map<String, Object?> json, {
  int expectedLimit = 20,
}) => UsageAttemptsPage.fromJson(json, expectedLimit: expectedLimit);

/// A connection that answers exactly one bounded read and refuses every other
/// method, so a retry or an unbounded request would fail the test.
final class _Host extends HostConnection {
  _Host(this.reply) : super(Uri.parse('http://fixture.invalid'), 'fixture');

  final Map<String, Object?> Function(String path, Map<String, String>? query)
  reply;

  final calls = <(String, String, Map<String, String>?)>[];
  int maxResponseBytes = 0;
  int expectedStatus = 0;

  @override
  Future<Map<String, Object?>> requestBoundedObject(
    String method,
    String path, {
    Map<String, Object?>? body,
    Map<String, String>? query,
    required int maxResponseBytes,
    required int expectedStatus,
    HostReadCancellation? cancellation,
  }) async {
    calls.add((method, path, query));
    this.maxResponseBytes = maxResponseBytes;
    this.expectedStatus = expectedStatus;
    return reply(path, query);
  }

  @override
  Future<Map<String, Object?>> request(
    String method,
    String path, {
    Map<String, Object?>? body,
    Map<String, String>? query,
    bool retryAuthentication = true,
    bool allowEmptySuccess = false,
  }) async => throw StateError('unbounded request must not be used');
}

void main() {
  group('accepts the frozen shape', () {
    test('a full page is projected without converting amounts', () {
      final page = _parse(_page());
      expect(page.schemaVersion, usageAttemptsSchemaVersion);
      expect(page.asOfUtc, DateTime.utc(2026, 12, 19, 13));
      expect(page.budgetDay, '2026-12-19');
      expect(page.zoneRevision, 'zone-7');
      expect(page.nextCursor, isNull);
      expect(page.isEmpty, isFalse);

      final bucket = page.summary.buckets.single;
      expect(bucket.bucketKind, UsageBucketKind.dailyTokens);
      expect(bucket.scope, 'daily');
      expect(bucket.unit, 'token');
      expect(bucket.currency, isNull);
      expect(bucket.limit, '100000');
      expect(bucket.settled, '70000');
      expect(bucket.held, '20000');
      expect(bucket.available, '10000');
      expect(bucket.boundState, UsageBoundState.known);

      expect(page.outstanding.pendingCount, 1);
      expect(
        page.outstanding.oldestStartedAtUtc,
        DateTime.utc(2026, 12, 18, 1),
      );
      expect(page.outstanding.affectedCapabilities, [ModelCapability.tts]);
      expect(page.outstanding.affectedBuckets.single.scope, 'tts');
      expect(page.outstanding.outsideWindow, isFalse);

      final item = page.items.single;
      expect(item.publicId, 'att-1');
      expect(item.startedAtUtc, DateTime.utc(2026, 12, 19, 12));
      expect(item.capability, ModelCapability.tts);
      expect(item.budgetLayer, BudgetLayer.b2DeepChat);
      expect(item.origin, UsageAttemptOrigin.owner);
      expect(item.executor, UsageAttemptExecutor.host);
      expect(item.backend, UsageAttemptBackend.cloud);
      expect(item.state, UsageAttemptState.pendingReview);
      expect(item.reason, UsageAttemptReason.awaitingReceipt);
      expect(item.costStatus, UsageAttemptCostStatus.unknown);
      expect(item.revision, 3);
      expect(item.measures.single.actual, '120');
      expect(item.measures.single.unit, 'character');
      expect(item.measures.single.conversionVersion, 'tts-char-v1');
      expect(item.holds.single.initialBound, '20000');
      expect(item.holds.single.remainingHold, '20000');
      expect(item.holds.single.charged, '0');
      expect(item.holds.single.currency, isNull);
    });

    test('unknown stays null and is never folded into zero', () {
      final page = _parse(
        _page(
          summary: {
            'startDay': '2026-12-13',
            'endDay': '2026-12-19',
            'buckets': [
              _bucket(
                limit: null,
                settled: null,
                held: null,
                available: null,
                boundState: 'unknown',
              ),
              _bucket(
                scope: 'b2DeepChat',
                bucketKind: 'layerTokens',
                settled: '0',
                held: '0',
                available: '0',
                boundState: 'known',
              ),
            ],
          },
          outstanding: {
            'pendingCount': 0,
            'oldestStartedAtUtc': null,
            'affectedCapabilities': const <Object?>[],
            'affectedBuckets': const <Object?>[],
            'outsideWindow': true,
          },
          items: [
            _attempt(
              reason: null,
              state: 'settled',
              costStatus: 'known',
              measures: [
                {
                  'metric': 'tokens',
                  'unit': 'token',
                  'actual': null,
                  'conversionVersion': null,
                },
              ],
              holds: [
                {
                  'bucketKind': 'capabilityUnit',
                  'scope': 'tts',
                  'unit': 'character',
                  'currency': 'USD',
                  'initialBound': null,
                  'remainingHold': null,
                  'charged': null,
                },
              ],
            ),
          ],
        ),
      );
      final unknown = page.summary.buckets.first;
      expect(unknown.limit, isNull);
      expect(unknown.settled, isNull);
      expect(unknown.held, isNull);
      expect(unknown.available, isNull);
      expect(unknown.boundState, UsageBoundState.unknown);
      final knownZero = page.summary.buckets.last;
      expect(knownZero.settled, '0');
      expect(knownZero.available, '0');
      expect(knownZero.boundState, UsageBoundState.known);
      expect(page.outstanding.oldestStartedAtUtc, isNull);
      expect(page.outstanding.outsideWindow, isTrue);
      final item = page.items.single;
      expect(item.reason, isNull);
      expect(item.measures.single.actual, isNull);
      expect(item.holds.single.initialBound, isNull);
      expect(item.holds.single.charged, isNull);
      expect(item.holds.single.currency, 'USD');
      expect(item.state, UsageAttemptState.settled);
      expect(item.costStatus, UsageAttemptCostStatus.known);
    });

    test('an empty range is an honest empty page', () {
      final page = _parse(
        _page(
          outstanding: {
            'pendingCount': 0,
            'oldestStartedAtUtc': null,
            'affectedCapabilities': const <Object?>[],
            'affectedBuckets': const <Object?>[],
            'outsideWindow': false,
          },
          items: const <Object?>[],
        ),
      );
      expect(page.items, isEmpty);
      expect(page.isEmpty, isTrue);
    });

    test('a missing zone revision stays unknown', () {
      final page = _parse(_page(zoneRevision: null));
      expect(page.zoneRevision, isNull);
    });
  });

  group('rejects an answer it cannot prove', () {
    test('unknown or missing keys', () {
      final root = _page()..['extra'] = 1;
      expect(() => _parse(root), throwsFormatException);
      final missing = _page()..remove('zoneRevision');
      expect(() => _parse(missing), throwsFormatException);
      expect(
        () => _parse(
          _page(
            summary: {
              'startDay': '2026-12-13',
              'endDay': '2026-12-19',
              'buckets': [_bucket()],
              'extra': true,
            },
          ),
        ),
        throwsFormatException,
      );
      expect(
        () => _parse(
          _page(
            summary: {
              'startDay': '2026-12-13',
              'endDay': '2026-12-19',
              'buckets': [_bucket()..['extra'] = 1],
            },
          ),
        ),
        throwsFormatException,
      );
      expect(
        () => _parse(_page(items: [_attempt()..['extra'] = 1])),
        throwsFormatException,
      );
      expect(
        () => _parse(
          _page(
            items: [
              _attempt(
                holds: [
                  {
                    'bucketKind': 'dailyTokens',
                    'scope': 'daily',
                    'unit': 'token',
                    'currency': null,
                    'initialBound': '1',
                    'remainingHold': '1',
                    'charged': '0',
                    'extra': 1,
                  },
                ],
              ),
            ],
          ),
        ),
        throwsFormatException,
      );
      expect(
        () => _parse(
          _page(
            items: [
              _attempt(
                measures: [
                  {
                    'metric': 'characters',
                    'unit': 'character',
                    'actual': '1',
                    'conversionVersion': null,
                    'extra': 1,
                  },
                ],
              ),
            ],
          ),
        ),
        throwsFormatException,
      );
    });

    test('unknown enum values', () {
      expect(
        () => _parse(_page(items: [_attempt(state: 'pending')])),
        throwsFormatException,
      );
      expect(
        () => _parse(_page(items: [_attempt(reason: 'because')])),
        throwsFormatException,
      );
      expect(
        () => _parse(_page(items: [_attempt(costStatus: 'zero')])),
        throwsFormatException,
      );
      expect(
        () => _parse(_page(items: [_attempt(executor: 'device')])),
        throwsFormatException,
      );
      expect(
        () => _parse(_page(items: [_attempt(backend: 'local')])),
        throwsFormatException,
      );
      expect(
        () => _parse(_page(items: [_attempt(origin: 'cron')])),
        throwsFormatException,
      );
      expect(
        () => _parse(_page(items: [_attempt(capability: 'video')])),
        throwsFormatException,
      );
      expect(
        () => _parse(_page(items: [_attempt(budgetLayer: 'b9')])),
        throwsFormatException,
      );
      // An Agent attempt is identified by origin='agent' and must still carry
      // a real B0–B4 layer; the legacy 'agent' layer name is not a budget layer.
      expect(
        () => _parse(_page(items: [_attempt(budgetLayer: 'agent')])),
        throwsFormatException,
      );
      expect(
        () => _parse(
          _page(items: [_attempt(budgetLayer: 'b2DeepChat', origin: 'agent')]),
        ),
        returnsNormally,
      );
      expect(
        () => _parse(
          _page(
            summary: {
              'startDay': '2026-12-13',
              'endDay': '2026-12-19',
              'buckets': [_bucket(bucketKind: 'hourlyTokens')],
            },
          ),
        ),
        throwsFormatException,
      );
      expect(
        () => _parse(
          _page(
            summary: {
              'startDay': '2026-12-13',
              'endDay': '2026-12-19',
              'buckets': [_bucket(boundState: 'maybe')],
            },
          ),
        ),
        throwsFormatException,
      );
      expect(
        () => _parse(
          _page(
            outstanding: {
              'pendingCount': 0,
              'oldestStartedAtUtc': null,
              'affectedCapabilities': ['video'],
              'affectedBuckets': const <Object?>[],
              'outsideWindow': false,
            },
          ),
        ),
        throwsFormatException,
      );
    });

    test('non-decimal amounts', () {
      for (final bad in <Object?>[
        -1,
        5,
        1.5,
        '',
        '-1',
        '01',
        '1e3',
        '1.',
        '.5',
        'abc',
        ' 1',
        '1 ',
        '0x10',
        '0' * (maxUsageAttemptsAmountLength + 1),
      ]) {
        expect(
          () => _parse(
            _page(
              summary: {
                'startDay': '2026-12-13',
                'endDay': '2026-12-19',
                'buckets': [_bucket(settled: bad)],
              },
            ),
          ),
          throwsFormatException,
          reason: 'settled=$bad',
        );
        expect(
          () => _parse(
            _page(
              items: [
                _attempt(
                  holds: [
                    {
                      'bucketKind': 'dailyTokens',
                      'scope': 'daily',
                      'unit': 'token',
                      'currency': null,
                      'initialBound': bad,
                      'remainingHold': '0',
                      'charged': '0',
                    },
                  ],
                ),
              ],
            ),
          ),
          throwsFormatException,
          reason: 'initialBound=$bad',
        );
      }
    });

    test('days and instants it may not reinterpret', () {
      expect(
        () => _parse(_page(budgetDay: '2026-02-31')),
        throwsFormatException,
      );
      expect(
        () => _parse(
          _page(
            summary: {
              'startDay': '2026-12-20',
              'endDay': '2026-12-19',
              'buckets': [_bucket()],
            },
          ),
        ),
        throwsFormatException,
      );
      expect(
        () => _parse(_page(asOfUtc: '2026-12-19T13:00:00.000')),
        throwsFormatException,
      );
      expect(
        () => _parse(_page(asOfUtc: '2026-12-19T21:00:00+08:00')),
        throwsFormatException,
      );
      expect(
        () => _parse(_page(items: [_attempt(startedAtUtc: 'yesterday')])),
        throwsFormatException,
      );
      expect(
        () => _parse(
          _page(
            outstanding: {
              'pendingCount': 1,
              'oldestStartedAtUtc': '2026-12-18T01:00:00',
              'affectedCapabilities': const <Object?>[],
              'affectedBuckets': const <Object?>[],
              'outsideWindow': false,
            },
          ),
        ),
        throwsFormatException,
      );
    });

    test('counts, revisions and identifiers', () {
      expect(
        () => _parse(
          _page(
            outstanding: {
              'pendingCount': -1,
              'oldestStartedAtUtc': null,
              'affectedCapabilities': const <Object?>[],
              'affectedBuckets': const <Object?>[],
              'outsideWindow': false,
            },
          ),
        ),
        throwsFormatException,
      );
      expect(
        () => _parse(_page(items: [_attempt(revision: 0)])),
        throwsFormatException,
      );
      expect(
        () => _parse(_page(items: [_attempt(revision: '3')])),
        throwsFormatException,
      );
      expect(
        () => _parse(_page(items: [_attempt(publicId: '')])),
        throwsFormatException,
      );
      expect(
        () => _parse(_page(items: [_attempt(publicId: ' att-1')])),
        throwsFormatException,
      );
      expect(
        () => _parse(_page(zoneRevision: '')),
        throwsFormatException,
      );
      expect(
        () => _parse(
          _page(
            summary: {
              'startDay': '2026-12-13',
              'endDay': '2026-12-19',
              'buckets': [_bucket(scope: 'daily\u0000')],
            },
          ),
        ),
        throwsFormatException,
      );
    });

    test('a page larger than the requested limit', () {
      expect(
        () => _parse(
          _page(items: [_attempt(publicId: 'a'), _attempt(publicId: 'b')]),
          expectedLimit: 1,
        ),
        throwsFormatException,
      );
      expect(
        () => _parse(
          _page(items: List.generate(101, (i) => _attempt(publicId: 'a$i'))),
          expectedLimit: 100,
        ),
        throwsFormatException,
      );
      expect(
        () => _parse(
          _page(
            items: [
              _attempt(
                holds: List.generate(
                  maxUsageAttemptsHolds + 1,
                  (i) => {
                    'bucketKind': 'dailyTokens',
                    'scope': 'daily',
                    'unit': 'token',
                    'currency': null,
                    'initialBound': '1',
                    'remainingHold': '1',
                    'charged': '0',
                  },
                ),
              ),
            ],
          ),
        ),
        throwsFormatException,
      );
      expect(
        () => _parse(
          _page(
            summary: {
              'startDay': '2026-12-13',
              'endDay': '2026-12-19',
              'buckets': List.generate(
                maxUsageAttemptsSummaryBuckets + 1,
                (_) => _bucket(),
              ),
            },
          ),
        ),
        throwsFormatException,
      );
    });

    test('duplicate rows, cursor abuse and schema drift', () {
      expect(
        () => _parse(
          _page(items: [_attempt(), _attempt()]),
        ),
        throwsFormatException,
      );
      expect(
        () => _parse(
          _page(items: const <Object?>[], nextCursor: 'cursor-2'),
        ),
        throwsFormatException,
      );
      expect(
        () => _parse(_page(nextCursor: 'c' * (maxUsageAttemptsCursorLength + 1))),
        throwsFormatException,
      );
      expect(
        () => _parse(_page(nextCursor: 'cur\u0007sor')),
        throwsFormatException,
      );
      expect(
        () => _parse(_page(nextCursor: ' cursor')),
        throwsFormatException,
      );
      expect(
        () => _parse(_page(nextCursor: 12)),
        throwsFormatException,
      );
      expect(
        () => _parse(_page(schemaVersion: 'usageAttempts/2')),
        throwsFormatException,
      );
      expect(
        () => _parse(_page(), expectedLimit: 0),
        throwsArgumentError,
      );
    });
  });

  group('query bounds', () {
    test('days and limit are validated before any request', () {
      final host = _Host((_, _) => _page());
      final client = UsageAttemptsClient(host);
      expect(
        () => UsageAttemptsQuery(days: 0),
        throwsArgumentError,
      );
      expect(
        () => UsageAttemptsQuery(days: maxUsageAttemptsDays + 1),
        throwsArgumentError,
      );
      expect(
        () => UsageAttemptsQuery(limit: 0),
        throwsArgumentError,
      );
      expect(
        () => UsageAttemptsQuery(limit: maxUsageAttemptsLimit + 1),
        throwsArgumentError,
      );
      expect(host.calls, isEmpty);
      expect(client, isA<UsageAttemptsApi>());
    });

    test('only whitelisted keys are sent and no owner selector exists', () {
      final query = UsageAttemptsQuery(
        days: 14,
        limit: 50,
        capability: ModelCapability.tts,
        state: UsageAttemptState.pendingReview,
        executor: UsageAttemptExecutor.host,
        origin: UsageAttemptOrigin.owner,
      );
      expect(query.toQuery(), {
        'days': '14',
        'limit': '50',
        'capability': 'tts',
        'state': 'pendingReview',
        'executor': 'host',
        'origin': 'owner',
      });
      expect(
        UsageAttemptsQuery().toQuery(),
        {'days': '$defaultUsageAttemptsDays', 'limit': '$defaultUsageAttemptsLimit'},
      );
    });

    test('a cursor can only be attached to the same filter set', () {
      final first = UsageAttemptsQuery(
        days: 7,
        limit: 20,
        state: UsageAttemptState.pendingReview,
      );
      final second = first.nextPage('opaque-cursor');
      expect(second.cursor, 'opaque-cursor');
      expect(second.days, first.days);
      expect(second.limit, first.limit);
      expect(second.state, first.state);
      expect(second.capability, first.capability);
      expect(second.executor, first.executor);
      expect(second.origin, first.origin);
      expect(second.toQuery()['cursor'], 'opaque-cursor');
      expect(first.cursor, isNull);
      expect(() => first.nextPage(''), throwsArgumentError);
      expect(
        () => first.nextPage('c' * (maxUsageAttemptsCursorLength + 1)),
        throwsArgumentError,
      );
      expect(() => first.nextPage('cur\u0007sor'), throwsArgumentError);
      expect(() => first.nextPage(' cursor'), throwsArgumentError);
    });
  });

  group('client reads exactly one bounded page', () {
    test('one GET on the attempts route, no retry, no unbounded read', () async {
      final host = _Host((_, _) => _page());
      final client = UsageAttemptsClient(host);
      final read = await client.readPage(
        aiId: 'profile-a',
        query: UsageAttemptsQuery(days: 7, limit: 20),
      );
      final page = (read as UsageAttemptsLoaded).page;
      expect(page.items.single.publicId, 'att-1');
      expect(host.calls, hasLength(1));
      final (method, path, query) = host.calls.single;
      expect(method, 'GET');
      expect(path, '/api/v1/ai-profiles/profile-a/usage/attempts');
      expect(query, {'days': '7', 'limit': '20'});
      expect(host.maxResponseBytes, maxUsageAttemptsResponseBytes);
      expect(host.expectedStatus, 200);
    });

    test('a cursor page keeps the filters and adds only the cursor', () async {
      final host = _Host((_, _) => _page(nextCursor: null));
      final client = UsageAttemptsClient(host);
      await client.readPage(
        aiId: 'profile-a',
        query: UsageAttemptsQuery(
          days: 30,
          limit: 100,
          state: UsageAttemptState.pendingReview,
        ).nextPage('cursor-2'),
      );
      expect(host.calls.single.$3, {
        'days': '30',
        'limit': '100',
        'state': 'pendingReview',
        'cursor': 'cursor-2',
      });
    });

    test('an invalid AI id never reaches the host', () async {
      final host = _Host((_, _) => _page());
      final client = UsageAttemptsClient(host);
      await expectLater(
        client.readPage(
          aiId: 'profile a/../other',
          query: UsageAttemptsQuery(),
        ),
        throwsFormatException,
      );
      expect(host.calls, isEmpty);
    });

    test('an oversized body surfaces as a host failure, not a partial page',
        () async {
      final host = _Host(
        (_, _) => throw const HostRequestException(
          Failure(FailureCode.unavailable, 'response too large'),
        ),
      );
      final client = UsageAttemptsClient(host);
      await expectLater(
        client.readPage(aiId: 'profile-a', query: UsageAttemptsQuery()),
        throwsA(isA<HostRequestException>()),
      );
      // One attempt only: a failed read is never replayed.
      expect(host.calls, hasLength(1));
    });

    test('an unparseable answer is rejected whole', () async {
      final host = _Host((_, _) => _page()..['items'] = 'none');
      final client = UsageAttemptsClient(host);
      await expectLater(
        client.readPage(aiId: 'profile-a', query: UsageAttemptsQuery()),
        throwsFormatException,
      );
      expect(host.calls, hasLength(1));
    });

    test('a host without a budget configuration answers honestly', () async {
      final host = _Host((_, _) => {'configurationRequired': true});
      final client = UsageAttemptsClient(host);
      final read = await client.readPage(
        aiId: 'profile-a',
        query: UsageAttemptsQuery(),
      );
      expect(read, isA<UsageAttemptsUnconfigured>());
      expect(host.calls, hasLength(1));
    });

    test('a configuration flag mixed into a page is not a page', () async {
      final host = _Host(
        (_, _) => _page()..['configurationRequired'] = true,
      );
      final client = UsageAttemptsClient(host);
      await expectLater(
        client.readPage(aiId: 'profile-a', query: UsageAttemptsQuery()),
        throwsFormatException,
      );
    });
  });
}
