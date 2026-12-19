/// Generates the malicious and attack-adjacent sample files under
/// `reference/malicious/{reject,accept}/` plus `manifest.json`.
///
/// Run from the package root:
///
/// ```powershell
/// dart run reference/malicious/generate_malicious.dart
/// ```
///
/// The generator is self-checking: every base package is first read with the
/// public reader (it must be accepted), every reject sample is then read and
/// must throw `DocumentReadException` with the expected category, and every
/// accept sample must read back successfully. Output is deterministic: fixed
/// templates, fixed entry order, fixed ZIP timestamps.
library;

import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:jingyu_documents/jingyu_documents.dart';

import 'zip_builder.dart';

const String _xmlDecl =
    '<?xml version="1.0" encoding="UTF-8" standalone="yes"?>\n';
const String _nsW = 'http://schemas.openxmlformats.org/wordprocessingml/2006/main';
const String _nsR =
    'http://schemas.openxmlformats.org/officeDocument/2006/relationships';
const String _nsPkgRel =
    'http://schemas.openxmlformats.org/package/2006/relationships';
const String _nsCt = 'http://schemas.openxmlformats.org/package/2006/content-types';
const String _nsX = 'http://schemas.openxmlformats.org/spreadsheetml/2006/main';
const String _nsP = 'http://schemas.openxmlformats.org/presentationml/2006/main';
const String _nsA = 'http://schemas.openxmlformats.org/drawingml/2006/main';
const String _relBase =
    'http://schemas.openxmlformats.org/officeDocument/2006/relationships';
const String _ctCore =
    'application/vnd.openxmlformats-package.core-properties+xml';
const String _ctDocxMain =
    'application/vnd.openxmlformats-officedocument.wordprocessingml.document.main+xml';
const String _ctXlsxMain =
    'application/vnd.openxmlformats-officedocument.spreadsheetml.sheet.main+xml';
const String _ctPptxMain =
    'application/vnd.openxmlformats-officedocument.presentationml.presentation.main+xml';
const String _ctWorksheet =
    'application/vnd.openxmlformats-officedocument.spreadsheetml.worksheet+xml';
const String _ctSlide =
    'application/vnd.openxmlformats-officedocument.presentationml.slide+xml';
const String _ctSharedStrings =
    'application/vnd.openxmlformats-officedocument.spreadsheetml.sharedStrings+xml';
const String _htmlCsp =
    "default-src 'none'; style-src 'unsafe-inline'; base-uri 'none'; form-action 'none'";

Uint8List _u8(String value) => Uint8List.fromList(utf8.encode(value));

String _esc(String value) => value
    .replaceAll('&', '&amp;')
    .replaceAll('<', '&lt;')
    .replaceAll('>', '&gt;')
    .replaceAll('"', '&quot;');

Uint8List _zipParts(Map<String, List<int>> parts) => buildZipBytes([
      for (final entry in parts.entries)
        ZipSpec(entry.key, entry.value, compress: entry.value.isNotEmpty),
    ]);

Map<String, List<int>> _with(
  Map<String, List<int>> base,
  String name,
  List<int> data,
) =>
    {...base, name: data};

Map<String, List<int>> _replace(
  Map<String, List<int>> base,
  String name,
  List<int> data,
) {
  if (!base.containsKey(name)) {
    throw StateError('base part missing: $name');
  }
  return {...base, name: data};
}

Map<String, List<int>> _replaceText(
  Map<String, List<int>> base,
  String name,
  String from,
  String to,
) {
  final current = base[name];
  if (current == null) throw StateError('base part missing: $name');
  final text = utf8.decode(current);
  if (!text.contains(from)) {
    throw StateError('pattern not found in $name: $from');
  }
  return {...base, name: _u8(text.replaceFirst(from, to))};
}

// ---------------------------------------------------------------------------
// Base packages (all verified by the reader before mutation)
// ---------------------------------------------------------------------------

const String _docxTitlePara =
    '<w:p><w:pPr><w:pStyle w:val="Title"/></w:pPr>'
    '<w:r><w:t xml:space="preserve">安全读取样例</w:t></w:r></w:p>';
const String _docxBodyPara =
    '<w:p><w:r><w:t xml:space="preserve">正文</w:t></w:r></w:p>';

String _docxXml(String body) =>
    '$_xmlDecl<w:document xmlns:w="$_nsW" xmlns:r="$_nsR">'
    '<w:body>$body<w:sectPr/></w:body></w:document>';

String _docxContentTypes({String documentType = _ctDocxMain}) =>
    '$_xmlDecl<Types xmlns="$_nsCt">'
    '<Default Extension="rels" ContentType="application/vnd.openxmlformats-package.relationships+xml"/>'
    '<Default Extension="xml" ContentType="application/xml"/>'
    '<Override PartName="/word/document.xml" ContentType="$documentType"/>'
    '<Override PartName="/docProps/core.xml" ContentType="$_ctCore"/>'
    '</Types>';

String _rootRels(String officeDocumentTarget) =>
    '$_xmlDecl<Relationships xmlns="$_nsPkgRel">'
    '<Relationship Id="rId1" Type="$_relBase/officeDocument" '
    'Target="$officeDocumentTarget"/>'
    '<Relationship Id="rId2" '
    'Type="http://schemas.openxmlformats.org/package/2006/relationships/metadata/core-properties" '
    'Target="docProps/core.xml"/>'
    '</Relationships>';

const String _coreXml =
    '$_xmlDecl<cp:coreProperties '
    'xmlns:cp="http://schemas.openxmlformats.org/package/2006/metadata/core-properties" '
    'xmlns:dc="http://purl.org/dc/elements/1.1/">'
    '<dc:title>安全读取样例</dc:title></cp:coreProperties>';

Map<String, List<int>> _docxBase() => {
      '[Content_Types].xml': _u8(_docxContentTypes()),
      '_rels/.rels': _u8(_rootRels('word/document.xml')),
      'word/document.xml': _u8(_docxXml('$_docxTitlePara$_docxBodyPara')),
      'word/_rels/document.xml.rels':
          _u8('$_xmlDecl<Relationships xmlns="$_nsPkgRel"/>'),
      'docProps/core.xml': _u8(_coreXml),
    };

Map<String, List<int>> _pptxBase() => {
      '[Content_Types].xml': _u8(
        '$_xmlDecl<Types xmlns="$_nsCt">'
        '<Default Extension="rels" ContentType="application/vnd.openxmlformats-package.relationships+xml"/>'
        '<Default Extension="xml" ContentType="application/xml"/>'
        '<Override PartName="/ppt/presentation.xml" ContentType="$_ctPptxMain"/>'
        '<Override PartName="/ppt/slides/slide1.xml" ContentType="$_ctSlide"/>'
        '<Override PartName="/ppt/slides/slide2.xml" ContentType="$_ctSlide"/>'
        '<Override PartName="/docProps/core.xml" ContentType="$_ctCore"/>'
        '</Types>',
      ),
      '_rels/.rels': _u8(_rootRels('ppt/presentation.xml')),
      'ppt/presentation.xml': _u8(
        '$_xmlDecl<p:presentation xmlns:a="$_nsA" xmlns:r="$_nsR" '
        'xmlns:p="$_nsP"><p:sldIdLst>'
        '<p:sldId id="256" r:id="rId1"/>'
        '<p:sldId id="257" r:id="rId2"/>'
        '</p:sldIdLst></p:presentation>',
      ),
      'ppt/_rels/presentation.xml.rels': _u8(
        '$_xmlDecl<Relationships xmlns="$_nsPkgRel">'
        '<Relationship Id="rId1" Type="$_relBase/slide" '
        'Target="slides/slide1.xml"/>'
        '<Relationship Id="rId2" Type="$_relBase/slide" '
        'Target="slides/slide2.xml"/>'
        '</Relationships>',
      ),
      'ppt/slides/slide1.xml': _u8(_pptxSlideXml('第一页', ['要点一', '要点二'])),
      'ppt/slides/slide2.xml': _u8(_pptxSlideXml('第二页', [])),
      'docProps/core.xml': _u8(_coreXml),
    };

