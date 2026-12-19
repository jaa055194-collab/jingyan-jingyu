/// Shared helpers for the `read_*` tests (not a test file itself).
///
/// Builds minimal but well-formed OOXML packages from raw XML fragments with
/// the `reference/malicious/zip_builder.dart` helper, writes IRs to bytes with
/// the public writer, and loads the malicious-sample manifest.
library;

import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:jingyu_documents/jingyu_documents.dart';
import 'package:test/test.dart';

import '../reference/malicious/zip_builder.dart';

const String xmlDecl =
    '<?xml version="1.0" encoding="UTF-8" standalone="yes"?>\n';
const String nsW = 'http://schemas.openxmlformats.org/wordprocessingml/2006/main';
const String nsR =
    'http://schemas.openxmlformats.org/officeDocument/2006/relationships';
const String nsPkgRel =
    'http://schemas.openxmlformats.org/package/2006/relationships';
const String nsCt = 'http://schemas.openxmlformats.org/package/2006/content-types';
const String nsX = 'http://schemas.openxmlformats.org/spreadsheetml/2006/main';
const String nsP = 'http://schemas.openxmlformats.org/presentationml/2006/main';
const String nsA = 'http://schemas.openxmlformats.org/drawingml/2006/main';
const String relBase =
    'http://schemas.openxmlformats.org/officeDocument/2006/relationships';
const String ctCore =
    'application/vnd.openxmlformats-package.core-properties+xml';
const String ctDocxMain =
    'application/vnd.openxmlformats-officedocument.wordprocessingml.document.main+xml';
const String ctXlsxMain =
    'application/vnd.openxmlformats-officedocument.spreadsheetml.sheet.main+xml';
const String ctPptxMain =
    'application/vnd.openxmlformats-officedocument.presentationml.presentation.main+xml';
const String ctWorksheet =
    'application/vnd.openxmlformats-officedocument.spreadsheetml.worksheet+xml';
const String ctSlide =
    'application/vnd.openxmlformats-officedocument.presentationml.slide+xml';
const String ctSharedStrings =
    'application/vnd.openxmlformats-officedocument.spreadsheetml.sharedStrings+xml';
const String ctRels =
    'application/vnd.openxmlformats-package.relationships+xml';
const String htmlCsp =
    "default-src 'none'; style-src 'unsafe-inline'; base-uri 'none'; form-action 'none'";

Uint8List u8(String value) => Uint8List.fromList(utf8.encode(value));

String xmlEscape(String value) => value
    .replaceAll('&', '&amp;')
    .replaceAll('<', '&lt;')
    .replaceAll('>', '&gt;')
    .replaceAll('"', '&quot;');

Uint8List zipOf(Map<String, List<int>> parts, {bool compress = true}) =>
    buildZipBytes([
      for (final entry in parts.entries)
        ZipSpec(
          entry.key,
          entry.value,
          compress: compress && entry.value.isNotEmpty,
        ),
    ]);

/// Writes [ir] with the public writer and returns the complete bytes.
Future<Uint8List> writeBytes(DocumentIr ir, {int chunkSize = 65536}) async {
  final builder = BytesBuilder(copy: false);
  await for (final chunk in writeDocument(ir, chunkSize: chunkSize)) {
    builder.add(chunk);
  }
  return builder.takeBytes();
}

/// Runs [readDocument] and returns the thrown [DocumentReadException].
///
/// Fails the test if nothing is thrown or if any other error type escapes.
DocumentReadException readFailure(
  List<int> bytes,
  DocumentReadFormat format, {
  DocumentReadLimits limits = const DocumentReadLimits(),
}) {
  try {
    readDocument(bytes, format: format, limits: limits);
  } on DocumentReadException catch (error) {
    return error;
  } catch (error) {
    fail(
      'expected DocumentReadException, got ${error.runtimeType}: $error',
    );
  }
  fail('expected DocumentReadException, but the input was accepted');
}

/// Asserts that [bytes] is rejected with [category].
void expectCategory(
  List<int> bytes,
  DocumentReadFormat format,
  DocumentReadCategory category, {
  DocumentReadLimits limits = const DocumentReadLimits(),
}) {
  final error = readFailure(bytes, format, limits: limits);
  expect(error.category, category, reason: error.message);
  expect(error.message, isNotEmpty);
}

// ---------------------------------------------------------------------------
// Malicious-sample manifest
// ---------------------------------------------------------------------------

final class MaliciousSample {
  MaliciousSample({
    required this.file,
    required this.format,
    required this.expect,
    required this.category,
    required this.threat,
    required this.note,
  });

