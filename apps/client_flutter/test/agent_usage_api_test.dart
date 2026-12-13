import 'dart:convert';
import 'dart:io';

import 'package:client_flutter/features/agent/agent_api_client.dart';
import 'package:client_flutter/features/agent/agent_usage.dart';
import 'package:client_flutter/net/host_connection.dart';
import 'package:flutter_test/flutter_test.dart';

/// A token counter the client must never reinterpret as an int: it is wider
/// than int64, so any numeric round-trip would silently change the value.
const _huge = '123456789012345678901234567890';

const _bucketKeys = <String>{
  'inputTokens',
  'outputTokens',
  'totalTokens',
  'costMicros',
  'requests',
  'unknownUsageRequests',
  'unsettledCostRows',
};

Map<String, Object?> _bucket({
  String input = '0',
  String output = '0',
  String total = '0',
  int costMicros = 0,
  int requests = 0,
  int unknownUsageRequests = 0,
  int unsettledCostRows = 0,
}) => {
  'inputTokens': input,
  'outputTokens': output,
  'totalTokens': total,
  'costMicros': costMicros,
  'requests': requests,
  'unknownUsageRequests': unknownUsageRequests,
  'unsettledCostRows': unsettledCostRows,
};

/// One honest window: [days] ascending recorded budget days ending 2026-12-13,
/// whose totals are exactly the sum of the buckets.
Map<String, Object?> _payload({
  int days = 7,
  String? aiId,
  int unknownUsageRequests = 0,
  int unsettledCostRows = 0,
  String input = '120',
  String output = '80',
  int costMicros = 4500,
  int requests = 2,
}) {
  final end = DateTime.utc(2026, 12, 13);
  final inputSum = BigInt.parse(input);
  final outputSum = BigInt.parse(output);
  final span = BigInt.from(days);
  final buckets = <Map<String, Object?>>[];
  for (var i = days - 1; i >= 0; i--) {
    final day = end.subtract(Duration(days: i));
    final key =
        '${day.year.toString().padLeft(4, '0')}-'
        '${day.month.toString().padLeft(2, '0')}-'
        '${day.day.toString().padLeft(2, '0')}';
    buckets.add({
      'day': key,
      if (aiId != null) 'aiId': aiId,
      ..._bucket(
        input: input,
        output: output,
        total: (inputSum + outputSum).toString(),
        costMicros: costMicros,
        requests: requests,
        unknownUsageRequests: unknownUsageRequests,
        unsettledCostRows: unsettledCostRows,
      ),
    });
  }
  final totals = _bucket(
    input: (inputSum * span).toString(),
    output: (outputSum * span).toString(),
    total: ((inputSum + outputSum) * span).toString(),
    costMicros: costMicros * days,
    requests: requests * days,
    unknownUsageRequests: unknownUsageRequests * days,
    unsettledCostRows: unsettledCostRows * days,
  );
  return {
    'window': 'agentRolling',
    'basis': 'recordedBudgetDay',
    'windowDays': days,
    'offsetMinutes': 480,
    'startDay': buckets.first['day'],
    'endDay': buckets.last['day'],
    if (aiId != null) 'aiId': aiId,
    'totals': totals,
    'days': buckets,
    'incomplete': unknownUsageRequests * days > 0 || unsettledCostRows * days > 0,
  };
}

