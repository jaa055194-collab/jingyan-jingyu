import 'dart:io';

import 'package:jingyu_core/jingyu_core.dart';
import 'package:jingyu_host/src/composition/migration_plan.dart';
import 'package:jingyu_host/src/storage/durable_task_store.dart';
import 'package:jingyu_host/src/storage/sqlite_database.dart';
import 'package:jingyu_host/src/storage/storage_upgrader.dart';
import 'package:test/test.dart';

void main() {
  late Directory dir;
  late String path;
  late FakeClock clock;
  final opened = <SqliteDatabase>[];

  Future<SqliteDatabase> open() async {
    final db = await SqliteDatabase.open(
      path,
      migrations: defaultMigrationPlan(),
    );
    opened.add(db);
    return db;
  }

  Future<DurableTaskStore> store() async =>
      DurableTaskStore(await open(), clock: clock);

  DurableTaskSpec spec({
    String businessId = 'task:1',
    String owner = 'owner-a',
    String? aiId = 'ai-1',
    String targetKind = 'document',
    String targetId = 'doc-1',
    String executor = 'host-a',
    String inputDigest = 'input:1',
    String scope = 'scope:a',
    int grantVersion = 1,
  }) => DurableTaskSpec(
    businessId: businessId,
    ownerAccountId: owner,
    aiId: aiId,
    targetKind: targetKind,
    targetId: targetId,
    executorId: executor,
    inputDigest: inputDigest,
    grantScope: scope,
    grantVersion: grantVersion,
  );

  T ok<T>(Result<T> result) {
    expect(
      result.isOk,
      isTrue,
      reason: 'expected Ok but got ${result.failureOrNull}',
    );
    return result.value;
  }

  Failure err<T>(Result<T> result) {
    expect(
      result.isErr,
      isTrue,
      reason: 'expected Err but got ${result.valueOrNull}',
    );
    return result.failureOrNull!;
  }

  setUp(() async {
    dir = await Directory.systemTemp.createTemp('b1-tasks-');
    path = '${dir.path}/host.sqlite';
    clock = FakeClock(DateTime.utc(2026, 12, 16, 10));
  });

  tearDown(() async {
    for (final db in opened.reversed) {
      await db.close();
    }
    opened.clear();
    await dir.delete(recursive: true);
  });

  test(
    'empty database receives durable task schema and records survive restart',
    () async {
      final s = await store();
      final db = opened.single;
      expect(await db.schemaVersion(), 1313);
      final tables = (await db.query(
        "SELECT name FROM sqlite_master WHERE type = 'table'",
      )).map((r) => r['name']).toSet();
      expect(
        tables,
        containsAll([
          'execution_grants',
          'durable_tasks',
          'durable_task_events',
        ]),
      );
      ok(
        await s.issueGrant(
          scopeKey: 'scope:a',
          ownerAccountId: 'owner-a',
          aiId: 'ai-1',
          version: 1,
        ),
      );
      final created = ok(await s.createTask(spec()));
      expect(created.status, DurableTaskStatus.pending);
      expect(created.grantVersion, 1);
      expect(created.executorId, 'host-a');
      expect(created.progress, isEmpty);

      // Simulate restart: close the first connection and open a second.
      await opened.removeLast().close();
      final restartedDb = await open();
      final restarted = DurableTaskStore(restartedDb, clock: clock);
      final loaded = ok(
        await restarted.getTask('task:1', ownerAccountId: 'owner-a'),
      );
      expect(loaded.businessId, 'task:1');
      expect(loaded.targetKind, 'document');
      expect(loaded.targetId, 'doc-1');
      expect(loaded.inputDigest, 'input:1');
      expect(loaded.status, DurableTaskStatus.pending);

      clock.advance(const Duration(seconds: 5));
      final progressed = ok(
        await restarted.reportProgress(
          businessId: 'task:1',
          ownerAccountId: 'owner-a',
          executorId: 'host-a',
          grantVersion: 1,
          progress: {'stage': 'render', 'percent': 40},
        ),
      );
      expect(progressed.status, DurableTaskStatus.running);
      expect(progressed.progress, {'stage': 'render', 'percent': 40});
      final completed = ok(
        await restarted.completeTask(
          businessId: 'task:1',
          ownerAccountId: 'owner-a',
          executorId: 'host-a',
          grantVersion: 1,
          resultDigest: 'result:1',
          receiptId: 'receipt:1',
          receipt: {
            'artifactId': 'doc-1',
            'bytes': 12,
            'delivery': 'delivered',
          },
        ),
      );
      expect(completed.status, DurableTaskStatus.completed);
      expect(completed.receiptId, 'receipt:1');
      expect(completed.receipt, containsPair('bytes', 12));
      expect(completed.completedAt, isNotNull);
      expect(await restartedDb.integrityCheck(), 'ok');
    },
  );

  test('grants are versioned, revocable and isolate owners', () async {
    final s = await store();
    final grant = ok(
      await s.issueGrant(
        scopeKey: 'scope:a',
        ownerAccountId: 'owner-a',
        aiId: 'ai-1',
        version: 1,
      ),
    );
    expect(grant.version, 1);
    expect(grant.active, isTrue);
    expect(grant.revokedAt, isNull);

    // Reissuing the same active version is idempotent.
    final again = ok(
      await s.issueGrant(
        scopeKey: 'scope:a',
        ownerAccountId: 'owner-a',
        aiId: 'ai-1',
        version: 1,
      ),
    );
    expect(again.version, 1);
    expect(again.revokedAt, isNull);

    // A different owner cannot reissue or revoke someone else's grant.
    expect(
      err(
        await s.issueGrant(
          scopeKey: 'scope:a',
          ownerAccountId: 'owner-b',
          aiId: 'ai-1',
          version: 2,
        ),
      ).code,
      FailureCode.forbidden,
    );
    expect(
      err(
        await s.revokeGrant(scopeKey: 'scope:a', ownerAccountId: 'owner-b'),
      ).code,
      FailureCode.forbidden,
    );
    // Reissuing the same active version is idempotent.
    final sameActive = ok(
      await s.issueGrant(
        scopeKey: 'scope:a',
        ownerAccountId: 'owner-a',
        aiId: 'ai-1',
        version: 1,
      ),
    );
    expect(sameActive.version, 1);
    expect(sameActive.revokedAt, isNull);
    // Issuing a lower version than the active grant is refused.
    expect(
      err(
        await s.issueGrant(
          scopeKey: 'scope:a',
          ownerAccountId: 'owner-a',
          aiId: 'ai-1',
          version: 0,
        ),
      ).code,
      FailureCode.invalidArgument,
    );

    final revoked = ok(
      await s.revokeGrant(scopeKey: 'scope:a', ownerAccountId: 'owner-a'),
    );
    expect(revoked.active, isFalse);
    expect(revoked.revokedAt, clock.now().toUtc());
    final revokedAgain = ok(
      await s.revokeGrant(scopeKey: 'scope:a', ownerAccountId: 'owner-a'),
    );
    expect(
      revokedAgain.revokedAt,
      revoked.revokedAt,
      reason: 'revoke is idempotent',
    );

    // Reactivation requires a strictly newer version.
    expect(
      err(
        await s.issueGrant(
          scopeKey: 'scope:a',
          ownerAccountId: 'owner-a',
          aiId: 'ai-1',
          version: 1,
        ),
      ).code,
      FailureCode.conflict,
    );
    clock.advance(const Duration(minutes: 1));
    final renewed = ok(
      await s.issueGrant(
        scopeKey: 'scope:a',
        ownerAccountId: 'owner-a',
        aiId: 'ai-1',
        version: 2,
      ),
    );
    expect(renewed.version, 2);
    expect(renewed.active, isTrue);
    expect(renewed.revokedAt, isNull);
  });

  test(
    'task creation is idempotent by business ID and digest, and conflicts on changed input',
    () async {
      final s = await store();
      ok(
        await s.issueGrant(
          scopeKey: 'scope:a',
          ownerAccountId: 'owner-a',
          aiId: 'ai-1',
          version: 1,
        ),
      );
      final first = ok(await s.createTask(spec()));
      clock.advance(const Duration(seconds: 1));
      final retry = ok(await s.createTask(spec()));
      expect(retry.createdAt, first.createdAt);
      expect(retry.businessId, first.businessId);

      final differentDigest = err(
        await s.createTask(spec(inputDigest: 'input:2')),
      );
      expect(differentDigest.code, FailureCode.conflict);
      expect(differentDigest.details['reason'], 'business_id_conflict');
      final differentTarget = err(await s.createTask(spec(targetId: 'doc-2')));
      expect(differentTarget.code, FailureCode.conflict);
      expect(differentTarget.details['reason'], 'business_id_conflict');

      // Another account cannot claim an existing global business ID.
      ok(
        await s.issueGrant(
          scopeKey: 'scope:b',
          ownerAccountId: 'owner-b',
          aiId: 'ai-2',
          version: 1,
        ),
      );
      final otherOwner = err(
        await s.createTask(
          spec(owner: 'owner-b', aiId: 'ai-2', scope: 'scope:b'),
        ),
      );
      expect(otherOwner.code, FailureCode.conflict);
      expect(
        (await opened.single.query(
          'SELECT COUNT(*) AS n FROM durable_tasks',
        )).single['n'],
        1,
      );
      expect(
        (await opened.single.query(
          'SELECT COUNT(*) AS n FROM durable_task_events',
        )).single['n'],
        1,
        reason: 'idempotent create must not duplicate audit events',
      );

      // After completion, retrying the same create returns the original receipt.
      ok(
        await s.completeTask(
          businessId: 'task:1',
          ownerAccountId: 'owner-a',
          executorId: 'host-a',
          grantVersion: 1,
          resultDigest: 'result:1',
          receiptId: 'receipt:1',
          receipt: {'artifactId': 'doc-1'},
        ),
      );
      final afterCompletion = ok(await s.createTask(spec()));
      expect(afterCompletion.status, DurableTaskStatus.completed);
      expect(afterCompletion.receiptId, 'receipt:1');
      expect(afterCompletion.receipt, {'artifactId': 'doc-1'});
    },
  );

  test(
    'task creation and progress require an active matching grant and assigned executor',
    () async {
      final s = await store();
      expect(
        err(await s.createTask(spec())).details['reason'],
        'grant_missing',
      );
      ok(
        await s.issueGrant(
          scopeKey: 'scope:a',
          ownerAccountId: 'owner-a',
          aiId: 'ai-1',
          version: 1,
        ),
      );
      expect(
        err(await s.createTask(spec(grantVersion: 2))).details['reason'],
        'stale_grant_version',
      );
      expect(
        err(await s.createTask(spec(owner: 'owner-b'))).details['reason'],
        'grant_owner_mismatch',
      );
      ok(await s.createTask(spec()));

      final wrongExecutor = err(
        await s.reportProgress(
          businessId: 'task:1',
          ownerAccountId: 'owner-a',
          executorId: 'host-b',
          grantVersion: 1,
          progress: {'percent': 10},
        ),
      );
      expect(wrongExecutor.code, FailureCode.forbidden);
      expect(wrongExecutor.details['reason'], 'not_executor');
      expect(
        (await opened.single.query(
          'SELECT progress_json FROM durable_tasks',
        )).single['progress_json'],
        '{}',
      );

      final wrongGrant = err(
        await s.reportProgress(
          businessId: 'task:1',
          ownerAccountId: 'owner-a',
          executorId: 'host-a',
          grantVersion: 2,
          progress: {'percent': 10},
        ),
      );
      expect(wrongGrant.code, FailureCode.forbidden);
      expect(wrongGrant.details['reason'], 'stale_grant_version');

      ok(await s.revokeGrant(scopeKey: 'scope:a', ownerAccountId: 'owner-a'));
      final afterRevoke = err(
        await s.reportProgress(
          businessId: 'task:1',
          ownerAccountId: 'owner-a',
          executorId: 'host-a',
          grantVersion: 1,
          progress: {'percent': 20},
        ),
      );
      expect(afterRevoke.code, FailureCode.forbidden);
      expect(afterRevoke.details['reason'], 'revoked');
    },
  );

  test(
    'account switch cannot read, progress, complete or list another account task',
    () async {
      final s = await store();
      ok(
        await s.issueGrant(
          scopeKey: 'scope:a',
          ownerAccountId: 'owner-a',
          aiId: 'ai-1',
          version: 1,
        ),
      );
      ok(await s.createTask(spec()));
      ok(
        await s.issueGrant(
          scopeKey: 'scope:b',
          ownerAccountId: 'owner-b',
          aiId: 'ai-2',
          version: 1,
        ),
      );

      expect(
        err(await s.getTask('task:1', ownerAccountId: 'owner-b')).code,
        FailureCode.notFound,
      );
      expect(ok(await s.listTasks('owner-b')), isEmpty);
      expect(
        err(
          await s.reportProgress(
            businessId: 'task:1',
            ownerAccountId: 'owner-b',
            executorId: 'host-a',
            grantVersion: 1,
            progress: {'percent': 99},
          ),
        ).code,
        FailureCode.notFound,
      );
      expect(
        err(
          await s.completeTask(
            businessId: 'task:1',
            ownerAccountId: 'owner-b',
            executorId: 'host-a',
            grantVersion: 1,
            resultDigest: 'result:1',
            receiptId: 'receipt:1',
            receipt: {'artifactId': 'doc-1'},
          ),
        ).code,
        FailureCode.notFound,
      );
      expect(
        err(await s.events('task:1', ownerAccountId: 'owner-b')).code,
        FailureCode.notFound,
      );
      final stillPending = ok(
        await s.getTask('task:1', ownerAccountId: 'owner-a'),
      );
      expect(stillPending.status, DurableTaskStatus.pending);
      expect(stillPending.receiptId, isNull);
      expect(
        (await opened.single.query(
          'SELECT COUNT(*) AS n FROM durable_task_events',
        )).single['n'],
        1,
        reason: 'cross-account attempts must not mutate or append events',
      );
    },
  );

  test(
    'completion is idempotent for the same result and conflicts for a different result',
    () async {
      final s = await store();
      ok(
        await s.issueGrant(
          scopeKey: 'scope:a',
          ownerAccountId: 'owner-a',
          aiId: 'ai-1',
          version: 1,
        ),
      );
      ok(await s.createTask(spec()));
      Future<Result<DurableTask>> complete({
        String digest = 'result:1',
        String receiptId = 'receipt:1',
        String executor = 'host-a',
        Map<String, Object?> receipt = const {
          'artifactId': 'doc-1',
          'delivery': 'delivered',
        },
      }) => s.completeTask(
        businessId: 'task:1',
        ownerAccountId: 'owner-a',
        executorId: executor,
        grantVersion: 1,
        resultDigest: digest,
        receiptId: receiptId,
        receipt: receipt,
      );
      final first = ok(await complete());
      final eventCount = (await opened.single.query(
        'SELECT COUNT(*) AS n FROM durable_task_events',
      )).single['n'];
      final retry = ok(await complete());
      expect(retry.receiptId, first.receiptId);
      expect(retry.completedAt, first.completedAt);
      expect(
        (await opened.single.query(
          'SELECT COUNT(*) AS n FROM durable_task_events',
        )).single['n'],
        eventCount,
        reason: 'idempotent completion adds no duplicate completed event',
      );

      final conflict = err(
        await complete(digest: 'result:2', receiptId: 'receipt:2'),
      );
      expect(conflict.code, FailureCode.conflict);
      expect(conflict.details['reason'], 'receipt_conflict');
      final changedReceipt = err(await complete(receiptId: 'receipt:3'));
      expect(changedReceipt.code, FailureCode.conflict);
      expect(changedReceipt.details['reason'], 'receipt_conflict');
      final changedBody = err(
        await complete(
          receipt: const {'artifactId': 'doc-1', 'delivery': 'tampered'},
        ),
      );
      expect(changedBody.code, FailureCode.conflict);
      expect(changedBody.details['reason'], 'receipt_conflict');
      // Equivalent JSON with a different key order is still the same content.
      final reordered = ok(
        await complete(
          receipt: const {'delivery': 'delivered', 'artifactId': 'doc-1'},
        ),
      );
      expect(reordered.receiptId, 'receipt:1');

      // Completed tasks reject late progress and remain unchanged.
      final lateProgress = err(
        await s.reportProgress(
          businessId: 'task:1',
          ownerAccountId: 'owner-a',
          executorId: 'host-a',
          grantVersion: 1,
          progress: {'percent': 100},
        ),
      );
      expect(lateProgress.code, FailureCode.conflict);
      final stored = ok(await s.getTask('task:1', ownerAccountId: 'owner-a'));
      expect(stored.resultDigest, 'result:1');
      expect(stored.receiptId, 'receipt:1');
      expect(stored.progress, isEmpty);
    },
  );

  test(
    'late result after revocation is recorded but never delivered; renewed grant leaves old task stale',
    () async {
      final s = await store();
      ok(
        await s.issueGrant(
          scopeKey: 'scope:a',
          ownerAccountId: 'owner-a',
          aiId: 'ai-1',
          version: 1,
        ),
      );
      ok(
        await s.createTask(
          spec(businessId: 'task:delivered', inputDigest: 'input:delivered'),
        ),
      );
      final delivered = ok(
        await s.completeTask(
          businessId: 'task:delivered',
          ownerAccountId: 'owner-a',
          executorId: 'host-a',
          grantVersion: 1,
          resultDigest: 'result:delivered',
          receiptId: 'receipt:delivered',
          receipt: {'artifactId': 'doc-delivered'},
        ),
      );
      expect(delivered.status, DurableTaskStatus.completed);

      ok(
        await s.createTask(
          spec(businessId: 'task:late', inputDigest: 'input:late'),
        ),
      );
      ok(
        await s.reportProgress(
          businessId: 'task:late',
          ownerAccountId: 'owner-a',
          executorId: 'host-a',
          grantVersion: 1,
          progress: {'stage': 'generating', 'percent': 70},
        ),
      );
      final revoked = ok(
        await s.revokeGrant(scopeKey: 'scope:a', ownerAccountId: 'owner-a'),
      );
      expect(revoked.active, isFalse);

      clock.advance(const Duration(seconds: 30));
      final late = err(
        await s.completeTask(
          businessId: 'task:late',
          ownerAccountId: 'owner-a',
          executorId: 'host-a',
          grantVersion: 1,
          resultDigest: 'result:late',
          receiptId: 'receipt:late',
          receipt: {'artifactId': 'doc-late', 'delivery': 'delivered'},
        ),
      );
      expect(late.code, FailureCode.forbidden);
      expect(late.details['reason'], 'revoked');
      expect(late.details['lateRejected'], isTrue);

      final rejectedTask = ok(
        await s.getTask('task:late', ownerAccountId: 'owner-a'),
      );
      expect(rejectedTask.status, DurableTaskStatus.rejected);
      expect(rejectedTask.receiptId, isNull);
      expect(rejectedTask.resultDigest, isNull);
      expect(rejectedTask.lastErrorCode, 'revoked');
      expect(rejectedTask.progress, {'stage': 'generating', 'percent': 70});
      final events = ok(await s.events('task:late', ownerAccountId: 'owner-a'));
      expect(events.last.event, 'late_rejected');
      expect(events.last.actorId, 'host-a');
      expect(events.last.detail['reason'], 'revoked');
      expect(events.last.detail['receiptId'], 'receipt:late');
      expect(events.last.detail['resultDigest'], 'result:late');
      expect(events.last.detail['grantVersion'], 1);

      // Previously delivered credentials stay intact after revocation.
      final preserved = ok(
        await s.getTask('task:delivered', ownerAccountId: 'owner-a'),
      );
      expect(preserved.status, DurableTaskStatus.completed);
      expect(preserved.receiptId, 'receipt:delivered');
      expect(preserved.receipt, {'artifactId': 'doc-delivered'});

      // Re-authorization requires version 2; old task version 1 stays stale.
      clock.advance(const Duration(minutes: 1));
      ok(
        await s.issueGrant(
          scopeKey: 'scope:a',
          ownerAccountId: 'owner-a',
          aiId: 'ai-1',
          version: 2,
        ),
      );
      ok(
        await s.createTask(
          spec(
            businessId: 'task:new',
            inputDigest: 'input:new',
            grantVersion: 2,
          ),
        ),
      );
      final stale = err(
        await s.completeTask(
          businessId: 'task:new',
          ownerAccountId: 'owner-a',
          executorId: 'host-a',
          grantVersion: 1,
          resultDigest: 'result:new',
          receiptId: 'receipt:new',
          receipt: {'artifactId': 'doc-new'},
        ),
      );
      expect(stale.code, FailureCode.forbidden);
      expect(stale.details['reason'], 'stale_grant_version');
      expect(
        (await opened.single.query(
          "SELECT COUNT(*) AS n FROM durable_task_events WHERE event = 'late_rejected'",
        )).single['n'],
        2,
      );
      final fresh = ok(
        await s.completeTask(
          businessId: 'task:new',
          ownerAccountId: 'owner-a',
          executorId: 'host-a',
          grantVersion: 2,
          resultDigest: 'result:new',
          receiptId: 'receipt:new',
          receipt: {'artifactId': 'doc-new'},
        ),
      );
      expect(fresh.status, DurableTaskStatus.completed);
      expect(fresh.receiptId, 'receipt:new');
    },
  );

  test(
    'unknown external result is parked for review and cannot be delivered automatically',
    () async {
      final s = await store();
      ok(
        await s.issueGrant(
          scopeKey: 'scope:a',
          ownerAccountId: 'owner-a',
          aiId: 'ai-1',
          version: 1,
        ),
      );
      ok(await s.createTask(spec()));
      final review = ok(
        await s.markNeedsReview(
          businessId: 'task:1',
          ownerAccountId: 'owner-a',
          executorId: 'host-a',
          reason: 'provider_timeout',
          detail: {'providerRequestId': 'req-unknown'},
        ),
      );
      expect(review.status, DurableTaskStatus.awaitingReview);
      expect(review.lastErrorCode, 'needs_review');
      expect(review.receiptId, isNull);
      final events = ok(await s.events('task:1', ownerAccountId: 'owner-a'));
      expect(events.last.event, 'needs_review');
      expect(events.last.detail['reason'], 'provider_timeout');
      expect(events.last.detail['providerRequestId'], 'req-unknown');

      final automaticDelivery = err(
        await s.completeTask(
          businessId: 'task:1',
          ownerAccountId: 'owner-a',
          executorId: 'host-a',
          grantVersion: 1,
          resultDigest: 'result:unknown',
          receiptId: 'receipt:unknown',
          receipt: {'artifactId': 'doc-unknown'},
        ),
      );
      expect(automaticDelivery.code, FailureCode.conflict);
      expect(automaticDelivery.details['reason'], 'needs_review');
      final stillPendingReview = ok(
        await s.getTask('task:1', ownerAccountId: 'owner-a'),
      );
      expect(stillPendingReview.status, DurableTaskStatus.awaitingReview);
      expect(stillPendingReview.receiptId, isNull);
    },
  );

  test(
    'upgrade rollback stops new writers while preserving revocations and delivered receipts',
    () async {
      final db = await open();
      final s = DurableTaskStore(db, clock: clock);
      ok(
        await s.issueGrant(
          scopeKey: 'scope:a',
          ownerAccountId: 'owner-a',
          aiId: 'ai-1',
          version: 1,
        ),
      );
      ok(
        await s.createTask(
          spec(businessId: 'task:done', inputDigest: 'input:done'),
        ),
      );
      ok(
        await s.completeTask(
          businessId: 'task:done',
          ownerAccountId: 'owner-a',
          executorId: 'host-a',
          grantVersion: 1,
          resultDigest: 'result:done',
          receiptId: 'receipt:done',
          receipt: {'artifactId': 'doc-done', 'delivery': 'delivered'},
        ),
      );
      ok(
        await s.createTask(
          spec(businessId: 'task:in-flight', inputDigest: 'input:in-flight'),
        ),
      );
      ok(await s.revokeGrant(scopeKey: 'scope:a', ownerAccountId: 'owner-a'));

      final upgrader = StorageUpgrader(db, clock: clock);
      final definition = UpgradeDefinition(
        name: 'b1.tasks.v2',
        sourceTable: 'durable_tasks',
        keyColumn: 'business_id',
        fromVersion: 1,
        toVersion: 2,
        batchSize: 1,
        apply: (tx, rows) async {
          // The task records are already in their final shape; this upgrade
          // only gates the read/write version around them.
          for (final row in rows) {
            expect(row['business_id'], isNotNull);
          }
        },
        verify: (tx, state) async {
          final expected =
              (await tx.query(
                    'SELECT COUNT(*) AS n FROM durable_tasks',
                  )).single['n']!
                  as int;
          final observed =
              (await tx.query(
                    'SELECT COUNT(*) AS n FROM durable_task_events WHERE event = ?',
                    ['completed'],
                  )).single['n']!
                  as int;
          final plan = await tx.query(
            'EXPLAIN QUERY PLAN SELECT * FROM durable_tasks WHERE business_id = ?',
            ['task:done'],
          );
          return BackfillEvidence(
            effectiveRows: 1,
            observedRows: 1,
            orphanCount: 0,
            referencesOk: expected == 2 && observed == 1,
            queryPlan: [for (final row in plan) row['detail']! as String],
            sampleDigest: 'b1-task-evidence',
          );
        },
      );
      await upgrader.run(definition);
      expect(
        (await upgrader.verify(definition)).status,
        UpgradeStatus.verified,
      );
      final cut = await upgrader.cutover(definition);
      expect(cut.writerEnabled, isTrue);
      expect(cut.readVersion, 2);

      final rolledBack = await upgrader.rollback(definition.name);
      expect(rolledBack.status, UpgradeStatus.rolledBack);
      expect(rolledBack.readVersion, 1);
      expect(rolledBack.writerEnabled, isFalse);

      // Revocation and the delivered receipt are retained through rollback, and
      // a late result for the in-flight task stays rejected.
      final grant = ok(await s.grant('scope:a'));
      expect(grant.active, isFalse);
      final delivered = ok(
        await s.getTask('task:done', ownerAccountId: 'owner-a'),
      );
      expect(delivered.status, DurableTaskStatus.completed);
      expect(delivered.receiptId, 'receipt:done');
      expect(delivered.receipt, {
        'artifactId': 'doc-done',
        'delivery': 'delivered',
      });
      final late = err(
        await s.completeTask(
          businessId: 'task:in-flight',
          ownerAccountId: 'owner-a',
          executorId: 'host-a',
          grantVersion: 1,
          resultDigest: 'result:in-flight',
          receiptId: 'receipt:in-flight',
          receipt: {'artifactId': 'doc-in-flight'},
        ),
      );
      expect(late.details['reason'], 'revoked');
      final rejected = ok(
        await s.getTask('task:in-flight', ownerAccountId: 'owner-a'),
      );
      expect(rejected.status, DurableTaskStatus.rejected);
      expect(rejected.receiptId, isNull);

      // Repeat rollback is idempotent and durable across reopen.
      await upgrader.rollback(definition.name);
      await db.close();
      opened.clear();
      final reopenedDb = await open();
      final reopened = StorageUpgrader(reopenedDb);
      final afterRestart = await reopened.state(definition.name);
      expect(afterRestart.status, UpgradeStatus.rolledBack);
      expect(afterRestart.readVersion, 1);
      expect(afterRestart.writerEnabled, isFalse);
      final reopenedStore = DurableTaskStore(reopenedDb, clock: clock);
      expect((ok(await reopenedStore.grant('scope:a'))).active, isFalse);
      expect(
        (ok(
          await reopenedStore.getTask('task:done', ownerAccountId: 'owner-a'),
        )).receiptId,
        'receipt:done',
      );
      expect(await reopenedDb.integrityCheck(), 'ok');
    },
  );
}
