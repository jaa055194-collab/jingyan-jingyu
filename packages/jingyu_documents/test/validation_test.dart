import 'package:jingyu_documents/jingyu_documents.dart';
import 'package:test/test.dart';

Map<String, Object?> docxJson() => {
      'schemaVersion': 1,
      'kind': 'docx',
      'title': '项目汇报 <Q4> & 风险',
      'paragraphs': [
        {'text': '目标：完成安卓离线文档。', 'style': 'heading1'},
        {'text': '进展：生成、修改、预览。', 'style': 'body'},
        {'text': '下一步：真机验收。', 'style': 'bullet'},
      ],
    };

Map<String, Object?> xlsxJson() => {
      'schemaVersion': 1,
      'kind': 'xlsx',
      'sheets': [
        {
          'name': '汇报',
          'rows': [
            ['事项', '负责人', '进度'],
            ['插件包', '小明', 0.8],
            ['特殊字符 <&>', '小红', 1],
          ],
        },
      ],
    };

Map<String, Object?> pptxJson() => {
      'schemaVersion': 1,
      'kind': 'pptx',
      'slides': [
        {
          'title': '项目汇报 <Q4>',
          'bullets': ['目标', '进展 & 风险'],
        },
        {
          'title': '下一步',
          'bullets': ['真机验收'],
        },
      ],
    };

Map<String, Object?> htmlJson() => {
      'schemaVersion': 1,
      'kind': 'html',
      'title': '周报 <草稿>',
      'blocks': [
        {'type': 'heading', 'text': '本周进展', 'level': 2},
        {'type': 'paragraph', 'text': '第一行\n第二行 & <script>alert(1)</script>'},
        {
          'type': 'list',
          'ordered': false,
          'items': ['完成 IR', '完成样件'],
        },
      ],
    };

Map<String, Object?> markdownJson() => {
      'schemaVersion': 1,
      'kind': 'markdown',
      'text': '# 周报\n\n- 完成 IR\n- 完成样件\n',
    };

