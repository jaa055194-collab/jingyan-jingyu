import 'package:jingyu_documents/jingyu_documents.dart';
import 'package:test/test.dart';

import 'read_support.dart';

HtmlIr readHtmlText(String html) => readHtml(u8(html));

void expectHtmlError(String html, DocumentReadCategory category) =>
    expectCategory(u8(html), DocumentReadFormat.html, category);

void main() {
  group('accepted restricted documents', () {
    test('all block types, heading levels, empty texts and literal entities',
        () {
      final html = restrictedHtml(
        title: '标题 <&> "引号"',
        blocks: '<h1>一</h1>\n<h2>二</h2>\n<h3>三</h3>\n<h4>四</h4>\n'
            '<h5>五</h5>\n<h6></h6>\n'
            '<p>文字 &amp; &lt;b&gt; &quot;x&quot; &apos;y&apos; &#65; &#x42; &#x1F600;</p>\n'
            '<p>第一行\r\n第二行\r第三行\n第四行\t制表</p>\n'
            '<ul>\n<li>甲</li>\n<li></li>\n</ul>\n'
            '<ol>\n</ol>\n',
      );
      final ir = readHtmlText(html);
      expect(ir.title, '标题 <&> "引号"');
      expect(ir.blocks, hasLength(10));
      final heading = ir.blocks[0] as HtmlHeadingBlock;
      expect(heading.text, '一');
      expect(heading.level, 1);
      final evidence = ir.blocks[4] as HtmlHeadingBlock;
      expect(evidence.text, '五');
      expect(evidence.level, 5);
      expect((ir.blocks[5] as HtmlHeadingBlock).text, '');
      expect((ir.blocks[5] as HtmlHeadingBlock).level, 6);
      expect(
        (ir.blocks[6] as HtmlParagraphBlock).text,
        '文字 & <b> "x" \'y\' A B 😀',
      );
      expect(
        (ir.blocks[7] as HtmlParagraphBlock).text,
        '第一行\n第二行\n第三行\n第四行\t制表',
      );
      final ul = ir.blocks[8] as HtmlListBlock;
      expect(ul.ordered, isFalse);
      expect(ul.items, ['甲', '']);
      final ol = ir.blocks[9] as HtmlListBlock;
      expect(ol.ordered, isTrue);
      expect(ol.items, isEmpty);
      final preview = buildPreviewModel(ir);
      expect(preview['kind'], 'html');
      expect(preview['title'], ir.title);
    });

    test('doctype is optional; uppercase tags/attrs and single quotes parse',
        () {
      const html = '<HTML LANG=\'zh-CN\'>\n<HEAD>\n'
          '<META CHARSET=\'utf-8\'>\n'
          '<META HTTP-EQUIV=\'Content-Security-Policy\' CONTENT="default-src \'none\'">\n'
          '<TITLE>大写样例</TITLE>\n'
          '</HEAD>\n<BODY>\n<MAIN CLASS=\'document\'>\n'
          '<HEADER CLASS=\'document-header\'><H1 CLASS=\'document-title\'>大写样例</H1></HEADER>\n'
          '<P>正文</P>\n</MAIN>\n</BODY>\n</HTML>\n';
      final ir = readHtmlText(html);
      expect(ir.title, '大写样例');
      expect((ir.blocks.single as HtmlParagraphBlock).text, '正文');
      // With no doctype the auto-sniffer still chooses HTML.
      expect(readDocument(u8(html)).kind, 'html');
    });

    test('comments, class attributes and optional style are accepted', () {
      final html = restrictedHtml(
        style: '',
        blocks: '<!-- 注释 -->\n'
            '<p class="lead">段落</p>\n'
            '<ul class="list"><li class="item">项</li></ul>\n',
        headExtra: '<!-- head注释 -->\n',
      );
      final ir = readHtmlText(html);
      expect((ir.blocks[0] as HtmlParagraphBlock).text, '段落');
      expect((ir.blocks[1] as HtmlListBlock).items, ['项']);
    });

    test('title may come from head only or from header h1 only', () {
      final headOnly = readHtmlText(
        restrictedHtml(includeHeader: false),
      );
      expect(headOnly.title, '安全读取样例');
      expect(headOnly.blocks, hasLength(3));

      final headerOnly = readHtmlText(
        restrictedHtml(includeTitle: false),
      );
      expect(headerOnly.title, '安全读取样例');

      // An empty <title> defers to the non-empty header title.
      final emptyHeadTitle = readHtmlText(
        restrictedHtml().replaceFirst(
          '<title>安全读取样例</title>',
          '<title></title>',
        ),
      );
      expect(emptyHeadTitle.title, '安全读取样例');
    });

    test('meta charset/name variants and minimal CSP variants are accepted', () {
      for (final csp in [
        "default-src 'none'",
        "default-src 'none'; style-src 'none'",
        "default-src 'none'; script-src 'none'",
        "DEFAULT-SRC 'NONE'; STYLE-SRC 'UNSAFE-INLINE'",
        "default-src 'none'; style-src 'unsafe-inline'; base-uri 'none'; form-action 'none'; connect-src 'none'",
      ]) {
        final ir = readHtmlText(restrictedHtml(csp: csp));
        expect(ir.title, '安全读取样例', reason: csp);
      }
      final withMeta = readHtmlText(
        restrictedHtml(
          headExtra: '<meta name="viewport" content="width=device-width">\n'
              '<meta name="description" content="desc">\n',
        ),
      );
      expect(withMeta.title, '安全读取样例');
    });

    test('CSS without external references or active constructs is allowed', () {
      final ir = readHtmlText(
        restrictedHtml(
          style: '@media (max-width: 600px) { body { color: #333; } }\n'
              'p::before { content: "a;b"; }\n',
        ),
      );
      expect(ir.title, '安全读取样例');
    });

    test('literal CRLF and CR normalize to LF; &#xD; stays CR', () {
      final ir = readHtmlText(
        restrictedHtml(
          blocks: '<p>a\r\nb\rc&#xD;d</p>\n',
        ),
      );
      expect((ir.blocks.single as HtmlParagraphBlock).text, 'a\nb\nc\rd');
    });
  });

  group('active and external content is rejected', () {
    test('inline script / iframe / object / embed without URLs are unsupported',
        () {
      for (final block in [
        '<script>alert(1)</script>',
        '<iframe></iframe>',
        '<object></object>',
        '<embed>',
        '<link rel="stylesheet">',
        '<form></form>',
        '<base>',
        '<svg></svg>',
        '<video></video>',
      ]) {
        expectHtmlError(
          restrictedHtml(blocks: '$htmlBaseBlocks$block\n'),
          DocumentReadCategory.unsupported,
        );
      }
      // Script in head is unsupported too.
      expectHtmlError(
        restrictedHtml(headExtra: '<script>alert(1)</script>\n'),
        DocumentReadCategory.unsupported,
      );
    });

    test('external URL attributes are external references', () {
      final cases = <String>[
        '<script src="https://example.invalid/x.js"></script>',
        '<iframe src="https://example.invalid/"></iframe>',
        '<object data="https://example.invalid/x"></object>',
        '<embed src="https://example.invalid/x">',
        '<a href="https://example.invalid/">链接</a>',
        '<a href="javascript:alert(1)">链接</a>',
        '<a href="//example.invalid/x">链接</a>',
        '<img src="https://example.invalid/x.png">',
        '<form action="https://example.invalid/"></form>',
      ];
      for (final block in cases) {
        expectHtmlError(
          restrictedHtml(blocks: '<p>$block</p>\n'),
          DocumentReadCategory.external,
        );
      }
      expectHtmlError(
        restrictedHtml(
          headExtra: '<link rel="stylesheet" href="https://example.invalid/x.css">\n',
        ),
        DocumentReadCategory.external,
      );
      expectHtmlError(
        restrictedHtml(headExtra: '<base href="https://example.invalid/">\n'),
        DocumentReadCategory.external,
      );
      expectHtmlError(
        restrictedHtml(
          headExtra: '<meta http-equiv="refresh" content="0;url=https://example.invalid/">\n',
        ),
        DocumentReadCategory.external,
      );
      // URL attributes win even when the element has another unsupported attr.
      expectHtmlError(
        restrictedHtml(
          headExtra:
              '<link rel="stylesheet" data-x="1" href="https://example.invalid/x.css">\n',
        ),
        DocumentReadCategory.external,
      );
    });

    test('event handler, inline style and unknown attributes are unsupported',
        () {
      for (final block in [
        '<p onclick="alert(1)">x</p>',
        '<p onmouseover="alert(1)">x</p>',
        '<p style="color:red">x</p>',
        '<p id="x">x</p>',
        '<p data-x="1">x</p>',
        '<p class="a" onclick="x">x</p>',
      ]) {
        expectHtmlError(
          restrictedHtml(blocks: '$block\n'),
          DocumentReadCategory.unsupported,
        );
      }
    });

    test('nested inline elements inside text blocks are rejected', () {
      expectHtmlError(
        restrictedHtml(blocks: '<p><b>粗体</b></p>\n'),
        DocumentReadCategory.unsupported,
      );
      expectHtmlError(
        restrictedHtml(blocks: '<p>a<br>b</p>\n'),
        DocumentReadCategory.unsupported,
      );
      expectHtmlError(
        restrictedHtml(blocks: '<p><img src="https://example.invalid/x.png"></p>\n'),
        DocumentReadCategory.external,
      );
      expectHtmlError(
        restrictedHtml(blocks: '<p><a href="https://example.invalid/">x</a></p>\n'),
        DocumentReadCategory.external,
      );
      expectHtmlError(
        restrictedHtml(blocks: '<ul><li>a<ul><li>b</li></ul></li></ul>\n'),
        DocumentReadCategory.unsupported,
      );
      expectHtmlError(
        restrictedHtml(blocks: '<ul><p>x</p></ul>\n'),
        DocumentReadCategory.unsupported,
      );
      expectHtmlError(
        restrictedHtml(blocks: '<div>块</div>\n'),
        DocumentReadCategory.unsupported,
      );
      expectHtmlError(
        restrictedHtml(blocks: '<h7>x</h7>\n'),
        DocumentReadCategory.unsupported,
      );
    });

    test('CSP must contain default-src \'none\' and nothing external', () {
      expectHtmlError(
        restrictedHtml(includeCsp: false),
        DocumentReadCategory.unsupported,
      );
      expectHtmlError(
        restrictedHtml(csp: 'default-src *'),
        DocumentReadCategory.external,
      );
      expectHtmlError(
        restrictedHtml(csp: "default-src 'self'"),
        DocumentReadCategory.external,
      );
      expectHtmlError(
        restrictedHtml(csp: 'default-src https:'),
        DocumentReadCategory.external,
      );
      expectHtmlError(
        restrictedHtml(csp: "default-src 'none'; script-src 'unsafe-inline'"),
        DocumentReadCategory.unsupported,
      );
      expectHtmlError(
        restrictedHtml(csp: "default-src 'none'; img-src https:"),
        DocumentReadCategory.external,
      );
      expectHtmlError(
        restrictedHtml(csp: "default-src 'none'; style-src 'self'"),
        DocumentReadCategory.external,
      );
      expectHtmlError(
        restrictedHtml(csp: "default-src 'none'; style-src 'unsafe-eval'"),
        DocumentReadCategory.unsupported,
      );
      expectHtmlError(
        restrictedHtml(csp: "default-src 'none'; base-uri *"),
        DocumentReadCategory.external,
      );
      expectHtmlError(
        restrictedHtml(csp: "default-src 'none'; form-action 'self'"),
        DocumentReadCategory.external,
      );
      expectHtmlError(
        restrictedHtml(csp: "default-src 'unsafe-inline'"),
        DocumentReadCategory.unsupported,
      );
      expectHtmlError(
        restrictedHtml(csp: "style-src 'unsafe-inline'"),
        DocumentReadCategory.unsupported,
      );
      expectHtmlError(
        restrictedHtml(csp: "default-src 'none'; default-src 'none'"),
        DocumentReadCategory.unsupported,
      );
      expectHtmlError(
        restrictedHtml(csp: "default-src"),
        DocumentReadCategory.unsupported,
      );
      expectHtmlError(
        restrictedHtml(csp: "default-src 'none'; style-src"),
        DocumentReadCategory.unsupported,
      );
      // Two CSP metas are rejected as ambiguous.
      expectHtmlError(
        restrictedHtml(
          headExtra:
              '<meta http-equiv="Content-Security-Policy" content="default-src \'none\'">\n',
        ),
        DocumentReadCategory.unsupported,
      );
    });

    test('CSS @import/url()/expression()/backslash are rejected', () {
      for (final style in [
        '@import url("https://example.invalid/x.css");\n',
        '@import "x.css";\n',
        'body { background: url(https://example.invalid/x.png); }\n',
        'body { background: URL(x.png); }\n',
        '@font-face { font-family: x; src: url(x.woff); }\n',
      ]) {
        expectHtmlError(
          restrictedHtml(style: style),
          DocumentReadCategory.external,
        );
      }
      for (final style in [
        'body { width: expression(alert(1)); }\n',
        'body { behavior: x; }\n',
        'body { color: red; } /* \\75 rl(x) */\n',
      ]) {
        expectHtmlError(
          restrictedHtml(style: style),
          DocumentReadCategory.unsupported,
        );
      }
      // javascript: in CSS is an active content marker.
      expectHtmlError(
        restrictedHtml(style: 'body { background: javascript:alert(1); }\n'),
        DocumentReadCategory.unsupported,
      );
    });
  });

  group('structure and entity errors', () {
    test('missing / duplicated document structure is unsupported', () {
      expectHtmlError('<div/>', DocumentReadCategory.unsupported);
      expectHtmlError(
        '<!doctype html><html><head><title>t</title>'
        '<meta http-equiv="Content-Security-Policy" content="default-src \'none\'">'
        '</head></html>',
        DocumentReadCategory.unsupported,
      );
      expectHtmlError(
        '<!doctype html><html><head><title>t</title>'
        '<meta http-equiv="Content-Security-Policy" content="default-src \'none\'">'
        '</head><body></body></html>',
        DocumentReadCategory.unsupported,
      );
      expectHtmlError(
        restrictedHtml(blocks: '裸文本\n'),
        DocumentReadCategory.unsupported,
      );
      expectHtmlError(
        restrictedHtml(includeTitle: false, includeHeader: false),
        DocumentReadCategory.unsupported,
      );
      // <title> and header h1 disagree.
      expectHtmlError(
        restrictedHtml(title: '标题一').replaceFirst(
          '<h1 class="document-title">标题一</h1>',
          '<h1 class="document-title">标题二</h1>',
        ),
        DocumentReadCategory.unsupported,
      );
      // Two headers / header with extra content / header without h1.
      expectHtmlError(
        restrictedHtml(
          blocks: '<header class="document-header"><h1>x</h1></header>\n',
        ),
        DocumentReadCategory.unsupported,
      );
      expectHtmlError(
        restrictedHtml(
          blocks: '<header class="document-header"><h1>x</h1><p>y</p></header>\n',
        ),
        DocumentReadCategory.unsupported,
      );
      expectHtmlError(
        restrictedHtml(
          blocks: '<header class="document-header"></header>\n',
        ),
        DocumentReadCategory.unsupported,
      );
      expectHtmlError(
        restrictedHtml(
          blocks: '<header class="document-header"><h1>a</h1><h1>b</h1></header>\n',
        ),
        DocumentReadCategory.unsupported,
      );
    });

    test('head/body/meta details', () {
      // head with bare text.
      expectHtmlError(
        restrictedHtml(headExtra: '裸文本\n'),
        DocumentReadCategory.unsupported,
      );
      // meta without a recognised attribute.
      expectHtmlError(
        restrictedHtml(headExtra: '<meta content="x">\n'),
        DocumentReadCategory.unsupported,
      );
      // meta name without content.
      expectHtmlError(
        restrictedHtml(headExtra: '<meta name="description">\n'),
        DocumentReadCategory.unsupported,
      );
      // non-UTF-8 charset.
      expectHtmlError(
        restrictedHtml().replaceFirst(
          '<meta charset="utf-8">',
          '<meta charset="iso-8859-1">',
        ),
        DocumentReadCategory.unsupported,
      );
      // unknown http-equiv.
      expectHtmlError(
        restrictedHtml(headExtra: '<meta http-equiv="X-UA-Compatible" content="IE=edge">\n'),
        DocumentReadCategory.unsupported,
      );
      // Two titles / two mains / two CSPs are covered above; two bodies:
      expectHtmlError(
        restrictedHtml(afterMain: '<main>second</main>\n'),
        DocumentReadCategory.unsupported,
      );
      // CSP meta without content.
      expectHtmlError(
        restrictedHtml().replaceFirst(
          '<meta http-equiv="Content-Security-Policy" content="$htmlCsp">',
          '<meta http-equiv="Content-Security-Policy">',
        ),
        DocumentReadCategory.unsupported,
      );
    });

    test('unknown entities are unsupported; bad references are XML errors', () {
      expectHtmlError(
        restrictedHtml(blocks: '<p>&nbsp;</p>\n'),
        DocumentReadCategory.unsupported,
      );
      expectHtmlError(
        restrictedHtml(blocks: '<p>&xxe;</p>\n'),
        DocumentReadCategory.unsupported,
      );
      for (final html in [
        restrictedHtml(blocks: '<p>&amp 没有分号</p>\n'),
        restrictedHtml(blocks: '<p>&#0;</p>\n'),
        restrictedHtml(blocks: '<p>&#x110000;</p>\n'),
        restrictedHtml(blocks: '<p>&#xD800;</p>\n'),
        restrictedHtml(blocks: '<p>&;</p>\n'),
      ]) {
        expectHtmlError(html, DocumentReadCategory.xml);
      }
    });

    test('DTD/DOCTYPE subsets and raw DTD declarations are xxe', () {
      final doctypeSubset = restrictedHtml().replaceFirst(
        '<!doctype html>',
        '<!DOCTYPE html [<!ENTITY xxe SYSTEM "file:///etc/passwd">]>',
      );
      expectHtmlError(doctypeSubset, DocumentReadCategory.xxe);
      expectHtmlError(
        restrictedHtml().replaceFirst(
          '<!doctype html>',
          '<!doctype html><!ENTITY xxe SYSTEM "file:///x">',
        ),
        DocumentReadCategory.xxe,
      );
      // External identifiers on the doctype are rejected as DTD-ish.
      expectHtmlError(
        restrictedHtml().replaceFirst(
          '<!doctype html>',
          '<!DOCTYPE html SYSTEM "about:legacy-compat">',
        ),
        DocumentReadCategory.xxe,
      );
      // Other doctypes are unsupported.
      expectHtmlError(
        restrictedHtml().replaceFirst('<!doctype html>', '<!DOCTYPE foo>'),
        DocumentReadCategory.unsupported,
      );
      // A second doctype is malformed.
      expectHtmlError(
        restrictedHtml().replaceFirst(
          '<!doctype html>',
          '<!doctype html>\n<!doctype html>',
        ),
        DocumentReadCategory.xml,
      );
    });

    test('malformed markup and bad encodings are XML errors', () {
      for (final html in [
        restrictedHtml(blocks: '<p>未闭合\n'),
        restrictedHtml(blocks: '<p>a</div>\n'),
        restrictedHtml(blocks: '<p>a</p></p>\n'),
        restrictedHtml(blocks: '<p a="1" a="2">x</p>\n'),
        restrictedHtml(blocks: '<p a=x"y>x</p>\n'),
        restrictedHtml(blocks: '<p a="x<y">x</p>\n'),
        restrictedHtml(blocks: '<!-- 未闭合注释\n'),
        restrictedHtml(blocks: '<p>a</p'),
        restrictedHtml(blocks: '<?xml version="1.0"?>\n'),
        restrictedHtml().replaceFirst('<!doctype html>', '<!doctypehtml>'),
      ]) {
        expectHtmlError(html, DocumentReadCategory.xml);
      }
      // Invalid UTF-8 and UTF-16 BOM.
      expectCategory(
        <int>[...u8(restrictedHtml()), 0xFF],
        DocumentReadFormat.html,
        DocumentReadCategory.xml,
      );
      expectCategory(
        <int>[0xFF, 0xFE, ...u8('<!doctype html>')],
        DocumentReadFormat.html,
        DocumentReadCategory.xml,
      );
      // Literal NUL is not a valid HTML character.
      expectCategory(
        u8(restrictedHtml(blocks: '<p>a\u0000b</p>\n')),
        DocumentReadFormat.html,
        DocumentReadCategory.xml,
      );
    });

    test('empty / non-HTML inputs', () {
      expectCategory(
        u8(''),
        DocumentReadFormat.html,
        DocumentReadCategory.unsupported,
      );
      expectCategory(
        u8('   \n'),
        DocumentReadFormat.html,
        DocumentReadCategory.unsupported,
      );
      expectCategory(
        u8('plain text'),
        DocumentReadFormat.html,
        DocumentReadCategory.xml,
      );
    });
  });

  group('limits', () {
    test('block count, list items and text length map to budget', () {
      final manyBlocks = StringBuffer();
      for (var i = 0; i < 2001; i++) {
        manyBlocks.write('<p>x</p>\n');
      }
      expectHtmlError(
        restrictedHtml(blocks: manyBlocks.toString()),
        DocumentReadCategory.budget,
      );
      final manyItems = StringBuffer('<ul>\n');
      for (var i = 0; i < 2001; i++) {
        manyItems.write('<li>x</li>\n');
      }
      manyItems.write('</ul>\n');
      expectHtmlError(
        restrictedHtml(blocks: manyItems.toString()),
        DocumentReadCategory.budget,
      );
      expectHtmlError(
        restrictedHtml(blocks: '<p>${'x' * 50001}</p>\n'),
        DocumentReadCategory.budget,
      );
      expectHtmlError(
        restrictedHtml(blocks: '<h2>${'x' * 50001}</h2>\n'),
        DocumentReadCategory.budget,
      );
      // 50000 characters are accepted.
      final max = readHtmlText(
        restrictedHtml(blocks: '<p>${'x' * 50000}</p>\n'),
      );
      expect((max.blocks.single as HtmlParagraphBlock).text.length, 50000);
      // Title over 50000 characters is a budget error.
      final longTitle = 'x' * 50001;
      expectHtmlError(
        restrictedHtml(title: longTitle),
        DocumentReadCategory.budget,
      );
    });

    test('XML node/depth/input budgets', () {
      final html = u8(restrictedHtml());
      final nodeError = readFailure(
        html,
        DocumentReadFormat.html,
        limits: const DocumentReadLimits(maxXmlNodes: 6),
      );
      expect(nodeError.category, DocumentReadCategory.budget);
      expect(nodeError.message, contains('节点数'));
      // html(1) > body(2) > main(3) > header(4) > h1(5) ...
      final depthError = readFailure(
        html,
        DocumentReadFormat.html,
        limits: const DocumentReadLimits(maxXmlDepth: 3),
      );
      expect(depthError.category, DocumentReadCategory.budget);
      expect(depthError.message, contains('深度'));
      final inputError = readFailure(
        html,
        DocumentReadFormat.html,
        limits: DocumentReadLimits(maxInputBytes: html.length - 1),
      );
      expect(inputError.category, DocumentReadCategory.budget);
      final timeError = readFailure(
        html,
        DocumentReadFormat.html,
        limits: const DocumentReadLimits(timeBudget: Duration.zero),
      );
      expect(timeError.category, DocumentReadCategory.budget);
    });
  });
}
