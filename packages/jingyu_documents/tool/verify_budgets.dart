// Exercises the D1 aggregate budgets on real generation inputs and writes a
// machine-readable report (acceptance at the limit, controlled rejection past
// the limit, partial-output discipline on abort).
//
// Run from packages/jingyu_documents:
//   dart run tool/verify_budgets.dart [evidence-output-dir]
import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:jingyu_documents/jingyu_documents.dart';

Future<({int bytes, int chunks, Object? error, int elapsedMs})> runWrite(
  DocumentIr ir, {
  DocumentBudgets budgets = DocumentBudgets.defaults,
  int chunkSize = 65536,
  DocumentCancelToken? cancel,
  int cancelAfterChunks = -1,
}) async {
  final watch = Stopwatch()..start();
  var bytes = 0;
  var chunks = 0;
  Object? error;
  try {
    await for (final chunk in writeDocument(
      ir,
      budgets: budgets,
      chunkSize: chunkSize,
      cancel: cancel,
    )) {
      bytes += chunk.length;
      chunks++;
      if (cancel != null && chunks == cancelAfterChunks) cancel.cancel();
    }
  } catch (e) {
    error = e;
  }
  watch.stop();
  return (
    bytes: bytes,
    chunks: chunks,
    error: error,
    elapsedMs: watch.elapsedMilliseconds,
  );
}

Map<String, Object?> describe(Object? error) {
  if (error == null) return {'error': null};
  if (error is DocumentBudgetException) {
    return {
      'error': 'DocumentBudgetException',
      'budget': error.budget.name,
      'limit': error.limit,
      'actual': error.actual,
    };
  }
  if (error is DocumentCancelledException) {
    return {'error': 'DocumentCancelledException'};
  }
  return {'error': error.runtimeType.toString(), 'message': '$error'};
}

DocxIr maxDocx({int paragraphs = maxDocxParagraphs, int textLength = 900}) =>
    DocxIr(
      title: '容量测试',
      paragraphs: List.generate(
        paragraphs,
        (i) => DocxParagraph(text: '段$i ${'中' * textLength}'),
      ),
    );

XlsxIr xlsxCells(int cells, {int columns = 20}) {
  final rows = <List<XlsxCell>>[];
  var left = cells;
  while (left > 0) {
    final width = left >= columns ? columns : left;
    rows.add(List<XlsxCell>.generate(
      width,
      (c) => XlsxTextCell('值${rows.length}_$c'),
    ));
    left -= width;
  }
  return XlsxIr(sheets: [XlsxSheet(name: '容量', rows: rows)]);
}

PptxIr maxPptx() => PptxIr(slides: [
      for (var s = 0; s < maxPptxSlides; s++)
        PptxSlide(
          title: '第${s + 1}页',
          bullets: List.generate(maxPptxBullets, (b) => '要点$b ${'文' * 40}'),
        ),
    ]);

