import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:jingyu_core/jingyu_core.dart';
import 'package:jingyu_host_kit/jingyu_host_kit.dart';

import 'agent_broker.dart';
import 'agent_execution_lease.dart';
import 'agent_execution_routes.dart';
import 'agent_owner_files.dart';
import 'agent_owner_file_routes.dart';
import 'agent_policy_routes.dart';
import 'agent_policy_store.dart';
import 'agent_schedule_routes.dart';
import 'agent_schedules.dart';
import 'agent_usage_report.dart';
import '../storage/database.dart';

const agentRunsRoute = '/api/v1/agent-runs';
const agentRunRoute = '/api/v1/agent-runs/{runId}';
const agentRunCancelRoute = '/api/v1/agent-runs/{runId}/cancel';
const agentRunApprovalRoute =
    '/api/v1/agent-runs/{runId}/approvals/{approvalId}';
const agentUsageRoute = '/api/v1/agent-usage';

/// Authenticated JSON control routes plus the raw HTTP SSE event surface.
final class AgentEventBus {
  AgentEventBus({
    required AgentRunControl runs,
    required AgentPolicyStore policies,
    required AgentOwnerFileService ownerFiles,
    required AgentUsageReport usage,
    required Authenticator authenticate,
    AgentScheduleStore? schedules,
    Database? database,
    Clock clock = const SystemClock(),
    AgentExecutionLease? executionLease,
  }) : _runs = runs,
       _policies = policies,
       _ownerFiles = ownerFiles,
       _usage = usage,
       _authenticate = authenticate,
       _schedules = schedules,
       _database = database,
       _clock = clock,
       _executionLease = executionLease;

  final AgentRunControl _runs;
  final AgentPolicyStore _policies;
  final AgentOwnerFileService _ownerFiles;
  final AgentUsageReport _usage;
  final Authenticator _authenticate;

  /// Null when the host assembled no schedule surface; the routes are then not
  /// mounted at all rather than mounted over a missing store.
  final AgentScheduleStore? _schedules;

  /// Shared storage, used only to read the owner/AI IANA zone for the R3/T3
  /// per-ID local projection. Null keeps the list endpoint on query-zone only.
  final Database? _database;
  final Clock _clock;

  /// Null when the host assembled no execution-lease surface; the R3/G7 PR2
  /// execution-right routes are then not mounted at all.
  final AgentExecutionLease? _executionLease;
  final Completer<void> _closed = Completer<void>();
  bool _closing = false;

  static final RegExp _eventsPath = RegExp(
    r'^/api/v1/agent-runs/([^/]+)/events$',
  );

  bool matchesSse(String method, String path) =>
      method.toUpperCase() == 'GET' && _eventsPath.hasMatch(path);

  void mount(Router router) {
    mountAgentOwnerFileRoutes(
      router,
      service: _ownerFiles,
      authenticate: _authenticate,
    );
    mountAgentPolicyRoutes(
      router,
      store: _policies,
      authenticate: _authenticate,
    );
    final schedules = _schedules;
    if (schedules != null) {
      mountAgentScheduleRoutes(
        router,
        store: schedules,
        clock: _clock,
        authenticate: _authenticate,
        database: _database,
      );
    }
    final executionLease = _executionLease;
    if (executionLease != null) {
      mountAgentExecutionRoutes(
        router,
        lease: executionLease,
        authenticate: _authenticate,
      );
    }
    router.get(agentRunsRoute, (request) async {
      final failure = await _recheck(request);
      if (failure != null) return failure;
      if (request.body != null ||
          request.query.keys.any((key) => key != 'limit' && key != 'aiId')) {
        return _invalid();
      }
      final rawLimit = request.query['limit'];
      final limit = rawLimit == null ? 20 : int.tryParse(rawLimit);
      if (limit == null) return _invalid();
      return HostResponse.fromResult(
        await _runs.recentRuns(
          ownerId: request.principal!.accountId,
          aiId: request.query['aiId'],
          limit: limit,
        ),
        (runs) => {'runs': [for (final run in runs) run.toJson()]},
      );
    });
    router.get(agentUsageRoute, (request) async {
      final failure = await _recheck(request);
      if (failure != null) return failure;
      // Owner scope comes from the principal only: any owner/AI selector in the
      // body or an unknown query key is a client defect, not a filter.
      if (request.body != null ||
          request.query.keys.any((key) => key != 'days' && key != 'aiId')) {
        return _invalid();
      }
      final rawDays = request.query['days'];
      final days = rawDays == null ? defaultAgentUsageDays : int.tryParse(rawDays);
      if (days == null ||
          days < minAgentUsageDays ||
          days > maxAgentUsageDays) {
        return _invalid();
      }
      final aiId = request.query['aiId'];
      if (aiId != null && !RegExp(r'^[A-Za-z0-9_-]{1,128}$').hasMatch(aiId)) {
        return _invalid();
      }
      return HostResponse.fromResult(
        await _usage.read(
          ownerId: request.principal!.accountId,
          aiId: aiId,
          days: days,
        ),
        (usage) => usage.toJson(),
      );
    });
    router.get(agentRunRoute, (request) async {
      final failure = await _recheck(request);
      if (failure != null) return failure;
      if (request.query.isNotEmpty || request.body != null) return _invalid();
      return HostResponse.fromResult(
        await _runs.runState(
          id: _runId(request.pathParams['runId']),
          ownerId: request.principal!.accountId,
        ),
        (state) => state.toJson(),
      );
    });
    router.post(agentRunCancelRoute, (request) async {
      final failure = await _recheck(request);
      if (failure != null) return failure;
      if (request.query.isNotEmpty || request.body != null) return _invalid();
      return HostResponse.fromResult(
        await _runs.cancel(
          id: _runId(request.pathParams['runId']),
          ownerId: request.principal!.accountId,
        ),
        (state) => state.toJson(),
      );
    });
    router.post(agentRunApprovalRoute, (request) async {
      final failure = await _recheck(request);
      if (failure != null) return failure;
      final body = request.body;
      if (request.query.isNotEmpty ||
          body is! Map<String, Object?> ||
          body.length != 1 ||
          body['decision'] is! String) {
        return _invalid();
      }
      final decision = switch (body['decision']) {
        'once' => AgentApprovalResponse.once,
        'always' => AgentApprovalResponse.always,
        'deny' => AgentApprovalResponse.deny,
        _ => null,
      };
      if (decision == null) return _invalid();
      final id = _runId(request.pathParams['runId']);
      final approvalId = _runId(request.pathParams['approvalId']);
      return HostResponse.fromResult(
        await _runs.answerApproval(
          id: id,
          approvalId: approvalId,
          ownerId: request.principal!.accountId,
          decision: decision,
        ),
        (_) => {
          'runId': id,
          'approvalId': approvalId,
          'decision': decision.name,
        },
      );
    });
  }