void main() {
  group('validateDocumentIr accepts reference-valid IR', () {
    test('docx/xlsx/pptx match the Work Modes shape and normalize', () {
      final docx = validateDocumentIr(docxJson());
      expect(docx, isA<DocxIr>());
      expect(docx.kind, 'docx');
      expect((docx as DocxIr).paragraphs[1].style, 'body');
      expect(validateDocumentIr(docx.toJson()).toJson(), docx.toJson());

      final xlsx = validateDocumentIr(xlsxJson()) as XlsxIr;
      expect(xlsx.sheets.single.name, '汇报');
      expect(xlsx.sheets.single.rows[0][0], const XlsxTextCell('事项'));
      expect(xlsx.sheets.single.rows[1][2], const XlsxNumberCell(0.8));
      expect(validateDocumentIr(xlsx.toJson()).toJson(), xlsx.toJson());

      final pptx = validateDocumentIr(pptxJson()) as PptxIr;
      expect(pptx.slides, hasLength(2));
      expect(pptx.slides[0].title, '项目汇报 <Q4>');
      expect(validateDocumentIr(pptx.toJson()).toJson(), pptx.toJson());
    });

    test('docx style defaults to body and empty text/bullets are allowed', () {
      final docx = validateDocumentIr({
        ...docxJson(),
        'paragraphs': [
          {'text': ''},
          {'text': '', 'style': 'bullet'},
        ],
      }) as DocxIr;
      expect(docx.paragraphs[0].style, 'body');
      expect(docx.paragraphs[1].style, 'bullet');

      final pptx = validateDocumentIr({
        ...pptxJson(),
        'slides': [
          {
            'title': '标题',
            'bullets': [''],
          },
        ],
      }) as PptxIr;
      expect(pptx.slides.single.bullets, ['']);
    });

    test('xlsx empty cells accept null and empty string, text stays text', () {
      final xlsx = validateDocumentIr({
        ...xlsxJson(),
        'sheets': [
          {
            'name': 'S1',
            'rows': [
              [null, '', '001', '=SUM(A1:A2)', -3.5, 0],
              [{'formula': 'SUM(A1:A2)'}],
            ],
          },
        ],
      }) as XlsxIr;
      final row = xlsx.sheets.single.rows[0];
      expect(row[0], const XlsxEmptyCell());
      expect(row[1], const XlsxEmptyCell());
      expect(row[2], const XlsxTextCell('001'));
      expect(row[3], const XlsxTextCell('=SUM(A1:A2)'));
      expect(row[4], const XlsxNumberCell(-3.5));
      expect(row[5], const XlsxNumberCell(0));
      expect(
        xlsx.sheets.single.rows[1][0],
        const XlsxFormulaCell('SUM(A1:A2)'),
      );
    });

    test('extra unknown fields are ignored like the reference validator', () {
      final docx = validateDocumentIr({
        ...docxJson(),
        'extra': true,
        'paragraphs': [
          {'text': 'x', 'unknown': 1},
        ],
      }) as DocxIr;
      expect(docx.paragraphs.single.text, 'x');
      expect(docx.toJson().containsKey('extra'), isFalse);
    });

    test('html accepts restricted blocks and defaults', () {
      final html = validateDocumentIr({
        'schemaVersion': 1,
        'kind': 'html',
        'title': '周报',
        'blocks': [
          {'type': 'heading', 'text': '标题'},
          {'type': 'paragraph', 'text': '段落'},
          {'type': 'list', 'items': ['a', 'b']},
        ],
      }) as HtmlIr;
      expect((html.blocks[0] as HtmlHeadingBlock).level, 1);
      expect((html.blocks[2] as HtmlListBlock).ordered, isFalse);
      expect(validateDocumentIr(html.toJson()).toJson(), html.toJson());
    });

    test('markdown preserves source verbatim including CRLF and trailing spaces',
        () {
      final source = '# 标题\r\n\r\n- 条目  \n  续行\n\n原文 & <tag>\n';
      final md = validateDocumentIr({
        'schemaVersion': 1,
        'kind': 'markdown',
        'text': source,
      }) as MarkdownIr;
      expect(md.text, source);
      expect(validateDocumentIr(md.toJson()).toJson(), md.toJson());
    });

    test('markdown empty source is allowed', () {
      final md = validateDocumentIr({
        'schemaVersion': 1,
        'kind': 'markdown',
        'text': '',
      }) as MarkdownIr;
      expect(md.text, '');
    });
  });

  group('validateDocumentIr rejects like the reference', () {
    Matcher typeError(String message) => throwsA(
          isA<DocumentValidationException>()
              .having((e) => e.category, 'category', DocumentErrorCategory.type)
              .having((e) => e.message, 'message', message),
        );
    Matcher rangeError(String message) => throwsA(
          isA<DocumentValidationException>()
              .having((e) => e.category, 'category', DocumentErrorCategory.range)
              .having((e) => e.message, 'message', message),
        );

    test('top-level container, schemaVersion and kind', () {
      expect(() => validateDocumentIr(null), typeError('文档IR必须是对象'));
      expect(() => validateDocumentIr(<Object?>[]), typeError('文档IR必须是对象'));
      expect(() => validateDocumentIr('x'), typeError('文档IR必须是对象'));
      expect(
        () => validateDocumentIr({...docxJson(), 'schemaVersion': 2}),
        rangeError('文档IR版本不受支持'),
      );
      expect(
        () => validateDocumentIr({...docxJson()}..remove('schemaVersion')),
        rangeError('文档IR版本不受支持'),
      );
      expect(
        () => validateDocumentIr({...docxJson(), 'kind': 'pdf'}),
        rangeError('文档类型不受支持'),
      );
      // The old plugin only accepts the three Office kinds; the shared
      // package declares the two additional kinds separately.
      expect(validateDocumentIr(htmlJson()).kind, 'html');
      expect(validateDocumentIr(markdownJson()).kind, 'markdown');
    });

    test('docx title, paragraphs, styles and limits', () {
      expect(
        () => validateDocumentIr({...docxJson(), 'title': ''}),
        typeError('DOCX标题必须是非空字符串'),
      );
      expect(
        () => validateDocumentIr({...docxJson(), 'title': '   '}),
        typeError('DOCX标题必须是非空字符串'),
      );
      // JS trim treats U+FEFF as blank but not U+0085; mirror that exactly.
      expect(
        () => validateDocumentIr({...docxJson(), 'title': '\uFEFF'}),
        typeError('DOCX标题必须是非空字符串'),
      );
      expect(
        validateDocumentIr({...docxJson(), 'title': '\u0085'}).kind,
        'docx',
      );
      expect(
        () => validateDocumentIr({...docxJson(), 'title': 7}),
        typeError('DOCX标题必须是非空字符串'),
      );
      expect(
        () => validateDocumentIr({...docxJson(), 'title': 'x' * 50001}),
        rangeError('DOCX标题内容过长'),
      );
      expect(
        () => validateDocumentIr({...docxJson(), 'title': 'ok\u0001bad'}),
        typeError('DOCX标题包含不支持的XML控制字符'),
      );
      expect(
        () => validateDocumentIr({...docxJson(), 'paragraphs': 'x'}),
        rangeError('DOCX段落必须是至多2000项的数组'),
      );
      expect(
        () => validateDocumentIr({...docxJson(), 'paragraphs': null}),
        rangeError('DOCX段落必须是至多2000项的数组'),
      );
      expect(
        () => validateDocumentIr({
          ...docxJson(),
          'paragraphs': [
            for (var i = 0; i <= 2000; i++) {'text': 'p$i'},
          ],
        }),
        rangeError('DOCX段落必须是至多2000项的数组'),
      );
      for (final invalid in [null, 'text', 3, true]) {
        expect(
          () => validateDocumentIr({
            ...docxJson(),
            'paragraphs': [invalid],
          }),
          typeError('DOCX段落格式无效'),
        );
      }
      expect(
        () => validateDocumentIr({
          ...docxJson(),
          'paragraphs': [
            {'text': 'x', 'style': 'heading2'},
          ],
        }),
        rangeError('DOCX段落样式不受支持'),
      );
      expect(
        () => validateDocumentIr({
          ...docxJson(),
          'paragraphs': [
            {'text': 'x', 'style': 1},
          ],
        }),
        rangeError('DOCX段落样式不受支持'),
      );
      expect(
        () => validateDocumentIr({
          ...docxJson(),
          'paragraphs': [
            {'text': 'x' * 50001},
          ],
        }),
        rangeError('DOCX段落内容过长'),
      );
      expect(
        () => validateDocumentIr({
          ...docxJson(),
          'paragraphs': [
            {'text': 'bad\u000B'},
          ],
        }),
        typeError('DOCX段落包含不支持的XML控制字符'),
      );
    });

    test('xlsx sheets, names, rows, columns and cells', () {
      expect(
        () => validateDocumentIr({...xlsxJson(), 'sheets': []}),
        rangeError('XLSX必须包含1至16个工作表'),
      );
      expect(
        () => validateDocumentIr({
          ...xlsxJson(),
          'sheets': [
            for (var i = 0; i < 17; i++)
              {
                'name': 'S$i',
                'rows': <Object?>[],
              },
          ],
        }),
        rangeError('XLSX必须包含1至16个工作表'),
      );
      expect(
        () => validateDocumentIr({
          ...xlsxJson(),
          'sheets': [null],
        }),
        typeError('工作表格式无效'),
      );
      expect(
        () => validateDocumentIr({
          ...xlsxJson(),
          'sheets': ['x'],
        }),
        typeError('工作表格式无效'),
      );
      expect(
        () => validateDocumentIr({
          ...xlsxJson(),
          'sheets': [
            {'name': '', 'rows': <Object?>[]},
          ],
        }),
        typeError('工作表名称必须是非空字符串'),
      );
      expect(
        () => validateDocumentIr({
          ...xlsxJson(),
          'sheets': [
            {'name': 'x' * 32, 'rows': <Object?>[]},
          ],
        }),
        rangeError('工作表名称重复、过长或包含保留字符'),
      );
      for (final bad in ['a/b', 'a\\b', 'a*b', 'a?b', 'a:b', 'a[b]']) {
        expect(
          () => validateDocumentIr({
            ...xlsxJson(),
            'sheets': [
              {'name': bad, 'rows': <Object?>[]},
            ],
          }),
          rangeError('工作表名称重复、过长或包含保留字符'),
          reason: 'reserved char in $bad',
        );
      }
      expect(
        () => validateDocumentIr({
          ...xlsxJson(),
          'sheets': [
            {'name': 'S', 'rows': <Object?>[]},
            {'name': 'S', 'rows': <Object?>[]},
          ],
        }),
        rangeError('工作表名称重复、过长或包含保留字符'),
      );
      // Duplicate detection is exact/case-sensitive in the reference.
      final caseDistinct = validateDocumentIr({
        ...xlsxJson(),
        'sheets': [
          {'name': 'S', 'rows': <Object?>[]},
          {'name': 's', 'rows': <Object?>[]},
        ],
      }) as XlsxIr;
      expect(caseDistinct.sheets, hasLength(2));

      expect(
        () => validateDocumentIr({
          ...xlsxJson(),
          'sheets': [
            {'name': 'S', 'rows': 'x'},
          ],
        }),
        rangeError('工作表行数超出限制'),
      );
      expect(
        () => validateDocumentIr({
          ...xlsxJson(),
          'sheets': [
            {
              'name': 'S',
              'rows': [
                for (var i = 0; i <= 5000; i++) <Object?>[],
              ],
            },
          ],
        }),
        rangeError('工作表行数超出限制'),
      );
      expect(
        () => validateDocumentIr({
          ...xlsxJson(),
          'sheets': [
            {
              'name': 'S',
              'rows': [
                [for (var i = 0; i <= 256; i++) ''],
              ],
            },
          ],
        }),
        rangeError('工作表列数超出限制'),
      );
      expect(
        () => validateDocumentIr({
          ...xlsxJson(),
          'sheets': [
            {
              'name': 'S',
              'rows': ['row'],
            },
          ],
        }),
        rangeError('工作表列数超出限制'),
      );
      expect(
        () => validateDocumentIr({
          ...xlsxJson(),
          'sheets': [
            {
              'name': 'S',
              'rows': [
                [double.infinity],
              ],
            },
          ],
        }),
        typeError('单元格数字必须有限'),
      );
      for (final invalid in [
        true,
        false,
        <Object?>[],
        {'formula': 5},
        {'formula': 'SUM(A1)', 'cached': 1},
        {'formula': 'SUM(A1)', 'x': 1},
        <String, Object?>{},
      ]) {
        expect(
          () => validateDocumentIr({
            ...xlsxJson(),
            'sheets': [
              {
                'name': 'S',
                'rows': [
                  [invalid],
                ],
              },
            ],
          }),
          typeError('单元格只支持文本、有限数字或{formula}对象'),
          reason: 'invalid cell $invalid',
        );
      }
      expect(
        () => validateDocumentIr({
          ...xlsxJson(),
          'sheets': [
            {
              'name': 'S',
              'rows': [
                [
                  {'formula': ''},
                ],
              ],
            },
          ],
        }),
        typeError('单元格公式必须是非空字符串'),
      );
      expect(
        () => validateDocumentIr({
          ...xlsxJson(),
          'sheets': [
            {
              'name': 'S',
              'rows': [
                [
                  {'formula': 'x' * 50001},
                ],
              ],
            },
          ],
        }),
        rangeError('单元格公式内容过长'),
      );
      expect(
        () => validateDocumentIr({
          ...xlsxJson(),
          'sheets': [
            {
              'name': 'S',
              'rows': [
                [
                  {'formula': 'SUM(\u0004)'},
                ],
              ],
            },
          ],
        }),
        typeError('单元格公式包含不支持的XML控制字符'),
      );
      expect(
        () => validateDocumentIr({
          ...xlsxJson(),
          'sheets': [
            {
              'name': 'S',
              'rows': [
                ['x' * 50001],
              ],
            },
          ],
        }),
        rangeError('单元格文本内容过长'),
      );
      expect(
        () => validateDocumentIr({
          ...xlsxJson(),
          'sheets': [
            {
              'name': 'S',
              'rows': [
                ['bad\u000E'],
              ],
            },
          ],
        }),
        typeError('单元格文本包含不支持的XML控制字符'),
      );
    });

    test('pptx slides, titles, bullets and limits', () {
      expect(
        () => validateDocumentIr({...pptxJson(), 'slides': []}),
        rangeError('PPTX至少一张幻灯片'),
      );
      expect(
        () => validateDocumentIr({...pptxJson(), 'slides': 'x'}),
        rangeError('PPTX至少一张幻灯片'),
      );
      expect(
        () => validateDocumentIr({
          ...pptxJson(),
          'slides': [
            for (var i = 0; i <= 100; i++) {'title': 'T$i', 'bullets': <String>[]},
          ],
        }),
        rangeError('PPTX幻灯片数量超出限制'),
      );
      expect(
        () => validateDocumentIr({
          ...pptxJson(),
          'slides': [null],
        }),
        typeError('幻灯片格式无效'),
      );
      expect(
        () => validateDocumentIr({
          ...pptxJson(),
          'slides': [
            {'title': '', 'bullets': <String>[]},
          ],
        }),
        typeError('幻灯片标题必须是非空字符串'),
      );
      expect(
        () => validateDocumentIr({
          ...pptxJson(),
          'slides': [
            {'title': 'T'},
          ],
        }),
        rangeError('幻灯片要点数量超出限制'),
      );
      expect(
        () => validateDocumentIr({
          ...pptxJson(),
          'slides': [
            {
              'title': 'T',
              'bullets': [for (var i = 0; i <= 50; i++) 'b'],
            },
          ],
        }),
        rangeError('幻灯片要点数量超出限制'),
      );
      expect(
        () => validateDocumentIr({
          ...pptxJson(),
          'slides': [
            {
              'title': 'T',
              'bullets': [1],
            },
          ],
        }),
        typeError('幻灯片要点必须是字符串'),
      );
      expect(
        () => validateDocumentIr({
          ...pptxJson(),
          'slides': [
            {
              'title': 'T',
              'bullets': ['ok\u0000bad'],
            },
          ],
        }),
        typeError('幻灯片要点包含不支持的XML控制字符'),
      );
    });

    test('html rejects raw/unknown blocks and invalid fields', () {
      expect(
        () => validateDocumentIr({...htmlJson(), 'title': ''}),
        typeError('HTML标题必须是非空字符串'),
      );
      expect(
        () => validateDocumentIr({...htmlJson(), 'blocks': 'x'}),
        typeError('HTML内容块必须是数组'),
      );
      expect(
        () => validateDocumentIr({
          ...htmlJson(),
          'blocks': [
            for (var i = 0; i <= 2000; i++) {'type': 'paragraph', 'text': 'p'},
          ],
        }),
        rangeError('HTML内容块数量超出限制'),
      );
      expect(
        () => validateDocumentIr({
          ...htmlJson(),
          'blocks': ['x'],
        }),
        typeError('HTML内容块格式无效'),
      );
      expect(
        () => validateDocumentIr({
          ...htmlJson(),
          'blocks': [
            {'type': 'raw', 'html': '<script>alert(1)</script>'},
          ],
        }),
        rangeError('HTML内容块类型不受支持'),
      );
      expect(
        () => validateDocumentIr({
          ...htmlJson(),
          'blocks': [
            {'type': 'html', 'text': '<script/>'},
          ],
        }),
        rangeError('HTML内容块类型不受支持'),
      );
      for (final level in [0, 7, 1.5, '1']) {
        expect(
          () => validateDocumentIr({
            ...htmlJson(),
            'blocks': [
              {'type': 'heading', 'text': 'H', 'level': level},
            ],
          }),
          rangeError('HTML标题级别必须在1至6之间'),
        );
      }
      expect(
        () => validateDocumentIr({
          ...htmlJson(),
          'blocks': [
            {'type': 'paragraph', 'text': 1},
          ],
        }),
        typeError('HTML段落文本必须是字符串'),
      );
      expect(
        () => validateDocumentIr({
          ...htmlJson(),
          'blocks': [
            {'type': 'list', 'items': 'x'},
          ],
        }),
        typeError('HTML列表items必须是数组'),
      );
      expect(
        () => validateDocumentIr({
          ...htmlJson(),
          'blocks': [
            {
              'type': 'list',
              'items': [1],
            },
          ],
        }),
        typeError('HTML列表项必须是字符串'),
      );
      expect(
        () => validateDocumentIr({
          ...htmlJson(),
          'blocks': [
            {
              'type': 'list',
              'items': ['a'],
              'ordered': 'yes',
            },
          ],
        }),
        typeError('HTML列表ordered必须是布尔值'),
      );
      expect(
        () => validateDocumentIr({
          ...htmlJson(),
          'blocks': [
            {
              'type': 'list',
              'items': [for (var i = 0; i <= 2000; i++) 'i'],
            },
          ],
        }),
        rangeError('HTML列表项数量超出限制'),
      );
    });

    test('markdown rejects non-strings, controls and oversized source', () {
      expect(
        () => validateDocumentIr({...markdownJson(), 'text': 1}),
        typeError('Markdown原文必须是字符串'),
      );
      expect(
        () => validateDocumentIr({...markdownJson(), 'text': 'ok\nbad\u0001'}),
        typeError('Markdown原文包含不支持的控制字符'),
      );
      expect(
        () => validateDocumentIr({
          ...markdownJson(),
          'text': 'ok\uD800',
        }),
        typeError('Markdown原文包含无效Unicode'),
      );
      expect(
        () => validateDocumentIr({
          ...markdownJson(),
          'text': 'ok\uDC00',
        }),
        typeError('Markdown原文包含无效Unicode'),
      );
      final emojiMarkdown = validateDocumentIr({
        ...markdownJson(),
        'text': 'ok\uD83D\uDE00 emoji',
      });
      expect(emojiMarkdown.kind, 'markdown');
      expect(
        () => validateDocumentIr({
          ...markdownJson(),
          'text': 'x' * 2000001,
        }),
        rangeError('Markdown原文内容过长'),
      );
      expect(
        () => validateDocumentIr({
          ...markdownJson(),
          'text': '中' * 1400000,
        }),
        rangeError('Markdown原文超过4MiB限制'),
      );
    });
  });
}
