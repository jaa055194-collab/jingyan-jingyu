import 'dart:async';

import 'package:jingyu_core/jingyu_core.dart';
import 'package:jingyu_tool_adapter/jingyu_tool_adapter.dart';
import 'package:test/test.dart';

const _owner = 'owner-1';
const _ai = 'ai-1';
const _run = 'run-1';

ToolInvocation _writeInv({
  String callId = 'call-1',
  String text = 'hello',
  int generation = 1,
}) => ToolInvocation(
  ownerId: _owner,
  aiProfileId: _ai,
  runId: _run,
  generation: generation,
  callId: callId,
  toolName: sendMessageTool,
  arguments: {'conversationId': 'conversation-1', 'text': text},
);

ToolInvocation _readInv({String callId = 'read-1', int generation = 1}) =>
    ToolInvocation(
      ownerId: _owner,
      aiProfileId: _ai,
      runId: _run,
      generation: generation,
      callId: callId,
      toolName: readMessagesTool,
      arguments: {'conversationId': 'conversation-1', 'limit': 5},
    );

final class _StubHandler extends ToolHandler {
  _StubHandler({this.onExecute, this.onReconcile});

  Future<ToolHandlerResult> Function(ToolHandlerRequest request)? onExecute;
  Future<ToolReconcileResult> Function(ToolHandlerRequest request)? onReconcile;
  int executes = 0;
  int reconciles = 0;
  final List<ToolHandlerRequest> requests = [];

  @override
  Future<ToolHandlerResult> execute(ToolHandlerRequest request) {
    executes++;
    requests.add(request);
    final handler = onExecute;
    if (handler != null) return handler(request);
    return Future.value(
      const ToolHandlerResult.succeeded(output: {'ok': true}),
    );
  }

  @override
  Future<ToolReconcileResult> reconcile(ToolHandlerRequest request) {
    reconciles++;
    final handler = onReconcile;
    if (handler != null) return handler(request);
    return Future.value(const ToolReconcileResult.unknown());
  }
}

final class _CountingPolicy implements ToolAccessPolicy {
  _CountingPolicy(this.inner);

  final StaticToolAccessPolicy inner;
  int calls = 0;

  @override
  Future<ToolAccessGrant> authorize(ToolAccessRequest request) {
    calls++;
    return inner.authorize(request);
  }
}

ToolAdapter _adapter({
  ToolAccessPolicy? policy,
  ToolCallLedger? ledger,
  Clock? clock,
  Duration? dispatchTimeout,
  int eventCapacity = 256,
  Map<String, _StubHandler>? handlers,
}) {
  final adapter = ToolAdapter(
    policy: policy ?? StaticToolAccessPolicy(),
    ledger: ledger,
    clock: clock ?? FakeClock(DateTime.utc(2026, 12, 18, 10)),
    dispatchTimeout: dispatchTimeout,
    eventCapacity: eventCapacity,
  );
  for (final name in [
    sendMessageTool,
    readMessagesTool,
    listConversationsTool,
    createDocumentTool,
  ]) {
    adapter.register(
      jingyuToolDefinition(name)!,
      handlers?[name] ?? _StubHandler(),
    );
  }
  return adapter;
}

Future<ToolCallReceipt> _approve(
  ToolAdapter adapter,
  ToolInvocation invocation, {
  ToolApprovalDecision decision = ToolApprovalDecision.once,
}) async {
  final pending = await adapter.begin(invocation);
  expect(pending.status, ToolCallStatus.awaitingApproval);
  expect(pending.approvalId, isNotNull);
  final decided = adapter.decideApproval(
    pending.approvalId!,
    actorId: invocation.ownerId,
    decision: decision,
  );
  expect(decided.status, ToolCallStatus.approved);
  return decided;
}

Matcher _throwsCode(String code) => throwsA(
  isA<ToolAdapterException>().having((error) => error.code, 'code', code),
);

