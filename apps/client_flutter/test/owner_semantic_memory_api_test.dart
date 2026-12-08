import 'dart:convert';
import 'dart:io';

import 'package:client_flutter/net/host_connection.dart';
import 'package:client_flutter/net/owner_semantic_memory_api.dart';
import 'package:flutter_test/flutter_test.dart';

const _profile = 'profile-a';
const _path = '/api/v1/ai-profiles/profile-a/owner-auto-memory/semantic';
const _updated = '2026-01-02T03:04:05.000Z';

Map<String, Object?> state({
  int revision = 0,
  bool semanticEnabled = false,
  bool defaults = true,
  Object? updatedAt = _updated,
  bool omitUpdatedAt = false,
}) => {
  'revision': revision,
  'semanticEnabled': semanticEnabled,
  'defaults': defaults,
  if (!omitUpdatedAt) 'updatedAt': updatedAt,
};

void main() {
  late HttpServer server;
  late HostConnection connection;
  late OwnerSemanticMemoryApi api;
  late Object? response;
  late int status;
  late int authRenewals;
  final requests = <(String method, String path, String raw)>[];

  setUp(() async {
    response = state();
    status = 200;
    authRenewals = 0;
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
      onUnauthorized: () async {
        authRenewals++;
        return true;
      },
    );
    api = OwnerSemanticMemoryApi(connection);
  });

  tearDown(() async {
    await connection.close();
    await server.close(force: true);
  });

  test('read is one explicit strict GET of the default-off state', () async {
    final result = await api.read(_profile);
    final settings = result.state!;
    expect(settings.profileId, _profile);
    expect(settings.revision, 0);
    expect(settings.semanticEnabled, isFalse);
    expect(settings.defaults, isTrue);
    expect(settings.updatedAt, DateTime.parse(_updated));
    expect(requests.single, ('GET', _path, ''));
    expect(authRenewals, 0);

    // A host that omits the nullable timestamp or sends null still decodes.
    for (final body in [state(updatedAt: null), state(omitUpdatedAt: true)]) {
      response = body;
      final reread = await api.read(_profile);
      expect(reread.state!.updatedAt, isNull);
    }
    expect(requests, hasLength(3));
  });

  test('enable and disable send exactly the strict CAS body', () async {
    final current = (await api.read(_profile)).state!;
    response = state(revision: 1, semanticEnabled: true, defaults: false);
    final enabled = await api.setEnabled(
      _profile,
      current: current,
      semanticEnabled: true,
    );
    expect(enabled.state!.semanticEnabled, isTrue);
    expect(enabled.state!.revision, 1);
    expect(enabled.state!.defaults, isFalse);
    expect(requests.last, (
      'PUT',
      _path,
      jsonEncode({'expectedRevision': 0, 'semanticEnabled': true}),
    ));

    response = state(revision: 2, semanticEnabled: false, defaults: false);
    final disabled = await api.setEnabled(
      _profile,
      current: enabled.state!,
      semanticEnabled: false,
    );
    expect(disabled.state!.semanticEnabled, isFalse);
    expect(requests.last, (
      'PUT',
      _path,
      jsonEncode({'expectedRevision': 1, 'semanticEnabled': false}),
    ));
    expect(authRenewals, 0);
  });

  test(
    'no-op and mismatched-profile writes are refused before the host',
    () async {
      final current = (await api.read(_profile)).state!;
      expect(
        (await api.setEnabled(
          _profile,
          current: current,
          semanticEnabled: false,
        )).problem,
        OwnerSemanticMemoryProblem.refused,
      );
      expect(
        (await api.setEnabled(
          'profile-b',
          current: current,
          semanticEnabled: true,
        )).problem,
        OwnerSemanticMemoryProblem.refused,
      );
      expect(requests, hasLength(1));
    },
  );

  test(
    'anonymous, refused, missing and conflicting reads map to problems',
    () async {
      for (final (code, problem) in [
        (400, OwnerSemanticMemoryProblem.refused),
        (401, OwnerSemanticMemoryProblem.refused),
        (403, OwnerSemanticMemoryProblem.refused),
        (404, OwnerSemanticMemoryProblem.refused),
        (409, OwnerSemanticMemoryProblem.conflict),
        (500, OwnerSemanticMemoryProblem.unavailable),
      ]) {
        status = code;
        response = {'error': 'private fixture error'};
        final result = await api.read(_profile);
        expect(result.state, isNull);
        expect(result.problem, problem, reason: 'GET $code');
      }
      expect(requests, hasLength(6));
      expect(authRenewals, 0);
    },
  );

  test(
    'write status errors distinguish refused, conflict and unknown',
    () async {
      final current = (await api.read(_profile)).state!;
      for (final (code, problem) in [
        (400, OwnerSemanticMemoryProblem.refused),
        (401, OwnerSemanticMemoryProblem.refused),
        (403, OwnerSemanticMemoryProblem.refused),
        (404, OwnerSemanticMemoryProblem.refused),
        (409, OwnerSemanticMemoryProblem.conflict),
        (500, OwnerSemanticMemoryProblem.unknown),
      ]) {
        status = code;
        response = {'error': 'private fixture error'};
        final result = await api.setEnabled(
          _profile,
          current: current,
          semanticEnabled: true,
        );
        expect(result.state, isNull);
        expect(result.problem, problem, reason: 'PUT $code');
      }
      expect(requests.where((request) => request.$1 == 'PUT'), hasLength(6));
      expect(authRenewals, 0);
    },
  );

  test('strict decode rejects malformed state responses', () async {
    for (final bad in [
      state(revision: -1),
      {...state(), 'revision': '0'},
      {...state(), 'semanticEnabled': 'false'},
      {...state(), 'defaults': 1},
      state(updatedAt: '2026-01-02T03:04:05+08:00'),
      state(updatedAt: '2026-01-02T03:04:05Z'),
      state(updatedAt: 7),
      {...state(), 'extra': true},
      {'revision': 0, 'semanticEnabled': false},
    ]) {
      response = bad;
      final result = await api.read(_profile);
      expect(
        result.problem,
        OwnerSemanticMemoryProblem.unavailable,
        reason: '$bad',
      );
    }
  });

  test(
    'success receipts must advance one revision and clear defaults',
    () async {
      final current = (await api.read(_profile)).state!;
      for (final bad in [
        state(revision: 0, semanticEnabled: true, defaults: false),
        state(revision: 2, semanticEnabled: true, defaults: false),
        state(revision: 1, semanticEnabled: false, defaults: false),
        state(revision: 1, semanticEnabled: true, defaults: true),
        {
          ...state(revision: 1, semanticEnabled: true, defaults: false),
          'extra': 1,
        },
      ]) {
        response = bad;
        final result = await api.setEnabled(
          _profile,
          current: current,
          semanticEnabled: true,
        );
        expect(
          result.problem,
          OwnerSemanticMemoryProblem.unknown,
          reason: '$bad',
        );
      }
      // Malformed write receipts are unknown too: the write may have landed.
      response = {'revision': 1};
      expect(
        (await api.setEnabled(
          _profile,
          current: current,
          semanticEnabled: true,
        )).problem,
        OwnerSemanticMemoryProblem.unknown,
      );
    },
  );

  test('invalid profile ids are refused without contacting the host', () async {
    for (final profile in ['', '../bad', 'profile a']) {
      expect(
        (await api.read(profile)).problem,
        OwnerSemanticMemoryProblem.refused,
      );
      final current = (await api.read(_profile)).state!;
      expect(
        (await api.setEnabled(
          profile,
          current: current,
          semanticEnabled: true,
        )).problem,
        OwnerSemanticMemoryProblem.refused,
      );
    }
    expect(requests, hasLength(3));
  });
}
