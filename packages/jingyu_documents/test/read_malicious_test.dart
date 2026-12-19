import 'dart:convert';

import 'package:jingyu_documents/jingyu_documents.dart';
import 'package:test/test.dart';

import 'read_support.dart';

void main() {
  final samples = loadManifestSamples();
  final byFile = {for (final sample in samples) sample.file: sample};

  group('malicious sample manifest', () {
    test('covers every rejection category and threat family', () {
      expect(samples.length, greaterThanOrEqualTo(80));
      final rejectSamples = samples.where((sample) => sample.isReject);
      final categories = rejectSamples
          .map((sample) => sample.category)
          .whereType<String>()
          .toSet();
      expect(
        categories,
        containsAll(<String>[
          'zip',
          'xml',
          'macro',
          'external',
          'xxe',
          'budget',
          'formula',
          'unsupported',
        ]),
      );
      final threats = samples.map((sample) => sample.threat).toSet();
      expect(
        threats,
        containsAll(<String>[
          'zip-structure',
          'zip-integrity',
          'zip-path',
          'zip-duplicate',
          'zip-encrypted',
          'zip64',
          'zip-budget',
          'zip-bomb',
          'macro',
          'external',
          'xxe',
          'formula-external',
          'formula-unsupported',
          'cell-error',
          'cell-bool',
          'cell-date',
          'cell-unknown',
          'read-budget',
          'unsupported-ooxml',
          'html-active',
          'html-external',
          'html-csp',
          'html-css',
          'html-subset',
          'html-malformed',
          'markdown-encoding',
          'markdown-control',
          'xml-encoding',
          'xml-malformed',
        ]),
      );
      // Every manifest file exists and every accept sample is present.
      expect(
        samples.where((sample) => sample.expect == 'accept').length,
        greaterThanOrEqualTo(8),
      );
    });

    for (final sample in samples) {
      test(
        '${sample.isReject ? 'rejects' : 'accepts'} ${sample.file} '
        '[${sample.threat}]',
        () {
          final bytes = sample.readBytes();
          if (sample.isReject) {
            final expected =
                DocumentReadCategory.values.byName(sample.category!);
            final error = readFailure(bytes, sample.readFormat);
            expect(
              error.category,
              expected,
              reason: '${sample.note}\nactual: ${error.message}',
            );
            expect(error.message, isNotEmpty);
            expect(error.toString(), contains(expected.name));
          } else {
            final ir = readDocument(bytes, format: sample.readFormat);
            expect(ir.kind, sample.format);
            final preview = buildPreviewModel(ir);
            expect(preview['kind'], sample.format);
            expect(preview['schemaVersion'], 1);
          }
        },
      );
    }
  });

  group('accepted edge sample semantics', () {
    test(
      'formula-like text cells stay text (formula injection rejected)',
      () async {
        final bytes =
            byFile['accept/xlsx-formula-like-text.xlsx']!.readBytes();
        final ir = readXlsx(bytes);
        expect(ir.sheets, hasLength(2));
        final row = ir.sheets.first.rows.single;
        final expected = <String>[
          '=1+1',
          '+1',
          '-1',
          '@SUM(A1)',
          '\t=1+1',
          '001',
          '=HYPERLINK("http://example.invalid/")',
          'DDE("cmd")',
        ];
        expect(row, hasLength(expected.length));
        for (var i = 0; i < expected.length; i++) {
          expect(row[i], isA<XlsxTextCell>(), reason: 'cell $i');
          expect((row[i] as XlsxTextCell).value, expected[i]);
        }
        // Writing the read IR and reading it again keeps every leading
        // character as text (the writer emits inline strings, never <f>).
        final again = readXlsx(await writeBytes(ir));
        expect(again.sheets, hasLength(2));
        final rowAgain = again.sheets.first.rows.single;
        for (var i = 0; i < expected.length; i++) {
          expect((rowAgain[i] as XlsxTextCell).value, expected[i]);
        }
      },
    );

    test('cached error/boolean results on formula cells are discarded', () {
      final bytes = byFile['accept/xlsx-formula-error-cache.xlsx']!.readBytes();
      final ir = readXlsx(bytes);
      final rows = ir.sheets.first.rows;
      expect(rows, hasLength(2));
      expect(rows[0], hasLength(2));
      expect((rows[0][0] as XlsxFormulaCell).formula, '1+1');
      expect((rows[0][1] as XlsxFormulaCell).formula, 'TRUE()');
      expect((rows[1][0] as XlsxFormulaCell).formula, '2+2');
      expect((rows[1][1] as XlsxFormulaCell).formula, 'SUM(A1:A2)');
      // No cached 42 / 1 / 4 / boolean leaked into the IR.
      expect(ir.toJson().toString(), isNot(contains('42')));
    });

    test('shared strings, rich text, phonetic runs, inlineStr and t="str"', () {
      final bytes = byFile['accept/xlsx-shared-strings.xlsx']!.readBytes();
      final ir = readXlsx(bytes);
      final row = ir.sheets.first.rows.single;
      expect((row[0] as XlsxTextCell).value, '共享一');
      expect((row[1] as XlsxTextCell).value, '富文本');
      expect((row[2] as XlsxTextCell).value, '  前后  ');
      expect((row[3] as XlsxTextCell).value, '音');
      expect((row[4] as XlsxTextCell).value, '行内富文本');
      expect((row[5] as XlsxTextCell).value, '=不是公式');
      expect((row[6] as XlsxTextCell).value, '001');
      expect(row[7], isA<XlsxNumberCell>());
      expect((row[7] as XlsxNumberCell).value, 100);
    });

    test('DOCX <w:br/> and <w:tab/> map back to newline and tab', () {
      final bytes = byFile['accept/docx-br-tab.docx']!.readBytes();
      final ir = readDocx(bytes);
      expect(ir.title, '安全读取样例');
      expect(ir.paragraphs, hasLength(1));
      expect(ir.paragraphs.single.text, '甲\n乙\t丙');
      expect(ir.paragraphs.single.style, 'body');
    });

    test('PPTX placeholders select title/body and ignore footer/slide number',
        () {
      final bytes = byFile['accept/pptx-placeholders.pptx']!.readBytes();
      final ir = readPptx(bytes);
      expect(ir.slides, hasLength(2));
      expect(ir.slides[0].title, '占位符标题');
      expect(ir.slides[0].bullets, ['要点甲', '要点乙']);
      expect(ir.slides[1].title, '第二页');
      expect(ir.slides[1].bullets, isEmpty);
    });

    test('DOCX falls back to docProps/core.xml dc:title when no Title para',
        () {
      final bytes = byFile['accept/docx-core-title-only.docx']!.readBytes();
      final ir = readDocx(bytes);
      expect(ir.title, '安全读取样例');
      expect(ir.paragraphs, hasLength(1));
      expect(ir.paragraphs.single.text, '无样式标题段');
      expect(ir.paragraphs.single.style, 'body');
    });

    test('Markdown preserves BOM, CRLF and trailing spaces; empty is valid',
        () {
      final crlf = byFile['accept/md-crlf-bom.md']!.readBytes();
      final ir = readMarkdown(crlf);
      expect(ir.text, '\uFEFF# 标题\r\n\r\n- 项  \r\n');
      expect(utf8.encode(ir.text), crlf);
      final empty = byFile['accept/md-empty.md']!.readBytes();
      expect(empty, isEmpty);
      expect(readMarkdown(empty).text, '');
    });

    test('restricted HTML accepts CRLF, character references and empty list items',
        () {
      final bytes = byFile['accept/html-restricted-valid.html']!.readBytes();
      final ir = readHtml(bytes);
      expect(ir.title, '安全 & 样例');
      expect(ir.blocks, hasLength(2));
      final paragraph = ir.blocks[0] as HtmlParagraphBlock;
      expect(paragraph.text, '第一行\r第二行 <b> 仍是文本');
      final list = ir.blocks[1] as HtmlListBlock;
      expect(list.ordered, isTrue);
      expect(list.items, ['一', '']);
    });

    test('directory entry is counted/validated but ignored', () {
      final bytes = byFile['accept/zip-directory-entry.docx']!.readBytes();
      final ir = readDocx(bytes);
      expect(ir.title, '安全读取样例');
      expect(ir.paragraphs, hasLength(1));
    });
  });
}
