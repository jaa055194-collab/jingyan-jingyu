import 'dart:convert';
import 'dart:typed_data';

import 'package:archive/archive.dart';
import 'package:crypto/crypto.dart';
import 'package:jingyu_documents/src/errors.dart';
import 'package:jingyu_documents/src/ir.dart';
import 'package:jingyu_documents/src/writers.dart';
import 'package:test/test.dart';

// ---------------------------------------------------------------------------
// Helpers
// ---------------------------------------------------------------------------

List<int> collect(Iterable<List<int>> chunks) {
  final out = <int>[];
  for (final chunk in chunks) {
    out.addAll(chunk);
  }
  return out;
}

String textOf(Iterable<List<int>> chunks) => utf8.decode(collect(chunks));

String sha256Hex(List<int> bytes) => sha256.convert(bytes).toString();

/// Collects chunks while asserting the output contract: non-empty chunks, no
/// chunk larger than [chunkSize], every non-final chunk exactly [chunkSize].
List<List<int>> collectChunks(
  Iterable<List<int>> chunks, {
  required int chunkSize,
  String? label,
}) {
  final out = chunks.toList();
  expect(out, isNotEmpty, reason: '$label: at least one chunk');
  for (var i = 0; i < out.length; i++) {
    expect(out[i], isNotEmpty, reason: '$label: no empty chunk at $i');
    expect(
      out[i].length,
      lessThanOrEqualTo(chunkSize),
      reason: '$label: chunk $i not larger than chunkSize',
    );
    if (i < out.length - 1) {
      expect(
        out[i].length,
        chunkSize,
        reason: '$label: non-final chunk $i must be full',
      );
    }
  }
  return out;
}

/// Deterministic xorshift bytes (near incompressible).
Uint8List noiseBytes(int length, [int seed = 0x12345678]) {
  final out = Uint8List(length);
  var x = seed & 0xFFFFFFFF;
  for (var i = 0; i < length; i++) {
    x ^= (x << 13) & 0xFFFFFFFF;
    x ^= x >> 17;
    x ^= (x << 5) & 0xFFFFFFFF;
    x &= 0xFFFFFFFF;
    out[i] = x & 0xFF;
  }
  return out;
}

// ---------------------------------------------------------------------------
// Minimal strict XML 1.0 well-formedness checker for the generated parts.
// (No `xml` package is in the dependency set; this independently checks tag
// balance, quoting, entity syntax, single root and XML Char validity.)
// ---------------------------------------------------------------------------

final RegExp _xmlName = RegExp(r'[A-Za-z_][A-Za-z0-9_.:-]*');
final RegExp _entity = RegExp(
  r'&(?:amp|lt|gt|quot|apos|#[0-9]+|#x[0-9A-Fa-f]+);',
);

void expectWellFormedXml(String xml, {String? label}) {
  final where = label ?? 'xml';
  var pos = 0;
  var rootSeen = false;
  var rootClosed = false;
  final stack = <String>[];
  final text = StringBuffer();

  Never fail(String message) {
    throw FormatException(
      '$where: XML not well-formed at offset $pos: $message\n'
      '${xml.substring(pos < 40 ? 0 : pos - 40, pos + 40 > xml.length ? xml.length : pos + 40)}',
    );
  }

  void checkText(String value) {
    // XML 1.0 Char check, including surrogate pairing.
    for (var i = 0; i < value.length; i++) {
      final unit = value.codeUnitAt(i);
      if (unit >= 0xD800 && unit <= 0xDBFF) {
        if (i + 1 >= value.length) fail('lone high surrogate in text');
        final low = value.codeUnitAt(i + 1);
        if (low < 0xDC00 || low > 0xDFFF) fail('unpaired high surrogate');
        i++;
      } else if (unit >= 0xDC00 && unit <= 0xDFFF) {
        fail('lone low surrogate in text');
      } else if (unit == 0x09 || unit == 0x0A || unit == 0x0D) {
        // allowed
      } else if (unit < 0x20 || unit == 0xFFFE || unit == 0xFFFF) {
        fail('illegal XML 1.0 character U+${unit.toRadixString(16)}');
      }
    }
  }

  void checkReferenceSyntax(String value) {
    var i = 0;
    while (i < value.length) {
      final amp = value.indexOf('&', i);
      if (amp < 0) break;
      final semi = value.indexOf(';', amp);
      if (semi < 0) fail('unterminated entity reference');
      final ref = value.substring(amp, semi + 1);
      if (!_entity.hasMatch(ref)) fail('unknown entity $ref');
      final numeric = RegExp(
        r'^&#(?:x([0-9A-Fa-f]+)|([0-9]+));$',
      ).firstMatch(ref);
      if (numeric != null) {
        final cp = numeric.group(1) != null
            ? int.parse(numeric.group(1)!, radix: 16)
            : int.parse(numeric.group(2)!);
        final valid =
            cp == 0x9 ||
            cp == 0xA ||
            cp == 0xD ||
            (cp >= 0x20 && cp <= 0xD7FF) ||
            (cp >= 0xE000 && cp <= 0xFFFD) ||
            (cp >= 0x10000 && cp <= 0x10FFFF);
        if (!valid) fail('illegal character reference $ref');
      }
      i = semi + 1;
    }
  }

  void parseAttributes(String tagBody) {
    var i = 0;
    final seen = <String>{};
    while (i < tagBody.length) {
      while (i < tagBody.length && tagBody.codeUnitAt(i) <= 0x20) {
        i++;
      }
      if (i >= tagBody.length) break;
      final nameMatch = _xmlName.matchAsPrefix(tagBody, i);
      if (nameMatch == null) fail('bad attribute name');
      final name = nameMatch.group(0)!;
      if (!seen.add(name)) fail('duplicate attribute $name');
      i = nameMatch.end;
      while (i < tagBody.length && tagBody.codeUnitAt(i) <= 0x20) {
        i++;
      }
      if (i >= tagBody.length || tagBody[i] != '=') {
        fail('missing = after $name');
      }
      i++;
      while (i < tagBody.length && tagBody.codeUnitAt(i) <= 0x20) {
        i++;
      }
      if (i >= tagBody.length || (tagBody[i] != '"' && tagBody[i] != "'")) {
        fail('attribute $name is not quoted');
      }
      final quote = tagBody[i];
      final close = tagBody.indexOf(quote, i + 1);
      if (close < 0) fail('unterminated attribute $name');
      final value = tagBody.substring(i + 1, close);
      if (value.contains('<')) fail('raw < in attribute $name');
      checkText(value);
      checkReferenceSyntax(value);
      i = close + 1;
    }
  }

  while (pos < xml.length) {
    final lt = xml.indexOf('<', pos);
    if (lt < 0) {
      final tail = xml.substring(pos);
      checkText(tail);
      checkReferenceSyntax(tail);
      text.write(tail);
      pos = xml.length;
      break;
    }
    if (lt > pos) {
      final chunk = xml.substring(pos, lt);
      checkText(chunk);
      checkReferenceSyntax(chunk);
      text.write(chunk);
      pos = lt;
    }
    if (xml.startsWith('<?xml ', pos)) {
      final end = xml.indexOf('?>', pos);
      if (end < 0) fail('unterminated XML declaration');
      if (rootSeen) fail('declaration after root');
      pos = end + 2;
      continue;
    }
    if (xml.startsWith('<!--', pos)) {
      fail('comments not expected in generated parts');
    }
    if (xml.startsWith('<![CDATA[', pos)) {
      fail('CDATA not expected in generated parts');
    }
    if (xml.startsWith('</', pos)) {
      final close = xml.indexOf('>', pos);
      if (close < 0) fail('unterminated end tag');
      final name = xml.substring(pos + 2, close).trim();
      if (stack.isEmpty) fail('end tag </$name> with no open tag');
      if (stack.last != name) {
        fail('end tag </$name> does not match <${stack.last}>');
      }
      stack.removeLast();
      if (stack.isEmpty) {
        rootClosed = true;
      }
      pos = close + 1;
      continue;
    }
    // Start tag.
    if (rootClosed) fail('content after root element');
    var i = pos + 1;
    final nameMatch = _xmlName.matchAsPrefix(xml, i);
    if (nameMatch == null) fail('bad start tag');
    final name = nameMatch.group(0)!;
    i = nameMatch.end;
    var quote = 0;
    var selfClosing = false;
    while (i < xml.length) {
      final ch = xml.codeUnitAt(i);
      if (ch == 0x22 || ch == 0x27) {
        quote = quote == 0 ? ch : (quote == ch ? 0 : quote);
        i++;
      } else if (quote == 0 && ch == 0x3E) {
        selfClosing = xml.codeUnitAt(i - 1) == 0x2F;
        break;
      } else {
        i++;
      }
    }
    if (i >= xml.length) fail('unterminated start tag <$name>');
    final body = xml.substring(nameMatch.end, i);
    parseAttributes(selfClosing ? body.substring(0, body.length - 1) : body);
    rootSeen = true;
    if (selfClosing) {
      if (stack.isEmpty) rootClosed = true;
    } else {
      stack.add(name);
    }
    pos = i + 1;
  }
  expect(stack, isEmpty, reason: '$where: unclosed tags $stack');
  expect(rootSeen, isTrue, reason: '$where: has a root element');
  expect(rootClosed, isTrue, reason: '$where: root element was closed');
  expect(text.toString(), isNotEmpty, reason: '$where: has text content');
}

Map<String, List<int>> unzipBytes(List<int> bytes, {String? label}) {
  final archive = ZipDecoder().decodeBytes(bytes, verify: true);
  return {
    for (final file in archive.files) file.name: List<int>.from(file.content),
  };
}

String unzipText(Map<String, List<int>> parts, String name) =>
    utf8.decode(parts[name]!, allowMalformed: false);

String join(Iterable<String> parts) => parts.join();

// ---------------------------------------------------------------------------
// Shared sample IR
// ---------------------------------------------------------------------------

const String specialText =
    '中文 & <tag> "双引号" \'单引号\' 😀 ]]> tab\tnewline\n保留  前后空格  ';