  final String file;
  final String format;
  final String expect;
  final String? category;
  final String threat;
  final String note;

  Uint8List readBytes() =>
      File('reference/malicious/$file').readAsBytesSync();

  DocumentReadFormat get readFormat =>
      DocumentReadFormat.values.byName(format);

  bool get isReject => expect == 'reject';
}

List<MaliciousSample> loadManifestSamples() {
  final manifestFile = File('reference/malicious/manifest.json');
  if (!manifestFile.existsSync()) {
    throw StateError(
      'missing reference/malicious/manifest.json; run '
      '`dart run reference/malicious/generate_malicious.dart`',
    );
  }
  final manifest =
      jsonDecode(manifestFile.readAsStringSync()) as Map<String, dynamic>;
  final samples = manifest['samples'] as List<dynamic>;
  return [
    for (final raw in samples)
      () {
        final map = raw as Map<String, dynamic>;
        return MaliciousSample(
          file: map['file'] as String,
          format: map['format'] as String,
          expect: map['expect'] as String,
          category: map['category'] as String?,
          threat: map['threat'] as String,
          note: map['note'] as String,
        );
      }(),
  ];
}

// ---------------------------------------------------------------------------
// OOXML package builders
// ---------------------------------------------------------------------------

String coreXml(String title) => '$xmlDecl<cp:coreProperties '
    'xmlns:cp="http://schemas.openxmlformats.org/package/2006/metadata/core-properties" '
    'xmlns:dc="http://purl.org/dc/elements/1.1/">'
    '${title.isEmpty ? '' : '<dc:title>${xmlEscape(title)}</dc:title>'}'
    '</cp:coreProperties>';

String rootRelsXml(String officeDocumentTarget) =>
    '$xmlDecl<Relationships xmlns="$nsPkgRel">'
    '<Relationship Id="rId1" Type="$relBase/officeDocument" '
    'Target="$officeDocumentTarget"/>'
    '<Relationship Id="rId2" '
    'Type="http://schemas.openxmlformats.org/package/2006/relationships/metadata/core-properties" '
    'Target="docProps/core.xml"/>'
    '</Relationships>';

String _contentTypesXml({String extraDefaults = '', String extraOverrides = ''}) =>
    '$xmlDecl<Types xmlns="$nsCt">'
    '<Default Extension="rels" ContentType="$ctRels"/>'
    '<Default Extension="xml" ContentType="application/xml"/>'
    '$extraDefaults$extraOverrides</Types>';

/// Builds a DOCX package. [body] is the XML inside `<w:body>`; [documentXml]
/// overrides the whole document part. [stylesXml] adds `word/styles.xml`.
Uint8List docxPackage({
  String body = '',
  String title = '样例',
  String? documentXml,
  String? stylesXml,
  String? documentRelsXml,
  bool includeCore = true,
  bool compress = true,
  Map<String, String> extraParts = const {},
}) {
  final overrides = StringBuffer()
    ..write('<Override PartName="/word/document.xml" ContentType="$ctDocxMain"/>')
    ..write(
      '<Override PartName="/word/styles.xml" '
      'ContentType="application/vnd.openxmlformats-officedocument.wordprocessingml.styles+xml"/>',
    );
  if (includeCore) {
    overrides.write(
      '<Override PartName="/docProps/core.xml" ContentType="$ctCore"/>',
    );
  }
  return zipOf({
    '[Content_Types].xml': u8(_contentTypesXml(extraOverrides: overrides.toString())),
    '_rels/.rels': u8(rootRelsXml('word/document.xml')),
    'word/document.xml': u8(
      documentXml ??
          '$xmlDecl<w:document xmlns:w="$nsW" xmlns:r="$nsR">'
              '<w:body>$body</w:body></w:document>',
    ),
    'word/_rels/document.xml.rels':
        u8(documentRelsXml ?? '$xmlDecl<Relationships xmlns="$nsPkgRel"/>'),
    if (includeCore) 'docProps/core.xml': u8(coreXml(title)),
    if (stylesXml != null) 'word/styles.xml': u8(stylesXml),
    for (final entry in extraParts.entries) entry.key: u8(entry.value),
  }, compress: compress);
}

String wRun(String text) =>
    '<w:r><w:t xml:space="preserve">${xmlEscape(text)}</w:t></w:r>';

String wPara(String inner, {String? style, String? extraPPr}) {
  final properties = StringBuffer();
  if (style != null) properties.write('<w:pStyle w:val="$style"/>');
  if (extraPPr != null) properties.write(extraPPr);
  final pPr =
      properties.isEmpty ? '' : '<w:pPr>${properties.toString()}</w:pPr>';
  return '<w:p>$pPr$inner</w:p>';
}

