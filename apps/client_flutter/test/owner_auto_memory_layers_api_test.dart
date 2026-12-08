import 'dart:convert';
import 'dart:io';

import 'package:client_flutter/net/host_connection.dart';
import 'package:client_flutter/net/owner_auto_memory_api.dart';
import 'package:flutter_test/flutter_test.dart';

const _profile = 'profile-a';
const _base = '/api/v1/ai-profiles/profile-a/owner-auto-memory';
const _created = '2026-01-01T09:00:00.000Z';

Map<String, Object?> entry({
  String id = 'mem-a',
  String text = '我最近睡得很晚',
  String tier = 't1',
  String status = 'pending',
  String createdAt = _created,
}) => {
  'id': id,
  'text': text,
  'tier': tier,
  'status': status,
  'createdAt': createdAt,
};

Map<String, Object?> listState({
  int revision = 0,
  int maxEntries = 50,
  List<Map<String, Object?>>? entries,
}) => {
  'revision': revision,
  'maxEntries': maxEntries,
  'entries': entries ?? <Map<String, Object?>>[],
};

void main() {
  late HttpServer server;
  late HostConnection connection;
  late OwnerAutoMemoryApi api;
  late Object? response;
  late int status;
  final requests = <(String method, String path, String raw)>[];
  setUp(() async {
    response = listState();
    status = 200;
    requests.clear();
    server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    server.listen((request) async {
      requests.add((
        request.method,
        request.uri.toString(),
        await utf8.decoder.bind(request).join(),
      ));
      request.response.statusCode = status;
      request.response.headers.contentType = ContentType.json;
      request.response.write(jsonEncode(response));
      await request.response.close();
    });
    connection = HostConnection(
      Uri.parse('http://127.0.0.1:${server.port}'),
      'synthetic',
    );
    api = OwnerAutoMemoryApi(connection);
  });
  tearDown(() async {
    await connection.close();
    await server.close(force: true);
  });

  test('confirm posts the exact CAS body and verifies activation', () async {
    response = listState(revision: 3, entries: [entry()]);
    final current = (await api.readEntries(_profile)).state!;
    response = listState(revision: 4, entries: [entry(status: 'active')]);
    final result = await api.confirmEntry(
      _profile,
      current: current,
      memoryId: 'mem-a',
    );
    expect(result.state!.revision, 4);
    expect(result.state!.entries.single.status, 'active');
    expect(requests.last, (
      'POST',
      '$_base/mem-a/confirm',
      jsonEncode({'expectedRevision': 3}),
    ));
  });

  test('reject posts the exact CAS body and verifies removal', () async {
    response = listState(revision: 3, entries: [entry()]);
    final current = (await api.readEntries(_profile)).state!;
    response = listState(revision: 4);
    final result = await api.rejectEntry(
      _profile,
      current: current,
      memoryId: 'mem-a',
    );
    expect(result.state!.revision, 4);
    expect(result.state!.entries, isEmpty);
    expect(requests.last, (
      'POST',
      '$_base/mem-a/reject',
      jsonEncode({'expectedRevision': 3}),
    ));
  });

  test(
    'confirm/reject refuse a receipt that does not advance one revision',
    () async {
      response = listState(revision: 3, entries: [entry()]);
      final current = (await api.readEntries(_profile)).state!;
      response = listState(revision: 3, entries: [entry(status: 'active')]);
      expect(
        (await api.confirmEntry(
          _profile,
          current: current,
          memoryId: 'mem-a',
        )).problem,
        OwnerAutoMemoryProblem.unknown,
      );
      response = listState(revision: 5);
      expect(
        (await api.rejectEntry(
          _profile,
          current: current,
          memoryId: 'mem-a',
        )).problem,
        OwnerAutoMemoryProblem.unknown,
      );
    },
  );

  test(
    'markPrivate posts to the private route and verifies a T2 receipt',
    () async {
      response = listState(
        revision: 2,
        entries: [entry(tier: 't0', status: 'active', text: '记住我喜欢桂花')],
      );
      final current = (await api.readEntries(_profile)).state!;
      response = listState(
        revision: 3,
        entries: [entry(tier: 't2', status: 'active', text: '记住我喜欢桂花')],
      );
      final result = await api.markPrivate(
        _profile,
        current: current,
        memoryId: 'mem-a',
      );
      expect(result.state!.revision, 3);
      expect(result.state!.entries.single.tier, 't2');
      expect(requests.last, (
        'POST',
        '$_base/mem-a/private',
        jsonEncode({'expectedRevision': 2}),
      ));
    },
  );

  test('private list and delete use the owner-only private routes', () async {
    response = listState(
      revision: 5,
      entries: [entry(tier: 't2', status: 'active')],
    );
    final current = (await api.readPrivateEntries(_profile)).state!;
    expect(current.entries.single.tier, 't2');
    expect(requests.last, ('GET', '$_base/private', ''));
    response = listState(revision: 6);
    final deleted = await api.deletePrivateEntry(
      _profile,
      current: current,
      memoryId: 'mem-a',
    );
    expect(deleted.state!.entries, isEmpty);
    expect(requests.last, (
      'DELETE',
      '$_base/private/mem-a',
      jsonEncode({'expectedRevision': 5}),
    ));
  });

  test('normal list rejects T2 and private list rejects T0/T1', () async {
    response = listState(entries: [entry(tier: 't2')]);
    expect(
      (await api.readEntries(_profile)).problem,
      OwnerAutoMemoryProblem.unavailable,
    );
    response = listState(entries: [entry(tier: 't1')]);
    expect(
      (await api.readPrivateEntries(_profile)).problem,
      OwnerAutoMemoryProblem.unavailable,
    );
    response = listState(entries: [entry(tier: 't0')]);
    expect(
      (await api.readPrivateEntries(_profile)).problem,
      OwnerAutoMemoryProblem.unavailable,
    );
  });

  test(
    'confirm/reject/private map host failures to distinct problems',
    () async {
      response = listState(revision: 0, entries: [entry()]);
      final current = (await api.readEntries(_profile)).state!;
      for (final (code, problem) in [
        (400, OwnerAutoMemoryProblem.refused),
        (401, OwnerAutoMemoryProblem.refused),
        (404, OwnerAutoMemoryProblem.refused),
        (409, OwnerAutoMemoryProblem.conflict),
        (500, OwnerAutoMemoryProblem.unknown),
      ]) {
        status = code;
        response = {'error': 'fixture'};
        expect(
          (await api.confirmEntry(
            _profile,
            current: current,
            memoryId: 'mem-a',
          )).problem,
          problem,
        );
      }
    },
  );
}