final DocxIr docxSample = DocxIr(
  title: '2026 年度规划 & <Roadmap> "鲸语"',
  paragraphs: const [
    DocxParagraph(
      text: '第一段：鲸言鲸语本地优先文档引擎，A & B < C > D "quoted" \'single\' 😀',
    ),
    DocxParagraph(text: '一、市场回顾 & 机会', style: 'heading1'),
    DocxParagraph(
      text: '要点一：<script>alert("x")</script> 不是标签',
      style: 'bullet',
    ),
    DocxParagraph(
      text: '  leading and trailing spaces\twith tab  ',
      style: 'bullet',
    ),
    DocxParagraph(text: '二、执行计划', style: 'heading1'),
    DocxParagraph(text: '', style: 'bullet'),
    DocxParagraph(text: ''),
    DocxParagraph(text: '第一行\n第二行\n第三行'),
    DocxParagraph(text: 'CR行一\r\nCR行二'),
    DocxParagraph(text: ']]> 与 &amp; 字面量'),
  ],
);

final XlsxIr xlsxSample = XlsxIr(
  sheets: [
    XlsxSheet(
      name: '销售数据 2026',
      rows: [
        const [
          XlsxTextCell('产品'),
          XlsxTextCell('编码'),
          XlsxTextCell('数量'),
          XlsxTextCell('金额'),
          XlsxTextCell('备注'),
        ],
        const [
          XlsxTextCell('鲸鱼玩偶'),
          XlsxTextCell('000123'),
          XlsxNumberCell(12),
          XlsxNumberCell(129.5),
          XlsxTextCell('= 不是公式'),
        ],
        const [
          XlsxTextCell('<标签>&"引号"'),
          XlsxTextCell('007'),
          XlsxNumberCell(0),
          XlsxTextCell('=1+1'),
          XlsxFormulaCell('SUM(C2:C3)'),
        ],
        const [
          XlsxTextCell('  pad  '),
          XlsxEmptyCell(),
          XlsxNumberCell(-3.25),
          XlsxNumberCell(1e21),
          XlsxTextCell('line1\nline2'),
        ],
        const [],
        const [],
      ],
    ),
    const XlsxSheet(name: '空表', rows: []),
    const XlsxSheet(
      name: 'Sheet3 & <x>',
      rows: [
        [XlsxTextCell('a&b'), XlsxTextCell('<c>')],
        [],
        [XlsxEmptyCell()],
      ],
    ),
    const XlsxSheet(
      name: '公式',
      rows: [
        [
          XlsxTextCell('=1+1'),
          XlsxFormulaCell('IF(1<2,"是","否")'),
          XlsxFormulaCell('CONCAT("a&b","c")'),
        ],
      ],
    ),
  ],
);

final PptxIr pptxSample = PptxIr(
  slides: const [
    PptxSlide(
      title: '鲸言鲸语 2026 产品发布',
      bullets: [
        '开场：<b>不是标签</b> & "引用"',
        '第二点：中文要点字数较长，用于检查换行与排版是否可读。',
        '第三点 123',
      ],
    ),
    PptxSlide(title: 'Roadmap & 计划', bullets: ['Q1 完成 & 上线', '', 'Q3 复盘']),
    PptxSlide(title: '谢谢 & 欢迎提问', bullets: []),
    PptxSlide(
      title: '第四页：多行文本',
      bullets: ['第一行\n第二行', '  前后空格  ', 'emoji 😀 与 <script>alert(1)</script>'],
    ),
  ],
);

const HtmlIr htmlSample = HtmlIr(
  title: '测试文档 & <Title>',
  blocks: [
    HtmlHeadingBlock(text: '一级标题 <script>alert(1)</script>', level: 1),
    HtmlParagraphBlock(
      text:
          '段落一：普通中文 & <b>粗体？</b> & "引号" & \'单引号\' & <img src=x onerror=alert(1)>',
    ),
    HtmlParagraphBlock(text: '第一行\n第二行\n第三行'),
    HtmlHeadingBlock(text: '六级标题', level: 6),
    HtmlHeadingBlock(text: '二级标题', level: 2),
    HtmlHeadingBlock(text: '三级标题', level: 3),
    HtmlHeadingBlock(text: '四级标题', level: 4),
    HtmlHeadingBlock(text: '五级标题', level: 5),
    HtmlListBlock(items: ['无序 & <li>', '第二项\n换行']),
    HtmlListBlock(items: ['有序一', '有序二'], ordered: true),
    HtmlListBlock(items: []),
    HtmlParagraphBlock(text: ''),
    HtmlParagraphBlock(text: 'emoji 😀 与 C1 \u0085 字符'),
  ],
);

const String markdownSampleText =
    '# 标题\r\n\r\n正文中文 with trailing spaces   \r\n- item\r\n'
    '```dart\nprint("hi");\n```\n\n结尾 no newline';

const MarkdownIr markdownSample = MarkdownIr(text: markdownSampleText);

// ---------------------------------------------------------------------------
// Package graph checks shared by DOCX / XLSX / PPTX
// ---------------------------------------------------------------------------

void expectOoxmlPackage(
  String format,
  Map<String, List<int>> parts, {
  required Set<String> requiredEntries,
}) {
  // Required entries exist.
  for (final name in requiredEntries) {
    expect(
      parts.containsKey(name),
      isTrue,
      reason: '$format: missing part $name',
    );
  }
  // All XML parts are well-formed XML 1.0.
  final xmlNames = parts.keys
      .where((name) => name.endsWith('.xml') || name.endsWith('.rels'))
      .toList();
  expect(xmlNames, isNotEmpty);
  for (final name in xmlNames) {
    final xml = unzipText(parts, name);
    expect(
      () => expectWellFormedXml(xml, label: '$format:$name'),
      returnsNormally,
      reason: '$format: $name must be well-formed XML',
    );
  }

  // Content types: every part is covered (by extension default or override)
  // and every override points at an existing part.
  final contentTypes = unzipText(parts, '[Content_Types].xml');
  final defaults = <String, String>{
    for (final m in RegExp(
      r'<Default Extension="([^"]+)" ContentType="([^"]+)"/>',
    ).allMatches(contentTypes))
      m.group(1)!: m.group(2)!,
  };
  final overrides = <String, String>{
    for (final m in RegExp(
      r'<Override PartName="([^"]+)" ContentType="([^"]+)"/>',
    ).allMatches(contentTypes))
      m.group(1)!.substring(1): m.group(2)!,
  };
  expect(
    defaults['rels'],
    'application/vnd.openxmlformats-package.relationships+xml',
  );
  expect(defaults['xml'], 'application/xml');
  for (final name in parts.keys) {
    if (name == '[Content_Types].xml') continue;
    final extension = name.contains('.') ? name.split('.').last : '';
    expect(
      overrides.containsKey(name) || defaults.containsKey(extension),
      isTrue,
      reason: '$format: no content type for $name',
    );
  }
  for (final partName in overrides.keys) {
    expect(
      parts.containsKey(partName),
      isTrue,
      reason: '$format: content-type override for missing part $partName',
    );
  }

  // Relationships: every target resolves to an existing part; targets are
  // unique per source; every non-rels, non-content-types part is referenced.
  final referenced = <String>{};
  for (final name in parts.keys.where((n) => n.endsWith('.rels'))) {
    final relsXml = unzipText(parts, name);
    expect(
      relsXml.contains(
        'xmlns="http://schemas.openxmlformats.org/package/2006/relationships"',
      ),
      isTrue,
      reason: '$format: $name has the relationships namespace',
    );
    final base = name == '_rels/.rels'
        ? ''
        : name.substring(0, name.indexOf('/_rels/'));
    final ids = <String>[];
    for (final m in RegExp(
      r'<Relationship Id="([^"]+)" Type="([^"]+)" Target="([^"]+)"/>',
    ).allMatches(relsXml)) {
      final id = m.group(1)!;
      final type = m.group(2)!;
      final target = m.group(3)!;
      ids.add(id);
      expect(
        type,
        startsWith('http://schemas.openxmlformats.org/'),
        reason:
            '$format: $name relationship type is an OOXML relationship type',
      );
      final resolved = _resolveTarget(base, target);
      expect(
        parts.containsKey(resolved),
        isTrue,
        reason: '$format: $name $id -> $target resolves to missing $resolved',
      );
      referenced.add(resolved);
    }
    expect(
      ids.toSet().length,
      ids.length,
      reason: '$format: $name relationship ids are unique',
    );
  }
  for (final name in parts.keys) {
    if (name == '[Content_Types].xml' || name.endsWith('.rels')) continue;
    expect(
      referenced.contains(name),
      isTrue,
      reason: '$format: part $name is not referenced by any relationship',
    );
  }

  // Every .rels source part exists (except the package-level _rels/.rels).
  for (final name in parts.keys.where((n) => n.endsWith('.rels'))) {
    if (name == '_rels/.rels') continue;
    final owner = name
        .replaceFirst('/_rels/', '/')
        .replaceFirst(RegExp(r'\.rels$'), '');
    expect(
      parts.containsKey(owner),
      isTrue,
      reason: '$format: relationship part $name has no owner $owner',
    );
  }
}

String _resolveTarget(String base, String target) {
  final segments = target.startsWith('/')
      ? <String>[]
      : base.split('/').where((s) => s.isNotEmpty).toList();
  final targetSegments = target.startsWith('/')
      ? target.substring(1).split('/')
      : target.split('/');
  for (final segment in targetSegments) {
    if (segment == '..') {
      expect(
        segments,
        isNotEmpty,
        reason: 'relationship target escapes the package: $target',
      );
      segments.removeLast();
    } else if (segment.isNotEmpty && segment != '.') {
      segments.add(segment);
    }
  }
  return segments.join('/');
}

Set<String> relTargets(Map<String, List<int>> parts, String relsName) {
  final relsXml = unzipText(parts, relsName);
  final base = relsName == '_rels/.rels'
      ? ''
      : relsName.substring(0, relsName.indexOf('/_rels/'));
  return {
    for (final m in RegExp(r'Target="([^"]+)"').allMatches(relsXml))
      _resolveTarget(base, m.group(1)!),
  };
}

