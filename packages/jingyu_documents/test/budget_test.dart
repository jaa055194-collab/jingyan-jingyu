import 'dart:async';
import 'dart:typed_data';

import 'package:jingyu_documents/jingyu_documents.dart';
import 'package:test/test.dart';

Future<List<int>> collectBytes(Stream<List<int>> stream) async {
  final builder = BytesBuilder(copy: false);
  await for (final chunk in stream) {
    builder.add(chunk);
  }
  return builder.takeBytes();
}

Future<DocumentBudgetException> expectBudget(
  Future<void> Function() body,
  DocumentBudgetKind kind,
) async {
  try {
    await body();
  } on DocumentBudgetException catch (error) {
    expect(error.budget, kind);
    return error;
  }
  fail('expected DocumentBudgetException(${kind.name})');
}

MarkdownIr markdownOf(int codeUnits) =>
    MarkdownIr(text: 'a' * codeUnits);

XlsxIr xlsxWithCells(int cells, {int columns = 256}) {
  // `cells` counted exactly by making full rows plus one partial row.
  final rows = <List<XlsxCell>>[];
  var left = cells;
  while (left > 0) {
    final width = left >= columns ? columns : left;
    rows.add(List<XlsxCell>.filled(width, const XlsxEmptyCell()));
    left -= width;
  }
  return XlsxIr(sheets: [XlsxSheet(name: 'S', rows: rows)]);
}

