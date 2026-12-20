import 'dart:async';
import 'dart:typed_data';

import 'package:crypto/crypto.dart';
import 'package:jingyu_core/jingyu_core.dart';
import 'package:jingyu_document_pipeline/jingyu_document_pipeline.dart';
import 'package:jingyu_documents/jingyu_documents.dart';
import 'package:jingyu_tool_adapter/jingyu_tool_adapter.dart';
import 'package:test/test.dart';

const _owner = 'owner-1';
const _ai = 'ai-1';
const _run = 'run-1';

Map<String, Object?> _docxIr({String title = '周报', String text = '本周进展'}) => {
  'schemaVersion': 1,
  'kind': 'docx',
  'title': title,
  'paragraphs': [
    {'text': text, 'style': 'body'},
    {'text': '要点一', 'style': 'bullet'},
    {'text': '要点二', 'style': 'bullet'},
  ],
};

Map<String, Object?> _xlsxIr({int rows = 4}) => {
  'schemaVersion': 1,
  'kind': 'xlsx',
  'sheets': [
    {
      'name': 'Sheet1',
      'rows': [
        ['项目', '值'],
        for (var i = 1; i < rows - 1; i++) ['项$i', i],
        ['合计', {'formula': 'SUM(B2:B${rows - 1})'}],
      ],
    },
  ],
};

Map<String, Object?> _pptxIr() => {
  'schemaVersion': 1,
  'kind': 'pptx',
  'slides': [
    {'title': '第一页', 'bullets': ['要点一', '要点二']},
    {'title': '第二页', 'bullets': ['要点三']},
  ],
};

Map<String, Object?> _htmlIr() => {
  'schemaVersion': 1,
  'kind': 'html',
  'title': '页面',
  'blocks': [
    {'type': 'heading', 'text': '标题', 'level': 1},
    {'type': 'paragraph', 'text': '正文'},
  ],
};

Map<String, Object?> _markdownIr({String text = '# 标题\n\n正文\n'}) => {
  'schemaVersion': 1,
  'kind': 'markdown',
  'text': text,
};

Map<String, Object?> _irFor(String format) => switch (format) {
  'docx' => _docxIr(),
  'xlsx' => _xlsxIr(),
  'pptx' => _pptxIr(),
  'html' => _htmlIr(),
  'markdown' => _markdownIr(),
  _ => throw ArgumentError(format),
};

Map<String, Object?> _args(
  String format, {
  String? name,
  Map<String, Object?>? ir,
  String? baseArtifactId,
  int? baseVersion,
  Map<String, Object?>? target,
}) => {
  'format': format,
  'name': name ?? '周报.${documentFormatInfo(format)!.extension}',
  'ir': ir ?? _irFor(format),
  'baseArtifactId': ?baseArtifactId,
  'baseVersion': ?baseVersion,
  'target': ?target,
};

ToolInvocation _inv(
  String callId,
  Map<String, Object?> arguments, {
  String owner = _owner,
  String ai = _ai,
  String run = _run,
  int generation = 1,
}) => ToolInvocation(
  ownerId: owner,
  aiProfileId: ai,
  runId: run,
  generation: generation,
  callId: callId,
  toolName: createDocumentTool,
  arguments: arguments,
);

ToolHandlerRequest _req(ToolInvocation invocation) => ToolHandlerRequest(
  invocation: invocation,
  definition: jingyuToolDefinition(createDocumentTool)!,
  claimToken: 'claim-token',
  argumentsDigest: invocation.argumentsDigest,
);

Future<List<int>> _collect(Stream<List<int>> stream) async {
  final builder = BytesBuilder(copy: false);
  await for (final chunk in stream) {
    builder.add(chunk);
  }
  return builder.takeBytes();
}

final class _Harness {
  _Harness({
    DocumentAdmission? admission,
    DocumentBudgets budgets = DocumentBudgets.defaults,
    int chunkSize = 65536,
    DocumentTempArea? tempArea,
  }) : admission = admission ?? StaticDocumentAdmission(),
       persistence = InMemoryDocumentPersistence(),
       temp = InMemoryDocumentTempArea(),
       clock = FakeClock(DateTime.utc(2026, 12, 20, 8)) {
    this.tempArea = tempArea ?? temp;
    pipeline = DocumentPipeline(
      persistence: persistence,
      tempArea: this.tempArea,
      admission: this.admission,
      clock: clock,
      budgets: budgets,
      chunkSize: chunkSize,
    );
  }

  final DocumentAdmission admission;
  final InMemoryDocumentPersistence persistence;
  final InMemoryDocumentTempArea temp;
  final FakeClock clock;
  late final DocumentTempArea tempArea;
  late final DocumentPipeline pipeline;

  Future<ToolHandlerResult> run(ToolInvocation invocation) =>
      pipeline.execute(_req(invocation));
}

ToolAdapter _adapterFor(_Harness harness) {
  final adapter = ToolAdapter(
    policy: StaticToolAccessPolicy(),
    ledger: InMemoryToolCallLedger(),
    clock: harness.clock,
  );
  adapter.register(harness.pipeline.definition, harness.pipeline);
  return adapter;
}