void expectDeterministicAndChunkInvariant(
  String format,
  Iterable<List<int>> Function(int chunkSize) build, {
  List<int> chunkSizes = const [1, 7, 64, 257, 1024],
}) {
  final firstChunks = collectChunks(
    build(65536),
    chunkSize: 65536,
    label: '$format default',
  );
  final first = collect(firstChunks);
  final digest = sha256Hex(first);
  final second = collect(build(65536));
  expect(
    second,
    first,
    reason: '$format: rebuild of same IR must be byte-identical',
  );
  expect(sha256Hex(second), digest);

  for (final chunkSize in chunkSizes) {
    final chunks = collectChunks(
      build(chunkSize),
      chunkSize: chunkSize,
      label: '$format chunk=$chunkSize',
    );
    final bytes = collect(chunks);
    expect(bytes, first, reason: '$format: chunkSize=$chunkSize changes bytes');
    expect(sha256Hex(bytes), digest);
  }
}

void main() {
  // -------------------------------------------------------------------------
  // DOCX
  // -------------------------------------------------------------------------
  group('writeDocxBytes', () {
    test('produces a real DOCX package with all required parts', () {
      final parts = unzipBytes(
        collect(writeDocxBytes(docxSample)),
        label: 'docx',
      );
      const required = {
        '[Content_Types].xml',
        '_rels/.rels',
        'docProps/core.xml',
        'docProps/app.xml',
        'word/document.xml',
        'word/styles.xml',
        'word/numbering.xml',
        'word/settings.xml',
        'word/_rels/document.xml.rels',
      };
      expect(parts.keys.toSet(), required);
      expectOoxmlPackage('docx', parts, requiredEntries: required);
      expect(relTargets(parts, '_rels/.rels'), {
        'word/document.xml',
        'docProps/core.xml',
        'docProps/app.xml',
      });
      expect(relTargets(parts, 'word/_rels/document.xml.rels'), {
        'word/styles.xml',
        'word/numbering.xml',
        'word/settings.xml',
      });
    });

    test('document.xml encodes title, headings, bullets and escaping', () {
      final parts = unzipBytes(collect(writeDocxBytes(docxSample)));
      final docXml = unzipText(parts, 'word/document.xml');
      // Title paragraph: Title style + explicit bold run + escaped title.
      expect(
        docXml,
        contains(
          '<w:p><w:pPr><w:pStyle w:val="Title"/></w:pPr>'
          '<w:r><w:rPr><w:b/></w:rPr><w:t xml:space="preserve">'
          '2026 年度规划 &amp; &lt;Roadmap&gt; "鲸语"</w:t></w:r></w:p>',
        ),
      );
      // Heading 1 paragraphs use the real Heading1 style.
      expect(
        RegExp(r'<w:pStyle w:val="Heading1"/>').allMatches(docXml).length,
        2,
      );
      // Bullets use ListParagraph + numbering (numId 1 / ilvl 0).
      expect(
        RegExp(r'<w:pStyle w:val="ListParagraph"/>').allMatches(docXml).length,
        3,
      );
      expect(
        RegExp(
          r'<w:numPr><w:ilvl w:val="0"/><w:numId w:val="1"/></w:numPr>',
        ).allMatches(docXml).length,
        3,
      );
      // Total paragraphs = title + IR paragraphs; empty body paragraphs are
      // still real paragraphs.
      expect(
        RegExp(r'<w:p[ >/]').allMatches(docXml).length,
        1 + docxSample.paragraphs.length,
      );
      // Escaping of &, <, > in text, including injection payloads.
      expect(
        docXml,
        contains(
          '第一段：鲸言鲸语本地优先文档引擎，A &amp; B &lt; C &gt; D "quoted" \'single\' 😀',
        ),
      );
      expect(
        docXml,
        contains('要点一：&lt;script&gt;alert("x")&lt;/script&gt; 不是标签'),
      );
      expect(docXml, contains(']]&gt; 与 &amp;amp; 字面量'));
      expect(docXml, isNot(contains('<script>')));
      expect(docXml, isNot(contains('<tag>')));
      // Whitespace-sensitive text: leading/trailing spaces, tab, newlines.
      expect(
        docXml,
        contains(
          '<w:t xml:space="preserve">  leading and trailing spaces\twith tab  </w:t>',
        ),
      );
      // Line feeds become real <w:br/> breaks (Word shows literal LF in w:t
      // as a space), with one w:t segment per source line.
      expect(
        docXml,
        contains(
          '<w:t xml:space="preserve">第一行</w:t><w:br/>'
          '<w:t xml:space="preserve">第二行</w:t><w:br/>'
          '<w:t xml:space="preserve">第三行</w:t>',
        ),
      );
      // CRLF is one visible break instead of a character reference plus LF;
      // XML EOL normalization can no longer rewrite it.
      expect(
        docXml,
        contains(
          '<w:t xml:space="preserve">CR行一</w:t><w:br/>'
          '<w:t xml:space="preserve">CR行二</w:t>',
        ),
      );
      // Empty body paragraph and empty bullet paragraph still carry styles.
      expect(docXml, contains('<w:p/>'));
      expect(
        docXml,
        contains(
          '<w:p><w:pPr><w:pStyle w:val="ListParagraph"/>'
          '<w:numPr><w:ilvl w:val="0"/><w:numId w:val="1"/></w:numPr></w:pPr></w:p>',
        ),
      );
      // Section properties close the body.
      expect(docXml, contains('<w:sectPr><w:pgSz w:w="11906" w:h="16838"/>'));
      expect(docXml, endsWith('</w:body></w:document>'));
      // No XML-invalid characters anywhere in the document part.
      expect(
        () => expectWellFormedXml(docXml, label: 'document.xml'),
        returnsNormally,
      );
    });

    test('styles, numbering and settings define real Word structures', () {
      final parts = unzipBytes(collect(writeDocxBytes(docxSample)));
      final styles = unzipText(parts, 'word/styles.xml');
      expect(
        styles,
        contains(
          '<w:style w:type="paragraph" w:default="1" w:styleId="Normal">',
        ),
      );
      expect(
        styles,
        contains('<w:style w:type="paragraph" w:styleId="Title">'),
      );
      expect(
        styles,
        contains('<w:style w:type="paragraph" w:styleId="Heading1">'),
      );
      expect(styles, contains('<w:name w:val="heading 1"/>'));
      expect(styles, contains('<w:outlineLvl w:val="0"/>'));
      expect(
        styles,
        contains('<w:style w:type="paragraph" w:styleId="ListParagraph">'),
      );
      expect(styles, contains('w:eastAsia="Microsoft YaHei"'));

      final numbering = unzipText(parts, 'word/numbering.xml');
      expect(numbering, contains('<w:abstractNum w:abstractNumId="0">'));
      expect(numbering, contains('<w:numFmt w:val="bullet"/>'));
      expect(numbering, contains('<w:lvl w:ilvl="8">'));
      expect(
        numbering,
        contains('<w:num w:numId="1"><w:abstractNumId w:val="0"/></w:num>'),
      );

      final settings = unzipText(parts, 'word/settings.xml');
      expect(settings, contains('<w:compatSetting w:name="compatibilityMode"'));
      expect(settings, contains('<w:defaultTabStop w:val="720"/>'));

      final core = unzipText(parts, 'docProps/core.xml');
      expect(
        core,
        contains('<dc:title>2026 年度规划 &amp; &lt;Roadmap&gt; "鲸语"</dc:title>'),
      );
      expect(
        core,
        contains(
          '<dcterms:created xsi:type="dcterms:W3CDTF">2024-01-01T00:00:00Z</dcterms:created>',
        ),
      );
      // Fixed metadata: every W3CDTF timestamp is the same constant, never
      // the wall clock.
      final stamps = RegExp(
        r'\d{4}-\d{2}-\d{2}T\d{2}:\d{2}:\d{2}Z',
      ).allMatches(core).map((m) => m.group(0)).toSet();
      expect(stamps, {'2024-01-01T00:00:00Z'});
    });

    test('empty paragraphs list still yields a valid document', () {
      const ir = DocxIr(title: '只有标题 & <ok>', paragraphs: []);
      final parts = unzipBytes(collect(writeDocxBytes(ir)));
      expectOoxmlPackage(
        'docx-empty',
        parts,
        requiredEntries: {'word/document.xml'},
      );
      final docXml = unzipText(parts, 'word/document.xml');
      expect(RegExp(r'<w:p[ >/]').allMatches(docXml).length, 1);
      expect(docXml, contains('只有标题 &amp; &lt;ok&gt;'));
      expect(docXml, contains('<w:sectPr>'));
    });

    test('deterministic and chunk-size invariant', () {
      expectDeterministicAndChunkInvariant(
        'docx',
        (chunkSize) => writeDocxBytes(docxSample, chunkSize: chunkSize),
      );
    });

    test('rejects invalid XML 1.0 characters and invalid Unicode', () {
      const badTexts = [
        '\u0000',
        '\u0008',
        '\u000B',
        '\u000C',
        '\u001F',
        '\uFFFE',
        '\uFFFF',
        '\uD800',
        '\uDC00',
        'a\uD800b',
        '\uDC00\uD800',
      ];
      // Title (docProps + document.xml) invalid characters.
      for (final bad in badTexts) {
        expect(
          () => collect(
            writeDocxBytes(DocxIr(title: '标题$bad', paragraphs: const [])),
          ),
          throwsA(isA<DocumentWriteException>()),
          reason: 'title ${bad.codeUnits}',
        );
        // Paragraph text invalid characters (body, heading, bullet).
        for (final style in ['body', 'heading1', 'bullet']) {
          expect(
            () => collect(
              writeDocxBytes(
                DocxIr(
                  title: '标题',
                  paragraphs: [DocxParagraph(text: '段落$bad', style: style)],
                ),
              ),
            ),
            throwsA(isA<DocumentWriteException>()),
            reason: 'paragraph $style ${bad.codeUnits}',
          );
        }
      }
      // C1 controls and tab/LF/CR are valid XML 1.0 characters and survive.
      final parts = unzipBytes(
        collect(
          writeDocxBytes(
            const DocxIr(
              title: 'C1 \u0085 控制',
              paragraphs: [
                DocxParagraph(text: 'C1: \u007F\u0080\u0085\u009F 结束'),
              ],
            ),
          ),
        ),
      );
      final docXml = unzipText(parts, 'word/document.xml');
      expect(docXml, contains('C1: \u007F\u0080\u0085\u009F 结束'));
      expect(docXml, contains('C1 \u0085 控制'));
      expect(
        () => expectWellFormedXml(docXml, label: 'docx C1'),
        returnsNormally,
      );
    });

    test('rejects unknown paragraph styles on direct writer calls', () {
      expect(
        () => collect(
          writeDocxBytes(
            const DocxIr(
              title: '标题',
              paragraphs: [DocxParagraph(text: 'x', style: 'quote')],
            ),
          ),
        ),
        throwsA(isA<DocumentWriteException>()),
      );
    });

    test('invalid chunkSize is rejected eagerly', () {
      for (final chunkSize in [0, -1]) {
        expect(
          () => writeDocxBytes(docxSample, chunkSize: chunkSize),
          throwsA(isA<DocumentWriteException>()),
        );
      }
    });

    test(
      '2000 paragraphs and a 50000-character Chinese paragraph stay bounded',
      () {
        final paragraphs = <DocxParagraph>[
          for (var i = 0; i < 1999; i++)
            DocxParagraph(
              text: '第$i段：鲸言鲸语流式文档写入测试，中文段落 & <tag> "quote"。',
              style: ['body', 'heading1', 'bullet'][i % 3],
            ),
          DocxParagraph(text: '鲸' * 50000),
        ];
        expect(paragraphs.length, 2000);
        final ir = DocxIr(title: '两千段落压力测试', paragraphs: paragraphs);
        final sw = Stopwatch()..start();
        final chunks = collectChunks(
          writeDocxBytes(ir),
          chunkSize: 65536,
          label: 'docx large',
        );
        final bytes = collect(chunks);
        sw.stop();
        expect(
          sw.elapsedMilliseconds,
          lessThan(30000),
          reason: '2000 paragraphs took ${sw.elapsedMilliseconds}ms',
        );
        final parts = unzipBytes(bytes, label: 'docx large');
        final docXml = unzipText(parts, 'word/document.xml');
        expect(RegExp(r'<w:p[ >/]').allMatches(docXml).length, 2001);
        expect(docXml, contains('鲸' * 50000));
        expect(
          RegExp(r'<w:pStyle w:val="Heading1"/>').allMatches(docXml).length,
          666,
        );
        expect(parts['word/document.xml']!.length, greaterThan(150000));
      },
    );
  });

  // -------------------------------------------------------------------------
  // XLSX
  // -------------------------------------------------------------------------
  group('writeXlsxBytes', () {
    test('produces a real XLSX package with all required parts', () {
      final parts = unzipBytes(
        collect(writeXlsxBytes(xlsxSample)),
        label: 'xlsx',
      );
      const required = {
        '[Content_Types].xml',
        '_rels/.rels',
        'docProps/core.xml',
        'docProps/app.xml',
        'xl/workbook.xml',
        'xl/_rels/workbook.xml.rels',
        'xl/styles.xml',
        'xl/worksheets/sheet1.xml',
        'xl/worksheets/sheet2.xml',
        'xl/worksheets/sheet3.xml',
        'xl/worksheets/sheet4.xml',
      };
      expect(parts.keys.toSet(), required);
      expectOoxmlPackage('xlsx', parts, requiredEntries: required);
      expect(relTargets(parts, '_rels/.rels'), {
        'xl/workbook.xml',
        'docProps/core.xml',
        'docProps/app.xml',
      });
      expect(relTargets(parts, 'xl/_rels/workbook.xml.rels'), {
        'xl/worksheets/sheet1.xml',
        'xl/worksheets/sheet2.xml',
        'xl/worksheets/sheet3.xml',
        'xl/worksheets/sheet4.xml',
        'xl/styles.xml',
      });
    });

    test('workbook lists sheets in order with escaped names and rels', () {
      final parts = unzipBytes(collect(writeXlsxBytes(xlsxSample)));
      final workbook = unzipText(parts, 'xl/workbook.xml');
      expect(
        workbook,
        contains('<sheet name="销售数据 2026" sheetId="1" r:id="rId1"/>'),
      );
      expect(workbook, contains('<sheet name="空表" sheetId="2" r:id="rId2"/>'));
      expect(
        workbook,
        contains(
          '<sheet name="Sheet3 &amp; &lt;x&gt;" sheetId="3" r:id="rId3"/>',
        ),
      );
      expect(workbook, contains('<sheet name="公式" sheetId="4" r:id="rId4"/>'));
      expect(
        workbook,
        contains('<calcPr calcId="191029" fullCalcOnLoad="1"/>'),
      );
      final rels = unzipText(parts, 'xl/_rels/workbook.xml.rels');
      expect(
        rels,
        contains(
          'Id="rId4" Type="http://schemas.openxmlformats.org/officeDocument/2006/relationships/worksheet" Target="worksheets/sheet4.xml"',
        ),
      );
      expect(
        rels,
        contains(
          'Id="rId5" Type="http://schemas.openxmlformats.org/officeDocument/2006/relationships/styles" Target="styles.xml"',
        ),
      );
      final styles = unzipText(parts, 'xl/styles.xml');
      expect(
        styles,
        contains(
          '<cellStyles count="1"><cellStyle name="Normal" xfId="0" builtinId="0"/></cellStyles>',
        ),
      );
    });

    test('cell types, exact text, formulas and dimension in sheet XML', () {
      final parts = unzipBytes(collect(writeXlsxBytes(xlsxSample)));
      final s1 = unzipText(parts, 'xl/worksheets/sheet1.xml');
      // Dimension follows engine.js semantics: last row (trailing empty rows
      // included) x last non-empty column; empty rows/columns are not emitted.
      expect(s1, contains('<dimension ref="A1:E6"/>'));
      expect(s1, isNot(contains('<row r="5"')));
      expect(s1, isNot(contains('<row r="6"')));
      // Text stays text: inlineStr with xml:space="preserve" for every text
      // cell, so leading zeros, leading '=', and < & are exact values.
      expect(
        s1,
        contains(
          '<c r="B2" t="inlineStr"><is><t xml:space="preserve">000123</t></is></c>',
        ),
      );
      expect(
        s1,
        contains(
          '<c r="B3" t="inlineStr"><is><t xml:space="preserve">007</t></is></c>',
        ),
      );
      expect(
        s1,
        contains(
          '<c r="E2" t="inlineStr"><is><t xml:space="preserve">= 不是公式</t></is></c>',
        ),
      );
      expect(
        s1,
        contains(
          '<c r="D3" t="inlineStr"><is><t xml:space="preserve">=1+1</t></is></c>',
        ),
      );
      expect(
        s1,
        contains(
          '<c r="A3" t="inlineStr"><is><t xml:space="preserve">&lt;标签&gt;&amp;"引号"</t></is></c>',
        ),
      );
      expect(
        s1,
        contains(
          '<c r="E4" t="inlineStr"><is><t xml:space="preserve">line1\nline2</t></is></c>',
        ),
      );
      expect(
        s1,
        contains(
          '<c r="A4" t="inlineStr"><is><t xml:space="preserve">  pad  </t></is></c>',
        ),
      );
      // Numbers: numeric <v>, no t attribute.
      expect(s1, contains('<c r="C2"><v>12</v></c>'));
      expect(s1, contains('<c r="D2"><v>129.5</v></c>'));
      expect(s1, contains('<c r="C3"><v>0</v></c>'));
      expect(s1, contains('<c r="C4"><v>-3.25</v></c>'));
      final bigNumber = RegExp(r'<c r="D4"><v>([^<]+)</v></c>').firstMatch(s1);
      expect(bigNumber, isNotNull);
      expect(double.parse(bigNumber!.group(1)!), 1e21);
      // Formula: <f> with escaped expression, NO cached <v>, and it is not a
      // text cell.
      expect(s1, contains('<c r="E3" t="str"><f>SUM(C2:C3)</f></c>'));
      final e3 = RegExp(r'<c r="E3"[^>]*>.*?</c>').firstMatch(s1)!.group(0)!;
      expect(e3, isNot(contains('<v')));
      expect(e3, contains('t="str"'));
      // Empty cells are omitted entirely (B4, A5, B5, C5, A6, E6).
      for (final addr in ['B4', 'A5', 'B5', 'C5', 'A6', 'E6']) {
        expect(
          s1,
          isNot(contains('r="$addr"')),
          reason: 'empty cell $addr must be omitted',
        );
      }
      // Empty sheet: valid dimension A1 + empty sheetData.
      final s2 = unzipText(parts, 'xl/worksheets/sheet2.xml');
      expect(s2, contains('<dimension ref="A1"/>'));
      expect(s2, contains('<sheetData></sheetData>'));
      // Trailing empty rows extend the dimension but not sheetData.
      final s3 = unzipText(parts, 'xl/worksheets/sheet3.xml');
      expect(s3, contains('<dimension ref="A1:B3"/>'));
      expect(s3, isNot(contains('<row r="2"')));
      expect(s3, isNot(contains('<row r="3"')));
      // Formula escaping (< and &) in the '公式' sheet.
      final s4 = unzipText(parts, 'xl/worksheets/sheet4.xml');
      expect(s4, contains('<c r="B1" t="str"><f>IF(1&lt;2,"是","否")</f></c>'));
      expect(
        s4,
        contains('<c r="C1" t="str"><f>CONCAT("a&amp;b","c")</f></c>'),
      );
      expect(
        s4,
        contains(
          '<c r="A1" t="inlineStr"><is><t xml:space="preserve">=1+1</t></is></c>',
        ),
      );
    });

    test(
      'rejects oversize Excel strings and formulas instead of truncating',
      () {
        // 32767 UTF-16 code units is Excel's cell text limit: accepted.
        final maxText = 'a' * kMaxExcelCellTextLength;
        final parts = unzipBytes(
          collect(
            writeXlsxBytes(
              XlsxIr(
                sheets: [
                  XlsxSheet(
                    name: 'S',
                    rows: [
                      [XlsxTextCell(maxText)],
                      [XlsxFormulaCell('X' * kMaxExcelFormulaLength)],
                    ],
                  ),
                ],
              ),
            ),
          ),
        );
        final sheet = unzipText(parts, 'xl/worksheets/sheet1.xml');
        expect(sheet, contains('r="A1"'));
        expect(sheet, contains('r="A2"'));

        expect(
          () => collect(
            writeXlsxBytes(
              XlsxIr(
                sheets: [
                  XlsxSheet(
                    name: 'S',
                    rows: [
                      [XlsxTextCell('a' * (kMaxExcelCellTextLength + 1))],
                    ],
                  ),
                ],
              ),
            ),
          ),
          throwsA(isA<DocumentWriteException>()),
          reason: '32768-char text cell must be rejected, not truncated',
        );
        // UTF-16 code units are what count: 16384 emoji = 32768 units.
        expect(
          () => collect(
            writeXlsxBytes(
              XlsxIr(
                sheets: [
                  XlsxSheet(
                    name: 'S',
                    rows: [
                      [XlsxTextCell('😀' * 16384)],
                    ],
                  ),
                ],
              ),
            ),
          ),
          throwsA(isA<DocumentWriteException>()),
          reason: 'surrogate pairs count as two UTF-16 code units',
        );
        expect(
          () => collect(
            writeXlsxBytes(
              XlsxIr(
                sheets: [
                  XlsxSheet(
                    name: 'S',
                    rows: [
                      [XlsxFormulaCell('X' * (kMaxExcelFormulaLength + 1))],
                    ],
                  ),
                ],
              ),
            ),
          ),
          throwsA(isA<DocumentWriteException>()),
          reason: '8193-char formula must be rejected',
        );
      },
    );

    test('deterministic and chunk-size invariant', () {
      expectDeterministicAndChunkInvariant(
        'xlsx',
        (chunkSize) => writeXlsxBytes(xlsxSample, chunkSize: chunkSize),
      );
    });

    test(
      'rejects invalid XML characters, non-finite numbers and invalid sheets',
      () {
        const badTexts = [
          '\u0000',
          '\u0008',
          '\u000B',
          '\u001F',
          '\uFFFE',
          '\uFFFF',
          '\uD800',
          '\uDC00',
        ];
        for (final bad in badTexts) {
          // Sheet name (attribute in workbook.xml).
          expect(
            () => collect(
              writeXlsxBytes(
                XlsxIr(
                  sheets: [XlsxSheet(name: '名$bad', rows: const [])],
                ),
              ),
            ),
            throwsA(isA<DocumentWriteException>()),
            reason: 'sheet name ${bad.codeUnits}',
          );
          // Text cell.
          expect(
            () => collect(
              writeXlsxBytes(
                XlsxIr(
                  sheets: [
                    XlsxSheet(
                      name: 'S',
                      rows: [
                        [XlsxTextCell('文$bad')],
                      ],
                    ),
                  ],
                ),
              ),
            ),
            throwsA(isA<DocumentWriteException>()),
            reason: 'text cell ${bad.codeUnits}',
          );
          // Formula cell.
          expect(
            () => collect(
              writeXlsxBytes(
                XlsxIr(
                  sheets: [
                    XlsxSheet(
                      name: 'S',
                      rows: [
                        [XlsxFormulaCell('SUM(A1$bad)')],
                      ],
                    ),
                  ],
                ),
              ),
            ),
            throwsA(isA<DocumentWriteException>()),
            reason: 'formula ${bad.codeUnits}',
          );
        }
        // Non-finite numbers never reach Excel as NaN/Infinity text.
        for (final value in [
          double.nan,
          double.infinity,
          double.negativeInfinity,
        ]) {
          expect(
            () => collect(
              writeXlsxBytes(
                XlsxIr(
                  sheets: [
                    XlsxSheet(
                      name: 'S',
                      rows: [
                        [XlsxNumberCell(value)],
                      ],
                    ),
                  ],
                ),
              ),
            ),
            throwsA(isA<DocumentWriteException>()),
            reason: 'non-finite $value',
          );
        }
        // C1 controls are legal XML 1.0 and preserved in attributes and text.
        final c1 = collect(
          writeXlsxBytes(
            const XlsxIr(
              sheets: [
                XlsxSheet(
                  name: 'C1 \u0085 表',
                  rows: [
                    [XlsxTextCell('值\u007F\u0085\u009F')],
                  ],
                ),
              ],
            ),
          ),
        );
        final parts = unzipBytes(c1);
        expect(
          unzipText(parts, 'xl/workbook.xml'),
          contains('name="C1 \u0085 表"'),
        );
        expect(
          unzipText(parts, 'xl/worksheets/sheet1.xml'),
          contains('值\u007F\u0085\u009F'),
        );

        // Writer-level structural guards.
        expect(
          () => collect(writeXlsxBytes(const XlsxIr(sheets: []))),
          throwsA(isA<DocumentWriteException>()),
        );
        expect(
          () => collect(
            writeXlsxBytes(
              XlsxIr(
                sheets: [
                  for (var i = 0; i < 17; i++)
                    XlsxSheet(name: '表$i', rows: const []),
                ],
              ),
            ),
          ),
          throwsA(isA<DocumentWriteException>()),
        );
        expect(
          () => collect(
            writeXlsxBytes(
              const XlsxIr(
                sheets: [
                  XlsxSheet(
                    name: 'S',
                    rows: [
                      [
                        XlsxTextCell('a'),
                        XlsxTextCell('b'),
                      ], // duplicate name test below
                    ],
                  ),
                  XlsxSheet(name: 'S', rows: []),
                ],
              ),
            ),
          ),
          throwsA(isA<DocumentWriteException>()),
        );
        expect(
          () => collect(
            writeXlsxBytes(
              XlsxIr(
                sheets: [
                  XlsxSheet(
                    name: 'S',
                    rows: [
                      [
                        for (var c = 0; c < maxXlsxColumns + 1; c++)
                          const XlsxEmptyCell(),
                      ],
                    ],
                  ),
                ],
              ),
            ),
          ),
          throwsA(isA<DocumentWriteException>()),
        );
        expect(
          () => collect(
            writeXlsxBytes(
              XlsxIr(
                sheets: [
                  XlsxSheet(
                    name: 'S',
                    rows: [for (var r = 0; r < maxXlsxRows + 1; r++) const []],
                  ),
                ],
              ),
            ),
          ),
          throwsA(isA<DocumentWriteException>()),
        );
      },
    );

    test('invalid chunkSize is rejected eagerly', () {
      expect(
        () => writeXlsxBytes(xlsxSample, chunkSize: 0),
        throwsA(isA<DocumentWriteException>()),
      );
    });

    test('5000 rows of cells stay bounded and round-trip', () {
      final rows = <List<XlsxCell>>[
        for (var r = 0; r < 4999; r++)
          [
            XlsxTextCell('行$r'),
            XlsxNumberCell(r),
            XlsxFormulaCell('A${r + 1}&"x"'),
            const XlsxEmptyCell(),
            XlsxTextCell('中文 & <tag>'),
          ],
        [const XlsxTextCell('最后一行')],
      ];
      final ir = XlsxIr(
        sheets: [XlsxSheet(name: '大表', rows: rows)],
      );
      final sw = Stopwatch()..start();
      final bytes = collect(writeXlsxBytes(ir));
      sw.stop();
      expect(
        sw.elapsedMilliseconds,
        lessThan(30000),
        reason: '5000 rows took ${sw.elapsedMilliseconds}ms',
      );
      final parts = unzipBytes(bytes);
      final sheet = unzipText(parts, 'xl/worksheets/sheet1.xml');
      expect(sheet, contains('<dimension ref="A1:E5000"/>'));
      expect(RegExp(r'<row r="').allMatches(sheet).length, 5000);
      expect(sheet, contains('<c r="C4999" t="str"><f>A4999&amp;"x"</f></c>'));
      expect(
        sheet,
        contains(
          '<row r="5000"><c r="A5000" t="inlineStr"><is><t xml:space="preserve">最后一行</t></is></c></row>',
        ),
      );
    });
  });

  // -------------------------------------------------------------------------
  // PPTX
  // -------------------------------------------------------------------------
  group('writePptxBytes', () {
    List<String> pptxRequiredEntries(int slides) => [
      '[Content_Types].xml',
      '_rels/.rels',
      'docProps/core.xml',
      'docProps/app.xml',
      'ppt/presentation.xml',
      'ppt/_rels/presentation.xml.rels',
      'ppt/presProps.xml',
      'ppt/viewProps.xml',
      'ppt/theme/theme1.xml',
      'ppt/slideMasters/slideMaster1.xml',
      'ppt/slideMasters/_rels/slideMaster1.xml.rels',
      'ppt/slideLayouts/slideLayout1.xml',
      'ppt/slideLayouts/_rels/slideLayout1.xml.rels',
      for (var i = 1; i <= slides; i++) 'ppt/slides/slide$i.xml',
      for (var i = 1; i <= slides; i++) 'ppt/slides/_rels/slide$i.xml.rels',
    ];

    test(
      'produces a complete PresentationML package with master/layout/theme',
      () {
        final parts = unzipBytes(
          collect(writePptxBytes(pptxSample)),
          label: 'pptx',
        );
        final required = pptxRequiredEntries(pptxSample.slides.length).toSet();
        expect(parts.keys.toSet(), required);
        expectOoxmlPackage('pptx', parts, requiredEntries: required);
        expect(relTargets(parts, '_rels/.rels'), {
          'ppt/presentation.xml',
          'docProps/core.xml',
          'docProps/app.xml',
        });
        final presRels = relTargets(parts, 'ppt/_rels/presentation.xml.rels');
        expect(
          presRels,
          containsAll({
            'ppt/slideMasters/slideMaster1.xml',
            'ppt/theme/theme1.xml',
            'ppt/presProps.xml',
            'ppt/viewProps.xml',
            for (var i = 1; i <= 4; i++) 'ppt/slides/slide$i.xml',
          }),
        );
        expect(
          relTargets(parts, 'ppt/slideMasters/_rels/slideMaster1.xml.rels'),
          {'ppt/slideLayouts/slideLayout1.xml', 'ppt/theme/theme1.xml'},
        );
        expect(
          relTargets(parts, 'ppt/slideLayouts/_rels/slideLayout1.xml.rels'),
          {'ppt/slideMasters/slideMaster1.xml'},
        );
        for (var i = 1; i <= 4; i++) {
          expect(relTargets(parts, 'ppt/slides/_rels/slide$i.xml.rels'), {
            'ppt/slideLayouts/slideLayout1.xml',
          });
        }
        final presentation = unzipText(parts, 'ppt/presentation.xml');
        expect(
          presentation,
          contains('<p:sldMasterId id="2147483648" r:id="rId1"/>'),
        );
        for (var i = 0; i < 4; i++) {
          expect(
            presentation,
            contains('<p:sldId id="${256 + i}" r:id="rId${i + 3}"/>'),
          );
        }
        expect(presentation, contains('<p:sldSz cx="12192000" cy="6858000"/>'));
        expect(
          presentation,
          contains('<p:notesSz cx="6858000" cy="9144000"/>'),
        );
        final master = unzipText(parts, 'ppt/slideMasters/slideMaster1.xml');
        expect(
          master,
          contains('<p:sldLayoutId id="2147483649" r:id="rId1"/>'),
        );
        expect(master, contains('<p:clrMap bg1="lt1" tx1="dk1"'));
        expect(master, contains('<a:defRPr sz="2800" b="1">'));
        final layout = unzipText(parts, 'ppt/slideLayouts/slideLayout1.xml');
        expect(layout, contains('type="blank" preserve="1"'));
        final theme = unzipText(parts, 'ppt/theme/theme1.xml');
        expect(theme, contains('<a:clrScheme name="Jingyu">'));
        expect(theme, contains('<a:fmtScheme name="Jingyu">'));
        expect(theme, contains('script="Hans" typeface="Microsoft YaHei"'));
        final viewProps = unzipText(parts, 'ppt/viewProps.xml');
        expect(viewProps, contains('<p:normalViewPr>'));
        final core = unzipText(parts, 'docProps/core.xml');
        expect(core, contains('<dc:title>鲸言鲸语 2026 产品发布</dc:title>'));
        expect(
          unzipText(parts, 'docProps/app.xml'),
          contains('<Slides>4</Slides>'),
        );
      },
    );

    test('slides keep IR order with editable title/bullet text boxes', () {
      final parts = unzipBytes(collect(writePptxBytes(pptxSample)));
      final slides = [
        for (var i = 1; i <= 4; i++) unzipText(parts, 'ppt/slides/slide$i.xml'),
      ];
      // Slide 1: title + 3 bullets.
      expect(slides[0], contains('name="Title 1"'));
      expect(slides[0], contains('txBox="1"'));
      expect(
        slides[0],
        contains('<a:t xml:space="preserve">鲸言鲸语 2026 产品发布</a:t>'),
      );
      expect(slides[0], contains('name="Content 2"'));
      for (final bullet in [
        '开场：&lt;b&gt;不是标签&lt;/b&gt; &amp; "引用"',
        '第二点：中文要点字数较长，用于检查换行与排版是否可读。',
        '第三点 123',
      ]) {
        expect(slides[0], contains('<a:t xml:space="preserve">$bullet</a:t>'));
      }
      expect(slides[0], isNot(contains('<script>')));
      expect(slides[0], isNot(contains('<b>')));
      expect(
        RegExp(r'<a:p>').allMatches(slides[0]).length,
        4,
      ); // title + 3 bullets
      expect(slides[0], contains('<a:buChar char="\u2022"/>'));
      expect(slides[0], contains('marL="342900" indent="-342900"'));
      // Slide 2: middle bullet is an empty paragraph that still has bullet
      // paragraph properties; title is attribute-escaped.
      expect(
        slides[1],
        contains('<a:t xml:space="preserve">Roadmap &amp; 计划</a:t>'),
      );
      expect(slides[1], contains('Q1 完成 &amp; 上线'));
      expect(slides[1], contains('Q3 复盘'));
      expect(
        slides[1],
        contains(
          '<a:p><a:pPr marL="342900" indent="-342900"><a:spcBef><a:spcPts val="600"/></a:spcBef><a:buFont typeface="Arial"/><a:buChar char="\u2022"/></a:pPr><a:endParaRPr lang="zh-CN" altLang="en-US" sz="2000" dirty="0"/></a:p>',
        ),
      );
      expect(RegExp(r'<a:p>').allMatches(slides[1]).length, 4);
      // Slide 3: no bullets -> title text box only (reference behaviour).
      expect(
        slides[2],
        contains('<a:t xml:space="preserve">谢谢 &amp; 欢迎提问</a:t>'),
      );
      expect(slides[2], isNot(contains('name="Content 2"')));
      expect(RegExp(r'<p:sp>').allMatches(slides[2]).length, 1);
      // Slide 4: multi-line bullet keeps literal newline; whitespace preserved;
      // injection text escaped inside a:t.
      expect(slides[3], contains('<a:t xml:space="preserve">第一行\n第二行</a:t>'));
      expect(slides[3], contains('<a:t xml:space="preserve">  前后空格  </a:t>'));
      expect(
        slides[3],
        contains('emoji 😀 与 &lt;script&gt;alert(1)&lt;/script&gt;'),
      );
      expect(slides[3], isNot(contains('<script>')));
      // All slides have the required clrMap override and reference the layout.
      for (final slide in slides) {
        expect(
          slide,
          startsWith('<?xml version="1.0" encoding="UTF-8" standalone="yes"?>'),
        );
        expect(
          slide,
          contains('<p:clrMapOvr><a:masterClrMapping/></p:clrMapOvr>'),
        );
      }
    });

    test('a single-slide deck is valid; empty bullet list handled', () {
      const ir = PptxIr(
        slides: [PptxSlide(title: '仅一页 & <ok>', bullets: [])],
      );
      final parts = unzipBytes(collect(writePptxBytes(ir)));
      expect(parts.keys.toSet(), pptxRequiredEntries(1).toSet());
      expectOoxmlPackage(
        'pptx-1',
        parts,
        requiredEntries: {'ppt/slides/slide1.xml'},
      );
      final slide = unzipText(parts, 'ppt/slides/slide1.xml');
      expect(slide, contains('仅一页 &amp; &lt;ok&gt;'));
      expect(slide, isNot(contains('name="Content 2"')));
      final pres = unzipText(parts, 'ppt/presentation.xml');
      expect(pres, contains('<p:sldId id="256" r:id="rId3"/>'));
      final rels = unzipText(parts, 'ppt/_rels/presentation.xml.rels');
      expect(
        rels,
        contains(
          'Id="rId4" Type="http://schemas.openxmlformats.org/officeDocument/2006/relationships/presProps" Target="presProps.xml"',
        ),
      );
      expect(
        rels,
        contains(
          'Id="rId5" Type="http://schemas.openxmlformats.org/officeDocument/2006/relationships/viewProps" Target="viewProps.xml"',
        ),
      );
      expect(
        unzipText(parts, 'docProps/app.xml'),
        contains('<Slides>1</Slides>'),
      );
    });

    test('deterministic and chunk-size invariant', () {
      expectDeterministicAndChunkInvariant(
        'pptx',
        (chunkSize) => writePptxBytes(pptxSample, chunkSize: chunkSize),
      );
    });

    test('rejects invalid XML characters and invalid slide sets', () {
      const badTexts = [
        '\u0000',
        '\u0008',
        '\u000B',
        '\u001F',
        '\uFFFE',
        '\uFFFF',
        '\uD800',
        '\uDC00',
        '\uDC00\uD800',
      ];
      for (final bad in badTexts) {
        expect(
          () => collect(
            writePptxBytes(
              PptxIr(
                slides: [PptxSlide(title: '标题$bad', bullets: const [])],
              ),
            ),
          ),
          throwsA(isA<DocumentWriteException>()),
          reason: 'title ${bad.codeUnits}',
        );
        expect(
          () => collect(
            writePptxBytes(
              PptxIr(
                slides: [
                  PptxSlide(title: '标题', bullets: ['要点$bad']),
                ],
              ),
            ),
          ),
          throwsA(isA<DocumentWriteException>()),
          reason: 'bullet ${bad.codeUnits}',
        );
      }
      expect(
        () => collect(writePptxBytes(const PptxIr(slides: []))),
        throwsA(isA<DocumentWriteException>()),
      );
      expect(
        () => collect(
          writePptxBytes(
            PptxIr(
              slides: [
                for (var i = 0; i < 101; i++)
                  PptxSlide(title: '页$i', bullets: const []),
              ],
            ),
          ),
        ),
        throwsA(isA<DocumentWriteException>()),
      );
      // C1 controls are valid XML 1.0 and preserved.
      final parts = unzipBytes(
        collect(
          writePptxBytes(
            const PptxIr(
              slides: [
                PptxSlide(
                  title: 'C1 \u0085 标题',
                  bullets: ['值\u007F\u0080\u009F'],
                ),
              ],
            ),
          ),
        ),
      );
      expect(
        unzipText(parts, 'ppt/slides/slide1.xml'),
        contains('C1 \u0085 标题'),
      );
      expect(
        unzipText(parts, 'ppt/slides/slide1.xml'),
        contains('值\u007F\u0080\u009F'),
      );
    });

    test('invalid chunkSize is rejected eagerly', () {
      expect(
        () => writePptxBytes(pptxSample, chunkSize: 0),
        throwsA(isA<DocumentWriteException>()),
      );
    });

    test('100 slides x 50 bullets stay bounded', () {
      final slides = <PptxSlide>[
        for (var s = 0; s < 100; s++)
          PptxSlide(
            title: '第$s页 & <标题>',
            bullets: [
              for (var b = 0; b < 50; b++) '要点$b：鲸言鲸语幻灯片内容 & <b>不是标签</b>',
            ],
          ),
      ];
      final ir = PptxIr(slides: slides);
      final sw = Stopwatch()..start();
      final bytes = collect(writePptxBytes(ir));
      sw.stop();
      expect(
        sw.elapsedMilliseconds,
        lessThan(30000),
        reason: '100 slides took ${sw.elapsedMilliseconds}ms',
      );
      final parts = unzipBytes(bytes);
      expect(parts.length, 13 + 2 * 100);
      expect(parts.containsKey('ppt/slides/slide100.xml'), isTrue);
      final last = unzipText(parts, 'ppt/slides/slide100.xml');
      expect(RegExp(r'<a:p>').allMatches(last).length, 51);
      expect(last, contains('要点49：'));
      expect(last, isNot(contains('<b>')));
      expectOoxmlPackage(
        'pptx-100',
        parts,
        requiredEntries: {'ppt/slides/slide100.xml', 'ppt/slides/slide1.xml'},
      );
    });
  });

  // -------------------------------------------------------------------------
  // HTML
  // -------------------------------------------------------------------------
  group('writeHtmlBytes', () {
    test('is a complete static UTF-8 HTML document with a script-free CSP', () {
      final html = textOf(writeHtmlBytes(htmlSample));
      expect(html, startsWith('<!doctype html>\n<html lang="zh-CN">\n'));
      expect(html, contains('<meta charset="utf-8">'));
      expect(
        html,
        contains(
          '<meta http-equiv="Content-Security-Policy" content="default-src \'none\'; style-src \'unsafe-inline\'; base-uri \'none\'; form-action \'none\'">',
        ),
      );
      expect(html, contains('<title>测试文档 &amp; &lt;Title&gt;</title>'));
      expect(html, contains('<style>\n'));
      expect(html, contains('white-space: pre-wrap;'));
      expect(html, endsWith('</html>\n'));
      // Visible title and all blocks rendered.
      expect(
        html,
        contains(
          '<header class="document-header"><h1 class="document-title">测试文档 &amp; &lt;Title&gt;</h1></header>',
        ),
      );
      expect(
        html,
        contains('<h1>一级标题 &lt;script&gt;alert(1)&lt;/script&gt;</h1>\n'),
      );
      expect(html, contains('<h6>六级标题</h6>\n'));
      for (var level = 2; level <= 5; level++) {
        expect(
          html,
          contains(
            '<h$level>${['二级标题', '三级标题', '四级标题', '五级标题'][level - 2]}</h$level>\n',
          ),
        );
      }
      // Escaping of &, <, >, including attribute-looking injection payloads.
      expect(html, contains('&lt;b&gt;粗体？&lt;/b&gt;'));
      expect(html, contains('&lt;img src=x onerror=alert(1)&gt;'));
      expect(html, isNot(contains('&quot;')));
      expect(html, contains('"引号"'));
      expect(html, contains('\'单引号\''));
      // Newlines stay literal and paragraphs are covered by pre-wrap CSS.
      expect(html, contains('<p>第一行\n第二行\n第三行</p>\n'));
      // Lists: unordered, ordered, empty, and newline inside an item.
      expect(
        html,
        contains(
          '<ul>\n<li>无序 &amp; &lt;li&gt;</li>\n<li>第二项\n换行</li>\n</ul>\n',
        ),
      );
      expect(html, contains('<ol>\n<li>有序一</li>\n<li>有序二</li>\n</ol>\n'));
      expect(html, contains('<ul>\n</ul>\n'));
      expect(html, contains('<p></p>\n'));
      expect(html, contains('emoji 😀 与 C1 \u0085 字符'));
      expect(
        html,
        contains(
          '段落一：普通中文 &amp; &lt;b&gt;粗体？&lt;/b&gt; &amp; "引号" &amp; \'单引号\' &amp; &lt;img src=x onerror=alert(1)&gt;',
        ),
      );
    });

    test('contains no raw scripts, tags or external-resource attributes', () {
      final html = textOf(writeHtmlBytes(htmlSample));
      expect(html.toLowerCase(), isNot(contains('<script')));
      expect(html.toLowerCase(), isNot(contains('<img')));
      expect(html.toLowerCase(), isNot(contains('<svg')));
      expect(html.toLowerCase(), isNot(contains('<iframe')));
      expect(html.toLowerCase(), isNot(contains('javascript:')));
      // Inspect every real tag (text is escaped, so '<' only starts markup).
      final tags = RegExp(
        r'<[a-zA-Z][^>]*>',
      ).allMatches(html).map((m) => m.group(0)!).toList();
      const allowed = {
        'html',
        'head',
        'meta',
        'title',
        'style',
        'body',
        'main',
        'header',
        'h1',
        'h2',
        'h3',
        'h4',
        'h5',
        'h6',
        'p',
        'ul',
        'ol',
        'li',
      };
      final tagNames = <String>[];
      for (final tag in tags) {
        final name = RegExp(
          r'^<([a-zA-Z0-9]+)',
        ).firstMatch(tag)!.group(1)!.toLowerCase();
        tagNames.add(name);
        expect(allowed, contains(name), reason: 'unexpected tag $tag');
        final attrs = RegExp(
          r'\s([a-zA-Z-]+)="([^"]*)"',
        ).allMatches(tag).toList();
        // Static structural attributes only: <html lang>, <main class>,
        // <header class>, the document title <h1 class>, and the static
        // meta tags. No event handlers, no href/src/style, nothing external.
        if (name == 'html') {
          expect(attrs.map((a) => a.group(1)!).toList(), ['lang']);
          expect(attrs.single.group(2), 'zh-CN');
        } else if (name == 'main') {
          expect(attrs.map((a) => a.group(1)!).toList(), ['class']);
          expect(attrs.single.group(2), 'document');
        } else if (name == 'header') {
          expect(attrs.map((a) => a.group(1)!).toList(), ['class']);
          expect(attrs.single.group(2), 'document-header');
        } else if (name == 'h1' && attrs.isNotEmpty) {
          // Only the document title heading carries a class.
          expect(attrs.map((a) => a.group(1)!).toList(), ['class']);
          expect(attrs.single.group(2), 'document-title');
        } else if (name == 'meta') {
          for (final attr in attrs) {
            expect({
              'charset',
              'name',
              'http-equiv',
              'content',
            }, contains(attr.group(1)));
          }
        } else {
          expect(
            attrs,
            isEmpty,
            reason: 'unexpected attribute on <$name>: $tag',
          );
        }
        for (final attr in attrs) {
          final attrName = attr.group(1)!;
          expect(
            attrName.startsWith('on'),
            isFalse,
            reason: 'event handler attribute on $tag',
          );
          expect(
            {
              'href',
              'src',
              'srcset',
              'action',
              'formaction',
              'style',
              'srcdoc',
            },
            isNot(contains(attrName)),
            reason: 'external/resource attribute on $tag',
          );
          if (attrName == 'class') {
            expect(
              attr.group(2),
              matches(RegExp(r'^[a-z][a-z-]*$')),
              reason: 'class values are static identifiers: $tag',
            );
          }
        }
      }
      expect(tagNames.where((n) => n == 'html').length, 1);
      expect(tagNames.where((n) => n == 'meta').length, 3);
      expect(
        tagNames.where((n) => n == 'h1').length,
        2,
      ); // document title + heading block
      expect(tagNames.where((n) => n == 'li').length, 4);
      // No external URL anywhere in the document.
      expect(html, isNot(contains('http://')));
      expect(html, isNot(contains('https://')));
      expect(html, isNot(contains('//')));
    });

    test('empty block list still yields a complete titled document', () {
      const ir = HtmlIr(title: '空文档 & <ok>', blocks: []);
      final html = textOf(writeHtmlBytes(ir));
      expect(html, startsWith('<!doctype html>'));
      expect(html, contains('<title>空文档 &amp; &lt;ok&gt;</title>'));
      expect(
        html,
        contains('<h1 class="document-title">空文档 &amp; &lt;ok&gt;</h1>'),
      );
      expect(html, isNot(contains('<p>')));
      expect(html, endsWith('</main>\n</body>\n</html>\n'));
    });

    test('deterministic and chunk-size invariant', () {
      expectDeterministicAndChunkInvariant(
        'html',
        (chunkSize) => writeHtmlBytes(htmlSample, chunkSize: chunkSize),
      );
    });

    test('rejects invalid XML/HTML characters and invalid heading levels', () {
      const badTexts = [
        '\u0000',
        '\u0008',
        '\u000B',
        '\u000C',
        '\u001F',
        '\uFFFE',
        '\uFFFF',
        '\uD800',
        '\uDC00',
        '\uD800x',
      ];
      for (final bad in badTexts) {
        expect(
          () => collect(
            writeHtmlBytes(HtmlIr(title: '标题$bad', blocks: const [])),
          ),
          throwsA(isA<DocumentWriteException>()),
          reason: 'title ${bad.codeUnits}',
        );
        expect(
          () => collect(
            writeHtmlBytes(
              HtmlIr(
                title: '标题',
                blocks: [HtmlParagraphBlock(text: '段$bad')],
              ),
            ),
          ),
          throwsA(isA<DocumentWriteException>()),
          reason: 'paragraph ${bad.codeUnits}',
        );
        expect(
          () => collect(
            writeHtmlBytes(
              HtmlIr(
                title: '标题',
                blocks: [HtmlHeadingBlock(text: '题$bad', level: 2)],
              ),
            ),
          ),
          throwsA(isA<DocumentWriteException>()),
          reason: 'heading ${bad.codeUnits}',
        );
        expect(
          () => collect(
            writeHtmlBytes(
              HtmlIr(
                title: '标题',
                blocks: [
                  HtmlListBlock(items: ['项$bad']),
                ],
              ),
            ),
          ),
          throwsA(isA<DocumentWriteException>()),
          reason: 'list item ${bad.codeUnits}',
        );
      }
      for (final level in [0, 7, -1, 99]) {
        expect(
          () => collect(
            writeHtmlBytes(
              HtmlIr(
                title: '标题',
                blocks: [HtmlHeadingBlock(text: '题', level: level)],
              ),
            ),
          ),
          throwsA(isA<DocumentWriteException>()),
          reason: 'heading level $level',
        );
      }
      // C1 controls and CR are valid input; CR is a char ref so newlines
      // survive HTML's CR/CRLF normalization.
      final html = textOf(
        writeHtmlBytes(
          const HtmlIr(
            title: 'C1 \u0085',
            blocks: [
              HtmlParagraphBlock(text: 'a\r\nb\rc\nd \u007F\u0080\u0085\u009F'),
            ],
          ),
        ),
      );
      expect(
        html,
        contains('<p>a&#xD;\nb&#xD;c\nd \u007F\u0080\u0085\u009F</p>'),
      );
      expect(html, contains('<title>C1 \u0085</title>'));
    });

    test('invalid chunkSize is rejected eagerly', () {
      expect(
        () => writeHtmlBytes(htmlSample, chunkSize: 0),
        throwsA(isA<DocumentWriteException>()),
      );
    });

    test('2000 blocks of Chinese text stay bounded', () {
      final blocks = <HtmlBlock>[
        for (var i = 0; i < 1999; i++)
          HtmlParagraphBlock(
            text: '第$i块：鲸言鲸语流式 HTML 写入测试，中文 & <tag> "quote" 内容。',
          ),
        HtmlListBlock(items: [for (var i = 0; i < 500; i++) '列表项$i & <li>']),
      ];
      final ir = HtmlIr(title: '压力测试', blocks: blocks);
      final sw = Stopwatch()..start();
      final bytes = collect(writeHtmlBytes(ir));
      sw.stop();
      expect(
        sw.elapsedMilliseconds,
        lessThan(30000),
        reason: '2000 blocks took ${sw.elapsedMilliseconds}ms',
      );
      final html = utf8.decode(bytes);
      expect(RegExp(r'<p>').allMatches(html).length, 1999);
      expect(RegExp(r'<li>').allMatches(html).length, 500);
      expect(html, contains('第1998块：'));
      expect(html, contains('列表项499 &amp; &lt;li&gt;'));
      expect(html, isNot(contains('<tag>')));
    });
  });

  // -------------------------------------------------------------------------
  // Markdown
  // -------------------------------------------------------------------------
  group('writeMarkdownBytes', () {
    test(
      'is the verbatim UTF-8 encoding of the IR text (no BOM/newline edits)',
      () {
        final bytes = collect(writeMarkdownBytes(markdownSample));
        expect(bytes, utf8.encode(markdownSampleText));
        expect(bytes.take(3).toList(), isNot(equals([0xEF, 0xBB, 0xBF])));
        expect(bytes, contains(0x0D)); // CRLF kept
        expect(utf8.decode(bytes), markdownSampleText);
        expect(
          utf8.decode(bytes).endsWith('\n'),
          isFalse,
          reason: 'no newline injected',
        );
        expect(utf8.decode(bytes), contains('   \r\n'));
      },
    );

    test('empty Markdown yields zero bytes (no chunks)', () {
      expect(collect(writeMarkdownBytes(const MarkdownIr(text: ''))), isEmpty);
      final chunks = writeMarkdownBytes(const MarkdownIr(text: '')).toList();
      expect(chunks, isEmpty);
    });

    test(
      'preserves Chinese, emoji, tabs, CRLF, trailing spaces and control-free text',
      () {
        final samples = [
          '纯中文内容，没有结尾换行',
          '  前后空白与\t制表符  ',
          'CRLF\r\n第二行\r\n',
          'emoji 😀🎉 与中文混排',
          '# 标题\n\n- 列表\n\n```\n代码 & <tag> "quote"\n```',
          '${'a' * 8191}😀${'b' * 9000}', // emoji straddles the 8192-unit slice
          '  ',
          '\n\n\n',
          'U+FFFE 非字符 \uFFFE 在 Markdown 中按原文 UTF-8 保留',
        ];
        for (final text in samples) {
          final bytes = collect(writeMarkdownBytes(MarkdownIr(text: text)));
          expect(bytes, utf8.encode(text), reason: 'text=${text.length} units');
        }
      },
    );

    test('only unpaired surrogates are rejected (DocumentWriteException)', () {
      final badSurrogates = [
        '\uD800',
        '\uDC00',
        '前\uD800后',
        '前\uDC00后',
        '\uDC00\uD800',
        '${'a' * 8192}\uD800b', // around the slice boundary
        '${'a' * 8191}\uD800',
        '😀\uDC00',
      ];
      for (final text in badSurrogates) {
        expect(
          () => collect(writeMarkdownBytes(MarkdownIr(text: text))),
          throwsA(isA<DocumentWriteException>()),
          reason: 'units=${text.codeUnits.take(20).toList()}',
        );
      }
    });

    test('deterministic and chunk-size invariant', () {
      expectDeterministicAndChunkInvariant(
        'markdown',
        (chunkSize) => writeMarkdownBytes(markdownSample, chunkSize: chunkSize),
      );
      // Including text whose UTF-8 length is not a multiple of any chunk size.
      final longText = '鲸言鲸语 & 😀\r\n' * 500 + '尾';
      final reference = utf8.encode(longText);
      for (final chunkSize in [1, 3, 7, 64, 1000, 4096, 65536, 100000]) {
        final chunks = collectChunks(
          writeMarkdownBytes(MarkdownIr(text: longText), chunkSize: chunkSize),
          chunkSize: chunkSize,
          label: 'md chunk=$chunkSize',
        );
        expect(collect(chunks), reference, reason: 'chunkSize=$chunkSize');
      }
    });

    test('invalid chunkSize is rejected eagerly', () {
      expect(
        () => writeMarkdownBytes(markdownSample, chunkSize: 0),
        throwsA(isA<DocumentWriteException>()),
      );
      expect(
        () => writeMarkdownBytes(markdownSample, chunkSize: -3),
        throwsA(isA<DocumentWriteException>()),
      );
    });

    test('1,000,000-code-unit Chinese Markdown streams in bounded time', () {
      // 1M Chinese code units = 3 MB UTF-8 (within the 4 MiB Markdown limit).
      final text = '鲸' * 1000000;
      final sw = Stopwatch()..start();
      final chunks = writeMarkdownBytes(MarkdownIr(text: text)).toList();
      sw.stop();
      expect(
        sw.elapsedMilliseconds,
        lessThan(15000),
        reason: '1M code-unit Markdown took ${sw.elapsedMilliseconds}ms',
      );
      expect(chunks.length, (3 * 1000000 + 65535) ~/ 65536);
      for (var i = 0; i < chunks.length - 1; i++) {
        expect(chunks[i].length, 65536);
      }
      final bytes = collect(chunks);
      expect(bytes.length, 3000000);
      expect(bytes, utf8.encode(text));
    });
  });

  // -------------------------------------------------------------------------
  // Cross-format determinism and default chunk size
  // -------------------------------------------------------------------------
  group('cross-format contract', () {
    test(
      'default chunk size is 65536 for the writers (large outputs expose it)',
      () {
        // Markdown: 150000 bytes -> 65536 + 65536 + 18928.
        final mdChunks = collectChunks(
          writeMarkdownBytes(MarkdownIr(text: 'x' * 150000)),
          chunkSize: 65536,
          label: 'markdown default',
        );
        expect(mdChunks.length, 3);
        expect(mdChunks[0].length, 65536);
        expect(mdChunks[1].length, 65536);
        expect(mdChunks[2].length, 150000 - 2 * 65536);
        // HTML: a large block list without an explicit chunkSize must still be
        // emitted in 65536-byte chunks (the writer re-chunks its parts).
        final bigHtml = HtmlIr(
          title: '大文档',
          blocks: [
            for (var i = 0; i < 1000; i++)
              HtmlParagraphBlock(text: '第$i段：${'鲸言鲸语' * 20}'),
          ],
        );
        final htmlChunks = collectChunks(
          writeHtmlBytes(bigHtml),
          chunkSize: 65536,
          label: 'html default',
        );
        expect(htmlChunks.length, greaterThan(1));
        expect(htmlChunks.first.length, 65536);
        // Every writer runs with its default argument.
        for (final build in <Iterable<List<int>> Function()>[
          () => writeDocxBytes(docxSample),
          () => writeXlsxBytes(xlsxSample),
          () => writePptxBytes(pptxSample),
          () => writeHtmlBytes(htmlSample),
          () => writeMarkdownBytes(markdownSample),
        ]) {
          expect(collect(build()), isNotEmpty);
        }
      },
    );

    test('all writers are synchronous Iterables (no async/futures)', () {
      // The API returns Iterable, not Stream/Future; iterating does not need
      // any event-loop turn and every chunk is List<int>.
      final iterables = <Iterable<List<int>>>[
        writeDocxBytes(docxSample),
        writeXlsxBytes(xlsxSample),
        writePptxBytes(pptxSample),
        writeHtmlBytes(htmlSample),
        writeMarkdownBytes(markdownSample),
      ];
      for (final iterable in iterables) {
        expect(iterable, isA<Iterable<List<int>>>());
        expect(iterable, isNot(isA<Future<void>>()));
        final chunk = iterable.iterator..moveNext();
        expect(chunk.current, isA<List<int>>());
        expect(chunk.current, isNotEmpty);
      }
    });

    test('chunkSize 1 works for every format with identical bytes', () {
      for (final entry in <String, Iterable<List<int>> Function(int chunkSize)>{
        'docx': (chunkSize) => writeDocxBytes(docxSample, chunkSize: chunkSize),
        'xlsx': (chunkSize) => writeXlsxBytes(xlsxSample, chunkSize: chunkSize),
        'pptx': (chunkSize) => writePptxBytes(pptxSample, chunkSize: chunkSize),
        'html': (chunkSize) => writeHtmlBytes(htmlSample, chunkSize: chunkSize),
        'markdown': (chunkSize) =>
            writeMarkdownBytes(markdownSample, chunkSize: chunkSize),
      }.entries) {
        final reference = collect(entry.value(65536));
        final chunks = collectChunks(
          entry.value(1),
          chunkSize: 1,
          label: entry.key,
        );
        expect(collect(chunks), reference, reason: '${entry.key} chunkSize=1');
      }
    });
  });
}
