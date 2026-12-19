import 'dart:convert';
import 'dart:io';

import 'package:jingyu_documents/jingyu_documents.dart';
import 'package:test/test.dart';

import 'read_support.dart';

/// Computes the XLSX read-back grid the reader must produce for [input]:
/// starting at A1, the union of the writer's dimension end (row count and
/// last non-empty column) and the cells, with empty cells filled with "".
Map<String, Object?> expectedXlsxReadBack(Map<String, Object?> input) {
  final sheets = input['sheets'] as List<dynamic>;
  return {
    'schemaVersion': 1,
    'kind': 'xlsx',
    'sheets': [
      for (final rawSheet in sheets)
        () {
          final sheet = rawSheet as Map<String, dynamic>;
          final rows = sheet['rows'] as List<dynamic>;
          var lastNonEmptyColumn = 0;
          for (final rawRow in rows) {
            final row = rawRow as List<dynamic>;
            for (var column = 0; column < row.length; column++) {
              final cell = row[column];
              if (cell != null && cell != '' && column + 1 > lastNonEmptyColumn) {
                lastNonEmptyColumn = column + 1;
              }
            }
          }
          final width = lastNonEmptyColumn == 0 ? 1 : lastNonEmptyColumn;
          final height = rows.isEmpty ? 1 : rows.length;
          return <String, Object?>{
            'name': sheet['name'],
            'rows': [
              for (var r = 0; r < height; r++)
                [
                  for (var c = 0; c < width; c++)
                    () {
                      if (r >= rows.length) return '';
                      final row = rows[r] as List<dynamic>;
                      if (c >= row.length) return '';
                      final cell = row[c];
                      return cell ?? '';
                    }(),
                ],
            ],
          };
        }(),
    ],
  };
}