Future<ToolCallReceipt> _approveAndDispatch(
  ToolAdapter adapter,
  ToolInvocation invocation, {
  String? preview,
}) async {
  final pending = await adapter.begin(invocation, preview: preview);
  expect(pending.status, ToolCallStatus.awaitingApproval);
  final decided = adapter.decideApproval(
    pending.approvalId!,
    actorId: invocation.ownerId,
    decision: ToolApprovalDecision.once,
  );
  expect(decided.status, ToolCallStatus.approved);
  return adapter.dispatch(invocation);
}

final class _CancellingTempFile implements DocumentTempFile {
  _CancellingTempFile(this._inner, this._onFirstWrite);

  final DocumentTempFile _inner;
  final void Function() _onFirstWrite;
  bool _fired = false;

  @override
  String get id => _inner.id;

  @override
  Future<void> write(List<int> chunk) async {
    await _inner.write(chunk);
    if (!_fired) {
      _fired = true;
      _onFirstWrite();
    }
  }

  @override
  Future<List<int>> readAll() => _inner.readAll();

  @override
  Future<void> delete() => _inner.delete();
}

final class _CancellingTempArea implements DocumentTempArea {
  _CancellingTempArea(this.inner, this.onFirstWrite);

  final InMemoryDocumentTempArea inner;
  final void Function() onFirstWrite;

  @override
  Future<DocumentTempFile> open({
    required String ownerId,
    required String aiProfileId,
    required String callKey,
  }) async {
    final file = await inner.open(
      ownerId: ownerId,
      aiProfileId: aiProfileId,
      callKey: callKey,
    );
    return _CancellingTempFile(file, onFirstWrite);
  }
}

/// Admission that lets the first call pass and parks every later call at the
/// pre-commit gate until [release] completes, modelling two racing edits.
final class _GatedAdmission implements DocumentAdmission {
  int beforeCommitCalls = 0;
  final Completer<void> secondArrived = Completer<void>();
  final Completer<void> release = Completer<void>();

  @override
  Future<DocumentAdmissionDecision> admit(
    DocumentAdmissionRequest request,
  ) async {
    if (request.phase != DocumentAdmissionPhase.beforeCommit) {
      return const DocumentAdmissionDecision.allow();
    }
    beforeCommitCalls++;
    if (beforeCommitCalls == 1) {
      return const DocumentAdmissionDecision.allow();
    }
    if (!secondArrived.isCompleted) secondArrived.complete();
    await release.future;
    return const DocumentAdmissionDecision.allow();
  }
}