String stylesXml(List<({String id, String name})> styles) =>
    '$xmlDecl<w:styles xmlns:w="$nsW">'
    '${styles.map((style) => '<w:style w:type="paragraph" w:styleId="${style.id}">'
        '<w:name w:val="${xmlEscape(style.name)}"/></w:style>').join()}'
    '</w:styles>';

String worksheetXml(String? dimension, String rows, {String extra = ''}) =>
    '$xmlDecl<worksheet xmlns="$nsX" xmlns:r="$nsR">'
    '${dimension == null ? '' : '<dimension ref="$dimension"/>'}'
    '<sheetData>$rows</sheetData>$extra</worksheet>';

/// Builds a single-sheet XLSX package (plus optional sharedStrings.xml).
///
/// [sheetXml] is the XML inside `<sheetData>`; [dimension] is the
/// `<dimension ref>` (pass `null` to omit the dimension element).
Uint8List xlsxPackage({
  String sheetXml = '<row r="1"><c r="A1" t="inlineStr"><is><t>x</t></is></c></row>',
  String? dimension = 'A1',
  String sheetName = 'Sheet1',
  String? sharedStringsXml,
  String workbookExtra = '',
  String workbookRelsExtra = '',
  String contentTypesExtra = '',
  String? workbookXml,
  String? workbookRelsXml,
  String? sheetRootXml,
  Map<String, String> extraParts = const {},
}) {
  final overrides = StringBuffer()
    ..write('<Override PartName="/xl/workbook.xml" ContentType="$ctXlsxMain"/>')
    ..write(
      '<Override PartName="/xl/worksheets/sheet1.xml" ContentType="$ctWorksheet"/>',
    );
  if (sharedStringsXml != null) {
    overrides.write(
      '<Override PartName="/xl/sharedStrings.xml" ContentType="$ctSharedStrings"/>',
    );
  }
  overrides.write('<Override PartName="/docProps/core.xml" ContentType="$ctCore"/>');
  final rels = StringBuffer(
    '<Relationship Id="rId1" Type="$relBase/worksheet" '
    'Target="worksheets/sheet1.xml"/>',
  );
  if (sharedStringsXml != null) {
    rels.write(
      '<Relationship Id="rId2" Type="$relBase/sharedStrings" '
      'Target="sharedStrings.xml"/>',
    );
  }
  rels.write(workbookRelsExtra);
  return zipOf({
    '[Content_Types].xml': u8(
      _contentTypesXml(
        extraOverrides: '${overrides.toString()}$contentTypesExtra',
      ),
    ),
    '_rels/.rels': u8(rootRelsXml('xl/workbook.xml')),
    'xl/workbook.xml': u8(
      workbookXml ??
          '$xmlDecl<workbook xmlns="$nsX" xmlns:r="$nsR"><sheets>'
              '<sheet name="${xmlEscape(sheetName)}" sheetId="1" r:id="rId1"/>'
              '$workbookExtra</sheets></workbook>',
    ),
    'xl/_rels/workbook.xml.rels': u8(
      workbookRelsXml ??
          '$xmlDecl<Relationships xmlns="$nsPkgRel">'
              '${rels.toString()}</Relationships>',
    ),
    'xl/worksheets/sheet1.xml': u8(
      sheetRootXml ?? worksheetXml(dimension, sheetXml),
    ),
    if (sharedStringsXml != null) 'xl/sharedStrings.xml': u8(sharedStringsXml),
    'docProps/core.xml': u8(coreXml('')),
    for (final entry in extraParts.entries) entry.key: u8(entry.value),
  });
}