void main() {
  late HttpServer server;
  late HostConnection connection;
  late AgentApiClient api;
  final requests = <String>[];
  late Map<String, Object?> Function() body;

  setUp(() async {
    requests.clear();
    body = () => _payload();
    server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    connection = HostConnection(
      Uri.parse('http://127.0.0.1:${server.port}'),
      'access-token',
    );
    api = AgentApiClient(connection);
    server.listen((request) async {
      requests.add('${request.method} ${request.uri}');
      request.response.headers.contentType = ContentType.json;
      request.response.write(jsonEncode(body()));
      await request.response.close();
    });
  });

  tearDown(() async {
    connection.client.close(force: true);
    await server.close(force: true);
  });

  test('reads the owner-scoped window and keeps counters as strings', () async {
    body = () => _payload(input: _huge, output: '0');

    final report = await api.readUsage();

    expect(report.window, 'agentRolling');
    expect(report.basis, 'recordedBudgetDay');
    expect(report.windowDays, 7);
    expect(report.offsetMinutes, 480);
    expect(report.startDay, '2026-12-07');
    expect(report.endDay, '2026-12-13');
    expect(report.aiId, isNull);
    expect(report.incomplete, isFalse);
    expect(report.days, hasLength(7));
    expect(report.days.first.day, '2026-12-07');
    expect(report.days.last.day, '2026-12-13');
    // Decimal strings survive verbatim: no int round-trip, no precision loss.
    expect(report.days.first.counters.inputTokens, _huge);
    expect(
      report.totals.inputTokens,
      (BigInt.parse(_huge) * BigInt.from(7)).toString(),
    );
    expect(report.totals.costMicros, 31500);
    expect(report.totals.requests, 14);
    expect(requests, ['GET /api/v1/agent-usage?days=7']);
  });

  test('narrows the window to one AI profile and echoes it', () async {
    body = () => _payload(days: 2, aiId: 'ai-1');

    final report = await api.readUsage(days: 2, aiId: 'ai-1');

    expect(report.aiId, 'ai-1');
    expect(report.windowDays, 2);
    expect(report.days.every((day) => day.aiId == 'ai-1'), isTrue);
    expect(requests, ['GET /api/v1/agent-usage?days=2&aiId=ai-1']);
  });

  test('flags an incomplete window from the recorded counts', () async {
    body = () => _payload(
      days: 1,
      unknownUsageRequests: 1,
      unsettledCostRows: 2,
    );

    final report = await api.readUsage(days: 1);

    expect(report.incomplete, isTrue);
    expect(report.totals.unknownUsageRequests, 1);
    expect(report.totals.unsettledCostRows, 2);
    expect(requests, ['GET /api/v1/agent-usage?days=1']);
  });

  test('cost-only records are not hidden as an empty window', () async {
    for (final cost in [0, 12]) {
      body = () => _payload(
        requests: 0,
        input: '0',
        output: '0',
        costMicros: cost,
        unsettledCostRows: cost == 0 ? 1 : 0,
      );
      expect((await api.readUsage()).isEmpty, isFalse);
    }
  });

  test('rejects an out-of-range window without contacting the host', () async {
    for (final days in [0, -1, 31, 365]) {
      await expectLater(
        api.readUsage(days: days),
        throwsA(isA<ArgumentError>()),
        reason: 'days=$days',
      );
    }
    expect(requests, isEmpty);
  });

  test('rejects an invalid AI id without contacting the host', () async {
    for (final aiId in ['', 'bad id', 'ai/1', 'ai?days=1', 'x' * 129]) {
      await expectLater(
        api.readUsage(aiId: aiId),
        throwsA(isA<ArgumentError>()),
        reason: 'aiId=$aiId',
      );
    }
    expect(requests, isEmpty);
  });

  group('rejects a malformed host answer', () {
    void expectMalformed(void Function(Map<String, Object?>) mutate) {
      final payload = _payload();
      mutate(payload);
      body = () => payload;
    }

    test('unknown top-level key', () async {
      expectMalformed((json) => json['ownerId'] = 'account-1');
      await expectLater(api.readUsage(), throwsFormatException);
    });

    test('missing totals', () async {
      expectMalformed((json) => json.remove('totals'));
      await expectLater(api.readUsage(), throwsFormatException);
    });

    test('numeric token counter', () async {
      expectMalformed(
        (json) => (json['days']! as List).first['inputTokens'] = 120,
      );
      await expectLater(api.readUsage(), throwsFormatException);
    });

    test('non-decimal token counter', () async {
      for (final value in ['12.5', '-1', '1e3', '', ' 12', '0x10']) {
        expectMalformed((json) {
          final day = (json['days']! as List).first as Map<String, Object?>;
          day['inputTokens'] = value;
          day['totalTokens'] = value;
        });
        await expectLater(
          api.readUsage(),
          throwsFormatException,
          reason: value,
        );
      }
    });

    test('negative or non-integer cost', () async {
      expectMalformed(
        (json) =>
            (json['totals']! as Map<String, Object?>)['costMicros'] = -1,
      );
      await expectLater(api.readUsage(), throwsFormatException);
      expectMalformed(
        (json) =>
            (json['totals']! as Map<String, Object?>)['costMicros'] = '4500',
      );
      await expectLater(api.readUsage(), throwsFormatException);
    });

    test('bucket count that contradicts the declared window', () async {
      expectMalformed(
        (json) => (json['days']! as List).removeLast(),
      );
      await expectLater(api.readUsage(), throwsFormatException);
    });

    test('window length that contradicts the request', () async {
      expectMalformed((json) => json['windowDays'] = 4);
      await expectLater(api.readUsage(), throwsFormatException);
    });

    test('days that are not the declared ascending range', () async {
      expectMalformed((json) => json['startDay'] = '2026-12-01');
      await expectLater(api.readUsage(), throwsFormatException);
      expectMalformed((json) {
        final days = (json['days']! as List).cast<Map<String, Object?>>();
        final first = days.first;
        days[0] = days[1];
        days[1] = first;
      });
      await expectLater(api.readUsage(), throwsFormatException);
    });

    test('an impossible calendar day', () async {
      expectMalformed((json) {
        final days = (json['days']! as List).cast<Map<String, Object?>>();
        days.last['day'] = '2026-02-31';
        json['endDay'] = '2026-02-31';
      });
      await expectLater(api.readUsage(), throwsFormatException);
    });

    test('totals that do not equal the sum of the buckets', () async {
      expectMalformed(
        (json) => (json['totals']! as Map<String, Object?>)['requests'] = 99,
      );
      await expectLater(api.readUsage(), throwsFormatException);
      expectMalformed(
        (json) => (json['totals']! as Map<String, Object?>)['costMicros'] = 1,
      );
      await expectLater(api.readUsage(), throwsFormatException);
    });

    test('a bucket whose input and output do not add up', () async {
      expectMalformed((json) {
        final day = (json['days']! as List).first as Map<String, Object?>;
        day['totalTokens'] = '999';
      });
      await expectLater(api.readUsage(), throwsFormatException);
    });

    test('an incomplete flag that contradicts the counts', () async {
      expectMalformed((json) => json['incomplete'] = true);
      await expectLater(api.readUsage(), throwsFormatException);
      expectMalformed((json) {
        final totals = json['totals']! as Map<String, Object?>;
        totals['unknownUsageRequests'] = 1;
        final days = (json['days']! as List).cast<Map<String, Object?>>();
        days.last['unknownUsageRequests'] = 1;
      });
      await expectLater(api.readUsage(), throwsFormatException);
    });

    test('a window or basis this client does not understand', () async {
      expectMalformed((json) => json['window'] = 'calendarWeek');
      await expectLater(api.readUsage(), throwsFormatException);
      expectMalformed((json) => json['basis'] = 'hostLocalDay');
      await expectLater(api.readUsage(), throwsFormatException);
    });

    test('an AI scope that contradicts the request', () async {
      expectMalformed((json) => json['aiId'] = 'ai-2');
      await expectLater(api.readUsage(aiId: 'ai-1'), throwsFormatException);
      expectMalformed((json) => json['aiId'] = 'ai-1');
      await expectLater(api.readUsage(), throwsFormatException);
    });

    test('an offset outside the recorded budget range', () async {
      expectMalformed((json) => json['offsetMinutes'] = 900);
      await expectLater(api.readUsage(), throwsFormatException);
      expectMalformed((json) => json['offsetMinutes'] = '480');
      await expectLater(api.readUsage(), throwsFormatException);
    });

    test('a bucket carrying an unknown key', () async {
      expectMalformed((json) {
        final day = (json['days']! as List).first as Map<String, Object?>;
        day['model'] = 'fixture-model';
      });
      await expectLater(api.readUsage(), throwsFormatException);
    });

    test('a bucket list that is not a list', () async {
      expectMalformed((json) => json['days'] = <String, Object?>{});
      await expectLater(api.readUsage(), throwsFormatException);
    });
  });

  test('a host failure surfaces unchanged and is never retried', () async {
    await server.close(force: true);
    final failing = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    addTearDown(() => failing.close(force: true));
    final failingConnection = HostConnection(
      Uri.parse('http://127.0.0.1:${failing.port}'),
      'access-token',
    );
    addTearDown(() => failingConnection.client.close(force: true));
    final seen = <String>[];
    failing.listen((request) async {
      seen.add('${request.method} ${request.uri}');
      request.response.statusCode = 500;
      await request.response.close();
    });

    await expectLater(
      AgentApiClient(failingConnection).readUsage(),
      throwsA(isA<HostRequestException>()),
    );
    expect(seen, ['GET /api/v1/agent-usage?days=7']);
  });

  test('the bucket contract is the host one', () {
    expect(_bucketKeys, AgentUsageCounters.keys);
    final counters = AgentUsageCounters.fromJson(_bucket(requests: 1));
    expect(counters.inputTokens, '0');
    expect(counters.requests, 1);
    expect(counters.costMicros, 0);
    expect(counters.unknownUsageRequests, 0);
    expect(counters.unsettledCostRows, 0);
    expect(counters.incomplete, isFalse);
  });
}