  Future<HostResponse?> _recheck(HostRequest request) async {
    final current = await _authenticate(request);
    if (current == null ||
        current.accountId != request.principal?.accountId ||
        current.deviceId != request.principal?.deviceId) {
      return HostResponse.failure(
        const Failure(FailureCode.unauthenticated, 'Authentication required'),
      );
    }
    return null;
  }

  HostResponse _invalid() => HostResponse.failure(
    const Failure(FailureCode.invalidArgument, 'Invalid agent run input'),
  );

  String _runId(String? raw) {
    final id = raw == null ? '' : Uri.decodeComponent(raw);
    if (!RegExp(r'^[A-Za-z0-9_-]{1,128}$').hasMatch(id)) {
      throw const FormatException('Invalid agent run id');
    }
    return id;
  }

  /// Synchronous validation prevents an invalid cursor becoming a hidden async
  /// subscription error. Cancelling this stream only stops event delivery.
  Stream<AgentEventView> subscribe({
    required String id,
    required String ownerId,
    int after = 0,
  }) {
    _runId(id);
    if (after < 0) throw ArgumentError('Invalid agent event cursor');
    if (_closing) return const Stream.empty();
    return _subscribe(id, ownerId, after);
  }

  Stream<AgentEventView> _subscribe(
    String id,
    String ownerId,
    int initialCursor,
  ) {
    var cursor = initialCursor;
    var stopped = false;
    var pumping = false;
    var dirty = false;
    StreamSubscription<String>? signals;
    late StreamController<AgentEventView> controller;

    Future<void> pump() async {
      if (pumping || stopped) return;
      pumping = true;
      try {
        do {
          dirty = false;
          final batch = await _runs.events(
            id: id,
            ownerId: ownerId,
            after: cursor,
          );
          if (batch.isErr) throw StateError('Agent events unavailable');
          for (final event in batch.value) {
            if (stopped) return;
            if (event.seq <= cursor) continue;
            cursor = event.seq;
            controller.add(event);
          }
          if (batch.value.length >= 1000) {
            dirty = true;
            continue;
          }
          final state = await _runs.runState(id: id, ownerId: ownerId);
          if (state.isErr) throw StateError('Agent run unavailable');
          if (state.value.status == AgentRunStatus.completed ||
              state.value.status == AgentRunStatus.failed ||
              state.value.status == AgentRunStatus.cancelled) {
            stopped = true;
            unawaited(signals?.cancel() ?? Future<void>.value());
            await controller.close();
            return;
          }
        } while (dirty && !stopped);
      } catch (_) {
        if (!stopped) {
          stopped = true;
          controller.addError(StateError('Agent event stream unavailable'));
          await controller.close();
        }
      } finally {
        pumping = false;
        if (dirty && !stopped) unawaited(pump());
      }
    }

    controller = StreamController<AgentEventView>(
      onListen: () {
        signals = _runs.notifications
            .where((changedRun) => changedRun == id)
            .listen((_) {
              dirty = true;
              unawaited(pump());
            });
        unawaited(
          _closed.future.then((_) async {
            if (stopped) return;
            stopped = true;
            await signals?.cancel();
            await controller.close();
          }),
        );
        unawaited(pump());
      },
      onCancel: () async {
        stopped = true;
        await signals?.cancel();
      },
    );
    return controller.stream;
  }