void main() {
  group('create_document v1 generation', () {
    test(
      'generates all five formats deterministically and publishes one version, '
      'one card and one receipt',
      () async {
        for (final format in kDocumentFormats) {
          final h = _Harness();
          final args = _args(format);
          final invocation = _inv('call-$format', args);
          final result = await h.run(invocation);

          expect(result.succeeded, isTrue, reason: format);
          final output = result.output!;
          final receipt = DocumentReceipt.fromJson(output);
          expect(receipt.artifactId, matches(RegExp(r'^doc_[0-9a-f]{24}$')));
          expect(receipt.version, 1);
          expect(receipt.delivery, DocumentDeliveryState.library);
          expect(receipt.previewRef, 'ref_${receipt.artifactId}_v1');

          final validated = validateDocumentIr(args['ir']);
          final expectedBytes = await _collect(writeDocument(validated));
          expect(receipt.bytes, expectedBytes.length, reason: format);
          expect(
            receipt.digest,
            sha256.convert(expectedBytes).toString(),
            reason: format,
          );

          final callKey = invocation.logicalKey;
          final stored = await h.persistence.findReceipt(callKey);
          expect(stored, isNotNull, reason: format);
          expect(stored!.toReceiptOutput(), output);
          expect(stored.receiptId, result.receiptId);
          expect(stored.format, format);
          expect(stored.mime, documentFormatInfo(format)!.mime);
          expect(stored.toDocumentReceipt().toJson(), output);
          expect(stored.name, '周报.${documentFormatInfo(format)!.extension}');

          final versions = h.persistence.versionsFor(
            _owner,
            _ai,
            receipt.artifactId,
          );
          expect(versions, hasLength(1));
          expect(versions.single.version, 1);
          expect(versions.single.baseVersion, isNull);
          expect(versions.single.sha256, receipt.digest);
          expect(
            h.persistence.committedBytes(_owner, _ai, receipt.artifactId, 1),
            expectedBytes,
          );

          final cards = await h.persistence.listOwnerCards(
            ownerId: _owner,
            aiProfileId: _ai,
          );
          expect(cards, hasLength(1));
          expect(cards.single.artifactId, receipt.artifactId);
          expect(cards.single.version, 1);
          expect(cards.single.previewRef, receipt.previewRef);

          expect(h.temp.openedCount, 1, reason: format);
          expect(h.temp.activeCount, 0, reason: format);
          expect(h.temp.deletedIds, hasLength(1), reason: format);
          expect(h.persistence.stagedBlobCount, 0);
          expect(h.persistence.committedBlobCount, 1);
          expect(h.persistence.storeBlobCalls, 1);
          expect(h.persistence.commitCalls, 1);

          final admission = h.admission as StaticDocumentAdmission;
          expect(
            admission.requests.map((r) => r.phase).toList(),
            [
              DocumentAdmissionPhase.beforeGenerate,
              DocumentAdmissionPhase.beforeCommit,
            ],
          );
          expect(admission.requests.first.actualBytes, isNull);
          expect(admission.requests.last.actualBytes, receipt.bytes);
          expect(admission.requests.last.version, 1);
          expect(admission.requests.last.usage.totalCells, isNonNegative);
        }
      },
    );

    test(
      'records an optional target only as a pending separate-approval delivery',
      () async {
        final h = _Harness();
        final invocation = _inv(
          'call-target',
          _args(
            'markdown',
            target: {'conversationId': 'conv-9'},
          ),
        );
        final result = await h.run(invocation);
        expect(result.succeeded, isTrue);
        final receipt = DocumentReceipt.fromJson(result.output!);
        expect(receipt.delivery, DocumentDeliveryState.pendingApproval);

        final stored = await h.persistence.findReceipt(invocation.logicalKey);
        expect(stored!.target?.conversationId, 'conv-9');
        expect(stored.delivery, DocumentDeliveryState.pendingApproval);
        // Generation alone only publishes the library version + card.
        final cards = await h.persistence.listOwnerCards(
          ownerId: _owner,
          aiProfileId: _ai,
        );
        expect(cards, hasLength(1));
        expect(cards.single.version, 1);
      },
    );
  });

  group('replay and conflicts', () {
    test('replays the same call key without generating or committing again', () async {
      final h = _Harness();
      final invocation = _inv('call-1', _args('docx'));
      final first = await h.run(invocation);
      final second = await h.run(invocation);

      expect(first.succeeded, isTrue);
      expect(second.succeeded, isTrue);
      expect(second.output, first.output);
      expect(second.receiptId, first.receiptId);
      expect(h.temp.openedCount, 1);
      expect(h.persistence.storeBlobCalls, 1);
      expect(h.persistence.commitCalls, 1);
      expect(h.persistence.receiptCount, 1);
      expect(h.persistence.cardCount, 1);
    });

    test('the same call id with changed arguments fails call_conflict', () async {
      final h = _Harness();
      final first = await h.run(_inv('call-1', _args('docx')));
      expect(first.succeeded, isTrue);

      final changed = await h.run(
        _inv('call-1', _args('docx', name: '别的名字.docx')),
      );
      expect(changed.succeeded, isFalse);
      expect(changed.errorCode, DocumentPipelineErrorCode.callConflict);
      expect(h.persistence.versionsFor(_owner, _ai, DocumentReceipt.fromJson(first.output!).artifactId), hasLength(1));
      expect(h.temp.openedCount, 1);
      expect(h.persistence.storeBlobCalls, 1);
      expect(h.persistence.commitCalls, 1);
      expect(h.persistence.cardCount, 1);
    });

    test('different call ids create distinct artifacts', () async {
      final h = _Harness();
      final first = await h.run(_inv('call-1', _args('docx')));
      final second = await h.run(_inv('call-2', _args('docx')));
      expect(first.succeeded, isTrue);
      expect(second.succeeded, isTrue);
      final a = DocumentReceipt.fromJson(first.output!).artifactId;
      final b = DocumentReceipt.fromJson(second.output!).artifactId;
      expect(a, isNot(b));
      expect(h.persistence.cardCount, 2);
      expect(h.persistence.committedBlobCount, 2);
      expect(h.persistence.receiptCount, 2);
    });

    test('receipts survive a pipeline restart: replay reuses and changed args conflict', () async {
      final h = _Harness();
      final invocation = _inv('call-restart', _args('pptx'));
      final first = await h.run(invocation);
      expect(first.succeeded, isTrue);

      final restarted = DocumentPipeline(
        persistence: h.persistence,
        tempArea: h.temp,
        admission: h.admission,
        clock: h.clock,
      );
      final replay = await restarted.execute(_req(invocation));
      expect(replay.succeeded, isTrue);
      expect(replay.output, first.output);
      expect(replay.receiptId, first.receiptId);
      expect(h.persistence.commitCalls, 1);

      final changed = await restarted.execute(
        _req(_inv('call-restart', _args('markdown'))),
      );
      expect(changed.succeeded, isFalse);
      expect(changed.errorCode, DocumentPipelineErrorCode.callConflict);
      expect(h.persistence.commitCalls, 1);
    });

    test('reconcile returns the committed receipt or proves not applied', () async {
      final h = _Harness();
      final invocation = _inv('call-1', _args('html'));
      final first = await h.run(invocation);
      expect(first.succeeded, isTrue);

      final reconciled = await h.pipeline.reconcile(_req(invocation));
      expect(reconciled.outcome, ToolReconcileOutcome.succeeded);
      expect(reconciled.output, first.output);
      expect(reconciled.receiptId, first.receiptId);

      final conflict = await h.pipeline.reconcile(
        _req(_inv('call-1', _args('html', name: 'changed.html'))),
      );
      expect(conflict.outcome, ToolReconcileOutcome.failed);
      expect(conflict.errorCode, DocumentPipelineErrorCode.callConflict);

      final unknown = await h.pipeline.reconcile(
        _req(_inv('never-started', _args('docx'))),
      );
      expect(unknown.outcome, ToolReconcileOutcome.notApplied);
    });
  });

  group('G4a adapter integration', () {
    test('per-call approval gates generation and dispatch is exactly once', () async {
      final h = _Harness();
      final adapter = _adapterFor(h);
      final invocation = _inv('call-1', _args('docx'));

      final pending = await adapter.begin(
        invocation,
        preview: '文档预览：周报.docx（docx）｜目标：library',
      );
      expect(pending.status, ToolCallStatus.awaitingApproval);
      expect(adapter.approval(pending.approvalId!)!.preview, contains('周报.docx'));
      expect(h.temp.openedCount, 0);
      expect(h.persistence.commitCalls, 0);

      final decided = adapter.decideApproval(
        pending.approvalId!,
        actorId: _owner,
        decision: ToolApprovalDecision.once,
      );
      expect(decided.status, ToolCallStatus.approved);

      final done = await adapter.dispatch(invocation);
      expect(done.status, ToolCallStatus.succeeded);
      final receipt = DocumentReceipt.fromJson(done.result!);
      expect(receipt.version, 1);
      expect(done.receiptId, isNotNull);

      final replay = await adapter.dispatch(invocation);
      expect(replay.status, ToolCallStatus.succeeded);
      expect(replay.result, done.result);
      expect(h.temp.openedCount, 1);
      expect(h.persistence.storeBlobCalls, 1);
      expect(h.persistence.commitCalls, 1);
      expect(h.persistence.cardCount, 1);
    });

    test('denied approval never generates or commits', () async {
      final h = _Harness();
      final adapter = _adapterFor(h);
      final invocation = _inv('call-deny', _args('docx'));

      final pending = await adapter.begin(invocation);
      final denied = adapter.decideApproval(
        pending.approvalId!,
        actorId: _owner,
        decision: ToolApprovalDecision.deny,
      );
      expect(denied.status, ToolCallStatus.denied);
      final dispatched = await adapter.dispatch(invocation);
      expect(dispatched.status, ToolCallStatus.denied);
      expect(h.temp.openedCount, 0);
      expect(h.persistence.storeBlobCalls, 0);
      expect(h.persistence.commitCalls, 0);
    });

    test('changed arguments for a claimed call surface call_conflict', () async {
      final h = _Harness();
      final adapter = _adapterFor(h);
      final invocation = _inv('call-1', _args('docx'));
      final done = await _approveAndDispatch(adapter, invocation);
      expect(done.status, ToolCallStatus.succeeded);

      await expectLater(
        adapter.begin(_inv('call-1', _args('docx', name: '新名字.docx'))),
        throwsA(
          isA<ToolAdapterException>().having(
            (error) => error.code,
            'code',
            ToolAdapterErrorCode.callConflict,
          ),
        ),
      );
      expect(h.persistence.commitCalls, 1);
      expect(h.persistence.cardCount, 1);
    });

    test(
      'a commit that succeeded before its acknowledgement was lost reconciles '
      'to the receipt without duplicate artifacts',
      () async {
        final h = _Harness();
        final adapter = _adapterFor(h);
        final invocation = _inv('call-ack', _args('xlsx'));
        h.persistence.throwAfterNextCommit = true;

        final done = await _approveAndDispatch(adapter, invocation);
        expect(done.status, ToolCallStatus.unknown);
        expect(h.persistence.committedBlobCount, 1);
        expect(h.persistence.cardCount, 1);
        expect(h.temp.activeCount, 0);

        final reconciled = await adapter.reconcile(invocation);
        expect(reconciled.status, ToolCallStatus.succeeded);
        final receipt = DocumentReceipt.fromJson(reconciled.result!);
        expect(receipt.version, 1);
        expect(reconciled.receiptId, isNotNull);

        // A replay after reconciliation neither re-executes nor duplicates.
        final replay = await adapter.dispatch(invocation);
        expect(replay.status, ToolCallStatus.succeeded);
        expect(replay.result, reconciled.result);
        expect(h.temp.openedCount, 1);
        expect(h.persistence.commitCalls, 1);
        expect(h.persistence.versionsFor(_owner, _ai, receipt.artifactId), hasLength(1));
        expect(h.persistence.cardCount, 1);
      },
    );

    test(
      'a commit that failed before applying reconciles to not_applied and '
      'sweeps the staged blob',
      () async {
        final h = _Harness();
        final adapter = _adapterFor(h);
        final invocation = _inv('call-fail', _args('docx'));
        h.persistence.nextCommitError = StateError('database unavailable');

        final done = await _approveAndDispatch(adapter, invocation);
        expect(done.status, ToolCallStatus.unknown);
        expect(h.temp.activeCount, 0);
        expect(h.persistence.stagedBlobCount, 1);
        expect(h.persistence.committedBlobCount, 0);

        final reconciled = await adapter.reconcile(invocation);
        expect(reconciled.status, ToolCallStatus.failed);
        expect(reconciled.errorCode, 'not_applied');
        expect(h.persistence.stagedBlobCount, 0);
        expect(h.persistence.committedBlobCount, 0);
        expect(h.persistence.receiptCount, 0);
        expect(h.persistence.cardCount, 0);
      },
    );
  });

  group('cancellation, revocation and quota cleanup', () {
    test('revocation before generation fails fast with no temp file', () async {
      final admission = StaticDocumentAdmission(
        allowed: false,
        denyCode: DocumentPipelineErrorCode.revoked,
      );
      final h = _Harness(admission: admission);
      final result = await h.run(_inv('call-1', _args('docx')));

      expect(result.succeeded, isFalse);
      expect(result.errorCode, DocumentPipelineErrorCode.revoked);
      expect(h.temp.openedCount, 0);
      expect(admission.requests, hasLength(1));
      expect(admission.requests.single.phase, DocumentAdmissionPhase.beforeGenerate);
      expect(h.persistence.storeBlobCalls, 0);
      expect(h.persistence.commitCalls, 0);
    });

    test('cancellation during generation deletes the temp file and commits nothing', () async {
      final temp = InMemoryDocumentTempArea();
      late _Harness h;
      final tempArea = _CancellingTempArea(temp, () {
        h.pipeline.cancel(_inv('call-cancel', _args('xlsx', ir: _xlsxIr(rows: 80))).logicalKey);
      });
      h = _Harness(
        tempArea: tempArea,
        chunkSize: 512,
      );
      // Big enough for several 512-byte slices even with cancel slicing.
      final bigRows = _xlsxIr(rows: 120);
      final invocation = _inv('call-cancel', _args('xlsx', ir: bigRows));
      final result = await h.run(invocation);

      expect(result.succeeded, isFalse);
      expect(result.errorCode, DocumentPipelineErrorCode.cancelled);
      expect(temp.openedCount, 1);
      expect(temp.activeCount, 0);
      expect(temp.deletedIds, hasLength(1));
      expect(h.persistence.storeBlobCalls, 0);
      expect(h.persistence.commitCalls, 0);
      expect(h.persistence.stagedBlobCount, 0);
      expect(h.persistence.committedBlobCount, 0);
      expect(h.persistence.receiptCount, 0);
      expect(h.persistence.cardCount, 0);
    });

    test('revocation after generation deletes the temp file and commits nothing', () async {
      final admission = StaticDocumentAdmission(
        onAdmit: (request) => request.phase == DocumentAdmissionPhase.beforeGenerate
            ? const DocumentAdmissionDecision.allow()
            : const DocumentAdmissionDecision.deny(
                DocumentPipelineErrorCode.revoked,
              ),
      );
      final h = _Harness(admission: admission);
      final result = await h.run(_inv('call-revoked', _args('docx')));

      expect(result.succeeded, isFalse);
      expect(result.errorCode, DocumentPipelineErrorCode.revoked);
      expect(
        admission.requests.map((r) => r.phase).toList(),
        [
          DocumentAdmissionPhase.beforeGenerate,
          DocumentAdmissionPhase.beforeCommit,
        ],
      );
      expect(h.temp.openedCount, 1);
      expect(h.temp.activeCount, 0);
      expect(h.temp.deletedIds, hasLength(1));
      expect(h.persistence.storeBlobCalls, 0);
      expect(h.persistence.commitCalls, 0);
      expect(h.persistence.receiptCount, 0);
      expect(h.persistence.cardCount, 0);
    });

    test('quota recheck before commit rejects with quota_exceeded and cleans up', () async {
      final admission = StaticDocumentAdmission(
        onAdmit: (request) => request.phase == DocumentAdmissionPhase.beforeGenerate
            ? const DocumentAdmissionDecision.allow()
            : const DocumentAdmissionDecision.deny(
                DocumentPipelineErrorCode.quotaExceeded,
              ),
      );
      final h = _Harness(admission: admission);
      final result = await h.run(_inv('call-quota', _args('markdown')));

      expect(result.succeeded, isFalse);
      expect(result.errorCode, DocumentPipelineErrorCode.quotaExceeded);
      expect(h.temp.activeCount, 0);
      expect(h.persistence.storeBlobCalls, 0);
      expect(h.persistence.commitCalls, 0);
      expect(h.persistence.cardCount, 0);
    });

    test('a store failure cleans the temp file and commits nothing', () async {
      final h = _Harness();
      h.persistence.nextStoreBlobError = StateError('disk full');
      final result = await h.run(_inv('call-store', _args('docx')));

      expect(result.succeeded, isFalse);
      expect(result.errorCode, DocumentPipelineErrorCode.documentStoreFailed);
      expect(h.temp.activeCount, 0);
      expect(h.persistence.stagedBlobCount, 0);
      expect(h.persistence.commitCalls, 0);
      expect(h.persistence.cardCount, 0);
    });
  });

  group('continue modification and version conflicts', () {
    test('baseArtifactId/baseVersion creates v2, keeps v1 and refreshes the same card', () async {
      final h = _Harness();
      final first = await h.run(_inv('call-v1', _args('docx')));
      expect(first.succeeded, isTrue);
      final v1 = DocumentReceipt.fromJson(first.output!);
      final v1Bytes = h.persistence.committedBytes(_owner, _ai, v1.artifactId, 1)!;

      final v2Invocation = _inv(
        'call-v2',
        _args(
          'docx',
          name: '周报-修订.docx',
          ir: _docxIr(text: '第二版正文'),
          baseArtifactId: v1.artifactId,
          baseVersion: 1,
        ),
      );
      final second = await h.run(v2Invocation);
      expect(second.succeeded, isTrue);
      final v2 = DocumentReceipt.fromJson(second.output!);
      expect(v2.artifactId, v1.artifactId);
      expect(v2.version, 2);
      expect(v2.previewRef, 'ref_${v1.artifactId}_v2');
      expect(v2.digest, isNot(v1.digest));

      final versions = h.persistence.versionsFor(_owner, _ai, v1.artifactId);
      expect(versions.map((v) => v.version).toList(), [1, 2]);
      expect(versions[0].sha256, v1.digest);
      expect(versions[1].sha256, v2.digest);
      expect(versions[1].baseVersion, 1);
      expect(versions[1].name, '周报-修订.docx');
      expect(h.persistence.committedBytes(_owner, _ai, v1.artifactId, 1), v1Bytes);
      expect(
        h.persistence.committedBytes(_owner, _ai, v1.artifactId, 2),
        isNot(v1Bytes),
      );

      final cards = await h.persistence.listOwnerCards(
        ownerId: _owner,
        aiProfileId: _ai,
      );
      expect(cards, hasLength(1));
      expect(cards.single.artifactId, v1.artifactId);
      expect(cards.single.version, 2);
      expect(cards.single.sha256, v2.digest);
      expect(cards.single.previewRef, v2.previewRef);
      expect(cards.single.name, '周报-修订.docx');

      final storedV2 = await h.persistence.findReceipt(v2Invocation.logicalKey);
      expect(storedV2!.baseVersion, 1);
      final storedV1 = await h.persistence.findReceipt(
        _inv('call-v1', _args('docx')).logicalKey,
      );
      expect(storedV1!.version, 1);
      expect(h.persistence.committedBlobCount, 2);
      expect(h.temp.activeCount, 0);
      expect(h.temp.deletedIds, hasLength(2));
    });

    test('an old baseVersion fails artifact_version_conflict before generating', () async {
      final h = _Harness();
      final v1 = DocumentReceipt.fromJson(
        (await h.run(_inv('call-v1', _args('docx')))).output!,
      );
      final v2 = await h.run(
        _inv(
          'call-v2',
          _args(
            'docx',
            ir: _docxIr(text: '第二版'),
            baseArtifactId: v1.artifactId,
            baseVersion: 1,
          ),
        ),
      );
      expect(v2.succeeded, isTrue);

      final stale = await h.run(
        _inv(
          'call-v3',
          _args(
            'docx',
            ir: _docxIr(text: '基于旧版'),
            baseArtifactId: v1.artifactId,
            baseVersion: 1,
          ),
        ),
      );
      expect(stale.succeeded, isFalse);
      expect(stale.errorCode, DocumentPipelineErrorCode.artifactVersionConflict);
      expect(h.temp.openedCount, 2);
      expect(h.persistence.storeBlobCalls, 2);
      expect(h.persistence.commitCalls, 2);
      expect(h.persistence.versionsFor(_owner, _ai, v1.artifactId), hasLength(2));
      final cards = await h.persistence.listOwnerCards(
        ownerId: _owner,
        aiProfileId: _ai,
      );
      expect(cards.single.version, 2);
    });

    test('an unknown baseArtifactId fails artifact_version_conflict', () async {
      final h = _Harness();
      final result = await h.run(
        _inv(
          'call-1',
          _args(
            'docx',
            baseArtifactId: 'doc_unknown_artifact',
            baseVersion: 1,
          ),
        ),
      );
      expect(result.succeeded, isFalse);
      expect(result.errorCode, DocumentPipelineErrorCode.artifactVersionConflict);
      expect(h.temp.openedCount, 0);
      expect(h.persistence.commitCalls, 0);
    });

    test('concurrent modifications: one wins, the loser is a version conflict and its blob is discarded', () async {
      final gated = _GatedAdmission();
      final h = _Harness(admission: gated);
      final v1 = DocumentReceipt.fromJson(
        (await h.run(_inv('call-v1', _args('docx')))).output!,
      );
      // Only the two racing modifications should be parked at the gate.
      gated.beforeCommitCalls = 0;

      final first = h.run(
        _inv(
          'call-v2a',
          _args(
            'docx',
            ir: _docxIr(text: '修订A'),
            baseArtifactId: v1.artifactId,
            baseVersion: 1,
          ),
        ),
      );
      final second = h.run(
        _inv(
          'call-v2b',
          _args(
            'docx',
            ir: _docxIr(text: '修订B'),
            baseArtifactId: v1.artifactId,
            baseVersion: 1,
          ),
        ),
      );

      final winner = await first;
      await gated.secondArrived.future;
      gated.release.complete();
      final loser = await second;

      expect(winner.succeeded, isTrue);
      expect(loser.succeeded, isFalse);
      expect(loser.errorCode, DocumentPipelineErrorCode.artifactVersionConflict);
      expect(DocumentReceipt.fromJson(winner.output!).version, 2);

      final versions = h.persistence.versionsFor(_owner, _ai, v1.artifactId);
      expect(versions.map((v) => v.version).toList(), [1, 2]);
      expect(h.persistence.cardCount, 1);
      final cards = await h.persistence.listOwnerCards(
        ownerId: _owner,
        aiProfileId: _ai,
      );
      expect(cards.single.version, 2);
      expect(h.persistence.committedBlobCount, 2);
      expect(h.persistence.stagedBlobCount, 0);
      expect(h.persistence.discardBlobCalls, 1);
      expect(h.temp.activeCount, 0);
      expect(h.temp.deletedIds, hasLength(3));
    });
  });

  group('request validation and budgets', () {
    test('invalid IR and format/kind mismatches are rejected before generating', () async {
      final h = _Harness();
      final badIr = await h.run(
        _inv(
          'call-bad-ir',
          _args('docx', ir: {'schemaVersion': 2, 'kind': 'docx'}),
        ),
      );
      expect(badIr.succeeded, isFalse);
      expect(badIr.errorCode, DocumentPipelineErrorCode.invalidDocumentIr);

      final mismatch = await h.run(
        _inv('call-mismatch', _args('docx', ir: _markdownIr())),
      );
      expect(mismatch.succeeded, isFalse);
      expect(mismatch.errorCode, DocumentPipelineErrorCode.formatMismatch);

      final rtf = await h.run(
        _inv(
          'call-rtf',
          {
            'format': 'rtf',
            'name': 'legacy.rtf',
            'ir': {'schemaVersion': 1, 'kind': 'rtf', 'text': 'x'},
          },
        ),
      );
      expect(rtf.succeeded, isFalse);
      expect(rtf.errorCode, DocumentPipelineErrorCode.invalidArguments);

      expect(h.temp.openedCount, 0);
      expect(h.persistence.storeBlobCalls, 0);
      expect(h.persistence.commitCalls, 0);
    });

    test('unsafe names, partial base references and bad targets are rejected', () async {
      final h = _Harness();
      final badArguments = <String, Map<String, Object?>>{
        'path traversal': _args('docx', name: '../evil.docx'),
        'separator': _args('docx', name: 'a/b.docx'),
        'control char': _args('docx', name: 'a\u0000b.docx'),
        'empty name': _args('docx', name: ''),
        'long name': _args('docx', name: '${'x' * 201}.docx'),
        'leading space': _args('docx', name: ' 周报.docx'),
        'base id only': _args('docx', baseArtifactId: 'doc_abc'),
        'base version only': _args('docx', baseVersion: 1),
        'bad base id': _args(
          'docx',
          baseArtifactId: 'bad id!',
          baseVersion: 1,
        ),
        'empty target conversation': _args(
          'docx',
          target: {'conversationId': ''},
        ),
        'extra target key': _args(
          'docx',
          target: {'conversationId': 'conv-1', 'extra': true},
        ),
      };
      final expectedCodes = <String, String>{
        'path traversal': DocumentPipelineErrorCode.invalidName,
        'separator': DocumentPipelineErrorCode.invalidName,
        'control char': DocumentPipelineErrorCode.invalidName,
        'empty name': DocumentPipelineErrorCode.invalidName,
        'long name': DocumentPipelineErrorCode.invalidName,
        'leading space': DocumentPipelineErrorCode.invalidName,
        'base id only': DocumentPipelineErrorCode.invalidArguments,
        'base version only': DocumentPipelineErrorCode.invalidArguments,
        'bad base id': DocumentPipelineErrorCode.invalidArtifactId,
        'empty target conversation': DocumentPipelineErrorCode.invalidArguments,
        'extra target key': DocumentPipelineErrorCode.invalidArguments,
      };
      var index = 0;
      for (final entry in badArguments.entries) {
        final result = await h.run(_inv('call-bad-${index++}', entry.value));
        expect(result.succeeded, isFalse, reason: entry.key);
        expect(result.errorCode, expectedCodes[entry.key], reason: entry.key);
      }
      expect(h.temp.openedCount, 0);
      expect(h.persistence.commitCalls, 0);
    });

    test('aggregate budgets are enforced before or during generation', () async {
      final cellBudget = _Harness(
        budgets: const DocumentBudgets(maxTotalCells: 5),
      );
      final tooManyCells = await cellBudget.run(
        _inv('call-cells', _args('xlsx')),
      );
      expect(tooManyCells.succeeded, isFalse);
      expect(
        tooManyCells.errorCode,
        DocumentPipelineErrorCode.documentBudgetExceeded,
      );
      expect(cellBudget.temp.openedCount, 0);
      expect(cellBudget.persistence.commitCalls, 0);

      final byteBudget = _Harness(
        budgets: const DocumentBudgets(maxOutputBytes: 200),
      );
      final tooManyBytes = await byteBudget.run(
        _inv('call-bytes', _args('docx')),
      );
      expect(tooManyBytes.succeeded, isFalse);
      expect(
        tooManyBytes.errorCode,
        DocumentPipelineErrorCode.documentBudgetExceeded,
      );
      expect(byteBudget.temp.openedCount, 1);
      expect(byteBudget.temp.activeCount, 0);
      expect(byteBudget.temp.deletedIds, hasLength(1));
      expect(byteBudget.persistence.storeBlobCalls, 0);
      expect(byteBudget.persistence.commitCalls, 0);
      expect(byteBudget.persistence.cardCount, 0);
    });

    test('direct request decoding rejects unsupported formats and extra keys', () {
      expect(
        () => DocumentCreateRequest.fromArguments(
          ownerId: _owner,
          aiProfileId: _ai,
          arguments: {
            'format': 'rtf',
            'name': 'legacy.rtf',
            'ir': {'schemaVersion': 1, 'kind': 'rtf', 'text': 'x'},
          },
        ),
        throwsA(
          isA<DocumentArgumentException>().having(
            (error) => error.code,
            'code',
            DocumentPipelineErrorCode.unsupportedFormat,
          ),
        ),
      );
      expect(
        () => DocumentCreateRequest.fromArguments(
          ownerId: _owner,
          aiProfileId: _ai,
          arguments: {
            'format': 'markdown',
            'name': 'a.md',
            'ir': _markdownIr(),
            'extra': true,
          },
        ),
        throwsA(
          isA<DocumentArgumentException>().having(
            (error) => error.code,
            'code',
            DocumentPipelineErrorCode.invalidArguments,
          ),
        ),
      );
    });
  });

  group('preview', () {
    test('shows target, content overview, estimate and source within 280 runes', () {
      final request = DocumentCreateRequest.fromArguments(
        ownerId: _owner,
        aiProfileId: _ai,
        arguments: _args(
          'docx',
          baseArtifactId: 'doc_abc',
          baseVersion: 1,
          target: {'conversationId': 'conv-9'},
        ),
      );
      final ir = validateDocumentIr(request.ir);
      final preview = buildDocumentPreview(
        request: request,
        ir: ir,
        source: 'agent:$_ai/$_run/call-1',
      );

      expect(preview.target, 'conversation:conv-9');
      expect(preview.name, '周报.docx');
      expect(preview.format, 'docx');
      expect(preview.summary, '标题《周报》· 3 段');
      expect(preview.source, 'agent:$_ai/$_run/call-1');
      expect(preview.estimatedBytes, greaterThan(0));
      expect(preview.baseArtifactId, 'doc_abc');
      expect(preview.baseVersion, 1);
      expect(preview.text, contains('conv-9'));
      expect(preview.text, contains('发送需单独审批'));
      expect(preview.text, contains('来源：agent:$_ai/$_run/call-1'));
      expect(preview.text, contains('估算'));
      expect(preview.text, contains('续改 doc_abc v1'));
      expect(preview.text.runes.length, lessThanOrEqualTo(kDocumentPreviewMaxRunes));
      expect(preview.toJson()['target'], 'conversation:conv-9');

      final libraryPreview = buildDocumentPreview(
        request: DocumentCreateRequest.fromArguments(
          ownerId: _owner,
          aiProfileId: _ai,
          arguments: _args('xlsx'),
        ),
        ir: validateDocumentIr(_xlsxIr()),
      );
      expect(libraryPreview.target, 'library');
      expect(libraryPreview.text, isNot(contains('发送需单独审批')));
      expect(libraryPreview.summary, contains('1 张表'));
    });

    test('truncates long previews and never includes the document body', () {
      final body = 'SECRET_BODY_MARKER ${'敏感正文' * 200}';
      final request = DocumentCreateRequest.fromArguments(
        ownerId: _owner,
        aiProfileId: _ai,
        arguments: _args(
          'markdown',
          name: '${'长' * 180}.md',
          ir: _markdownIr(text: body),
          target: {'conversationId': 'conv-${'9' * 80}'},
        ),
      );
      final preview = buildDocumentPreview(
        request: request,
        ir: validateDocumentIr(request.ir),
        source: 'agent:${'source-' * 80}',
        maxRunes: 120,
      );
      expect(preview.text.runes.length, lessThanOrEqualTo(120));
      expect(preview.text.endsWith('…'), isTrue);
      expect(preview.text, isNot(contains('SECRET_BODY_MARKER')));
      expect(preview.text, isNot(contains('敏感正文')));

      expect(truncateRunes('abcdef', 4), 'abc…');
      expect(truncateRunes('abc', 3), 'abc');
      expect(truncateRunes('😀😀😀', 2), '😀…');
      expect(truncateRunes('😀😀😀', 3), '😀😀😀');
      expect(truncateRunes('abc', 1), '…');
      expect(formatDocumentBytes(123), '123 B');
      expect(formatDocumentBytes(4710), '4.6 KiB');
      expect(formatDocumentBytes(2202009), '2.1 MiB');
    });
  });
}