String _pptxShapeXml(
  int id,
  String name,
  List<String> paragraphs, {
  String? placeholderType,
}) {
  final ph = placeholderType == null
      ? '<p:nvPr/>'
      : '<p:nvPr><p:ph type="$placeholderType"/></p:nvPr>';
  final body = paragraphs.isEmpty
      ? '<a:p><a:endParaRPr lang="zh-CN"/></a:p>'
      : paragraphs
          .map(
            (text) => text.isEmpty
                ? '<a:p><a:endParaRPr lang="zh-CN"/></a:p>'
                : '<a:p><a:r><a:rPr lang="zh-CN"/><a:t>${_esc(text)}</a:t>'
                    '</a:r></a:p>',
          )
          .join();
  return '<p:sp><p:nvSpPr><p:cNvPr id="$id" name="$name"/>'
      '<p:cNvSpPr txBox="1"/>$ph</p:nvSpPr><p:spPr/>'
      '<p:txBody><a:bodyPr/><a:lstStyle/>$body</p:txBody></p:sp>';
}

String _pptxSlideXml(
  String title,
  List<String> bullets, {
  String extraShapes = '',
}) {
  final titleShape = _pptxShapeXml(2, 'Title 1', [title]);
  final body = bullets.isEmpty
      ? ''
      : _pptxShapeXml(3, 'Content 2', bullets);
  return '$_xmlDecl<p:sld xmlns:a="$_nsA" xmlns:r="$_nsR" xmlns:p="$_nsP">'
      '<p:cSld><p:spTree>$titleShape$body$extraShapes</p:spTree></p:cSld></p:sld>';
}

Map<String, List<int>> _xlsxBase() => {
      '[Content_Types].xml': _u8(
        '$_xmlDecl<Types xmlns="$_nsCt">'
        '<Default Extension="rels" ContentType="application/vnd.openxmlformats-package.relationships+xml"/>'
        '<Default Extension="xml" ContentType="application/xml"/>'
        '<Override PartName="/xl/workbook.xml" ContentType="$_ctXlsxMain"/>'
        '<Override PartName="/xl/worksheets/sheet1.xml" ContentType="$_ctWorksheet"/>'
        '<Override PartName="/xl/worksheets/sheet2.xml" ContentType="$_ctWorksheet"/>'
        '<Override PartName="/docProps/core.xml" ContentType="$_ctCore"/>'
        '</Types>',
      ),
      '_rels/.rels': _u8(_rootRels('xl/workbook.xml')),
      'xl/workbook.xml': _u8(
        '$_xmlDecl<workbook xmlns="$_nsX" xmlns:r="$_nsR"><sheets>'
        '<sheet name="Sheet1" sheetId="1" r:id="rId1"/>'
        '<sheet name="表2" sheetId="2" r:id="rId2"/>'
        '</sheets></workbook>',
      ),
      'xl/_rels/workbook.xml.rels': _u8(
        '$_xmlDecl<Relationships xmlns="$_nsPkgRel">'
        '<Relationship Id="rId1" Type="$_relBase/worksheet" '
        'Target="worksheets/sheet1.xml"/>'
        '<Relationship Id="rId2" Type="$_relBase/worksheet" '
        'Target="worksheets/sheet2.xml"/>'
        '</Relationships>',
      ),
      'xl/worksheets/sheet1.xml': _u8(
        _worksheetXml(
          'A1:C1',
          '<row r="1"><c r="A1" t="inlineStr"><is><t>文本</t></is></c>'
          '<c r="B1"><v>1</v></c>'
          '<c r="C1" t="str"><f>SUM(A1:B1)</f></c></row>',
        ),
      ),
      'xl/worksheets/sheet2.xml': _u8(
        _worksheetXml(
          'A1',
          '<row r="1"><c r="A1" t="inlineStr"><is><t>第二表内容</t></is></c></row>',
        ),
      ),
      'docProps/core.xml': _u8(
        '$_xmlDecl<cp:coreProperties '
        'xmlns:cp="http://schemas.openxmlformats.org/package/2006/metadata/core-properties" '
        'xmlns:dc="http://purl.org/dc/elements/1.1/"/>',
      ),
    };

String _worksheetXml(
  String dimension,
  String rows, {
  String extra = '',
}) =>
    '$_xmlDecl<worksheet xmlns="$_nsX" xmlns:r="$_nsR">'
    '<dimension ref="$dimension"/><sheetData>$rows</sheetData>$extra</worksheet>';

Map<String, List<int>> _xlsxWithSheet1(
  Map<String, List<int>> base,
  String dimension,
  String rows,
) =>
    _replace(
      base,
      'xl/worksheets/sheet1.xml',
      _u8(_worksheetXml(dimension, rows)),
    );

// ---------------------------------------------------------------------------
// HTML / Markdown bases
// ---------------------------------------------------------------------------

const String _htmlBaseMain =
    '<h2>小节</h2>\n<p>正文 &lt;script&gt; 被转义。</p>\n'
    '<ul>\n<li>要点</li>\n</ul>\n';

String _htmlDocument({
  String headExtra = '',
  String styleExtra = '',
  String mainContent = _htmlBaseMain,
  bool includeHeader = true,
  bool includeCsp = true,
  String csp = _htmlCsp,
  bool includeTitle = true,
  String titleText = '安全读取样例',
}) {
  final out = StringBuffer()
    ..write('<!doctype html>\n<html lang="zh-CN">\n<head>\n')
    ..write('<meta charset="utf-8">\n')
    ..write(
      includeCsp
          ? '<meta http-equiv="Content-Security-Policy" content="$csp">\n'
          : '',
    )
    ..write(includeTitle ? '<title>${_esc(titleText)}</title>\n' : '')
    ..write('<style>\nbody { color: #1f2933; }\n')
    ..write(styleExtra)
    ..write('</style>\n')
    ..write(headExtra)
    ..write('</head>\n<body>\n<main class="document">\n');
  if (includeHeader) {
    out.write(
      '<header class="document-header"><h1 class="document-title">'
      '${_esc(titleText)}</h1></header>\n',
    );
  }
  out
    ..write(mainContent)
    ..write('</main>\n</body>\n</html>\n');
  return out.toString();
}

// ---------------------------------------------------------------------------
// Sample description
// ---------------------------------------------------------------------------

final class _Sample {
  _Sample(
    this.file,
    this.format,
    this.bytes, {
    this.expect = 'reject',
    this.category,
    this.threat = '',
    this.note = '',
  });

  final String file;
  final String format;
  final List<int> bytes;
  final String expect;
  final DocumentReadCategory? category;
  final String threat;
  final String note;
}

// ---------------------------------------------------------------------------
// Generator
// ---------------------------------------------------------------------------