void main() {
  group('writer → reader round-trip', () {
    test('DOCX: title, heading, body, bullets, long Chinese, escapes, newlines',
        () async {
      final data = <String, Object?>{
        'schemaVersion': 1,
        'kind': 'docx',
        'title': '标题 <&> "引号" \'单引号\'\n第二行',
        'paragraphs': [
          {'text': '正文第一段 <script>alert(1)</script> & 符号'},
          {'text': '一级标题\n带换行', 'style': 'heading1'},
          {'text': '要点一', 'style': 'bullet'},
          {'text': '', 'style': 'body'},
          {'text': '  前后空格  ', 'style': 'body'},
          {'text': '带制表符\t的段落', 'style': 'body'},
          {'text': '长中文段落：${'鲸言鲸语的本地文档引擎' * 12}', 'style': 'body'},
          {'text': 'Emoji 😀 与补充平面字符 𝄞', 'style': 'body'},
        ],
      };
      final ir = validateDocumentIr(data);
      final bytes = await writeBytes(ir);
      final read = readDocx(bytes);
      expect(read.toJson(), ir.toJson());
      expect(buildPreviewModel(read), buildPreviewModel(ir));
      // Re-writing the read IR yields identical bytes.
      expect(await writeBytes(read), bytes);
      // Auto-sniffing selects DOCX from the ZIP package.
      expect(readDocument(bytes).kind, 'docx');
    });

    test('XLSX: multi-sheet grid normalization, leading zeros, formulas, lengths',
        () async {
      final data = <String, Object?>{
        'schemaVersion': 1,
        'kind': 'xlsx',
        'sheets': [
          {
            'name': '周报',
            'rows': [
              ['事项', '负责人', '进度', '备注'],
              ['001', '=保持文本', 0.8, '+7 与 -9 与 @文本'],
              ['特殊字符 <&>', '小红', 1, ''],
              ['', 'x', '', ''],
              ['合计', '', {'formula': 'SUM(C2:C4)'}, ''],
            ],
          },
          {
            'name': 'S',
            'rows': [
              ['=1+1', ''],
            ],
          },
          {
            'name': 's',
            'rows': [],
          },
          {
            'name': "A&B <'x'>",
            'rows': [
              [1, 2.5, -3.5, 1e308, 0.1],
            ],
          },
        ],
      };
      final ir = validateDocumentIr(data);
      final bytes = await writeBytes(ir);
      final read = readXlsx(bytes);
      final expected = validateDocumentIr(
        expectedXlsxReadBack(data),
      );
      expect(read.toJson(), expected.toJson());
      expect(buildPreviewModel(read), buildPreviewModel(expected));
      expect(await writeBytes(read), bytes);
      expect(readDocument(bytes).kind, 'xlsx');
    });

    test('XLSX: trailing empty rows, leading empty columns and empty sheet',
        () async {
      final data = <String, Object?>{
        'schemaVersion': 1,
        'kind': 'xlsx',
        'sheets': [
          {
            'name': 'edge',
            'rows': [
              ['', 'a', ''],
              [],
              ['b'],
              ['', 'c'],
            ],
          },
          {
            'name': 'empty',
            'rows': [],
          },
          {
            'name': 'emptyRows',
            'rows': [[], []],
          },
        ],
      };
      final ir = validateDocumentIr(data);
      final read = readXlsx(await writeBytes(ir));
      final expected = validateDocumentIr(expectedXlsxReadBack(data));
      expect(read.toJson(), expected.toJson());
      expect(read.sheets[1].rows, [
        [const XlsxEmptyCell()],
      ]);
      expect(read.sheets[2].rows, hasLength(2));
      expect(read.sheets[2].rows[0], [const XlsxEmptyCell()]);
      expect(await writeBytes(read), await writeBytes(ir));
    });

    test('PPTX: four slides, Chinese, empty bullets and newlines', () async {
      final data = <String, Object?>{
        'schemaVersion': 1,
        'kind': 'pptx',
        'slides': [
          {
            'title': '第一页 <&>',
            'bullets': ['要点一', '', '换行\n要点'],
          },
          {'title': '第二页', 'bullets': []},
          {
            'title': '第三页\n标题换行',
            'bullets': ['  前后空格  ', '制表\t符'],
          },
          {'title': '第四页', 'bullets': ['长中文要点：${'鲸言鲸语' * 20}']},
        ],
      };
      final ir = validateDocumentIr(data);
      final bytes = await writeBytes(ir);
      final read = readPptx(bytes);
      expect(read.toJson(), ir.toJson());
      expect(buildPreviewModel(read), buildPreviewModel(ir));
      expect(await writeBytes(read), bytes);
      expect(readDocument(bytes).kind, 'pptx');
    });

    test('HTML: restricted blocks, all heading levels, lists, escapes and CR',
        () async {
      final data = <String, Object?>{
        'schemaVersion': 1,
        'kind': 'html',
        'title': 'HTML <&> 标题',
        'blocks': [
          {'type': 'heading', 'text': '一级', 'level': 1},
          {'type': 'heading', 'text': '二级\n换行', 'level': 2},
          {'type': 'heading', 'text': '三级', 'level': 3},
          {'type': 'heading', 'text': '四级', 'level': 4},
          {'type': 'heading', 'text': '五级', 'level': 5},
          {'type': 'heading', 'text': '', 'level': 6},
          {
            'type': 'paragraph',
            'text': '正文 <script>alert(1)</script> & 换行\n下一行\r回车\t制表',
          },
          {'type': 'paragraph', 'text': '  前后空格  '},
          {'type': 'paragraph', 'text': ''},
          {
            'type': 'list',
            'ordered': false,
            'items': ['一', '', '<img src=x onerror=alert(1)>'],
          },
          {'type': 'list', 'ordered': true, 'items': []},
          {
            'type': 'paragraph',
            'text': '长中文：${'鲸言鲸语的受限静态HTML' * 20}',
          },
        ],
      };
      final ir = validateDocumentIr(data);
      final bytes = await writeBytes(ir);
      final read = readHtml(bytes);
      expect(read.toJson(), ir.toJson());
      expect(buildPreviewModel(read), buildPreviewModel(ir));
      expect(await writeBytes(read), bytes);
      // HTML text that merely looks like markup is safe: the reader sees no
      // script element, only text.
      expect(utf8.decode(bytes), contains('&lt;script&gt;alert(1)&lt;/script&gt;'));
      expect(readDocument(bytes).kind, 'html');
    });

    test('Markdown: verbatim source including CRLF, trailing spaces and BOM',
        () async {
      final data = <String, Object?>{
        'schemaVersion': 1,
        'kind': 'markdown',
        'text': '# 标题\r\n\r\n- 项  \n  续行\t制表\n\n<script>alert(1)</script> 是文本\n'
            '\u0085 与 \uFFFE 与 😀\n',
      };
      final ir = validateDocumentIr(data);
      final bytes = await writeBytes(ir);
      final read = readMarkdown(bytes);
      expect(read.toJson(), ir.toJson());
      expect(await writeBytes(read), bytes);
      expect(utf8.encode(read.text), bytes);
      expect(readDocument(bytes).kind, 'markdown');

      // A leading U+FEFF in the source survives as a BOM byte sequence.
      final withBom = validateDocumentIr({
        'schemaVersion': 1,
        'kind': 'markdown',
        'text': '\uFEFF# 带BOM\n',
      });
      final bomBytes = await writeBytes(withBom);
      expect(bomBytes.take(3), [0xEF, 0xBB, 0xBF]);
      final readBom = readMarkdown(bomBytes);
      expect(readBom.toJson(), withBom.toJson());

      // Empty Markdown source: the writer emits no bytes; the reader accepts
      // empty bytes when the format is explicit.
      final empty = validateDocumentIr({
        'schemaVersion': 1,
        'kind': 'markdown',
        'text': '',
      });
      expect(await writeBytes(empty), isEmpty);
      expect(readMarkdown(const <int>[]).toJson(), empty.toJson());
      expect(
        () => readDocument(const <int>[]),
        throwsA(
          isA<DocumentReadException>().having(
            (error) => error.category,
            'category',
            DocumentReadCategory.unsupported,
          ),
        ),
      );
    });
  });

  group('D0 reference samples (JSZip/SheetJS/docx/pptxgenjs output)', () {
    final base = 'reference/samples';
    test('DOCX full/minimal/template read back semantically', () {
      final full = readDocx(File('$base/docx/full.docx').readAsBytesSync());
      expect(full.title, '项目汇报 <Q4> & 风险');
      expect(
        full.paragraphs.map((p) => '${p.style}:${p.text}').toList(),
        [
          'heading1:目标：完成安卓离线文档。',
          'body:进展：生成、修改、预览。',
          'bullet:下一步：真机验收。',
        ],
      );

      final minimal = readDocx(File('$base/docx/minimal.docx').readAsBytesSync());
      expect(minimal.title, 'T');
      expect(minimal.paragraphs, isEmpty);
      expect(buildPreviewModel(minimal)['paragraphs'], isEmpty);

      final template =
          readDocx(File('$base/docx/template.docx').readAsBytesSync());
      expect(template.title, '模板 {{name}}');
      expect(
        template.paragraphs.map((p) => '${p.style}:${p.text}').toList(),
        [
          'body:{{name}}：{{action}}',
          'heading1:前缀 {{name}} 中缀 {{missing}} 后缀',
          'bullet:{{empty}}结尾',
          'body:无占位符段落',
          'body:{{ name }} 带空格',
          'body:{{name}}{{name}}',
        ],
      );
    });

    test('XLSX full/minimal/one-cell/edge-cells/edge-ref/two-sheets', () {
      final full = readXlsx(File('$base/xlsx/full.xlsx').readAsBytesSync());
      expect(full.sheets, hasLength(1));
      expect(full.sheets.single.name, '汇报');
      expect(
        full.toJson()['sheets'],
        [
          {
            'name': '汇报',
            'rows': [
              ['事项', '负责人', '进度'],
              ['插件包', '小明', 0.8],
              ['特殊字符 <&>', '小红', 1],
            ],
          },
        ],
      );

      final minimal =
          readXlsx(File('$base/xlsx/minimal.xlsx').readAsBytesSync());
      expect(minimal.sheets.single.name, 'S');
      expect(minimal.sheets.single.rows, [
        [const XlsxEmptyCell()],
      ]);

      final oneCell =
          readXlsx(File('$base/xlsx/one-cell.xlsx').readAsBytesSync());
      expect(oneCell.sheets.single.rows.single.single, const XlsxTextCell('x'));

      // SheetJS writes formula cells with a bogus t="e": they must read back
      // as formulas (cached value discarded), never as numbers.
      final edgeCells =
          readXlsx(File('$base/xlsx/edge-cells.xlsx').readAsBytesSync());
      expect(
        edgeCells.toJson()['sheets'],
        [
          {
            'name': 'S',
            'rows': [
              ['=1+1', '001', 0, 1e308, 0.1, -3.5, '  '],
              [
                {'formula': 'SUM(A1:B1)'},
                {'formula': '=SUM(A1:B1)'},
                {'formula': 'IF(A1<5,"a&b","c")'},
                '',
                '',
                '',
                '',
              ],
              ['', '', '', '', '', '', ''],
            ],
          },
        ],
      );
      final formulas = edgeCells.sheets.single.rows[1];
      expect(formulas[0], const XlsxFormulaCell('SUM(A1:B1)'));
      expect(formulas[1], const XlsxFormulaCell('=SUM(A1:B1)'));
      expect(formulas[2], const XlsxFormulaCell('IF(A1<5,"a&b","c")'));

      final edgeRef =
          readXlsx(File('$base/xlsx/edge-ref.xlsx').readAsBytesSync());
      expect(
        edgeRef.toJson()['sheets'],
        [
          {
            'name': 'S',
            'rows': [
              ['', 'a'],
              ['', ''],
              ['b', ''],
              ['', 'c'],
            ],
          },
        ],
      );

      final twoSheets =
          readXlsx(File('$base/xlsx/two-sheets.xlsx').readAsBytesSync());
      expect(
        twoSheets.toJson()['sheets'],
        [
          {
            'name': "A&B <'x'>",
            'rows': [
              ['s1'],
            ],
          },
          {
            'name': 'S 2',
            'rows': [
              ['s2'],
            ],
          },
        ],
      );
    });

    test('PPTX full/minimal read back with shape text as title/bullets', () {
      final full = readPptx(File('$base/pptx/full.pptx').readAsBytesSync());
      expect(
        full.toJson()['slides'],
        [
          {
            'title': '项目汇报 <Q4>',
            'bullets': ['目标', '进展 & 风险'],
          },
          {
            'title': '下一步',
            'bullets': ['真机验收'],
          },
        ],
      );
      final minimal =
          readPptx(File('$base/pptx/minimal.pptx').readAsBytesSync());
      expect(
        minimal.toJson()['slides'],
        [
          {'title': 'T', 'bullets': <Object?>[]},
        ],
      );
    });

    test('every reference Office sample is sniffed correctly and previewable',
        () {
      for (final path in [
        'docx/full.docx',
        'docx/minimal.docx',
        'docx/template.docx',
        'xlsx/full.xlsx',
        'xlsx/minimal.xlsx',
        'xlsx/one-cell.xlsx',
        'xlsx/edge-cells.xlsx',
        'xlsx/edge-ref.xlsx',
        'xlsx/two-sheets.xlsx',
        'pptx/full.pptx',
        'pptx/minimal.pptx',
      ]) {
        final bytes = File('$base/$path').readAsBytesSync();
        final ir = readDocument(bytes);
        expect(ir.kind, path.split('/').first, reason: path);
        final preview = buildPreviewModel(ir);
        expect(preview['kind'], ir.kind);
      }
    });
  });

  group('PR1 D1 evidence samples (when present on the branch)', () {
    final evidence = d1EvidenceDirectory();
    test(
      'D1 sample.{docx,xlsx,pptx,html,md} read back equal to inputs/*.json',
      () {
        expect(evidence, isNotNull);
        final dir = evidence!;
        final expectations = <String, String>{
          'docx': 'sample.docx',
          'xlsx': 'sample.xlsx',
          'pptx': 'sample.pptx',
          'html': 'sample.html',
          'markdown': 'sample.md',
        };
        for (final entry in expectations.entries) {
          final format = entry.key;
          final input = jsonDecode(
            File('${dir.path}/inputs/$format.json').readAsStringSync(),
          ) as Map<String, dynamic>;
          final expected = validateDocumentIr(input);
          final bytes = File('${dir.path}/samples/${entry.value}').readAsBytesSync();
          final read = readDocument(
            bytes,
            format: DocumentReadFormat.values.byName(format),
          );
          if (format == 'xlsx') {
            final expectedGrid = validateDocumentIr(
              expectedXlsxReadBack(input),
            );
            expect(read.toJson(), expectedGrid.toJson(), reason: format);
          } else {
            expect(read.toJson(), expected.toJson(), reason: format);
          }
          expect(
            buildPreviewModel(read),
            buildPreviewModel(expected),
            reason: format,
          );
          expect(readDocument(bytes).kind, format);
        }
      },
      skip: evidence == null
          ? 'PR1 D1 evidence (apps/client_flutter/evidence/r3/batch1/D1) not present on this branch yet'
          : false,
    );
  });

  group('format selection', () {
    test('explicit format mismatch is rejected as unsupported', () async {
      final docx = await writeBytes(
        validateDocumentIr({
          'schemaVersion': 1,
          'kind': 'docx',
          'title': 'T',
          'paragraphs': [],
        }),
      );
      for (final format in [
        DocumentReadFormat.xlsx,
        DocumentReadFormat.pptx,
      ]) {
        final error = readFailure(docx, format);
        expect(error.category, DocumentReadCategory.unsupported);
        expect(error.message, contains('不匹配'));
      }
      expect(
        readFailure(docx, DocumentReadFormat.html).category,
        DocumentReadCategory.xml,
      );
    });

    test('sniffing: zip → OOXML kind, text → html/markdown', () async {
      final htmlBytes = utf8.encode(restrictedHtml());
      expect(readDocument(htmlBytes).kind, 'html');
      expect(readDocument(utf8.encode('# 标题\n')).kind, 'markdown');
      expect(
        readDocument(utf8.encode('  ${restrictedHtml()}')).kind,
        'html',
      );
      // A non-ZIP payload requested as OOXML is a ZIP error, not a raw error.
      expect(
        readFailure(utf8.encode('plain'), DocumentReadFormat.docx).category,
        DocumentReadCategory.zip,
      );
    });
  });
}