void main() {
  group('budget constants match the D0 decision record', () {
    test('documented defaults', () {
      const budgets = DocumentBudgets.defaults;
      expect(kMaxDocumentCells, 100000);
      expect(kMaxDocumentTextCodeUnits, 2000000);
      expect(kMaxDocumentOutputBytes, 16 * 1024 * 1024);
      expect(kMaxDocumentUnpackedBytes, 64 * 1024 * 1024);
      expect(kMaxDocumentEntryBytes, 16 * 1024 * 1024);
      expect(kDefaultWriteTimeBudget, const Duration(seconds: 5));
      expect(budgets.maxTotalCells, kMaxDocumentCells);
      expect(budgets.maxTotalTextCodeUnits, kMaxDocumentTextCodeUnits);
      expect(budgets.maxOutputBytes, kMaxDocumentOutputBytes);
      expect(budgets.writeTimeBudget, kDefaultWriteTimeBudget);
    });
  });

  group('measureDocumentUsage', () {
    test('docx counts title + paragraphs', () {
      final usage = measureDocumentUsage(
        const DocxIr(
          title: '标题',
          paragraphs: [
            DocxParagraph(text: '甲'),
            DocxParagraph(text: '乙乙', style: 'bullet'),
          ],
        ),
      );
      expect(usage.totalCells, 0);
      expect(usage.totalTextCodeUnits, 5);
    });

    test('xlsx counts all cells including empty ones', () {
      final usage = measureDocumentUsage(
        const XlsxIr(sheets: [
          XlsxSheet(name: '表一', rows: [
            [XlsxTextCell('甲'), XlsxEmptyCell(), XlsxNumberCell(1)],
            [XlsxFormulaCell('SUM(A1:A2)')],
          ]),
        ]),
      );
      expect(usage.totalCells, 4);
      // sheet name 2 + text 1 + number allowance 20 + formula 10.
      expect(usage.totalTextCodeUnits, 33);
    });

    test('pptx counts titles + bullets', () {
      final usage = measureDocumentUsage(
        const PptxIr(slides: [
          PptxSlide(title: '一', bullets: ['二', '三']),
          PptxSlide(title: '四', bullets: []),
        ]),
      );
      expect(usage.totalTextCodeUnits, 4);
    });

    test('html counts title + block text', () {
      final usage = measureDocumentUsage(
        const HtmlIr(title: '题', blocks: [
          HtmlHeadingBlock(text: '标', level: 2),
          HtmlParagraphBlock(text: '文'),
          HtmlListBlock(items: ['甲', '乙乙']),
        ]),
      );
      expect(usage.totalTextCodeUnits, 6);
    });

    test('markdown counts source code units', () {
      expect(measureDocumentUsage(markdownOf(12)).totalTextCodeUnits, 12);
    });
  });

  group('enforceDocumentBudgets', () {
    test('xlsx cell budget is inclusive at the limit and rejects +1', () {
      const budgets = DocumentBudgets(maxTotalCells: 10);
      enforceDocumentBudgets(xlsxWithCells(10, columns: 4), budgets: budgets);
      expect(
        () => enforceDocumentBudgets(xlsxWithCells(11, columns: 4),
            budgets: budgets),
        throwsA(isA<DocumentBudgetException>()
            .having((e) => e.budget, 'budget', DocumentBudgetKind.totalCells)
            .having((e) => e.limit, 'limit', 10)
            .having((e) => e.actual, 'actual', 11)),
      );
    });

    test('defaults reject 100,001 xlsx cells', () {
      final ir = xlsxWithCells(100001, columns: 21);
      expect(
        () => enforceDocumentBudgets(ir),
        throwsA(isA<DocumentBudgetException>()
            .having((e) => e.budget, 'budget', DocumentBudgetKind.totalCells)),
      );
      expect(xlsxWithCells(100000, columns: 20).sheets.first.rows.length, 5000);
      enforceDocumentBudgets(xlsxWithCells(100000, columns: 20));
    });

    test('xlsx text is governed by cells, not the 2M text budget', () {
      const budgets = DocumentBudgets(
        maxTotalCells: 1000,
        maxTotalTextCodeUnits: 5,
      );
      final ir = XlsxIr(sheets: [
        XlsxSheet(name: 'S', rows: [
          [const XlsxTextCell('0123456789')],
        ]),
      ]);
      enforceDocumentBudgets(ir, budgets: budgets);
    });

    test('docx / pptx / html / markdown total text rejects +1', () {
      const budgets = DocumentBudgets(maxTotalTextCodeUnits: 5);
      final cases = <DocumentIr>[
        const DocxIr(title: 'ab', paragraphs: [DocxParagraph(text: 'cde')]),
        const PptxIr(slides: [
          PptxSlide(title: 'ab', bullets: ['cde']),
        ]),
        const HtmlIr(title: 'ab', blocks: [HtmlParagraphBlock(text: 'cde')]),
        markdownOf(5),
      ];
      for (final ir in cases) {
        enforceDocumentBudgets(ir, budgets: budgets);
        final over = switch (ir) {
          DocxIr() => const DocxIr(
              title: 'ab', paragraphs: [DocxParagraph(text: 'cdef')]),
          PptxIr() => const PptxIr(slides: [
                PptxSlide(title: 'ab', bullets: ['cdef']),
              ]),
          HtmlIr() => const HtmlIr(
              title: 'ab', blocks: [HtmlParagraphBlock(text: 'cdef')]),
          MarkdownIr() => markdownOf(6),
          XlsxIr() => throw StateError('unreachable'),
        };
        expect(
          () => enforceDocumentBudgets(over, budgets: budgets),
          throwsA(isA<DocumentBudgetException>().having(
              (e) => e.budget, 'budget', DocumentBudgetKind.totalTextCodeUnits)),
          reason: ir.kind,
        );
      }
    });

    test('defaults reject 2,000,001 markdown code units', () {
      expect(
        () => enforceDocumentBudgets(markdownOf(2000001)),
        throwsA(isA<DocumentBudgetException>().having(
            (e) => e.budget, 'budget', DocumentBudgetKind.totalTextCodeUnits)),
      );
      enforceDocumentBudgets(markdownOf(2000000));
    });
  });

  group('writeDocument structural budgets', () {
    test('rejects over-budget documents before yielding any chunk', () async {
      for (final (ir, kind) in <(DocumentIr, DocumentBudgetKind)>[
        (
          xlsxWithCells(11, columns: 4),
          DocumentBudgetKind.totalCells,
        ),
        (markdownOf(11), DocumentBudgetKind.totalTextCodeUnits),
      ]) {
        final chunks = <List<int>>[];
        Object? error;
        try {
          await for (final chunk in writeDocument(ir,
              budgets: const DocumentBudgets(
                maxTotalCells: 10,
                maxTotalTextCodeUnits: 10,
              ))) {
            chunks.add(chunk);
          }
        } catch (e) {
          error = e;
        }
        expect(error, isA<DocumentBudgetException>(), reason: kind.name);
        expect((error as DocumentBudgetException).budget, kind);
        expect(chunks, isEmpty, reason: 'no partial bytes before pre-check');
      }
    });

    test('xlsx does not use the total text budget', () async {
      final ir = XlsxIr(sheets: [
        XlsxSheet(name: 'S', rows: [
          [const XlsxTextCell('0123456789')],
        ]),
      ]);
      final bytes = await collectBytes(writeDocument(ir,
          budgets: const DocumentBudgets(maxTotalTextCodeUnits: 5)));
      expect(bytes, isNotEmpty);
    });
  });

  group('writeDocument output byte budget', () {
    test('exact limit passes for every format; limit-1 rejects without overflow',
        () async {
      final docs = <DocumentIr>[
        markdownOf(100),
        const HtmlIr(title: '标题', blocks: [HtmlParagraphBlock(text: '正文')]),
        const DocxIr(title: '标题', paragraphs: [DocxParagraph(text: '正文')]),
        const PptxIr(slides: [
          PptxSlide(title: '标题', bullets: ['要点一', '要点二']),
        ]),
        const XlsxIr(sheets: [
          XlsxSheet(name: '表', rows: [
            [XlsxTextCell('甲'), XlsxTextCell('乙')],
          ]),
        ]),
      ];
      for (final ir in docs) {
        final full = await collectBytes(writeDocument(ir));
        final exact = await collectBytes(writeDocument(
          ir,
          budgets: DocumentBudgets(maxOutputBytes: full.length),
        ));
        expect(exact, full, reason: '${ir.kind}: exact budget is inclusive');

        final chunks = <List<int>>[];
        Object? error;
        try {
          await for (final chunk in writeDocument(
            ir,
            chunkSize: 32,
            budgets: DocumentBudgets(maxOutputBytes: full.length - 1),
          )) {
            chunks.add(chunk);
          }
        } catch (e) {
          error = e;
        }
        expect(error, isA<DocumentBudgetException>(), reason: ir.kind);
        final budgetError = error as DocumentBudgetException;
        expect(budgetError.budget, DocumentBudgetKind.outputBytes);
        expect(budgetError.limit, full.length - 1);
        expect(budgetError.actual, greaterThan(full.length - 1));
        final yielded = chunks.fold<int>(0, (sum, c) => sum + c.length);
        expect(yielded, lessThanOrEqualTo(full.length - 1),
            reason: '${ir.kind}: no chunk may push the consumer over budget');
      }
    });

    test('zero byte budget rejects markdown without yielding', () async {
      final chunks = <List<int>>[];
      Object? error;
      try {
        await for (final chunk in writeDocument(
          markdownOf(10),
          budgets: const DocumentBudgets(maxOutputBytes: 0),
        )) {
          chunks.add(chunk);
        }
      } catch (e) {
        error = e;
      }
      expect(error, isA<DocumentBudgetException>());
      expect((error as DocumentBudgetException).budget,
          DocumentBudgetKind.outputBytes);
      expect(chunks, isEmpty);
    });

    test('negative byte budget is a configuration error', () async {
      expect(
        () => collectBytes(writeDocument(markdownOf(1),
            budgets: const DocumentBudgets(maxOutputBytes: -1))),
        throwsA(isA<DocumentWriteException>()),
      );
    });

    test('the largest supported documents fit the default byte budget',
        () async {
      final docx = DocxIr(
        title: '容量',
        paragraphs: List.generate(
          maxDocxParagraphs,
          (i) => DocxParagraph(text: '段$i ${'中' * 490}'),
        ),
      );
      final xlsx = XlsxIr(sheets: [
        for (var s = 0; s < 4; s++)
          XlsxSheet(
            name: '表$s',
            rows: List.generate(
              5000,
              (r) => List<XlsxCell>.generate(
                5,
                (c) => XlsxTextCell('值${s}_${r}_$c'),
              ),
            ),
          ),
      ]);
      final pptx = PptxIr(slides: [
        for (var s = 0; s < maxPptxSlides; s++)
          PptxSlide(
            title: '第$s页',
            bullets: List.generate(maxPptxBullets, (b) => '要点$b ${'文' * 20}'),
          ),
      ]);
      for (final ir in <DocumentIr>[docx, xlsx, pptx]) {
        final bytes = await collectBytes(writeDocument(ir));
        expect(bytes.length, lessThanOrEqualTo(kMaxDocumentOutputBytes),
            reason: ir.kind);
      }
      expect((await collectBytes(writeDocument(xlsx))).length,
          lessThanOrEqualTo(kMaxDocumentOutputBytes));
    });

    test('consumer backpressure is not charged to the write-time budget',
        () async {
      final ir = HtmlIr(
        title: '慢读者',
        blocks: [
          for (var i = 0; i < 300; i++)
            const HtmlParagraphBlock(text: '段落内容 <&> 长一点'),
        ],
      );
      final chunks = <List<int>>[];
      await for (final chunk in writeDocument(
        ir,
        chunkSize: 256,
        budgets: const DocumentBudgets(
          writeTimeBudget: Duration(milliseconds: 50),
        ),
      )) {
        chunks.add(chunk);
        await Future<void>.delayed(const Duration(milliseconds: 3));
      }
      expect(chunks.length, greaterThan(5));
      final bytes = await collectBytes(writeDocument(ir));
      expect(chunks.fold<int>(0, (s, c) => s + c.length), bytes.length);
    });
  });

  group('writeDocument time budget', () {
    test('zero time budget aborts a multi-chunk document', () async {
      final ir = markdownOf(400000);
      final chunks = <List<int>>[];
      Object? error;
      try {
        await for (final chunk in writeDocument(
          ir,
          chunkSize: 1024,
          budgets: const DocumentBudgets(
            writeTimeBudget: Duration.zero,
            maxOutputBytes: 10 * 1024 * 1024,
          ),
        )) {
          chunks.add(chunk);
        }
      } catch (e) {
        error = e;
      }
      expect(error, isA<DocumentBudgetException>());
      final budgetError = error as DocumentBudgetException;
      expect(budgetError.budget, DocumentBudgetKind.writeTime);
      expect(budgetError.limit, 0);
      expect(budgetError.actual, isNotNull);
      // Partial output only; never the full document.
      final yielded = chunks.fold<int>(0, (s, c) => s + c.length);
      expect(yielded, lessThan(400000));
    });

    test('withoutTimeLimit disables only the time budget', () async {
      const budgets = DocumentBudgets.withoutTimeLimit(maxTotalCells: 7);
      expect(budgets.writeTimeBudget, isNull);
      expect(budgets.maxTotalCells, 7);
      expect(budgets.maxTotalTextCodeUnits, kMaxDocumentTextCodeUnits);
      final bytes = await collectBytes(writeDocument(
        markdownOf(20000),
        budgets: budgets,
      ));
      expect(bytes.length, 20000);
    });

    test('a generous time budget completes the largest documents', () async {
      final xlsx = XlsxIr(sheets: [
        for (var s = 0; s < 4; s++)
          XlsxSheet(
            name: '表$s',
            rows: List.generate(
              5000,
              (r) => List<XlsxCell>.generate(
                5,
                (c) => XlsxTextCell('值${s}_${r}_$c'),
              ),
            ),
          ),
      ]);
      final bytes = await collectBytes(writeDocument(
        xlsx,
        budgets: const DocumentBudgets(
          writeTimeBudget: Duration(seconds: 30),
        ),
      ));
      expect(bytes, isNotEmpty);
    });
  });

  group('cancel token interactions', () {
    test('pre-cancelled token wins over a budget rejection', () async {
      final token = DocumentCancelToken()..cancel();
      await expectLater(
        collectBytes(writeDocument(
          markdownOf(2000001),
          cancel: token,
        )),
        throwsA(isA<DocumentCancelledException>()),
      );
    });

    test('cancellation during streaming leaves only partial output', () async {
      final token = DocumentCancelToken();
      final chunks = <List<int>>[];
      Object? error;
      try {
        await for (final chunk in writeDocument(
          markdownOf(300000),
          chunkSize: 512,
          cancel: token,
        )) {
          chunks.add(chunk);
          if (chunks.length == 1) token.cancel();
        }
      } catch (e) {
        error = e;
      }
      expect(error, isA<DocumentCancelledException>());
      expect(chunks.fold<int>(0, (s, c) => s + c.length), lessThan(300000));
    });
  });

  group('budget error shape', () {
    test('message names the budget, limit and actual value', () {
      const error = DocumentBudgetException(
        budget: DocumentBudgetKind.totalCells,
        limit: 100000,
        actual: 100001,
      );
      expect(error.message, contains('totalCells'));
      expect(error.message, contains('100000 cells'));
      expect(error.message, contains('100001 cells'));
      expect(error.toString(), startsWith('DocumentBudgetException:'));
    });
  });
}