Future<void> main(List<String> args) async {
  final outDir = Directory(
    args.isNotEmpty
        ? args.first
        : '../../apps/client_flutter/evidence/r3/batch1/D1',
  )..createSync(recursive: true);

  final results = <Map<String, Object?>>[];
  void record(
    String name,
    String expected,
    ({int bytes, int chunks, Object? error, int elapsedMs}) run, {
    required bool passed,
    String? note,
  }) {
    results.add({
      'case': name,
      'expected': expected,
      'observedBytes': run.bytes,
      'observedChunks': run.chunks,
      'elapsedMs': run.elapsedMs,
      ...describe(run.error),
      'passed': passed,
      'note': ?note,
    });
    stdout.writeln('${passed ? 'PASS' : 'FAIL'} $name ${describe(run.error)}');
  }

  // 1. Maximum supported inputs are accepted inside the default budgets.
  final docx = await runWrite(maxDocx());
  record(
    'docx-2000-paragraphs-accepted',
    'accepted, bytes <= 16 MiB',
    docx,
    passed: docx.error == null && docx.bytes <= kMaxDocumentOutputBytes,
  );
  final xlsxAtLimit = await runWrite(xlsxCells(100000));
  record(
    'xlsx-100000-cells-accepted',
    'accepted',
    xlsxAtLimit,
    passed: xlsxAtLimit.error == null && xlsxAtLimit.bytes > 0,
  );
  final xlsxOver = await runWrite(xlsxCells(100020));
  record(
    'xlsx-100020-cells-rejected',
    'DocumentBudgetException(totalCells) before any chunk',
    xlsxOver,
    passed: xlsxOver.error is DocumentBudgetException &&
        (xlsxOver.error as DocumentBudgetException).budget ==
            DocumentBudgetKind.totalCells &&
        xlsxOver.chunks == 0,
  );
  final pptx = await runWrite(maxPptx());
  record(
    'pptx-100-slides-50-bullets-accepted',
    'accepted, bytes <= 16 MiB',
    pptx,
    passed: pptx.error == null && pptx.bytes <= kMaxDocumentOutputBytes,
  );

  // 2. Total text budget for the text formats.
  final mdAtLimit = await runWrite(MarkdownIr(text: 'a' * 2000000));
  record(
    'markdown-2000000-code-units-accepted',
    'accepted (2,000,000 UTF-8 bytes)',
    mdAtLimit,
    passed: mdAtLimit.error == null && mdAtLimit.bytes == 2000000,
  );
  final mdOver = await runWrite(MarkdownIr(text: 'a' * 2000001));
  record(
    'markdown-2000001-code-units-rejected',
    'DocumentBudgetException(totalTextCodeUnits) before any chunk',
    mdOver,
    passed: mdOver.error is DocumentBudgetException &&
        (mdOver.error as DocumentBudgetException).budget ==
            DocumentBudgetKind.totalTextCodeUnits &&
        mdOver.chunks == 0,
  );
  final docxTextOver = await runWrite(
    DocxIr(
      title: '超长',
      paragraphs: List.generate(
        maxDocxParagraphs,
        (i) => DocxParagraph(text: '段$i ${'中' * 1200}'),
      ),
    ),
  );
  record(
    'docx-over-2m-code-units-rejected',
    'DocumentBudgetException(totalTextCodeUnits) before any chunk',
    docxTextOver,
    passed: docxTextOver.error is DocumentBudgetException &&
        (docxTextOver.error as DocumentBudgetException).budget ==
            DocumentBudgetKind.totalTextCodeUnits &&
        docxTextOver.chunks == 0,
  );

  // 3. Output byte budget, exact limit and one byte below it.
  const small = HtmlIr(title: '字节', blocks: [HtmlParagraphBlock(text: '正文')]);
  final full = await runWrite(small);
  final exact = await runWrite(
    small,
    budgets: DocumentBudgets(maxOutputBytes: full.bytes),
  );
  record(
    'html-output-budget-exact-limit-accepted',
    'accepted at exactly maxOutputBytes',
    exact,
    passed: exact.error == null && exact.bytes == full.bytes,
  );
  final below = await runWrite(
    small,
    budgets: DocumentBudgets(maxOutputBytes: full.bytes - 1),
    chunkSize: 32,
  );
  record(
    'html-output-budget-minus-one-rejected',
    'DocumentBudgetException(outputBytes); consumer never exceeds the budget',
    below,
    passed: below.error is DocumentBudgetException &&
        (below.error as DocumentBudgetException).budget ==
            DocumentBudgetKind.outputBytes &&
        below.bytes <= full.bytes - 1,
  );
  final capped = await runWrite(
    maxDocx(paragraphs: 400),
    budgets: const DocumentBudgets(maxOutputBytes: 4096),
    chunkSize: 256,
  );
  record(
    'docx-small-output-cap-rejected',
    'DocumentBudgetException(outputBytes); partial output only',
    capped,
    passed: capped.error is DocumentBudgetException &&
        capped.bytes <= 4096,
  );

  // 4. Time budget: abort and completion; consumer time is not charged.
  final zeroTime = await runWrite(
    MarkdownIr(text: 'a' * 400000),
    budgets: const DocumentBudgets(writeTimeBudget: Duration.zero),
    chunkSize: 1024,
  );
  record(
    'markdown-zero-time-budget-aborts',
    'DocumentBudgetException(writeTime); partial output only',
    zeroTime,
    passed: zeroTime.error is DocumentBudgetException &&
        (zeroTime.error as DocumentBudgetException).budget ==
            DocumentBudgetKind.writeTime &&
        zeroTime.bytes < 400000,
  );
  final generous = await runWrite(
    xlsxCells(100000),
    budgets: const DocumentBudgets(
      writeTimeBudget: Duration(seconds: 30),
    ),
  );
  record(
    'xlsx-100000-cells-generous-time-budget',
    'accepted',
    generous,
    passed: generous.error == null,
  );

  var slowBytes = 0;
  Object? slowError;
  final slowWatch = Stopwatch()..start();
  try {
    await for (final chunk in writeDocument(
      const HtmlIr(
        title: '慢读者',
        blocks: [
          HtmlParagraphBlock(text: '段落内容 <&> 长一点'),
        ],
      ),
      chunkSize: 64,
      budgets: const DocumentBudgets(
        writeTimeBudget: Duration(milliseconds: 50),
      ),
    )) {
      slowBytes += chunk.length;
      await Future<void>.delayed(const Duration(milliseconds: 5));
    }
  } catch (e) {
    slowError = e;
  }
  slowWatch.stop();
  results.add({
    'case': 'consumer-backpressure-not-charged',
    'expected': 'no writeTime error even though wall clock exceeds 50 ms',
    'observedBytes': slowBytes,
    'wallClockMs': slowWatch.elapsedMilliseconds,
    ...describe(slowError),
    'passed': slowError == null && slowWatch.elapsedMilliseconds > 50,
  });
  stdout.writeln(
    '${slowError == null ? 'PASS' : 'FAIL'} consumer-backpressure-not-charged',
  );

  // 5. Cancellation cleanup: no complete document after cancel.
  final token = DocumentCancelToken();
  final cancelled = await runWrite(
    MarkdownIr(text: 'a' * 300000),
    chunkSize: 512,
    cancel: token,
    cancelAfterChunks: 1,
  );
  record(
    'markdown-cancel-after-first-chunk',
    'DocumentCancelledException; partial output only',
    cancelled,
    passed: cancelled.error is DocumentCancelledException &&
        cancelled.bytes < 300000,
  );

  final allPassed = results.every((r) => r['passed'] == true);
  final report = {
    'unit': 'R3/D1',
    'runtime': Platform.executable.toLowerCase().endsWith('dart.exe')
        ? 'vm'
        : 'aot',
    'dartVersion': Platform.version,
    'os': Platform.operatingSystem,
    'budgets': {
      'maxTotalCells': kMaxDocumentCells,
      'maxTotalTextCodeUnits': kMaxDocumentTextCodeUnits,
      'maxOutputBytes': kMaxDocumentOutputBytes,
      'maxUnpackedBytes': kMaxDocumentUnpackedBytes,
      'maxEntryBytes': kMaxDocumentEntryBytes,
      'writeTimeBudgetMs': kDefaultWriteTimeBudget.inMilliseconds,
    },
    'note': 'elapsedMs includes consumer time; the writeTime budget itself '
        'pauses while the consumer processes a chunk. Rejections before any '
        'chunk prove the pre-check; partial bytes on abort must be discarded '
        'by the caller.',
    'cases': results,
    'allPassed': allPassed,
  };
  final file = File('${outDir.path}/budget-report.json');
  file.writeAsStringSync(
    '${const JsonEncoder.withIndent('  ').convert(report)}\n',
  );
  stdout.writeln('allPassed=$allPassed -> ${file.path}');
  if (!allPassed) exitCode = 1;
}
