import 'package:client_flutter/net/host_connection.dart';
import 'package:client_flutter/net/reply_policy_api.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:jingyu_core/jingyu_core.dart';

const _ai = 'profile-a';
const _path = '/api/v1/ai-profiles/profile-a/reply-policy';

Map<String, Object?> payload({
  String policy = 'judge',
  bool force = true,
  int revision = 0,
  int skipped = 0,
}) => {
  'policy': policy,
  'forceAfterSkips': force,
  'revision': revision,
  'skippedSinceReply': skipped,
};

class _FakeConnection extends HostConnection {
  _FakeConnection() : super(Uri.parse('http://reply.invalid'), 'synthetic');

  final calls = <(String method, String path, Map<String, Object?>? body)>[];
  Map<String, Object?> response = payload();
  int status = 200;

  Never _throwHttp(int code) => throw HostRequestException(
    Failure(
      switch (code) {
        400 => FailureCode.invalidArgument,
        401 => FailureCode.unauthenticated,
        403 => FailureCode.forbidden,
        404 => FailureCode.notFound,
        409 => FailureCode.conflict,
        _ => FailureCode.unavailable,
      },
      'synthetic',
    ),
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
    if (status != 200) _throwHttp(status);
    return response;
  }

  @override
  Future<Map<String, Object?>> getBoundedJson(
    String path, {
    required int maxResponseBytes,
    HostReadCancellation? cancellation,
  }) async {
    calls.add(('GET', path, null));
    if (status != 200) _throwHttp(status);
    return response;
  }
}

void main() {
  late _FakeConnection host;
  late ReplyPolicyApi api;
  setUp(() {
    host = _FakeConnection();
    api = ReplyPolicyApi(host);
  });
  tearDown(() async {
    await host.close();
  });

  test('reads strict policy state from the profile route', () async {
    host.response = payload(
      policy: 'always',
      force: false,
      revision: 3,
      skipped: 7,
    );
    final result = await api.read(_ai);
    expect(result, isA<ReplyPolicyLoaded>());
    final state = (result as ReplyPolicyLoaded).state;
    expect(
      (state.policy, state.forceAfterSkips, state.revision, state.skippedSinceReply),
      (ReplyPolicy.always, false, 3, 7),
    );
    expect(host.calls.single.$1, 'GET');
    expect(host.calls.single.$2, _path);
  });

  test('malformed policy responses fail closed', () async {
    for (final invalid in [
      payload()..remove('policy'),
      payload()..remove('forceAfterSkips'),
      payload()..remove('revision'),
      payload()..remove('skippedSinceReply'),
      {...payload(), 'unexpected': true},
      payload(policy: 'sometimes'),
      payload(revision: -1),
      payload(skipped: -1),
      payload(force: false)..['forceAfterSkips'] = 'yes',
    ]) {
      host.response = invalid;
      final result = await api.read(_ai);
      expect(result, isA<ReplyPolicyUnavailable>());
      expect(
        (result as ReplyPolicyUnavailable).problem,
        ReplyPolicyProblem.malformed,
      );
    }
  });

  test('write sends exact CAS body and validates the receipt', () async {
    host.response = payload(policy: 'always', force: false, revision: 1, skipped: 0);
    final current = ReplyPolicyState.fromJson(_ai, payload());
    final result = await api.write(
      _ai,
      current: current,
      policy: ReplyPolicy.always,
      forceAfterSkips: false,
    );
    expect(result, isA<ReplyPolicyWritten>());
    expect(host.calls.single.$1, 'PUT');
    expect(host.calls.single.$3, {
      'policy': 'always',
      'forceAfterSkips': false,
      'expectedRevision': 0,
    });
  });

  test('mismatched receipts are unknown, never retried', () async {
    final current = ReplyPolicyState.fromJson(_ai, payload());
    for (final invalid in [
      payload(policy: 'judge', revision: 1),
      payload(policy: 'always', force: true, revision: 2),
      payload(policy: 'always', force: true, revision: 1)..remove('skippedSinceReply'),
    ]) {
      host.response = invalid;
      final result = await api.write(
        _ai,
        current: current,
        policy: ReplyPolicy.always,
        forceAfterSkips: true,
      );
      expect(result, isA<ReplyPolicyUnavailable>());
      expect((result as ReplyPolicyUnavailable).problem, ReplyPolicyProblem.unknown);
    }
    expect(host.calls.where((call) => call.$1 == 'PUT'), hasLength(3));
  });

  test('HTTP conflict, refusal and unavailable map distinctly', () async {
    final current = ReplyPolicyState.fromJson(_ai, payload());
    for (final (code, problem) in [
      (400, ReplyPolicyProblem.refused),
      (403, ReplyPolicyProblem.refused),
      (404, ReplyPolicyProblem.refused),
      (409, ReplyPolicyProblem.conflict),
      (500, ReplyPolicyProblem.unknown),
    ]) {
      host.status = code;
      final result = await api.write(
        _ai,
        current: current,
        policy: ReplyPolicy.always,
        forceAfterSkips: true,
      );
      expect((result as ReplyPolicyUnavailable).problem, problem);
    }
    host.status = 409;
    expect((await api.read(_ai) as ReplyPolicyUnavailable).problem,
        ReplyPolicyProblem.unavailable);
  });

  test('mismatched profile ids are refused before any request', () async {
    final current = ReplyPolicyState.fromJson(_ai, payload());
    final result = await api.write(
      'profile-b',
      current: current,
      policy: ReplyPolicy.judge,
      forceAfterSkips: true,
    );
    expect((result as ReplyPolicyUnavailable).problem, ReplyPolicyProblem.refused);
    expect(host.calls, isEmpty);
  });
}