void main() {
  final scriptDir = File.fromUri(Platform.script).parent;
  final rejectDir = Directory('${scriptDir.path}/reject');
  final acceptDir = Directory('${scriptDir.path}/accept');
  for (final dir in [rejectDir, acceptDir]) {
    if (dir.existsSync()) dir.deleteSync(recursive: true);
    dir.createSync(recursive: true);
  }

  final docxBase = _docxBase();
  final xlsxBase = _xlsxBase();
  final pptxBase = _pptxBase();
  final docxBaseBytes = _zipParts(docxBase);
  final xlsxBaseBytes = _zipParts(xlsxBase);
  final pptxBaseBytes = _zipParts(pptxBase);
  final htmlBase = _htmlDocument();
  final mdBase = '# 安全读取样例\n\n- 原文\n';

  // Base packages must be accepted before any mutation.
  _expectAccept('base docx', docxBaseBytes, DocumentReadFormat.docx);
  _expectAccept('base xlsx', xlsxBaseBytes, DocumentReadFormat.xlsx);
  _expectAccept('base pptx', pptxBaseBytes, DocumentReadFormat.pptx);
  _expectAccept(
    'base html',
    _u8(htmlBase),
    DocumentReadFormat.html,
  );
  _expectAccept(
    'base markdown',
    _u8(mdBase),
    DocumentReadFormat.markdown,
  );

  final samples = <_Sample>[];
  void reject(
    String file,
    DocumentReadFormat format,
    List<int> bytes,
    DocumentReadCategory category,
    String threat,
    String note,
  ) {
    samples.add(
      _Sample(
        file,
        format.name,
        bytes,
        category: category,
        threat: threat,
        note: note,
      ),
    );
  }

  void accept(
    String file,
    DocumentReadFormat format,
    List<int> bytes,
    String threat,
    String note,
  ) {
    samples.add(
      _Sample(file, format.name, bytes, expect: 'accept', threat: threat, note: note),
    );
  }

  // -- ZIP structure / path / duplicate / encryption / ZIP64 -----------------

  reject(
    'zip-empty.docx',
    DocumentReadFormat.docx,
    Uint8List(0),
    DocumentReadCategory.zip,
    'zip-structure',
    '空字节；不是ZIP。',
  );
  reject(
    'zip-not-a-zip.docx',
    DocumentReadFormat.docx,
    _u8('this is not a zip archive'),
    DocumentReadCategory.zip,
    'zip-structure',
    '非ZIP文本。',
  );
  reject(
    'zip-truncated.docx',
    DocumentReadFormat.docx,
    Uint8List.sublistView(
      docxBaseBytes,
      0,
      (docxBaseBytes.length * 0.6).floor(),
    ),
    DocumentReadCategory.zip,
    'zip-structure',
    '截断的合法DOCX，缺少完整中央目录/EOCD。',
  );

  final badCrcSpecs = <ZipSpec>[
    for (final entry in docxBase.entries)
      ZipSpec(
        entry.key,
        entry.value,
        compress: entry.value.isNotEmpty,
        declaredCrc: entry.key == 'docProps/core.xml'
            ? crc32(entry.value) ^ 0xFFFFFFFF
            : null,
      ),
  ];
  reject(
    'zip-bad-crc.docx',
    DocumentReadFormat.docx,
    buildZipBytes(badCrcSpecs),
    DocumentReadCategory.zip,
    'zip-integrity',
    'docProps/core.xml 的中央目录CRC被篡改。',
  );
  reject(
    'zip-unsupported-method.docx',
    DocumentReadFormat.docx,
    buildZipBytes([
      for (final entry in docxBase.entries)
        ZipSpec(entry.key, entry.value, compress: entry.value.isNotEmpty),
      ZipSpec('word/extra.xml', _u8('<extra/>'), compress: false, methodOverride: 12),
    ]),
    DocumentReadCategory.zip,
    'zip-structure',
    '条目使用压缩方法12（仅支持存储0与DEFLATE 8）。',
  );
  reject(
    'zip-encrypted.docx',
    DocumentReadFormat.docx,
    buildZipBytes([
      for (final entry in docxBase.entries)
        ZipSpec(entry.key, entry.value, compress: entry.value.isNotEmpty),
      ZipSpec(
        'word/extra.xml',
        _u8('<extra/>'),
        compress: false,
        encrypt: true,
      ),
    ]),
    DocumentReadCategory.zip,
    'zip-encrypted',
    '通用标志位0（加密）置位的条目。',
  );
  reject(
    'zip64-eocd.docx',
    DocumentReadFormat.docx,
    buildZipBytes(
      [
        for (final entry in docxBase.entries)
          ZipSpec(entry.key, entry.value, compress: entry.value.isNotEmpty),
      ],
      zip64Eocd: true,
    ),
    DocumentReadCategory.zip,
    'zip64',
    'EOCD条目数0xFFFF/偏移0xFFFFFFFF，ZIP64哨兵。',
  );
  reject(
    'zip64-extra.docx',
    DocumentReadFormat.docx,
    buildZipBytes([
      for (final entry in docxBase.entries)
        ZipSpec(
          entry.key,
          entry.value,
          compress: entry.value.isNotEmpty,
          zip64Extra: entry.key == 'word/document.xml',
        ),
    ]),
    DocumentReadCategory.zip,
    'zip64',
    '中央目录条目带ZIP64扩展字段(0x0001)。',
  );

  final evil = _u8('evil');
  for (final entry in <String, String>{
    'zip-slip.docx': '../evil.txt',
    'zip-slip-nested.docx': 'word/../../evil.txt',
    'zip-absolute.docx': '/evil.txt',
    'zip-backslash.docx': r'word\evil.txt',
    'zip-unc.docx': r'\\server\share\evil.txt',
    'zip-drive.docx': 'C:evil.txt',
    'zip-dot-segment.docx': 'word/./evil.txt',
    'zip-empty-segment.docx': 'word//evil.txt',
  }.entries) {
    final name = entry.key;
    final path = entry.value;
    reject(
      name,
      DocumentReadFormat.docx,
      _zipParts(_with(docxBase, path, evil)),
      DocumentReadCategory.zip,
      'zip-path',
      '额外条目使用不安全原始路径：$path',
    );
  }
  reject(
    'zip-duplicate.docx',
    DocumentReadFormat.docx,
    buildZipBytes([
      for (final entry in docxBase.entries)
        ZipSpec(entry.key, entry.value, compress: entry.value.isNotEmpty),
      ZipSpec(
        'word/document.xml',
        _u8(_docxXml('$_docxTitlePara${_docxBodyPara.replaceAll('正文', '重复')}')),
        compress: true,
      ),
    ]),
    DocumentReadCategory.zip,
    'zip-duplicate',
    '两个同名 word/document.xml 条目。',
  );
  reject(
    'zip-duplicate-case.docx',
    DocumentReadFormat.docx,
    _zipParts(
      _with(
        docxBase,
        'WORD/DOCUMENT.XML',
        _u8(_docxXml('$_docxTitlePara${_docxBodyPara.replaceAll('正文', '大小写')}')),
      ),
    ),
    DocumentReadCategory.zip,
    'zip-duplicate',
    'word/document.xml 与 WORD/DOCUMENT.XML 大小写不敏感重名。',
  );

  final countEntries = <ZipSpec>[
    for (final entry in docxBase.entries)
      ZipSpec(entry.key, entry.value, compress: entry.value.isNotEmpty),
    for (var i = 0; i < 510; i++)
      ZipSpec('extra/e${i.toString().padLeft(3, '0')}.txt', _u8('x'), compress: false),
  ];
  reject(
    'zip-entry-count.docx',
    DocumentReadFormat.docx,
    buildZipBytes(countEntries),
    DocumentReadCategory.budget,
    'zip-budget',
    '515个条目（含目录计数）超过512条目上限。',
  );

  final zeros5 = Uint8List(5 * 1024 * 1024);
  reject(
    'zip-bomb-ratio.docx',
    DocumentReadFormat.docx,
    _zipParts(_with(docxBase, 'extra/zeros.bin', zeros5)),
    DocumentReadCategory.budget,
    'zip-bomb',
    '5 MiB零字节单条目：解压总量>4 MiB且总解压/输入>100。',
  );
  reject(
    'zip-bomb-single-entry.docx',
    DocumentReadFormat.docx,
    _zipParts(_with(docxBase, 'extra/big.bin', Uint8List(17 * 1024 * 1024))),
    DocumentReadCategory.budget,
    'zip-bomb',
    '17 MiB单条目超过16 MiB单条解压上限。',
  );
  final totalBomb = <String, List<int>>{...docxBase};
  for (var i = 0; i < 5; i++) {
    totalBomb['extra/big$i.bin'] = Uint8List(14 * 1024 * 1024);
  }
  reject(
    'zip-bomb-total.docx',
    DocumentReadFormat.docx,
    _zipParts(totalBomb),
    DocumentReadCategory.budget,
    'zip-bomb',
    '5×14 MiB零字节条目：总解压70 MiB+超过64 MiB上限（先于压缩比检查）。',
  );
  reject(
    'zip-declared-size-lie.docx',
    DocumentReadFormat.docx,
    buildZipBytes([
      for (final entry in docxBase.entries)
        ZipSpec(entry.key, entry.value, compress: entry.value.isNotEmpty),
      ZipSpec(
        'word/extra.xml',
        Uint8List(1024 * 1024),
        compress: true,
        declaredUncompressedSize: 1000,
      ),
    ]),
    DocumentReadCategory.zip,
    'zip-bomb',
    'word/extra.xml 中央目录声明1000字节，实际DEFLATE输出1 MiB；流式限流在超过声明时拒绝。',
  );
  accept(
    'zip-directory-entry.docx',
    DocumentReadFormat.docx,
    _zipParts(_with(docxBase, 'word/', const <int>[])),
    'zip-edge',
    '合法包附带目录条目 word/（计条目、校验路径/重复，是0字节目录时忽略）。',
  );

  // -- Macro / ActiveX -------------------------------------------------------

  reject(
    'docx-macro-vba.docx',
    DocumentReadFormat.docx,
    _zipParts(_with(docxBase, 'word/vbaProject.bin', _u8('fake vba project'))),
    DocumentReadCategory.macro,
    'macro',
    'word/vbaProject.bin 宏工程部件。',
  );
  reject(
    'docx-macro-contenttype.docx',
    DocumentReadFormat.docx,
    _zipParts(
      _replace(
        docxBase,
        '[Content_Types].xml',
        _u8(
          _docxContentTypes(
            documentType:
                'application/vnd.ms-word.document.macroEnabled.main+xml',
          ),
        ),
      ),
    ),
    DocumentReadCategory.macro,
    'macro',
    '主部件内容类型改为 macroEnabled。',
  );
  reject(
    'docx-activex.docx',
    DocumentReadFormat.docx,
    _zipParts(
      _with(docxBase, 'word/activeX/activeX1.xml', _u8('<activeX/>')),
    ),
    DocumentReadCategory.macro,
    'macro',
    'word/activeX/ 活动控件部件。',
  );
  reject(
    'xlsx-macro-vba.xlsx',
    DocumentReadFormat.xlsx,
    _zipParts(_with(xlsxBase, 'xl/vbaProject.bin', _u8('fake vba project'))),
    DocumentReadCategory.macro,
    'macro',
    'xl/vbaProject.bin 宏工程部件。',
  );
  reject(
    'xlsx-macro-contenttype.xlsx',
    DocumentReadFormat.xlsx,
    _zipParts(
      _replaceText(
        xlsxBase,
        '[Content_Types].xml',
        _ctXlsxMain,
        'application/vnd.ms-excel.sheet.macroEnabled.main+xml',
      ),
    ),
    DocumentReadCategory.macro,
    'macro',
    '工作簿主内容类型改为 macroEnabled。',
  );
  reject(
    'xlsx-vba-data.xlsx',
    DocumentReadFormat.xlsx,
    _zipParts(_with(xlsxBase, 'xl/vbaData.xml', _u8('<vbaData/>'))),
    DocumentReadCategory.macro,
    'macro',
    'xl/vbaData.xml 宏数据部件。',
  );
  reject(
    'pptx-macro-vba.pptx',
    DocumentReadFormat.pptx,
    _zipParts(_with(pptxBase, 'ppt/vbaProject.bin', _u8('fake vba project'))),
    DocumentReadCategory.macro,
    'macro',
    'ppt/vbaProject.bin 宏工程部件。',
  );
  reject(
    'xlsx-macro-bin-mapping.xlsx',
    DocumentReadFormat.xlsx,
    _zipParts(
      _with(
        _replaceText(
          xlsxBase,
          '[Content_Types].xml',
          '<Default Extension="xml" ContentType="application/xml"/>',
          '<Default Extension="xml" ContentType="application/xml"/>'
              '<Default Extension="bin" '
              'ContentType="application/vnd.ms-excel.sheet.binary.macroEnabled.main"/>',
        ),
        'xl/macro.bin',
        _u8('binary macro payload'),
      ),
    ),
    DocumentReadCategory.macro,
    'macro',
    'Default Extension="bin" 映射到macroEnabled且有实际 .bin 部件。',
  );

  // -- External references ---------------------------------------------------

  const externalHyperlinkRel =
      '<Relationship Id="rId9" Type="$_relBase/hyperlink" '
      'Target="https://example.invalid/x" TargetMode="External"/>';
  reject(
    'docx-external-hyperlink-rel.docx',
    DocumentReadFormat.docx,
    _zipParts(
      _replace(
        docxBase,
        'word/_rels/document.xml.rels',
        _u8('$_xmlDecl<Relationships xmlns="$_nsPkgRel">$externalHyperlinkRel</Relationships>'),
      ),
    ),
    DocumentReadCategory.external,
    'external',
    '关系声明 TargetMode="External"（超链接）。',
  );
  reject(
    'docx-external-image-rel.docx',
    DocumentReadFormat.docx,
    _zipParts(
      _replace(
        docxBase,
        'word/_rels/document.xml.rels',
        _u8(
          '$_xmlDecl<Relationships xmlns="$_nsPkgRel">'
          '<Relationship Id="rId9" Type="$_relBase/image" '
          'Target="https://example.invalid/x.png" TargetMode="External"/>'
          '</Relationships>',
        ),
      ),
    ),
    DocumentReadCategory.external,
    'external',
    '图片关系声明 TargetMode="External"。',
  );
  reject(
    'docx-embedding-ole.docx',
    DocumentReadFormat.docx,
    _zipParts(
      _with(docxBase, 'word/embeddings/oleObject1.bin', _u8('ole payload')),
    ),
    DocumentReadCategory.external,
    'external',
    'word/embeddings/oleObject1.bin OLE嵌入对象。',
  );
  reject(
    'docx-field-dde.docx',
    DocumentReadFormat.docx,
    _zipParts(
      _replace(
        docxBase,
        'word/document.xml',
        _u8(
          _docxXml(
            '$_docxTitlePara'
            '<w:p><w:r><w:fldChar w:fldCharType="begin"/></w:r>'
            '<w:r><w:instrText xml:space="preserve"> DDEAUTO '
            r'c:\windows\system32\cmd.exe "/c calc" </w:instrText></w:r>'
            '<w:r><w:fldChar w:fldCharType="separate"/></w:r>'
            '<w:r><w:t>1</w:t></w:r>'
            '<w:r><w:fldChar w:fldCharType="end"/></w:r></w:p>',
          ),
        ),
      ),
    ),
    DocumentReadCategory.external,
    'external',
    'DOCX域代码 DDEAUTO 外部调用。',
  );
  reject(
    'docx-field-hyperlink.docx',
    DocumentReadFormat.docx,
    _zipParts(
      _replace(
        docxBase,
        'word/document.xml',
        _u8(
          _docxXml(
            '$_docxTitlePara'
            '<w:p><w:r><w:fldChar w:fldCharType="begin"/></w:r>'
            '<w:r><w:instrText xml:space="preserve"> HYPERLINK '
            '"https://example.invalid/" </w:instrText></w:r>'
            '<w:r><w:fldChar w:fldCharType="end"/></w:r></w:p>',
          ),
        ),
      ),
    ),
    DocumentReadCategory.external,
    'external',
    'DOCX域代码 HYPERLINK 外部地址。',
  );
  reject(
    'docx-altchunk.docx',
    DocumentReadFormat.docx,
    _zipParts(
      _replace(
        docxBase,
        'word/document.xml',
        _u8(
          _docxXml(
            '$_docxTitlePara'
            '<w:altChunk r:id="rId9"/>'
            '<w:p><w:r><w:t>之后</w:t></w:r></w:p>',
          ),
        ),
      ),
    ),
    DocumentReadCategory.external,
    'external',
    'w:altChunk 引用外部内容块。',
  );
  reject(
    'docx-object-element.docx',
    DocumentReadFormat.docx,
    _zipParts(
      _replace(
        docxBase,
        'word/document.xml',
        _u8(
          _docxXml(
            '$_docxTitlePara'
            '<w:p><w:r><w:object><w:embed/></w:object></w:r></w:p>',
          ),
        ),
      ),
    ),
    DocumentReadCategory.external,
    'external',
    'w:object OLE对象元素。',
  );
  reject(
    'xlsx-external-rel.xlsx',
    DocumentReadFormat.xlsx,
    _zipParts(
      _replace(
        xlsxBase,
        'xl/_rels/workbook.xml.rels',
        _u8(
          '$_xmlDecl<Relationships xmlns="$_nsPkgRel">'
          '<Relationship Id="rId1" Type="$_relBase/worksheet" '
          'Target="worksheets/sheet1.xml"/>'
          '<Relationship Id="rId2" Type="$_relBase/worksheet" '
          'Target="worksheets/sheet2.xml"/>'
          '<Relationship Id="rId9" Type="$_relBase/externalLink" '
          'Target="https://example.invalid/book.xlsx" TargetMode="External"/>'
          '</Relationships>',
        ),
      ),
    ),
    DocumentReadCategory.external,
    'external',
    '工作簿关系声明 externalLink 且 TargetMode="External"。',
  );
  reject(
    'xlsx-external-link-part.xlsx',
    DocumentReadFormat.xlsx,
    _zipParts(
      _with(
        xlsxBase,
        'xl/externalLinks/externalLink1.xml',
        _u8('$_xmlDecl<externalLink xmlns="$_nsX"/>'),
      ),
    ),
    DocumentReadCategory.external,
    'external',
    'xl/externalLinks/ 外部链接部件。',
  );
  reject(
    'xlsx-embedding-ole.xlsx',
    DocumentReadFormat.xlsx,
    _zipParts(
      _with(xlsxBase, 'xl/embeddings/oleObject1.bin', _u8('ole payload')),
    ),
    DocumentReadCategory.external,
    'external',
    'xl/embeddings/oleObject1.bin OLE嵌入对象。',
  );
  reject(
    'xlsx-connections.xlsx',
    DocumentReadFormat.xlsx,
    _zipParts(
      _with(xlsxBase, 'xl/connections.xml', _u8('$_xmlDecl<connections xmlns="$_nsX"/>')),
    ),
    DocumentReadCategory.external,
    'external',
    'xl/connections.xml 外部数据连接。',
  );
  reject(
    'xlsx-external-reference-element.xlsx',
    DocumentReadFormat.xlsx,
    _zipParts(
      _replaceText(
        xlsxBase,
        'xl/workbook.xml',
        '</sheets></workbook>',
        '</sheets><externalReferences><externalReference r:id="rId9"/>'
            '</externalReferences></workbook>',
      ),
    ),
    DocumentReadCategory.external,
    'external',
    'workbook.xml 包含 externalReferences/externalReference 元素。',
  );
  reject(
    'pptx-external-rel.pptx',
    DocumentReadFormat.pptx,
    _zipParts(
      _replaceText(
        pptxBase,
        'ppt/_rels/presentation.xml.rels',
        '</Relationships>',
        '$externalHyperlinkRel</Relationships>',
      ),
    ),
    DocumentReadCategory.external,
    'external',
    '演示文稿关系声明 TargetMode="External"。',
  );
  reject(
    'pptx-ole-object.pptx',
    DocumentReadFormat.pptx,
    _zipParts(
      _with(pptxBase, 'ppt/embeddings/oleObject1.bin', _u8('ole payload')),
    ),
    DocumentReadCategory.external,
    'external',
    'ppt/embeddings/oleObject1.bin OLE嵌入对象。',
  );

  // -- XXE / DTD / entities --------------------------------------------------

  const doctypeXxe =
      '<!DOCTYPE foo [<!ENTITY xxe SYSTEM "file:///c:/windows/win.ini">]>';
  reject(
    'docx-xxe-doctype.docx',
    DocumentReadFormat.docx,
    _zipParts(
      _replace(
        docxBase,
        'word/document.xml',
        _u8(
          '$_xmlDecl$doctypeXxe'
          '<w:document xmlns:w="$_nsW" xmlns:r="$_nsR"><w:body>'
          '<w:p><w:r><w:t>&xxe;</w:t></w:r></w:p>'
          '</w:body></w:document>',
        ),
      ),
    ),
    DocumentReadCategory.xxe,
    'xxe',
    'document.xml 含外部实体 DOCTYPE。',
  );
  reject(
    'docx-xxe-param-entity.docx',
    DocumentReadFormat.docx,
    _zipParts(
      _replace(
        docxBase,
        'word/document.xml',
        _u8(
          '$_xmlDecl<!DOCTYPE foo [<!ENTITY % xxe SYSTEM '
          '"http://example.invalid/evil.dtd"> %xxe;]>'
          '<w:document xmlns:w="$_nsW"><w:body>'
          '<w:p><w:r><w:t>参数实体</w:t></w:r></w:p>'
          '</w:body></w:document>',
        ),
      ),
    ),
    DocumentReadCategory.xxe,
    'xxe',
    'DOCTYPE 声明参数实体并引用外部DTD。',
  );
  reject(
    'docx-xxe-unused-part.docx',
    DocumentReadFormat.docx,
    _zipParts(
      _with(
        docxBase,
        'word/settings.xml',
        _u8('$_xmlDecl<!DOCTYPE settings [<!ENTITY xxe SYSTEM "file:///x">]>'
            '<w:settings xmlns:w="$_nsW"/>'),
      ),
    ),
    DocumentReadCategory.xxe,
    'xxe',
    '未被读取的 word/settings.xml 含 DOCTYPE：全XML部件DTD扫描仍拒绝。',
  );
  reject(
    'docx-entity-unknown.docx',
    DocumentReadFormat.docx,
    _zipParts(
      _replace(
        docxBase,
        'word/document.xml',
        _u8(
          _docxXml(
            '$_docxTitlePara'
            '<w:p><w:r><w:t>未知实体 &amp; &xxe; 结尾</w:t></w:r></w:p>',
          ),
        ),
      ),
    ),
    DocumentReadCategory.xxe,
    'xxe',
    '正文出现未声明的实体引用 &xxe;（无DTD）。',
  );
  reject(
    'docx-xml-invalid-utf8.docx',
    DocumentReadFormat.docx,
    _zipParts(
      _with(
        docxBase,
        'word/extra.xml',
        Uint8List.fromList([0xFF, 0xFE, 0x00, 0x41]),
      ),
    ),
    DocumentReadCategory.xml,
    'xml-encoding',
    'XML部件为UTF-16 BOM/非UTF-8字节。',
  );
  reject(
    'xlsx-xxe-sharedstrings.xlsx',
    DocumentReadFormat.xlsx,
    _zipParts(
      _with(
        xlsxBase,
        'xl/sharedStrings.xml',
        _u8('$_xmlDecl$doctypeXxe<si xmlns="$_nsX"><t>&xxe;</t></si>'),
      ),
    ),
    DocumentReadCategory.xxe,
    'xxe',
    '未被引用的 xl/sharedStrings.xml 含 DOCTYPE。',
  );
  reject(
    'pptx-xxe-slide.pptx',
    DocumentReadFormat.pptx,
    _zipParts(
      _replace(
        pptxBase,
        'ppt/slides/slide1.xml',
        _u8('$_xmlDecl$doctypeXxe<p:sld xmlns:p="$_nsP"/>'),
      ),
    ),
    DocumentReadCategory.xxe,
    'xxe',
    'slide1.xml 含 DOCTYPE。',
  );
  reject(
    'html-doctype-subset.html',
    DocumentReadFormat.html,
    _u8(
      _htmlDocument().replaceFirst(
        '<!doctype html>',
        '<!DOCTYPE html [<!ENTITY xxe SYSTEM "file:///etc/passwd">]>',
      ),
    ),
    DocumentReadCategory.xxe,
    'xxe',
    'HTML doctype 携带内部子集 ENTITY。',
  );

  // -- Formula safety --------------------------------------------------------

  Map<String, List<int>> xlsxWithFormula(String formula) {
    return _xlsxWithSheet1(
      xlsxBase,
      'A1:C1',
      '<row r="1"><c r="A1" t="inlineStr"><is><t>a</t></is></c>'
      '<c r="B1"><v>1</v></c>'
      '<c r="C1"><f>${_esc(formula)}</f></c></row>',
    );
  }

  final formulaCases = <String, String>{
    'xlsx-formula-external-index.xlsx': '[1]Sheet1!A1',
    'xlsx-formula-external-book.xlsx': "'[Book1.xlsx]Sheet1'!A1",
    'xlsx-formula-unc.xlsx': r"'\\server\share\x.xlsx'!A1",
    'xlsx-formula-webservice.xlsx': 'WEBSERVICE("https://example.invalid/")',
    'xlsx-formula-dde.xlsx': 'DDE("cmd";"/c calc";"A1")',
    'xlsx-formula-call.xlsx': 'CALL("kernel32";"GetTickCount")',
    'xlsx-formula-rtd.xlsx': 'RTD("progid";"server";"topic")',
  };
  formulaCases.forEach((file, formula) {
    reject(
      file,
      DocumentReadFormat.xlsx,
      _zipParts(xlsxWithFormula(formula)),
      DocumentReadCategory.formula,
      'formula-external',
      '公式含外部引用/外部调用：$formula',
    );
  });
  reject(
    'xlsx-formula-shared.xlsx',
    DocumentReadFormat.xlsx,
    _zipParts(
      _xlsxWithSheet1(
        xlsxBase,
        'A1:C1',
        '<row r="1"><c r="A1" t="inlineStr"><is><t>a</t></is></c>'
        '<c r="C1"><f t="shared" ref="C1:C2" si="0">A1&amp;"x"</f></c></row>',
      ),
    ),
    DocumentReadCategory.formula,
    'formula-unsupported',
    '共享公式 t="shared" 不受支持。',
  );
  reject(
    'xlsx-formula-array.xlsx',
    DocumentReadFormat.xlsx,
    _zipParts(
      _xlsxWithSheet1(
        xlsxBase,
        'A1:C1',
        '<row r="1"><c r="C1"><f t="array" ref="C1">A1</f></c></row>',
      ),
    ),
    DocumentReadCategory.formula,
    'formula-unsupported',
    '数组公式 t="array" 不受支持。',
  );
  reject(
    'xlsx-formula-empty.xlsx',
    DocumentReadFormat.xlsx,
    _zipParts(xlsxWithFormula('   ')),
    DocumentReadCategory.formula,
    'formula-unsupported',
    '显式 <f> 但公式文本为空白。',
  );

  // -- Cell types that must never be read as numbers -------------------------

  reject(
    'xlsx-error-cell.xlsx',
    DocumentReadFormat.xlsx,
    _zipParts(
      _xlsxWithSheet1(
        xlsxBase,
        'A1',
        '<row r="1"><c r="A1" t="e"><v>42</v></c></row>',
      ),
    ),
    DocumentReadCategory.unsupported,
    'cell-error',
    't="e" 错误单元格（无 <f>）带数字错误码42：不得读成数字。',
  );
  reject(
    'xlsx-bool-cell.xlsx',
    DocumentReadFormat.xlsx,
    _zipParts(
      _xlsxWithSheet1(
        xlsxBase,
        'A1',
        '<row r="1"><c r="A1" t="b"><v>1</v></c></row>',
      ),
    ),
    DocumentReadCategory.unsupported,
    'cell-bool',
    't="b" 布尔单元格（无 <f>）：IR无布尔类型，受控拒绝。',
  );
  reject(
    'xlsx-date-cell.xlsx',
    DocumentReadFormat.xlsx,
    _zipParts(
      _xlsxWithSheet1(
        xlsxBase,
        'A1',
        '<row r="1"><c r="A1" t="d"><v>2024-01-01T00:00:00Z</v></c></row>',
      ),
    ),
    DocumentReadCategory.unsupported,
    'cell-date',
    't="d" ISO日期单元格：不转序列号也不转数字。',
  );
  reject(
    'xlsx-unknown-cell-type.xlsx',
    DocumentReadFormat.xlsx,
    _zipParts(
      _xlsxWithSheet1(
        xlsxBase,
        'A1',
        '<row r="1"><c r="A1" t="z"><v>x</v></c></row>',
      ),
    ),
    DocumentReadCategory.unsupported,
    'cell-unknown',
    '未知单元格类型 t="z"。',
  );

  // -- Other read budgets / unsupported OOXML features -----------------------

  reject(
    'xlsx-dimension-oversize.xlsx',
    DocumentReadFormat.xlsx,
    _zipParts(
      _xlsxWithSheet1(
        xlsxBase,
        'A1:IV5000',
        '<row r="1"><c r="A1" t="inlineStr"><is><t>x</t></is></c></row>',
      ),
    ),
    DocumentReadCategory.budget,
    'read-budget',
    'dimension A1:IV5000 → 1,280,000 格超过10万格预算。',
  );
  reject(
    'xlsx-cell-row-over-limit.xlsx',
    DocumentReadFormat.xlsx,
    _zipParts(
      _xlsxWithSheet1(
        xlsxBase,
        'A1',
        '<row r="1"><c r="A5001" t="inlineStr"><is><t>x</t></is></c></row>',
      ),
    ),
    DocumentReadCategory.budget,
    'read-budget',
    'cell r="A5001" 超过5000行上限。',
  );
  reject(
    'docx-table.docx',
    DocumentReadFormat.docx,
    _zipParts(
      _replace(
        docxBase,
        'word/document.xml',
        _u8(
          _docxXml(
            '$_docxTitlePara'
            '<w:tbl><w:tr><w:tc><w:p><w:r><w:t>单元格</w:t></w:r></w:p>'
            '</w:tc></w:tr></w:tbl>',
          ),
        ),
      ),
    ),
    DocumentReadCategory.unsupported,
    'unsupported-ooxml',
    'DOCX 表格（IR不表示表格）。',
  );
  reject(
    'docx-heading2.docx',
    DocumentReadFormat.docx,
    _zipParts(
      _replace(
        docxBase,
        'word/document.xml',
        _u8(
          _docxXml(
            '$_docxTitlePara'
            '<w:p><w:pPr><w:pStyle w:val="Heading2"/></w:pPr>'
            '<w:r><w:t>二级标题</w:t></w:r></w:p>',
          ),
        ),
      ),
    ),
    DocumentReadCategory.unsupported,
    'unsupported-ooxml',
    'DOCX Heading2 段落（IR只有heading1）。',
  );
  reject(
    'docx-malformed-xml.docx',
    DocumentReadFormat.docx,
    _zipParts(
      _replace(
        docxBase,
        'word/document.xml',
        _u8('$_xmlDecl<w:document xmlns:w="$_nsW"><w:body><w:p>'),
      ),
    ),
    DocumentReadCategory.xml,
    'xml-malformed',
    'document.xml 截断未闭合。',
  );
  reject(
    'pptx-table.pptx',
    DocumentReadFormat.pptx,
    _zipParts(
      _replace(
        pptxBase,
        'ppt/slides/slide1.xml',
        _u8(
          '$_xmlDecl<p:sld xmlns:a="$_nsA" xmlns:r="$_nsR" xmlns:p="$_nsP">'
          '<p:cSld><p:spTree>'
          '${_pptxShapeXml(2, 'Title 1', ['表格页'])}'
          '<p:graphicFrame><a:graphic><a:graphicData><a:tbl/></a:graphicData>'
          '</a:graphic></p:graphicFrame>'
          '</p:spTree></p:cSld></p:sld>',
        ),
      ),
    ),
    DocumentReadCategory.unsupported,
    'unsupported-ooxml',
    'PPTX graphicFrame（表格/图表/SmartArt）。',
  );

  // -- HTML restrictions -----------------------------------------------------

  void htmlReject(
    String file,
    String html,
    DocumentReadCategory category,
    String threat,
    String note,
  ) {
    reject(file, DocumentReadFormat.html, _u8(html), category, threat, note);
  }

  htmlReject(
    'html-script.html',
    _htmlDocument(mainContent: '$_htmlBaseMain<script>alert(1)</script>\n'),
    DocumentReadCategory.unsupported,
    'html-active',
    '内联 <script>（无外部URL）。',
  );
  htmlReject(
    'html-script-src.html',
    _htmlDocument(
      mainContent: '$_htmlBaseMain'
          '<script src="https://example.invalid/x.js"></script>\n',
    ),
    DocumentReadCategory.external,
    'html-active',
    '<script src=外部URL>。',
  );
  htmlReject(
    'html-iframe-src.html',
    _htmlDocument(
      mainContent: '$_htmlBaseMain<iframe src="https://example.invalid/"></iframe>\n',
    ),
    DocumentReadCategory.external,
    'html-active',
    '<iframe src=外部URL>。',
  );
  htmlReject(
    'html-object-data.html',
    _htmlDocument(
      mainContent: '$_htmlBaseMain<object data="https://example.invalid/x"></object>\n',
    ),
    DocumentReadCategory.external,
    'html-active',
    '<object data=外部URL>。',
  );
  htmlReject(
    'html-embed-src.html',
    _htmlDocument(
      mainContent: '$_htmlBaseMain<embed src="https://example.invalid/x">\n',
    ),
    DocumentReadCategory.external,
    'html-active',
    '<embed src=外部URL>。',
  );
  htmlReject(
    'html-link-stylesheet.html',
    _htmlDocument(
      headExtra: '<link rel="stylesheet" href="https://example.invalid/x.css">\n',
    ),
    DocumentReadCategory.external,
    'html-external',
    '<link href=外部样式表>。',
  );
  htmlReject(
    'html-img-external.html',
    _htmlDocument(
      mainContent: '$_htmlBaseMain'
          '<p><img src="https://example.invalid/x.png" alt="x"></p>\n',
    ),
    DocumentReadCategory.external,
    'html-external',
    '<p> 内 <img src=外部URL>。',
  );
  htmlReject(
    'html-form-action.html',
    _htmlDocument(
      mainContent: '$_htmlBaseMain<form action="https://example.invalid/"></form>\n',
    ),
    DocumentReadCategory.external,
    'html-active',
    '<form action=外部URL>。',
  );
  htmlReject(
    'html-base-href.html',
    _htmlDocument(headExtra: '<base href="https://example.invalid/">\n'),
    DocumentReadCategory.external,
    'html-active',
    '<base href=外部URL>。',
  );
  htmlReject(
    'html-anchor-external.html',
    _htmlDocument(
      mainContent: '$_htmlBaseMain'
          '<p><a href="https://example.invalid/">链接</a></p>\n',
    ),
    DocumentReadCategory.external,
    'html-external',
    '<a href=外部URL>。',
  );
  htmlReject(
    'html-event-handler.html',
    _htmlDocument(
      mainContent: '$_htmlBaseMain<p onclick="alert(1)">点击</p>\n',
    ),
    DocumentReadCategory.unsupported,
    'html-active',
    '事件处理属性 onclick。',
  );
  htmlReject(
    'html-missing-csp.html',
    _htmlDocument(includeCsp: false),
    DocumentReadCategory.unsupported,
    'html-csp',
    '缺少 Content-Security-Policy meta。',
  );
  htmlReject(
    'html-csp-star.html',
    _htmlDocument(csp: 'default-src *'),
    DocumentReadCategory.external,
    'html-csp',
    'CSP default-src 允许 *（外部来源）。',
  );
  htmlReject(
    'html-csp-script-src.html',
    _htmlDocument(csp: "default-src 'none'; script-src 'unsafe-inline'"),
    DocumentReadCategory.unsupported,
    'html-csp',
    "CSP 含 script-src 'unsafe-inline'（不在受限子集）。",
  );
  htmlReject(
    'html-css-import.html',
    _htmlDocument(styleExtra: '@import url("https://example.invalid/x.css");\n'),
    DocumentReadCategory.external,
    'html-css',
    'CSS @import 外部样式。',
  );
  htmlReject(
    'html-css-url.html',
    _htmlDocument(
      styleExtra: 'body { background: url(https://example.invalid/x.png); }\n',
    ),
    DocumentReadCategory.external,
    'html-css',
    'CSS url() 外部资源。',
  );
  htmlReject(
    'html-unknown-element.html',
    _htmlDocument(mainContent: '$_htmlBaseMain<div>块</div>\n'),
    DocumentReadCategory.unsupported,
    'html-subset',
    '不在受限子集的 <div>。',
  );
  htmlReject(
    'html-missing-title.html',
    _htmlDocument(includeTitle: false, includeHeader: false),
    DocumentReadCategory.unsupported,
    'html-subset',
    '无 <title> 且无 header 标题。',
  );
  htmlReject(
    'html-malformed.html',
    _htmlDocument(mainContent: '$_htmlBaseMain<p>未闭合\n'),
    DocumentReadCategory.xml,
    'html-malformed',
    '<p> 未闭合（严格解析，不推断闭合）。',
  );
  final invalidUtf8Html = <int>[..._u8(_htmlDocument()), 0xFF];
  reject(
    'html-invalid-utf8.html',
    DocumentReadFormat.html,
    invalidUtf8Html,
    DocumentReadCategory.xml,
    'html-malformed',
    'HTML 末尾含非法UTF-8字节0xFF。',
  );
  htmlReject(
    'html-entity-unknown.html',
    _htmlDocument(mainContent: '$_htmlBaseMain<p>&xxe;</p>\n'),
    DocumentReadCategory.unsupported,
    'html-subset',
    '未知命名实体 &xxe;（仅支持五个预定义实体与数字引用）。',
  );

  // -- Markdown --------------------------------------------------------------

  reject(
    'md-invalid-utf8.md',
    DocumentReadFormat.markdown,
    Uint8List.fromList([..._u8('# 标题\n'), 0xFF, 0xFE]),
    DocumentReadCategory.xml,
    'markdown-encoding',
    '非法UTF-8字节。',
  );
  reject(
    'md-nul.md',
    DocumentReadFormat.markdown,
    Uint8List.fromList([..._u8('# 标题\n'), 0x00, 0x0A]),
    DocumentReadCategory.unsupported,
    'markdown-control',
    'NUL 控制字符（C0）。',
  );

  // -- Accepted edge samples -------------------------------------------------

  accept(
    'docx-br-tab.docx',
    DocumentReadFormat.docx,
    _zipParts(
      _replace(
        docxBase,
        'word/document.xml',
        _u8(
          _docxXml(
            '$_docxTitlePara'
            '<w:p><w:r><w:t xml:space="preserve">甲</w:t><w:br/>'
            '<w:t xml:space="preserve">乙</w:t><w:tab/>'
            '<w:t xml:space="preserve">丙</w:t></w:r></w:p>',
          ),
        ),
      ),
    ),
    'accept-edge',
    'DOCX 段内 <w:br/> 与 <w:tab/> 读回为换行与制表符（PR1 新换行语义）。',
  );
  accept(
    'pptx-placeholders.pptx',
    DocumentReadFormat.pptx,
    _zipParts(
      _replace(
        pptxBase,
        'ppt/slides/slide1.xml',
        _u8(
          '$_xmlDecl<p:sld xmlns:a="$_nsA" xmlns:r="$_nsR" xmlns:p="$_nsP">'
          '<p:cSld><p:spTree>'
          '<p:sp><p:nvSpPr><p:cNvPr id="2" name="Title Placeholder 1"/>'
          '<p:cNvSpPr/><p:nvPr><p:ph type="title"/></p:nvPr></p:nvSpPr>'
          '<p:spPr/><p:txBody><a:bodyPr/><a:lstStyle/><a:p><a:r>'
          '<a:t>占位符标题</a:t></a:r></a:p></p:txBody></p:sp>'
          '<p:sp><p:nvSpPr><p:cNvPr id="3" name="Content Placeholder 2"/>'
          '<p:cNvSpPr/><p:nvPr><p:ph idx="1"/></p:nvPr></p:nvSpPr>'
          '<p:spPr/><p:txBody><a:bodyPr/><a:lstStyle/>'
          '<a:p><a:r><a:t>要点甲</a:t></a:r></a:p>'
          '<a:p><a:r><a:t>要点乙</a:t></a:r></a:p></p:txBody></p:sp>'
          '<p:sp><p:nvSpPr><p:cNvPr id="4" name="Footer Placeholder 3"/>'
          '<p:cNvSpPr/><p:nvPr><p:ph type="ftr"/></p:nvPr></p:nvSpPr>'
          '<p:spPr/><p:txBody><a:bodyPr/><a:lstStyle/><a:p><a:r>'
          '<a:t>页脚文字</a:t></a:r></a:p></p:txBody></p:sp>'
          '<p:sp><p:nvSpPr><p:cNvPr id="5" name="Slide Number Placeholder 4"/>'
          '<p:cNvSpPr/><p:nvPr><p:ph type="sldNum"/></p:nvPr></p:nvSpPr>'
          '<p:spPr/><p:txBody><a:bodyPr/><a:lstStyle/><a:p>'
          '<a:fld type="slidenum"><a:t>1</a:t></a:fld></a:p></p:txBody></p:sp>'
          '</p:spTree></p:cSld></p:sld>',
        ),
      ),
    ),
    'accept-edge',
    'PPTX 占位符：title 占位符为标题，body 为要点，页脚/页码占位符忽略。',
  );
  accept(
    'xlsx-formula-like-text.xlsx',
    DocumentReadFormat.xlsx,
    _zipParts(
      _xlsxWithSheet1(
        xlsxBase,
        'A1:H1',
        '<row r="1">'
        '<c r="A1" t="inlineStr"><is><t>=1+1</t></is></c>'
        '<c r="B1" t="inlineStr"><is><t>+1</t></is></c>'
        '<c r="C1" t="inlineStr"><is><t>-1</t></is></c>'
        '<c r="D1" t="inlineStr"><is><t>@SUM(A1)</t></is></c>'
        '<c r="E1" t="inlineStr"><is><t xml:space="preserve">\t=1+1</t></is></c>'
        '<c r="F1" t="inlineStr"><is><t>001</t></is></c>'
        '<c r="G1" t="inlineStr"><is><t>=HYPERLINK("http://example.invalid/")</t></is></c>'
        '<c r="H1" t="inlineStr"><is><t>DDE("cmd")</t></is></c>'
        '</row>',
      ),
    ),
    'formula-injection',
    '公式注入尝试：所有以 = + - @ 制表符开头的文本单元格都保持文本，不变成公式。',
  );
  accept(
    'xlsx-formula-error-cache.xlsx',
    DocumentReadFormat.xlsx,
    _zipParts(
      _xlsxWithSheet1(
        xlsxBase,
        'B1:B2',
        '<row r="1"><c r="A1" t="e"><f>1+1</f><v>42</v></c>'
        '<c r="B1" t="b"><f>TRUE()</f><v>1</v></c></row>'
        '<row r="2"><c r="A2"><f>2+2</f><v>4</v></c>'
        '<c r="B2"><f>SUM(A1:A2)</f></c></row>',
      ),
    ),
    'formula-cache',
    't="e"/"b" 仅作为公式缓存结果出现时读为公式并丢弃缓存值；绝不会读到缓存数字/布尔。',
  );
  accept(
    'xlsx-shared-strings.xlsx',
    DocumentReadFormat.xlsx,
    _zipParts(
      _with(
        _with(
          _replaceText(
            xlsxBase,
            '[Content_Types].xml',
            '</Types>',
            '<Override PartName="/xl/sharedStrings.xml" '
                'ContentType="$_ctSharedStrings"/></Types>',
          ),
          'xl/sharedStrings.xml',
          _u8(
            '$_xmlDecl<sst xmlns="$_nsX" count="4" uniqueCount="4">'
            '<si><t>共享一</t></si>'
            '<si><r><t>富</t></r><r><t>文本</t></r></si>'
            '<si><t xml:space="preserve">  前后  </t></si>'
            '<si><rPh sb="0" eb="1"><t>phonetic</t></rPh><t>音</t></si>'
            '</sst>',
          ),
        ),
        'xl/worksheets/sheet1.xml',
        _u8(
          _worksheetXml(
            'A1:H1',
            '<row r="1">'
            '<c r="A1" t="s"><v>0</v></c>'
            '<c r="B1" t="s"><v>1</v></c>'
            '<c r="C1" t="s"><v>2</v></c>'
            '<c r="D1" t="s"><v>3</v></c>'
            '<c r="E1" t="inlineStr"><is><r><t>行内</t></r><r><t>富文本</t></r></is></c>'
            '<c r="F1" t="str"><v>=不是公式</v></c>'
            '<c r="G1" t="str"><v>001</v></c>'
            '<c r="H1"><v>1e2</v></c>'
            '</row>',
          ),
        ),
      ),
    ),
    'accept-edge',
    '共享字符串(si/r/rPh)、行内富文本、t="str"文本、数字。',
  );
  accept(
    'docx-core-title-only.docx',
    DocumentReadFormat.docx,
    _zipParts(
      _replace(
        docxBase,
        'word/document.xml',
        _u8(
          _docxXml(
            '<w:p><w:r><w:t xml:space="preserve">无样式标题段</w:t></w:r></w:p>',
          ),
        ),
      ),
    ),
    'accept-edge',
    '无 Title 段时标题回退到 docProps/core.xml 的 dc:title。',
  );
  accept(
    'md-crlf-bom.md',
    DocumentReadFormat.markdown,
    Uint8List.fromList([0xEF, 0xBB, 0xBF, ..._u8('# 标题\r\n\r\n- 项  \r\n')]),
    'accept-edge',
    'UTF-8 BOM 保留为 U+FEFF，CRLF 与行尾空格逐字节保留。',
  );
  accept(
    'md-empty.md',
    DocumentReadFormat.markdown,
    Uint8List(0),
    'accept-edge',
    '空 Markdown 源（显式 format: markdown）合法。',
  );
  accept(
    'html-restricted-valid.html',
    DocumentReadFormat.html,
    _u8(
      '<!doctype html>\r\n<html lang="zh-CN">\r\n<head>\r\n'
      '<meta charset="utf-8">\r\n'
      '<meta http-equiv="Content-Security-Policy" content="$_htmlCsp">\r\n'
      '<title>安全 &amp; 样例</title>\r\n'
      '<style>\r\nbody { color: #333; }\r\n</style>\r\n</head>\r\n<body>\r\n'
      '<main class="doc">\r\n'
      '<header class="document-header"><h1 class="document-title">'
      '安全 &amp; 样例</h1></header>\r\n'
      '<p>第一行&#xD;第二行 &lt;b&gt; 仍是文本</p>\r\n'
      '<ol>\r\n<li>一</li>\r\n<li></li>\r\n</ol>\r\n'
      '</main>\r\n</body>\r\n</html>\r\n',
    ),
    'accept-edge',
    '手写受限HTML：CRLF、&#xD;字符引用、实体、有序列表与空列表项。',
  );

  // -- Write, self-verify, write manifest ------------------------------------

  samples.sort((a, b) => a.file.compareTo(b.file));
  final manifestSamples = <Map<String, Object?>>[];
  final failures = <String>[];
  for (final sample in samples) {
    final isReject = sample.expect == 'reject';
    final dir = isReject ? rejectDir : acceptDir;
    final target = File('${dir.path}/${sample.file}');
    target.writeAsBytesSync(sample.bytes, flush: true);
    final format = DocumentReadFormat.values.byName(sample.format);
    try {
      final ir = readDocument(sample.bytes, format: format);
      if (isReject) {
        failures.add(
          '${sample.file}: expected reject '
          '${sample.category?.name} but read back ${ir.kind}',
        );
      }
    } on DocumentReadException catch (error) {
      if (!isReject) {
        failures.add('${sample.file}: expected accept but got $error');
      } else if (error.category != sample.category) {
        failures.add(
          '${sample.file}: expected ${sample.category?.name} '
          'but got ${error.category.name} (${error.message})',
        );
      }
    } catch (error) {
      failures.add('${sample.file}: unexpected ${error.runtimeType}: $error');
    }
    manifestSamples.add({
      'file': '${isReject ? 'reject' : 'accept'}/${sample.file}',
      'format': sample.format,
      'expect': sample.expect,
      if (isReject) 'category': sample.category?.name,
      'threat': sample.threat,
      'note': sample.note,
    });
  }
  if (failures.isNotEmpty) {
    stderr.writeln('Self-check failed:');
    for (final failure in failures) {
      stderr.writeln('  - $failure');
    }
    exitCode = 1;
  }
  final manifest = <String, Object?>{
    'generator': 'reference/malicious/generate_malicious.dart',
    'description':
        'Malicious and attack-adjacent samples for the safe readers (R3/D1 PR2). '
        'reject/ samples must throw DocumentReadException with the listed '
        'category; accept/ samples must read back successfully.',
    'counts': {
      'reject': samples.where((s) => s.expect == 'reject').length,
      'accept': samples.where((s) => s.expect == 'accept').length,
    },
    'samples': manifestSamples,
  };
  File('${scriptDir.path}/manifest.json').writeAsStringSync(
    '${const JsonEncoder.withIndent('  ').convert(manifest)}\n',
  );
  stdout.writeln(
    'Wrote ${samples.where((s) => s.expect == 'reject').length} reject and '
    '${samples.where((s) => s.expect == 'accept').length} accept samples '
    'to ${scriptDir.path}',
  );
  if (failures.isNotEmpty) exit(1);
}

void _expectAccept(String label, List<int> bytes, DocumentReadFormat format) {
  try {
    readDocument(bytes, format: format);
  } on DocumentReadException catch (error) {
    stderr.writeln('Base package "$label" was rejected: $error');
    exit(2);
  }
}
