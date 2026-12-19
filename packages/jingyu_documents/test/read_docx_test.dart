import 'package:jingyu_documents/jingyu_documents.dart';
import 'package:test/test.dart';

import 'read_support.dart';

String fieldXml(String instruction, {String display = '1'}) =>
    '<w:p><w:r><w:fldChar w:fldCharType="begin"/></w:r>'
    '<w:r><w:instrText xml:space="preserve">${xmlEscape(instruction)}'
    '</w:instrText></w:r>'
    '<w:r><w:fldChar w:fldCharType="separate"/></w:r>'
    '<w:r><w:t>${xmlEscape(display)}</w:t></w:r>'
    '<w:r><w:fldChar w:fldCharType="end"/></w:r></w:p>';

String styleMapXml(List<({String id, String name})> styles) =>
    stylesXml(styles);

void main() {
  group('paragraph styles and title', () {
    test('Title is consumed as title; Heading1 and numbered paragraphs map', () {
      final ir = readDocx(
        docxPackage(
          title: 'core标题',
          body: [
            wPara(wRun('文档标题'), style: 'Title'),
            wPara(wRun('一级'), style: 'Heading1'),
            wPara(wRun('正文')),
            wPara(
              wRun('要点'),
              style: 'ListParagraph',
              extraPPr: '<w:numPr><w:ilvl w:val="0"/><w:numId w:val="1"/></w:numPr>',
            ),
            wPara(wRun('无编号列表段'), style: 'ListParagraph'),
            wPara(
              wRun('numId为0'),
              extraPPr: '<w:numPr><w:ilvl w:val="0"/><w:numId w:val="0"/></w:numPr>',
            ),
            wPara(wRun('未知样式'), style: 'Fancy'),
          ].join(),
        ),
      );
      expect(ir.title, '文档标题');
      expect(
        ir.paragraphs.map((p) => '${p.style}:${p.text}').toList(),
        [
          'heading1:一级',
          'body:正文',
          'bullet:要点',
          'body:无编号列表段',
          'body:numId为0',
          'body:未知样式',
        ],
      );
    });

    test('style ids resolve through styles.xml (localized ids like "1")', () {
      final ir = readDocx(
        docxPackage(
          title: 'core',
          stylesXml: styleMapXml([
            (id: 'a', name: 'Title'),
            (id: '1', name: 'heading 1'),
            (id: '2', name: 'heading 2'),
            (id: 'LP', name: 'List Paragraph'),
          ]),
          body: [
            wPara(wRun('本地化标题'), style: 'a'),
            wPara(wRun('本地化一级'), style: '1'),
            wPara(
              wRun('本地化要点'),
              style: 'LP',
              extraPPr: '<w:numPr><w:numId w:val="1"/></w:numPr>',
            ),
          ].join(),
        ),
      );
      expect(ir.title, '本地化标题');
      expect(
        ir.paragraphs.map((p) => '${p.style}:${p.text}').toList(),
        ['heading1:本地化一级', 'bullet:本地化要点'],
      );

      // heading 2 via the style name is unsupported.
      expectCategory(
        docxPackage(
          title: 'core',
          stylesXml: styleMapXml([(id: '2', name: 'heading 2')]),
          body: wPara(wRun('二级'), style: '2'),
        ),
        DocumentReadFormat.docx,
        DocumentReadCategory.unsupported,
      );
      // Heading2 by direct id is unsupported as well.
      expectCategory(
        docxPackage(body: wPara(wRun('二级'), style: 'Heading2')),
        DocumentReadFormat.docx,
        DocumentReadCategory.unsupported,
      );
    });

    test('a second Title paragraph becomes a heading1 paragraph', () {
      final ir = readDocx(
        docxPackage(
          body: [
            wPara(wRun('第一标题'), style: 'Title'),
            wPara(wRun('第二标题'), style: 'Title'),
            wPara(wRun('正文')),
          ].join(),
        ),
      );
      expect(ir.title, '第一标题');
      expect(
        ir.paragraphs.map((p) => '${p.style}:${p.text}').toList(),
        ['heading1:第二标题', 'body:正文'],
      );
    });

    test('title fallback: Title paragraph > core title > unsupported', () {
      // Whitespace-only Title paragraph is treated as absent; core title wins.
      final fallback = readDocx(
        docxPackage(
          title: '核心标题',
          body: [wPara(wRun('   '), style: 'Title'), wPara(wRun('正文'))].join(),
        ),
      );
      expect(fallback.title, '核心标题');
      expect(fallback.paragraphs.map((p) => p.text).toList(), ['正文']);

      // No Title paragraph, no core title.
      expectCategory(
        docxPackage(
          body: wPara(wRun('正文')),
          includeCore: false,
        ),
        DocumentReadFormat.docx,
        DocumentReadCategory.unsupported,
      );
      // Core title is empty but a Title paragraph exists.
      final fromParagraph = readDocx(
        docxPackage(
          title: '',
          body: wPara(wRun('段落标题'), style: 'Title'),
        ),
      );
      expect(fromParagraph.title, '段落标题');
      expect(fromParagraph.paragraphs, isEmpty);
    });
  });

  group('run text, breaks and ignored markup', () {
    test('runs concatenate; br/cr/tab/hyphens map to characters', () {
      final ir = readDocx(
        docxPackage(
          body: wPara(
            '<w:r><w:t>甲</w:t><w:t>乙</w:t></w:r>'
            '<w:r><w:br/><w:t>丙</w:t><w:tab/><w:t>丁</w:t></w:r>'
            '<w:r><w:cr/><w:noBreakHyphen/><w:softHyphen/></w:r>'
            '<w:r><w:br w:type="page"/><w:t>末</w:t></w:r>',
          ),
        ),
      );
      expect(ir.paragraphs.single.text, '甲乙\n丙\t丁\n\u2011\u00AD\n末');
    });

    test('character references and CDATA are decoded as text', () {
      final ir = readDocx(
        docxPackage(
          body: wPara(
            '<w:r><w:t xml:space="preserve">A&#xD;B &lt;&amp;&gt; '
            '&#x4E2D;&#20013;</w:t></w:r>'
            '<w:r><w:t><![CDATA[<raw & text>]]></w:t></w:r>',
          ),
        ),
      );
      expect(
        ir.paragraphs.single.text,
        'A\rB <&> 中中<raw & text>',
      );
    });

    test('deleted content is ignored, inserted content and hyperlinks included',
        () {
      final ir = readDocx(
        docxPackage(
          body: wPara(
            '<w:r><w:t>保留</w:t></w:r>'
            '<w:del><w:r><w:delText>删除</w:delText></w:r></w:del>'
            '<w:ins><w:r><w:t>插入</w:t></w:r></w:ins>'
            '<w:hyperlink w:anchor="bookmark"><w:r><w:t>链接文字</w:t></w:r>'
            '</w:hyperlink>'
            '<w:smartTag><w:r><w:t>智能</w:t></w:r></w:smartTag>'
            '<w:r><w:t>尾</w:t></w:r>',
          ),
        ),
      );
      expect(ir.paragraphs.single.text, '保留插入链接文字智能尾');
    });

    test('drawings, pictures, symbols and text boxes contribute no text', () {
      final ir = readDocx(
        docxPackage(
          body: wPara(
            '<w:r><w:t>前</w:t></w:r>'
            '<w:r><w:drawing><w:txbxContent><w:p><w:r><w:t>框内文字</w:t>'
            '</w:r></w:p></w:txbxContent></w:drawing></w:r>'
            '<w:r><w:pict><w:t>图片内文字</w:t></w:pict></w:r>'
            '<w:r><w:sym w:font="Wingdings" w:char="F0FC"/></w:r>'
            '<w:r><w:t>后</w:t></w:r>',
          ),
        ),
      );
      expect(ir.paragraphs.single.text, '前后');
    });

    test('AlternateContent uses Choice only (Fallback is not duplicated)', () {
      final ir = readDocx(
        docxPackage(
          body: wPara(
            '<w:r><w:t>前</w:t></w:r>'
            '<w:r><AlternateContent><Choice><w:t>选择</w:t></Choice>'
            '<Fallback><w:t>回退</w:t></Fallback></AlternateContent></w:r>'
            '<w:r><w:t>后</w:t></w:r>',
          ),
        ),
      );
      expect(ir.paragraphs.single.text, '前选择后');
    });
  });

  group('block-level structure', () {
    test('sdt, customXml, ins are walked; del/delete content is skipped', () {
      final ir = readDocx(
        docxPackage(
          body: [
            '<w:sdt><w:sdtPr/><w:sdtContent>${wPara(wRun('sdt内容'))}'
                '</w:sdtContent></w:sdt>',
            '<w:customXml>${wPara(wRun('custom内容'))}</w:customXml>',
            '<w:ins>${wPara(wRun('插入段落'))}</w:ins>',
            '<w:del>${wPara(wRun('删除段落'))}</w:del>',
            '<w:bookmarkStart w:id="0" w:name="b"/><w:bookmarkEnd w:id="0"/>',
            '<w:proofErr w:type="spellStart"/>',
            wPara(wRun('正文')),
          ].join(),
        ),
      );
      expect(
        ir.paragraphs.map((p) => p.text).toList(),
        ['sdt内容', 'custom内容', '插入段落', '正文'],
      );
    });

    test('tables, unknown block elements and altChunk are rejected by type', () {
      expectCategory(
        docxPackage(
          body: '<w:tbl><w:tr><w:tc>${wPara(wRun('单元格'))}</w:tc></w:tr></w:tbl>',
        ),
        DocumentReadFormat.docx,
        DocumentReadCategory.unsupported,
      );
      expectCategory(
        docxPackage(body: '<w:foo/>'),
        DocumentReadFormat.docx,
        DocumentReadCategory.unsupported,
      );
      expectCategory(
        docxPackage(body: '<w:altChunk r:id="rId9"/>'),
        DocumentReadFormat.docx,
        DocumentReadCategory.external,
      );
      expectCategory(
        docxPackage(body: '<w:subDoc r:id="rId9"/>'),
        DocumentReadFormat.docx,
        DocumentReadCategory.external,
      );
      // A table nested inside an sdt is still rejected.
      expectCategory(
        docxPackage(
          body: '<w:sdt><w:sdtContent><w:tbl/></w:sdtContent></w:sdt>',
        ),
        DocumentReadFormat.docx,
        DocumentReadCategory.unsupported,
      );
    });

    test('table inside a paragraph text box is ignored (not a body table)', () {
      final ir = readDocx(
        docxPackage(
          body: wPara(
            '<w:r><w:t>正文</w:t></w:r>'
            '<w:r><w:drawing><w:txbxContent><w:tbl/></w:txbxContent>'
            '</w:drawing></w:r>',
          ),
        ),
      );
      expect(ir.paragraphs.single.text, '正文');
    });

    test('malformed document structure', () {
      expectCategory(
        docxPackage(
          documentXml: '$xmlDecl<w:document xmlns:w="$nsW"><w:body>'
              '<w:p><w:r><w:t>未闭合</w:t></w:r>',
        ),
        DocumentReadFormat.docx,
        DocumentReadCategory.xml,
      );
      expectCategory(
        docxPackage(
          documentXml: '$xmlDecl<w:document xmlns:w="$nsW"/>',
        ),
        DocumentReadFormat.docx,
        DocumentReadCategory.xml,
      );
      expectCategory(
        docxPackage(
          documentXml: '$xmlDecl<w:notDocument xmlns:w="$nsW"><w:body/></w:notDocument>',
        ),
        DocumentReadFormat.docx,
        DocumentReadCategory.xml,
      );
      // Malformed core.xml / styles.xml are XML errors when parsed.
      expectCategory(
        docxPackage(
          body: wPara(wRun('正文')),
          extraParts: {'docProps/core.xml': '<cp:coreProperties'},
        ),
        DocumentReadFormat.docx,
        DocumentReadCategory.xml,
      );
      expectCategory(
        docxPackage(body: wPara(wRun('正文')), stylesXml: '<w:styles'),
        DocumentReadFormat.docx,
        DocumentReadCategory.xml,
      );
    });
  });

  group('fields and external references', () {
    test('dangerous field instructions are rejected as external', () {
      for (final instruction in [
        ' DDEAUTO c:\\\\windows\\\\system32\\\\cmd.exe "/c calc" ',
        ' DDE "cmd" "/c calc" ',
        ' HYPERLINK "https://example.invalid/" ',
        ' INCLUDETEXT "C:\\\\secret.txt" ',
        ' INCLUDEPICTURE "https://example.invalid/x.png" ',
        ' INCLUDEPDF "x.pdf" ',
        ' LINK "https://example.invalid/x.xlsx" ',
        ' EMBED "x" ',
        ' DATABASE "x" ',
        ' IMPORT "x" ',
        ' PAGE "https://example.invalid/" ',
        ' PAGE "\\\\\\\\server\\\\share\\\\x" ',
      ]) {
        final error = readFailure(
          docxPackage(body: fieldXml(instruction)),
          DocumentReadFormat.docx,
        );
        expect(
          error.category,
          DocumentReadCategory.external,
          reason: '$instruction -> ${error.message}',
        );
      }
    });

    test('fldSimple instruction is checked; safe fields keep displayed text',
        () {
      final byte = docxPackage(
        body: fieldXml(' PAGE ', display: '1')
            + fieldXml(' TOC \\o "1-3" \\h \\z \\u ', display: '目录')
            .replaceFirst('<w:p>', '<w:p>'),
      );
      final ir = readDocx(byte);
      expect(ir.paragraphs.map((p) => p.text).toList(), ['1', '目录']);

      // fldSimple: safe instruction, displayed run text is kept.
      final simple = readDocx(
        docxPackage(
          body: '<w:p><w:fldSimple w:instr=" PAGE ">'
              '<w:r><w:t>2</w:t></w:r></w:fldSimple></w:p>',
        ),
      );
      expect(simple.paragraphs.single.text, '2');

      // fldSimple: DDE instruction is rejected.
      expectCategory(
        docxPackage(
          body: '<w:p><w:fldSimple w:instr=" DDEAUTO cmd /c calc ">'
              '<w:r><w:t>x</w:t></w:r></w:fldSimple></w:p>',
        ),
        DocumentReadFormat.docx,
        DocumentReadCategory.external,
      );
    });

    test('plain text that looks like a field or URL is kept as text', () {
      final ir = readDocx(
        docxPackage(
          body: wPara(
            wRun('DDE("cmd") 只是文本；HYPERLINK 也是文本；https://example.invalid/ 仍是文本'),
          ),
        ),
      );
      expect(
        ir.paragraphs.single.text,
        'DDE("cmd") 只是文本；HYPERLINK 也是文本；https://example.invalid/ 仍是文本',
      );
    });

    test('OLE/object/control elements are rejected', () {
      expectCategory(
        docxPackage(body: wPara('<w:r><w:object><w:embed/></w:object></w:r>')),
        DocumentReadFormat.docx,
        DocumentReadCategory.external,
      );
      expectCategory(
        docxPackage(body: wPara('<w:r><w:control r:id="rId1" w:name="x"/></w:r>')),
        DocumentReadFormat.docx,
        DocumentReadCategory.macro,
      );
    });

    test('external relationships are rejected even on unused relationships',
        () {
      final rels = '$xmlDecl<Relationships xmlns="$nsPkgRel">'
          '<Relationship Id="rId1" Type="$relBase/styles" Target="styles.xml"/>'
          '<Relationship Id="rId9" Type="$relBase/hyperlink" '
          'Target="https://example.invalid/" TargetMode="External"/>'
          '</Relationships>';
      final error = readFailure(
        docxPackage(
          body: wPara(wRun('正文')),
          documentRelsXml: rels,
        ),
        DocumentReadFormat.docx,
      );
      expect(error.category, DocumentReadCategory.external);
    });
  });

  group('limits and budgets', () {
    test('paragraph count and text length limits map to budget', () {
      // 2000 empty paragraphs are accepted (title comes from core.xml).
      final max = readDocx(
        docxPackage(body: List.filled(2000, '<w:p/>').join()),
      );
      expect(max.paragraphs, hasLength(2000));
      expectCategory(
        docxPackage(body: List.filled(2001, '<w:p/>').join()),
        DocumentReadFormat.docx,
        DocumentReadCategory.budget,
      );
      // Paragraph text 50000 accepted, 50001 budget.
      final long = readDocx(
        docxPackage(body: wPara(wRun('x' * 50000))),
      );
      expect(long.paragraphs.single.text.length, 50000);
      expectCategory(
        docxPackage(body: wPara(wRun('x' * 50001))),
        DocumentReadFormat.docx,
        DocumentReadCategory.budget,
      );
      // Title text 50000 accepted, 50001 budget.
      final longTitle = readDocx(
        docxPackage(body: wPara(wRun('x' * 50000), style: 'Title')),
      );
      expect(longTitle.title.length, 50000);
      expectCategory(
        docxPackage(body: wPara(wRun('x' * 50001), style: 'Title')),
        DocumentReadFormat.docx,
        DocumentReadCategory.budget,
      );
    });

    test('XML node/depth budgets and time budget', () {
      final simple = docxPackage(body: wPara(wRun('正文')));
      final error = readFailure(
        simple,
        DocumentReadFormat.docx,
        limits: const DocumentReadLimits(maxXmlNodes: 2),
      );
      expect(error.category, DocumentReadCategory.budget);
      expect(error.message, contains('节点数'));

      // document(1) > body(2) > p(3) > r(4) > t(5).
      final shallow = readFailure(
        simple,
        DocumentReadFormat.docx,
        limits: const DocumentReadLimits(maxXmlDepth: 4),
      );
      expect(shallow.category, DocumentReadCategory.budget);
      expect(shallow.message, contains('深度'));
      expect(
        readDocx(
          simple,
          limits: const DocumentReadLimits(maxXmlDepth: 5),
        ).paragraphs.single.text,
        '正文',
      );

      final timedOut = readFailure(
        simple,
        DocumentReadFormat.docx,
        limits: const DocumentReadLimits(timeBudget: Duration.zero),
      );
      expect(timedOut.category, DocumentReadCategory.budget);
    });
  });
}