/// Builds a PPTX package with one slide part per entry of [slides] (each a
/// full `<p:sld>` XML document).
Uint8List pptxPackage({
  required List<String> slides,
  String? presentationXml,
  String? presentationRelsXml,
  Map<String, String> extraParts = const {},
  String contentTypesExtra = '',
}) {
  final overrides = StringBuffer()
    ..write(
      '<Override PartName="/ppt/presentation.xml" ContentType="$ctPptxMain"/>',
    );
  for (var i = 0; i < slides.length; i++) {
    overrides.write(
      '<Override PartName="/ppt/slides/slide${i + 1}.xml" ContentType="$ctSlide"/>',
    );
  }
  overrides.write('<Override PartName="/docProps/core.xml" ContentType="$ctCore"/>');
  final sldIds = StringBuffer();
  final rels = StringBuffer();
  for (var i = 0; i < slides.length; i++) {
    sldIds.write('<p:sldId id="${256 + i}" r:id="rId${i + 1}"/>');
    rels.write(
      '<Relationship Id="rId${i + 1}" Type="$relBase/slide" '
      'Target="slides/slide${i + 1}.xml"/>',
    );
  }
  final parts = <String, List<int>>{
    '[Content_Types].xml': u8(
      _contentTypesXml(extraOverrides: '${overrides.toString()}$contentTypesExtra'),
    ),
    '_rels/.rels': u8(rootRelsXml('ppt/presentation.xml')),
    'ppt/presentation.xml': u8(
      presentationXml ??
          '$xmlDecl<p:presentation xmlns:a="$nsA" xmlns:r="$nsR" xmlns:p="$nsP">'
              '<p:sldIdLst>${sldIds.toString()}</p:sldIdLst></p:presentation>',
    ),
    'ppt/_rels/presentation.xml.rels': u8(
      presentationRelsXml ??
          '$xmlDecl<Relationships xmlns="$nsPkgRel">${rels.toString()}</Relationships>',
    ),
    'docProps/core.xml': u8(coreXml('')),
    for (var i = 0; i < slides.length; i++)
      'ppt/slides/slide${i + 1}.xml': u8(slides[i]),
    for (final entry in extraParts.entries) entry.key: u8(entry.value),
  };
  return zipOf(parts);
}

String pptxSlideXml(String shapes, {String extra = ''}) =>
    '$xmlDecl<p:sld xmlns:a="$nsA" xmlns:r="$nsR" xmlns:p="$nsP">'
    '<p:cSld><p:spTree>$shapes</p:spTree></p:cSld>$extra</p:sld>';

String pptxTextShape({
  int id = 2,
  String name = 'Title 1',
  String? placeholderType,
  List<String> paragraphs = const [],
  String? rawParagraphs,
}) {
  final placeholder = placeholderType == null
      ? '<p:nvPr/>'
      : '<p:nvPr><p:ph type="$placeholderType"/></p:nvPr>';
  final content = rawParagraphs ??
      paragraphs
          .map(
            (text) => text.isEmpty
                ? '<a:p><a:endParaRPr/></a:p>'
                : '<a:p><a:r><a:t>${xmlEscape(text)}</a:t></a:r></a:p>',
          )
          .join();
  return '<p:sp><p:nvSpPr><p:cNvPr id="$id" name="${xmlEscape(name)}"/>'
      '<p:cNvSpPr txBox="1"/>$placeholder</p:nvSpPr><p:spPr/>'
      '<p:txBody><a:bodyPr/><a:lstStyle/>$content</p:txBody></p:sp>';
}

// ---------------------------------------------------------------------------
// Restricted HTML builder
// ---------------------------------------------------------------------------

const String htmlBaseBlocks =
    '<h2>小节</h2>\n<p>正文 &lt;script&gt; 被转义。</p>\n'
    '<ul>\n<li>要点</li>\n</ul>\n';

String restrictedHtml({
  String headExtra = '',
  String style = 'body { color: #1f2933; }\n',
  String blocks = htmlBaseBlocks,
  bool includeHeader = true,
  bool includeCsp = true,
  String csp = htmlCsp,
  bool includeTitle = true,
  String title = '安全读取样例',
  String htmlAttributes = ' lang="zh-CN"',
  String mainAttributes = ' class="document"',
  String beforeMain = '',
  String afterMain = '',
}) {
  final out = StringBuffer()
    ..write('<!doctype html>\n<html$htmlAttributes>\n<head>\n')
    ..write('<meta charset="utf-8">\n')
    ..write(
      includeCsp
          ? '<meta http-equiv="Content-Security-Policy" content="$csp">\n'
          : '',
    )
    ..write(includeTitle ? '<title>${xmlEscape(title)}</title>\n' : '')
    ..write('<style>\n$style</style>\n')
    ..write(headExtra)
    ..write('</head>\n<body>\n')
    ..write(beforeMain)
    ..write('<main$mainAttributes>\n');
  if (includeHeader) {
    out.write(
      '<header class="document-header"><h1 class="document-title">'
      '${xmlEscape(title)}</h1></header>\n',
    );
  }
  out
    ..write(blocks)
    ..write('</main>\n')
    ..write(afterMain)
    ..write('</body>\n</html>\n');
  return out.toString();
}

// ---------------------------------------------------------------------------
// D1 evidence (present after the PR1 generator PR merges)
// ---------------------------------------------------------------------------

Directory? d1EvidenceDirectory() {
  final dir = Directory('../../apps/client_flutter/evidence/r3/batch1/D1');
  return dir.existsSync() ? dir : null;
}