  Future<void> handleSse(HttpRequest request) async {
    final response = request.response;
    StreamSubscription<AgentEventView>? subscription;
    Timer? heartbeat;
    Future<void> writes = Future<void>.value();
    try {
      if (_closing || !matchesSse(request.method, request.uri.path)) {
        await _reject(response, HttpStatus.notFound);
        return;
      }
      final match = _eventsPath.firstMatch(request.uri.path)!;
      final id = _runId(Uri.decodeComponent(match.group(1)!));
      final query = request.uri.queryParameters;
      final afterRaw = query['after'];
      final after = afterRaw == null ? 0 : int.tryParse(afterRaw);
      if ((query.isNotEmpty && (query.length != 1 || afterRaw == null)) ||
          after == null ||
          after < 0) {
        await _reject(response, HttpStatus.badRequest);
        return;
      }
      final headers = <String, String>{};
      request.headers.forEach(
        (name, values) => headers[name.toLowerCase()] = values.join(','),
      );
      final hostRequest = HostRequest(
        method: 'GET',
        path: request.uri.path,
        query: query,
        headers: headers,
      );
      final principal = await _authenticate(hostRequest);
      if (principal == null) {
        await _reject(response, HttpStatus.unauthorized);
        return;
      }
      final state = await _runs.runState(id: id, ownerId: principal.accountId);
      if (state.isErr) {
        await _reject(response, HttpStatus.notFound);
        return;
      }
      response.statusCode = HttpStatus.ok;
      response.headers.contentType = ContentType(
        'text',
        'event-stream',
        charset: 'utf-8',
      );
      response.headers.set('cache-control', 'no-store');
      response.headers.set('x-accel-buffering', 'no');
      response.bufferOutput = false;
      final done = Completer<void>();
      var transportClosed = false;
      void transportDone() {
        transportClosed = true;
        if (!done.isCompleted) done.complete();
      }

      // `IOSink.flush()` temporarily binds the sink to its internal stream, so
      // another `write()` before that future completes throws
      // `StreamSink is bound to a stream`. SSE events and heartbeats can arrive
      // while the previous flush is still pending, so every frame goes through
      // one serialized write/flush chain. A synchronous write/flush failure is
      // contained in this handler instead of escaping the stream listener and
      // killing the host process.
      void enqueueFrame(String frame) {
        if (transportClosed) return;
        writes = writes.then((_) async {
          if (transportClosed) return;
          try {
            response.write(frame);
            await response.flush();
          } catch (_) {
            transportDone();
          }
        });
      }

      unawaited(
        response.done.then<void>(
          (_) => transportDone(),
          onError: (_) => transportDone(),
        ),
      );
      subscription =
          subscribe(id: id, ownerId: principal.accountId, after: after).listen(
            (event) {
              enqueueFrame(
                'id: ${event.seq}\n'
                'event: ${event.type}\n'
                'data: ${jsonEncode(event.toJson())}\n\n',
              );
            },
            onError: (Object _) {
              if (!done.isCompleted) done.complete();
            },
            onDone: () {
              if (!done.isCompleted) done.complete();
            },
            cancelOnError: true,
          );
      heartbeat = Timer.periodic(const Duration(seconds: 15), (_) {
        enqueueFrame(': keepalive\n\n');
      });
      await Future.any<void>([response.done, done.future]);
    } on FormatException {
      await _reject(response, HttpStatus.badRequest);
    } catch (_) {
      // Once SSE headers are sent, only closing the transport is safe.
    } finally {
      heartbeat?.cancel();
      await subscription?.cancel();
      try {
        await writes;
      } catch (_) {}
      try {
        await response.close();
      } catch (_) {}
    }
  }

  Future<void> _reject(HttpResponse response, int status) async {
    try {
      response.statusCode = status;
      response.headers.contentType = ContentType.json;
      response.write(
        jsonEncode({
          'error': switch (status) {
            HttpStatus.unauthorized => 'unauthenticated',
            HttpStatus.notFound => 'not_found',
            HttpStatus.badRequest => 'invalid_argument',
            _ => 'unavailable',
          },
        }),
      );
      await response.close();
    } catch (_) {}
  }

  Future<void> close() async {
    if (_closing) return;
    _closing = true;
    if (!_closed.isCompleted) _closed.complete();
  }
}