void main() {
  group('registration and shared manifest', () {
    test(
      'registers the 17+1 manifest once and rejects a second registration',
      () async {
        final handlers = <String, _StubHandler>{};
        final adapter = ToolAdapter(policy: StaticToolAccessPolicy());
        adapter.registerManifest(
          jingyuAgentToolManifest(),
          (definition) => handlers[definition.name] = _StubHandler(),
        );
        expect(adapter.registeredToolNames, jingyuAllToolNames);
        expect(adapter.registeredToolNames, hasLength(18));

        final duplicate = _StubHandler();
        expect(
          () => adapter.register(
            jingyuToolDefinition(sendMessageTool)!,
            duplicate,
          ),
          _throwsCode(ToolAdapterErrorCode.toolAlreadyRegistered),
        );
        expect(adapter.registeredToolNames, hasLength(18));

        // The first handler stays authoritative; the rejected one never runs.
        final receipt = await adapter.dispatch(
          ToolInvocation(
            ownerId: _owner,
            aiProfileId: _ai,
            runId: _run,
            generation: 1,
            callId: 'call-1',
            toolName: listConversationsTool,
            arguments: const {},
          ),
        );
        expect(receipt.status, ToolCallStatus.succeeded);
        expect(handlers[listConversationsTool]!.executes, 1);
        expect(duplicate.executes, 0);
      },
    );

    test(
      'registerManifest is all-or-nothing when a name already exists',
      () async {
        final adapter = ToolAdapter(policy: StaticToolAccessPolicy());
        final first = _StubHandler();
        adapter.register(jingyuToolDefinition(sendMessageTool)!, first);
        expect(
          () => adapter.registerManifest(
            jingyuAgentToolManifest(),
            (_) => _StubHandler(),
          ),
          _throwsCode(ToolAdapterErrorCode.toolAlreadyRegistered),
        );
        expect(adapter.registeredToolNames, [sendMessageTool]);
        expect(first.executes, 0);
      },
    );

    test(
      'unknown tools and invalid arguments fail before policy or handler',
      () async {
        final policy = _CountingPolicy(StaticToolAccessPolicy());
        final handlers = <String, _StubHandler>{};
        final adapter = _adapter(policy: policy, handlers: handlers);
        final unknown = ToolInvocation(
          ownerId: _owner,
          aiProfileId: _ai,
          runId: _run,
          generation: 1,
          callId: 'call-1',
          toolName: 'not_a_tool',
          arguments: const {},
        );
        await expectLater(
          adapter.begin(unknown),
          _throwsCode(ToolAdapterErrorCode.unknownTool),
        );
        final invalid = ToolInvocation(
          ownerId: _owner,
          aiProfileId: _ai,
          runId: _run,
          generation: 1,
          callId: 'call-2',
          toolName: sendMessageTool,
          arguments: const {'conversationId': 'conversation-1'},
        );
        await expectLater(
          adapter.begin(invalid),
          _throwsCode(ToolAdapterErrorCode.invalidArguments),
        );
        expect(policy.calls, 0);
        expect(
          handlers.values.every((handler) => handler.executes == 0),
          isTrue,
        );
        await expectLater(
          adapter.begin(
            ToolInvocation(
              ownerId: '',
              aiProfileId: _ai,
              runId: _run,
              generation: 1,
              callId: 'call-3',
              toolName: sendMessageTool,
              arguments: const {},
            ),
          ),
          _throwsCode(ToolAdapterErrorCode.invalidInvocation),
        );
      },
    );
  });

  group('approval and reauthorization', () {
    test(
      'a write waits for its owner, approves exactly once and executes once',
      () async {
        final handler = _StubHandler();
        final adapter = _adapter(handlers: {sendMessageTool: handler});
        final invocation = _writeInv();
        final pending = await adapter.begin(invocation);
        expect(pending.status, ToolCallStatus.awaitingApproval);
        expect(pending.claimCount, 0);
        expect(adapter.pendingApprovals(ownerId: _owner), hasLength(1));
        expect(adapter.pendingApprovals(ownerId: 'someone-else'), isEmpty);
        expect(handler.executes, 0);

        // Re-reading the same pending call is idempotent.
        final again = await adapter.begin(invocation);
        expect(again.approvalId, pending.approvalId);
        expect(adapter.pendingApprovals(), hasLength(1));

        final approvalId = pending.approvalId!;
        expect(
          () => adapter.decideApproval(
            approvalId,
            actorId: 'owner-2',
            decision: ToolApprovalDecision.once,
          ),
          _throwsCode(ToolAdapterErrorCode.approvalActorMismatch),
        );
        final approved = adapter.decideApproval(
          approvalId,
          actorId: _owner,
          decision: ToolApprovalDecision.once,
          generation: 1,
          authorizationRevision: 1,
        );
        expect(approved.status, ToolCallStatus.approved);
        expect(approved.approvalStatus, ToolApprovalStatus.approvedOnce);
        expect(approved.claimCount, 0);

        // Repeating the same decision is an idempotent read, not a new event.
        final repeated = adapter.decideApproval(
          approvalId,
          actorId: _owner,
          decision: ToolApprovalDecision.once,
        );
        expect(repeated.status, ToolCallStatus.approved);
        expect(
          () => adapter.decideApproval(
            approvalId,
            actorId: _owner,
            decision: ToolApprovalDecision.deny,
          ),
          _throwsCode(ToolAdapterErrorCode.approvalAlreadyResolved),
        );
        expect(
          () => adapter.decideApproval(
            'missing-approval',
            actorId: _owner,
            decision: ToolApprovalDecision.once,
          ),
          _throwsCode(ToolAdapterErrorCode.approvalNotFound),
        );

        final done = await adapter.dispatch(invocation);
        expect(done.status, ToolCallStatus.succeeded);
        expect(done.claimCount, 1);
        expect(done.receiptId, contains('claim:'));
        expect(handler.executes, 1);
        expect(handler.requests.single.invocation.arguments['text'], 'hello');

        // Replaying the same call never executes again.
        final replay = await adapter.dispatch(invocation);
        expect(replay.status, ToolCallStatus.succeeded);
        expect(replay.claimCount, 1);
        expect(handler.executes, 1);

        final events = adapter.readEvents(afterSeq: 0, limit: 100).events;
        expect(
          events.where((event) => event.type == ToolEventType.approvalResolved),
          hasLength(1),
        );
        expect(
          events.where((event) => event.type == ToolEventType.callClaimed),
          hasLength(1),
        );
        expect(
          events.where((event) => event.type == ToolEventType.callSucceeded),
          hasLength(1),
        );
        for (final event in events) {
          expect(event.toJson().toString(), isNot(contains('hello')));
        }
      },
    );

    test(
      'changed arguments on a pending call invalidate the old approval',
      () async {
        final handler = _StubHandler();
        final adapter = _adapter(handlers: {sendMessageTool: handler});
        final first = await adapter.begin(
          _writeInv(callId: 'call-1', text: 'first'),
        );
        expect(first.status, ToolCallStatus.awaitingApproval);
        final oldApproval = first.approvalId!;

        final changed = await adapter.begin(
          _writeInv(callId: 'call-1', text: 'second'),
        );
        expect(changed.status, ToolCallStatus.awaitingApproval);
        expect(changed.approvalId, isNot(oldApproval));
        expect(changed.argumentsDigest, isNot(first.argumentsDigest));
        expect(changed.attempt, 2);
        expect(
          adapter.approval(oldApproval)!.status,
          ToolApprovalStatus.cancelled,
        );
        expect(
          () => adapter.decideApproval(
            oldApproval,
            actorId: _owner,
            decision: ToolApprovalDecision.once,
          ),
          _throwsCode(ToolAdapterErrorCode.approvalStale),
        );

        // Dispatch before the new consent only reports the wait, never executes.
        final waiting = await adapter.dispatch(
          _writeInv(callId: 'call-1', text: 'second'),
        );
        expect(waiting.status, ToolCallStatus.awaitingApproval);
        expect(handler.executes, 0);

        adapter.decideApproval(
          changed.approvalId!,
          actorId: _owner,
          decision: ToolApprovalDecision.once,
        );
        final done = await adapter.dispatch(
          _writeInv(callId: 'call-1', text: 'second'),
        );
        expect(done.status, ToolCallStatus.succeeded);
        expect(handler.executes, 1);
        expect(handler.requests.single.invocation.arguments['text'], 'second');
      },
    );

    test('changed arguments after consent require a new approval', () async {
      final handler = _StubHandler();
      final adapter = _adapter(handlers: {sendMessageTool: handler});
      final approved = await _approve(
        adapter,
        _writeInv(callId: 'call-1', text: 'first'),
      );
      final oldApproval = approved.approvalId!;

      final changed = await adapter.begin(
        _writeInv(callId: 'call-1', text: 'second'),
      );
      expect(changed.status, ToolCallStatus.awaitingApproval);
      expect(changed.approvalId, isNot(oldApproval));
      expect(
        () => adapter.decideApproval(
          oldApproval,
          actorId: _owner,
          decision: ToolApprovalDecision.once,
        ),
        _throwsCode(ToolAdapterErrorCode.approvalStale),
      );
      final waiting = await adapter.dispatch(
        _writeInv(callId: 'call-1', text: 'second'),
      );
      expect(waiting.status, ToolCallStatus.awaitingApproval);
      expect(handler.executes, 0);

      adapter.decideApproval(
        changed.approvalId!,
        actorId: _owner,
        decision: ToolApprovalDecision.once,
      );
      final done = await adapter.dispatch(
        _writeInv(callId: 'call-1', text: 'second'),
      );
      expect(done.status, ToolCallStatus.succeeded);
      expect(handler.executes, 1);
      expect(handler.requests.single.invocation.arguments['text'], 'second');
    });

    test(
      'a newer authorization revision invalidates consent before claim',
      () async {
        final policy = _CountingPolicy(StaticToolAccessPolicy());
        final handler = _StubHandler();
        final adapter = _adapter(
          policy: policy,
          handlers: {sendMessageTool: handler},
        );
        final invocation = _writeInv(callId: 'call-1');
        final pending = await adapter.begin(invocation);
        final oldApproval = pending.approvalId!;
        adapter.decideApproval(
          oldApproval,
          actorId: _owner,
          decision: ToolApprovalDecision.once,
        );

        policy.inner.bumpRevision();
        final result = await adapter.dispatch(invocation);
        expect(result.status, ToolCallStatus.awaitingApproval);
        expect(result.authorizationRevision, 2);
        expect(result.approvalId, isNot(oldApproval));
        expect(result.attempt, 2);
        expect(handler.executes, 0);
        expect(policy.calls, greaterThanOrEqualTo(2));
        expect(
          () => adapter.decideApproval(
            oldApproval,
            actorId: _owner,
            decision: ToolApprovalDecision.once,
          ),
          _throwsCode(ToolAdapterErrorCode.approvalStale),
        );
        expect(
          () => adapter.decideApproval(
            result.approvalId!,
            actorId: _owner,
            decision: ToolApprovalDecision.once,
            authorizationRevision: 1,
          ),
          _throwsCode(ToolAdapterErrorCode.approvalRevisionMismatch),
        );

        adapter.decideApproval(
          result.approvalId!,
          actorId: _owner,
          decision: ToolApprovalDecision.once,
          authorizationRevision: 2,
        );
        final done = await adapter.dispatch(invocation);
        expect(done.status, ToolCallStatus.succeeded);
        expect(handler.executes, 1);
      },
    );

    test(
      'revocation after consent blocks claim and is terminal for that call',
      () async {
        final policy = _CountingPolicy(StaticToolAccessPolicy());
        final handler = _StubHandler();
        final adapter = _adapter(
          policy: policy,
          handlers: {sendMessageTool: handler},
        );
        final invocation = _writeInv();
        await _approve(adapter, invocation);
        policy.inner.denyTool(sendMessageTool);

        final revoked = await adapter.dispatch(invocation);
        expect(revoked.status, ToolCallStatus.revoked);
        expect(revoked.errorCode, 'policy_denied');
        expect(handler.executes, 0);
        expect(
          (await adapter.begin(invocation)).status,
          ToolCallStatus.revoked,
        );
        expect(
          (await adapter.dispatch(invocation)).status,
          ToolCallStatus.revoked,
        );
        expect(handler.executes, 0);
      },
    );

    test(
      'a newer generation must obtain fresh consent for an unclaimed call',
      () async {
        final adapter = _adapter();
        final pending = await adapter.begin(_writeInv(generation: 1));
        final newGeneration = await adapter.begin(_writeInv(generation: 2));
        expect(newGeneration.status, ToolCallStatus.awaitingApproval);
        expect(newGeneration.generation, 2);
        expect(newGeneration.approvalId, isNot(pending.approvalId));
        expect(
          () => adapter.decideApproval(
            pending.approvalId!,
            actorId: _owner,
            decision: ToolApprovalDecision.once,
          ),
          _throwsCode(ToolAdapterErrorCode.approvalStale),
        );
      },
    );

    test(
      'pending approval expires at its TTL and cannot be approved late',
      () async {
        final clock = FakeClock(DateTime.utc(2026, 12, 18, 10));
        final adapter = _adapter(clock: clock);
        final pending = await adapter.begin(_writeInv());
        clock.advance(const Duration(minutes: 2));
        expect(
          () => adapter.decideApproval(
            pending.approvalId!,
            actorId: _owner,
            decision: ToolApprovalDecision.once,
          ),
          _throwsCode(ToolAdapterErrorCode.approvalExpired),
        );
        final receipt = adapter.query(_writeInv())!;
        expect(receipt.status, ToolCallStatus.expired);
        expect(receipt.errorCode, 'approval_expired');
        expect(adapter.pendingApprovals(), isEmpty);
        expect(
          (await adapter.dispatch(_writeInv())).status,
          ToolCallStatus.expired,
        );
      },
    );

    test(
      'always is a narrow session grant: same args and revision only',
      () async {
        final policy = _CountingPolicy(StaticToolAccessPolicy());
        final handler = _StubHandler();
        final adapter = _adapter(
          policy: policy,
          handlers: {sendMessageTool: handler},
        );
        final first = _writeInv(callId: 'call-1', text: 'same');
        await _approve(adapter, first, decision: ToolApprovalDecision.always);
        expect(
          (await adapter.dispatch(first)).status,
          ToolCallStatus.succeeded,
        );
        expect(handler.executes, 1);

        final second = _writeInv(callId: 'call-2', text: 'same');
        final reused = await adapter.begin(second);
        expect(reused.status, ToolCallStatus.approved);
        expect(reused.approvalId, isNull);
        expect(reused.approvalStatus, ToolApprovalStatus.approvedAlways);
        expect(adapter.pendingApprovals(), isEmpty);
        expect(
          (await adapter.dispatch(second)).status,
          ToolCallStatus.succeeded,
        );
        expect(handler.executes, 2);

        // Different arguments never inherit the grant.
        final different = _writeInv(callId: 'call-3', text: 'different');
        final waiting = await adapter.begin(different);
        expect(waiting.status, ToolCallStatus.awaitingApproval);
        expect(handler.executes, 2);

        // A newer authorization revision never inherits the grant either.
        policy.inner.bumpRevision();
        final afterRevision = await adapter.begin(
          _writeInv(callId: 'call-4', text: 'same'),
        );
        expect(afterRevision.status, ToolCallStatus.awaitingApproval);
        expect(afterRevision.authorizationRevision, 2);
      },
    );

    test('once does not carry over to another call id', () async {
      final handler = _StubHandler();
      final adapter = _adapter(handlers: {sendMessageTool: handler});
      final first = _writeInv(callId: 'call-1', text: 'same');
      await _approve(adapter, first);
      expect((await adapter.dispatch(first)).status, ToolCallStatus.succeeded);
      final second = await adapter.begin(
        _writeInv(callId: 'call-2', text: 'same'),
      );
      expect(second.status, ToolCallStatus.awaitingApproval);
    });
  });

  group('exactly-once claim and receipts', () {
    test('concurrent dispatch of one logical call executes once', () async {
      final gate = Completer<ToolHandlerResult>();
      final handler = _StubHandler(onExecute: (_) => gate.future);
      final adapter = _adapter(handlers: {readMessagesTool: handler});
      final invocation = _readInv();
      final first = adapter.dispatch(invocation);
      final second = adapter.dispatch(invocation);
      await Future<void>.delayed(Duration.zero);
      expect(handler.executes, 1);
      expect(adapter.query(invocation)!.status, ToolCallStatus.claimed);
      expect(adapter.query(invocation)!.claimCount, 1);

      gate.complete(
        const ToolHandlerResult.succeeded(output: {'messages': []}),
      );
      final results = await Future.wait([first, second]);
      expect(handler.executes, 1);
      expect(
        results.map((receipt) => receipt.status),
        everyElement(anyOf(ToolCallStatus.claimed, ToolCallStatus.succeeded)),
      );
      expect(
        results.any((receipt) => receipt.status == ToolCallStatus.succeeded),
        isTrue,
      );
      final receipt = adapter.query(invocation)!;
      expect(receipt.status, ToolCallStatus.succeeded);
      expect(receipt.claimCount, 1);
      expect(adapter.query(invocation)!.callKey, invocation.logicalKey);
      expect(
        adapter.receiptsForRun(ownerId: _owner, aiProfileId: _ai, runId: _run),
        hasLength(1),
      );
    });

    test('reusing a claimed call id with other arguments conflicts', () async {
      final handler = _StubHandler();
      final adapter = _adapter(handlers: {sendMessageTool: handler});
      final invocation = _writeInv(callId: 'call-1', text: 'first');
      await _approve(adapter, invocation);
      expect(
        (await adapter.dispatch(invocation)).status,
        ToolCallStatus.succeeded,
      );
      await expectLater(
        adapter.begin(_writeInv(callId: 'call-1', text: 'second')),
        _throwsCode(ToolAdapterErrorCode.callConflict),
      );
      await expectLater(
        adapter.dispatch(_writeInv(callId: 'call-1', text: 'second')),
        _throwsCode(ToolAdapterErrorCode.callConflict),
      );
      expect(handler.executes, 1);
      expect(
        adapter.query(invocation)!.argumentsDigest,
        invocation.argumentsDigest,
      );
    });

    test('a different call id runs independently', () async {
      final handler = _StubHandler();
      final adapter = _adapter(handlers: {sendMessageTool: handler});
      await _approve(adapter, _writeInv(callId: 'call-1'));
      await _approve(adapter, _writeInv(callId: 'call-2'));
      expect(
        (await adapter.dispatch(_writeInv(callId: 'call-1'))).status,
        ToolCallStatus.succeeded,
      );
      expect(
        (await adapter.dispatch(_writeInv(callId: 'call-2'))).status,
        ToolCallStatus.succeeded,
      );
      expect(handler.executes, 2);
    });
  });

  group('unknown results and reconciliation', () {
    test(
      'a thrown write stays unknown and only reconcile may resolve it',
      () async {
        final handler = _StubHandler(
          onExecute: (_) async => throw StateError('network cut'),
        );
        final adapter = _adapter(handlers: {sendMessageTool: handler});
        final invocation = _writeInv();
        await _approve(adapter, invocation);
        final unknown = await adapter.dispatch(invocation);
        expect(unknown.status, ToolCallStatus.unknown);
        expect(unknown.errorCode, 'result_unknown');
        expect(unknown.needsReconciliation, isTrue);
        expect(handler.executes, 1);
        expect(handler.reconciles, 0);

        // Dispatch never retries an unknown side effect in place.
        final replay = await adapter.dispatch(invocation);
        expect(replay.status, ToolCallStatus.unknown);
        expect(handler.executes, 1);

        // An inconclusive lookup keeps it unknown.
        final inconclusive = await adapter.reconcile(invocation);
        expect(inconclusive.status, ToolCallStatus.unknown);
        expect(handler.reconciles, 1);
        expect(handler.executes, 1);

        handler.onReconcile = (_) async => const ToolReconcileResult.succeeded(
          output: {'artifactId': 'artifact-1'},
          receiptId: 'receipt-1',
        );
        final reconciled = await adapter.reconcile(invocation);
        expect(reconciled.status, ToolCallStatus.succeeded);
        expect(reconciled.result, {'artifactId': 'artifact-1'});
        expect(reconciled.receiptId, 'receipt-1');
        expect(reconciled.claimCount, 1);
        expect(handler.reconciles, 2);
        expect(handler.executes, 1);

        // Idempotent terminal reads and reconcile calls do no extra work.
        expect(
          (await adapter.dispatch(invocation)).status,
          ToolCallStatus.succeeded,
        );
        expect(
          (await adapter.reconcile(invocation)).status,
          ToolCallStatus.succeeded,
        );
        expect(handler.executes, 1);
        expect(handler.reconciles, 2);
      },
    );

    test(
      'a timeout becomes unknown and late completion cannot overwrite reconcile',
      () async {
        final gate = Completer<ToolHandlerResult>();
        final handler = _StubHandler(
          onExecute: (_) => gate.future,
          onReconcile: (_) async => const ToolReconcileResult.notApplied(),
        );
        final adapter = _adapter(
          handlers: {sendMessageTool: handler},
          dispatchTimeout: const Duration(milliseconds: 10),
        );
        final invocation = _writeInv();
        await _approve(adapter, invocation);
        final unknown = await adapter.dispatch(invocation);
        expect(unknown.status, ToolCallStatus.unknown);
        expect(unknown.errorCode, 'timeout');
        expect(handler.executes, 1);

        final reconciled = await adapter.reconcile(invocation);
        expect(reconciled.status, ToolCallStatus.failed);
        expect(reconciled.errorCode, 'not_applied');
        expect(reconciled.result, {'notApplied': true});

        gate.complete(
          const ToolHandlerResult.succeeded(output: {'late': true}),
        );
        await Future<void>.delayed(const Duration(milliseconds: 5));
        final receipt = adapter.query(invocation)!;
        expect(receipt.status, ToolCallStatus.failed);
        expect(receipt.errorCode, 'not_applied');
        expect(handler.executes, 1);
      },
    );

    test('a read-only failure is a definite failure, not unknown', () async {
      final handler = _StubHandler(
        onExecute: (_) async => throw StateError('bad query'),
      );
      final adapter = _adapter(handlers: {readMessagesTool: handler});
      final invocation = _readInv();
      final failed = await adapter.dispatch(invocation);
      expect(failed.status, ToolCallStatus.failed);
      expect(failed.errorCode, 'tool_error');
      final reconciled = await adapter.reconcile(invocation);
      expect(reconciled.status, ToolCallStatus.failed);
      expect(handler.executes, 1);
      expect(handler.reconciles, 0);
    });

    test(
      'reconcile checks generation and arguments against the record',
      () async {
        final handler = _StubHandler(
          onExecute: (_) async => throw StateError('cut'),
        );
        final adapter = _adapter(handlers: {sendMessageTool: handler});
        final invocation = _writeInv();
        await _approve(adapter, invocation);
        await adapter.dispatch(invocation);
        await expectLater(
          adapter.reconcile(_writeInv(generation: 2)),
          _throwsCode(ToolAdapterErrorCode.staleGeneration),
        );
        await expectLater(
          adapter.reconcile(_writeInv(text: 'other')),
          _throwsCode(ToolAdapterErrorCode.callConflict),
        );
      },
    );
  });

  group('budget', () {
    test(
      'a call budget blocks a second call, never double charges a replay',
      () async {
        final handler = _StubHandler();
        final adapter = _adapter(handlers: {readMessagesTool: handler});
        final budget = ToolBudget(maxCalls: 1, maxCost: 1);
        adapter.setBudget(
          ownerId: _owner,
          aiProfileId: _ai,
          runId: _run,
          budget: budget,
        );
        final first = _readInv(callId: 'read-1');
        expect(
          (await adapter.dispatch(first)).status,
          ToolCallStatus.succeeded,
        );
        expect(budget.usedCalls, 1);
        expect(budget.usedCost, 1);

        final second = _readInv(callId: 'read-2');
        final exhausted = await adapter.dispatch(second);
        expect(exhausted.status, ToolCallStatus.budgetExhausted);
        expect(exhausted.errorCode, 'budget_exhausted');
        expect(handler.executes, 1);
        expect(budget.usedCalls, 1);

        expect(
          (await adapter.dispatch(first)).status,
          ToolCallStatus.succeeded,
        );
        expect(
          (await adapter.begin(second)).status,
          ToolCallStatus.budgetExhausted,
        );
        expect(budget.usedCalls, 1);
        expect(budget.usedCost, 1);
      },
    );

    test('a denied approval consumes no budget', () async {
      final handler = _StubHandler();
      final adapter = _adapter(
        handlers: {sendMessageTool: handler, readMessagesTool: handler},
      );
      final budget = ToolBudget(maxCalls: 1);
      adapter.setBudget(
        ownerId: _owner,
        aiProfileId: _ai,
        runId: _run,
        budget: budget,
      );
      final write = _writeInv();
      final pending = await adapter.begin(write);
      adapter.decideApproval(
        pending.approvalId!,
        actorId: _owner,
        decision: ToolApprovalDecision.deny,
      );
      expect(adapter.query(write)!.status, ToolCallStatus.denied);
      expect(budget.usedCalls, 0);

      expect(
        (await adapter.dispatch(_readInv(callId: 'read-1'))).status,
        ToolCallStatus.succeeded,
      );
      expect(budget.usedCalls, 1);
      expect(handler.executes, 1);
    });

    test(
      'two calls racing for the last budget unit yield one execution',
      () async {
        final gate = Completer<ToolHandlerResult>();
        final handler = _StubHandler(onExecute: (_) => gate.future);
        final adapter = _adapter(handlers: {readMessagesTool: handler});
        final budget = ToolBudget(maxCalls: 1);
        adapter.setBudget(
          ownerId: _owner,
          aiProfileId: _ai,
          runId: _run,
          budget: budget,
        );
        final first = adapter.dispatch(_readInv(callId: 'read-1'));
        final second = adapter.dispatch(_readInv(callId: 'read-2'));
        await Future<void>.delayed(Duration.zero);
        gate.complete(
          const ToolHandlerResult.succeeded(output: {'messages': []}),
        );
        final results = await Future.wait([first, second]);
        expect(handler.executes, 1);
        expect(budget.usedCalls, 1);
        expect(
          results.where(
            (receipt) => receipt.status == ToolCallStatus.succeeded,
          ),
          hasLength(1),
        );
        expect(
          results.where(
            (receipt) => receipt.status == ToolCallStatus.budgetExhausted,
          ),
          hasLength(1),
        );
      },
    );
  });

  group('close and exactly-once approval resolution', () {
    test(
      'close cancels a pending approval once and rejects late decisions',
      () async {
        final handler = _StubHandler();
        final adapter = _adapter(handlers: {sendMessageTool: handler});
        final invocation = _writeInv();
        final pending = await adapter.begin(invocation);
        final approvalId = pending.approvalId!;

        adapter.close();
        adapter.close(); // idempotent
        expect(adapter.isClosed, isTrue);
        expect(adapter.query(invocation)!.status, ToolCallStatus.cancelled);
        expect(adapter.query(invocation)!.errorCode, 'adapter_closed');
        expect(
          adapter.approval(approvalId)!.status,
          ToolApprovalStatus.cancelled,
        );
        expect(adapter.pendingApprovals(), isEmpty);
        expect(
          () => adapter.decideApproval(
            approvalId,
            actorId: _owner,
            decision: ToolApprovalDecision.once,
          ),
          _throwsCode(ToolAdapterErrorCode.adapterClosed),
        );
        await expectLater(
          adapter.dispatch(invocation),
          _throwsCode(ToolAdapterErrorCode.adapterClosed),
        );
        await expectLater(
          adapter.begin(invocation),
          _throwsCode(ToolAdapterErrorCode.adapterClosed),
        );
        expect(handler.executes, 0);

        final events = adapter.readEvents(afterSeq: 0, limit: 100).events;
        expect(
          events.where(
            (event) =>
                event.type == ToolEventType.approvalResolved &&
                event.approvalId == approvalId,
          ),
          hasLength(1),
        );
        expect(
          events.where((event) => event.type == ToolEventType.callCancelled),
          hasLength(1),
        );
      },
    );

    test(
      'approval that wins before close remains one resolution, execution stops',
      () async {
        final handler = _StubHandler();
        final adapter = _adapter(handlers: {sendMessageTool: handler});
        final invocation = _writeInv();
        final pending = await adapter.begin(invocation);
        final approvalId = pending.approvalId!;
        adapter.decideApproval(
          approvalId,
          actorId: _owner,
          decision: ToolApprovalDecision.once,
        );
        adapter.close();
        final receipt = adapter.query(invocation)!;
        expect(receipt.status, ToolCallStatus.cancelled);
        expect(receipt.errorCode, 'adapter_closed');
        expect(receipt.approvalStatus, ToolApprovalStatus.approvedOnce);
        expect(handler.executes, 0);

        final events = adapter.readEvents(afterSeq: 0, limit: 100).events;
        final resolutions = events
            .where(
              (event) =>
                  event.type == ToolEventType.approvalResolved &&
                  event.approvalId == approvalId,
            )
            .toList();
        expect(resolutions, hasLength(1));
        expect(
          resolutions.single.approvalStatus,
          ToolApprovalStatus.approvedOnce,
        );
        expect(
          events.where((event) => event.type == ToolEventType.callCancelled),
          hasLength(1),
        );
      },
    );

    test(
      'many pending approvals are each resolved exactly once on close',
      () async {
        final adapter = _adapter();
        final invocations = [
          for (var index = 0; index < 5; index++)
            _writeInv(callId: 'call-$index', text: 'msg-$index'),
        ];
        final approvals = <String>[];
        for (final invocation in invocations) {
          final pending = await adapter.begin(invocation);
          approvals.add(pending.approvalId!);
        }
        // Two decisions win before close, three remain pending.
        adapter.decideApproval(
          approvals[0],
          actorId: _owner,
          decision: ToolApprovalDecision.once,
        );
        adapter.decideApproval(
          approvals[1],
          actorId: _owner,
          decision: ToolApprovalDecision.always,
        );
        adapter.close();

        for (final invocation in invocations) {
          expect(adapter.query(invocation)!.status, ToolCallStatus.cancelled);
        }
        final events = adapter.readEvents(afterSeq: 0, limit: 200).events;
        for (final approvalId in approvals) {
          final resolutions = events
              .where(
                (event) =>
                    event.type == ToolEventType.approvalResolved &&
                    event.approvalId == approvalId,
              )
              .toList();
          expect(resolutions, hasLength(1), reason: approvalId);
        }
        expect(
          events
              .where(
                (event) =>
                    event.type == ToolEventType.approvalResolved &&
                    event.approvalStatus == ToolApprovalStatus.approvedOnce,
              )
              .length,
          1,
        );
        expect(
          events
              .where(
                (event) =>
                    event.type == ToolEventType.approvalResolved &&
                    event.approvalStatus == ToolApprovalStatus.approvedAlways,
              )
              .length,
          1,
        );
        expect(
          events
              .where(
                (event) =>
                    event.type == ToolEventType.approvalResolved &&
                    event.approvalStatus == ToolApprovalStatus.cancelled,
              )
              .length,
          3,
        );
        expect(
          events.where((event) => event.type == ToolEventType.callCancelled),
          hasLength(5),
        );
      },
    );

    test(
      'a handler already claimed finishes after close, never twice',
      () async {
        final gate = Completer<ToolHandlerResult>();
        final handler = _StubHandler(onExecute: (_) => gate.future);
        final adapter = _adapter(handlers: {sendMessageTool: handler});
        final invocation = _writeInv();
        await _approve(adapter, invocation);
        final running = adapter.dispatch(invocation);
        await Future<void>.delayed(Duration.zero);
        expect(adapter.query(invocation)!.status, ToolCallStatus.claimed);

        adapter.close();
        expect(adapter.query(invocation)!.status, ToolCallStatus.claimed);
        gate.complete(
          const ToolHandlerResult.succeeded(
            output: {'messageId': 'message-1'},
            receiptId: 'receipt-1',
          ),
        );
        final done = await running;
        expect(done.status, ToolCallStatus.succeeded);
        expect(done.receiptId, 'receipt-1');
        expect(adapter.query(invocation)!.status, ToolCallStatus.succeeded);
        expect(handler.executes, 1);
        adapter.close();
        expect(adapter.query(invocation)!.status, ToolCallStatus.succeeded);
      },
    );
  });

  group('restart recovery and terminal query', () {
    test(
      'pending approvals and approved calls fail closed after restart',
      () async {
        final ledger = InMemoryToolCallLedger();
        final first = _adapter(ledger: ledger);
        final pendingInvocation = _writeInv(callId: 'pending');
        final pending = await first.begin(pendingInvocation);
        final approvedInvocation = _writeInv(callId: 'approved');
        await _approve(first, approvedInvocation);

        final second = _adapter(ledger: ledger);
        final pendingReceipt = second.query(pendingInvocation)!;
        expect(pendingReceipt.status, ToolCallStatus.expired);
        expect(pendingReceipt.errorCode, 'restart_expired');
        expect(pendingReceipt.approvalId, isNull);
        expect(second.pendingApprovals(), isEmpty);
        expect(
          () => second.decideApproval(
            pending.approvalId!,
            actorId: _owner,
            decision: ToolApprovalDecision.once,
          ),
          _throwsCode(ToolAdapterErrorCode.approvalNotFound),
        );
        expect(
          second.query(approvedInvocation)!.status,
          ToolCallStatus.expired,
        );
        expect(
          (await second.begin(pendingInvocation)).status,
          ToolCallStatus.expired,
        );
        expect(
          (await second.begin(approvedInvocation)).status,
          ToolCallStatus.expired,
        );
      },
    );

    test(
      'an unknown call survives restart and reconciles through the new handler',
      () async {
        final ledger = InMemoryToolCallLedger();
        final broken = _StubHandler(
          onExecute: (_) async => throw StateError('connection reset'),
        );
        final first = _adapter(
          ledger: ledger,
          handlers: {sendMessageTool: broken},
        );
        final invocation = _writeInv();
        await _approve(first, invocation);
        expect(
          (await first.dispatch(invocation)).status,
          ToolCallStatus.unknown,
        );

        final recovered = _StubHandler(
          onReconcile: (_) async => const ToolReconcileResult.succeeded(
            output: {'messageId': 'message-7'},
            receiptId: 'receipt-7',
          ),
        );
        final second = _adapter(
          ledger: ledger,
          handlers: {sendMessageTool: recovered},
        );
        expect(second.query(invocation)!.status, ToolCallStatus.unknown);
        expect(second.query(invocation)!.needsReconciliation, isTrue);
        expect(
          (await second.dispatch(invocation)).status,
          ToolCallStatus.unknown,
        );
        expect(recovered.executes, 0);
        expect(recovered.reconciles, 0);

        final reconciled = await second.reconcile(invocation);
        expect(reconciled.status, ToolCallStatus.succeeded);
        expect(reconciled.result, {'messageId': 'message-7'});
        expect(reconciled.receiptId, 'receipt-7');
        expect(recovered.executes, 0);
        expect(recovered.reconciles, 1);
        expect(
          (await second.dispatch(invocation)).status,
          ToolCallStatus.succeeded,
        );
        expect(recovered.executes, 0);
      },
    );

    test(
      'an in-flight claim becomes unknown across restart and is never re-executed',
      () async {
        final ledger = InMemoryToolCallLedger();
        final gate = Completer<ToolHandlerResult>();
        final original = _StubHandler(onExecute: (_) => gate.future);
        final first = _adapter(
          ledger: ledger,
          handlers: {sendMessageTool: original},
        );
        final invocation = _writeInv();
        await _approve(first, invocation);
        final running = first.dispatch(invocation);
        await Future<void>.delayed(Duration.zero);
        expect(first.query(invocation)!.status, ToolCallStatus.claimed);

        final recovered = _StubHandler(
          onReconcile: (_) async => const ToolReconcileResult.succeeded(
            output: {'messageId': 'message-8'},
            receiptId: 'receipt-8',
          ),
        );
        final second = _adapter(
          ledger: ledger,
          handlers: {sendMessageTool: recovered},
        );
        expect(second.query(invocation)!.status, ToolCallStatus.unknown);
        expect(second.query(invocation)!.errorCode, 'restart_unknown');
        expect(recovered.executes, 0);

        final reconciled = await second.reconcile(invocation);
        expect(reconciled.status, ToolCallStatus.succeeded);
        expect(reconciled.receiptId, 'receipt-8');
        expect(recovered.executes, 0);

        gate.complete(
          const ToolHandlerResult.succeeded(output: {'late': true}),
        );
        final finished = await running;
        expect(finished.status, ToolCallStatus.succeeded);
        expect(first.query(invocation)!.receiptId, 'receipt-8');
        expect(original.executes, 1);
        expect(recovered.executes, 0);
      },
    );

    test(
      'terminal query works after events were evicted and after close',
      () async {
        final adapter = _adapter(eventCapacity: 2);
        final invocation = _readInv();
        final done = await adapter.dispatch(invocation);
        expect(done.status, ToolCallStatus.succeeded);
        expect(adapter.latestEventSeq, 3);
        expect(adapter.readEvents(afterSeq: 0).needsResync, isTrue);
        expect(adapter.query(invocation)!.status, ToolCallStatus.succeeded);
        expect(
          adapter
              .queryByCall(
                ownerId: _owner,
                aiProfileId: _ai,
                runId: _run,
                callId: invocation.callId,
              )!
              .status,
          ToolCallStatus.succeeded,
        );
        adapter.close();
        expect(adapter.query(invocation)!.status, ToolCallStatus.succeeded);
        expect(
          adapter.queryByCall(
            ownerId: _owner,
            aiProfileId: _ai,
            runId: _run,
            callId: 'missing',
          ),
          isNull,
        );
      },
    );
  });

  group('bounded events and slow consumers', () {
    test(
      'a slow subscription detaches without blocking and reconnects by resync',
      () async {
        final handler = _StubHandler();
        final adapter = _adapter(
          handlers: {readMessagesTool: handler},
          eventCapacity: 4,
        );
        final slow = adapter.subscribe(afterSeq: 0, maxPending: 2);
        final first = _readInv(callId: 'read-1');
        expect(
          (await adapter.dispatch(first)).status,
          ToolCallStatus.succeeded,
        );
        expect(slow.isDetached, isTrue);
        expect(slow.detachReason, 'slow_consumer');
        final poll = slow.poll();
        expect(poll.detached, isTrue);
        expect(poll.active, isFalse);
        expect(poll.events, isEmpty);
        expect(poll.nextCursor, 0);
        expect(poll.detachReason, 'slow_consumer');

        final second = _readInv(callId: 'read-2');
        expect(
          (await adapter.dispatch(second)).status,
          ToolCallStatus.succeeded,
        );
        expect(adapter.latestEventSeq, 6);
        final resync = adapter.readEvents(afterSeq: slow.lastAckedSeq);
        expect(resync.needsResync, isTrue);
        expect(resync.latestSeq, 6);
        expect(resync.nextCursor, 0);
        expect(adapter.droppedEvents, greaterThan(0));

        // Terminal query is the resync path: both calls are durable receipts.
        expect(adapter.query(first)!.status, ToolCallStatus.succeeded);
        expect(adapter.query(second)!.status, ToolCallStatus.succeeded);

        // A fresh consumer resumes from the latest cursor and sees new events.
        final fresh = adapter.subscribe(
          afterSeq: resync.latestSeq,
          maxPending: 16,
        );
        final third = _readInv(callId: 'read-3');
        await adapter.dispatch(third);
        final freshPoll = fresh.poll(maxEvents: 16);
        expect(freshPoll.active, isTrue);
        expect(freshPoll.detached, isFalse);
        expect(freshPoll.events.map((event) => event.seq), [7, 8, 9]);
        expect(freshPoll.nextCursor, 9);
        expect(fresh.lastAckedSeq, 9);
        expect(fresh.pendingCount, 0);
      },
    );

    test(
      'a normal consumer receives every event once and can cancel',
      () async {
        final adapter = _adapter(handlers: {readMessagesTool: _StubHandler()});
        final subscription = adapter.subscribe(afterSeq: 0, maxPending: 16);
        await adapter.dispatch(_readInv(callId: 'read-1'));
        await adapter.dispatch(_readInv(callId: 'read-2'));
        expect(subscription.isActive, isTrue);
        expect(subscription.pendingCount, 6);
        final firstPoll = subscription.poll(maxEvents: 4);
        expect(firstPoll.events.map((event) => event.seq), [1, 2, 3, 4]);
        expect(firstPoll.nextCursor, 4);
        final secondPoll = subscription.poll(maxEvents: 16);
        expect(secondPoll.events.map((event) => event.seq), [5, 6]);
        expect(secondPoll.nextCursor, 6);
        expect(secondPoll.events.map((event) => event.type), [
          ToolEventType.callClaimed,
          ToolEventType.callSucceeded,
        ]);
        expect(subscription.poll().events, isEmpty);

        subscription.cancel();
        expect(subscription.isCancelled, isTrue);
        expect(subscription.isActive, isFalse);
        await adapter.dispatch(_readInv(callId: 'read-3'));
        expect(subscription.poll().events, isEmpty);
        final page = adapter.readEvents(afterSeq: 6, limit: 10);
        expect(page.events.map((event) => event.seq), [7, 8, 9]);
        expect(page.hasMore, isFalse);
      },
    );
  });
}
