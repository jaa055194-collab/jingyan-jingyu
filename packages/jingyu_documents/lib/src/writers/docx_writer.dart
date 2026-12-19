/// Streaming DOCX (WordprocessingML) writer.
///
/// Emits a self-contained minimal OOXML package:
/// `[Content_Types].xml`, `_rels/.rels`, docProps, `word/document.xml`,
/// `word/styles.xml`, `word/numbering.xml`, `word/settings.xml` and
/// `word/_rels/document.xml.rels`. Title / heading 1 / bullet semantics map to
/// real Word styles and a real bullet numbering definition, so Word, LibreOffice
/// and python-docx treat the output as an ordinary editable document.
library;

import 'dart:convert';
import 'dart:typed_data';

import '../errors.dart';
import '../ir.dart';
import '../zip_stream.dart';
import 'byte_utils.dart';
import 'ooxml_common.dart';

const String _wNs =
    'http://schemas.openxmlformats.org/wordprocessingml/2006/main';
const String _rNs =
    'http://schemas.openxmlformats.org/officeDocument/2006/relationships';

const String _ctDocument =
    'application/vnd.openxmlformats-officedocument.wordprocessingml.document.main+xml';
const String _ctStyles =
    'application/vnd.openxmlformats-officedocument.wordprocessingml.styles+xml';
const String _ctNumbering =
    'application/vnd.openxmlformats-officedocument.wordprocessingml.numbering+xml';
const String _ctSettings =
    'application/vnd.openxmlformats-officedocument.wordprocessingml.settings+xml';

const String _relStyles =
    'http://schemas.openxmlformats.org/officeDocument/2006/relationships/styles';
const String _relNumbering =
    'http://schemas.openxmlformats.org/officeDocument/2006/relationships/numbering';
const String _relSettings =
    'http://schemas.openxmlformats.org/officeDocument/2006/relationships/settings';

const String _description =
    'Generated locally from the versioned Jingyu document IR.';

/// Builds the DOCX package for a validated [ir] as a lazy byte stream.
///
/// Every step after the eager chunk-size check happens while the returned
/// iterable is consumed: the entry list, metadata parts and per-paragraph XML
/// are all produced lazily.
Iterable<List<int>> writeDocxArchive(
  DocxIr ir, {
  required int chunkSize,
}) sync* {
  final entries = <ZipEntry>[
    ZipEntry('[Content_Types].xml', [xmlPartBytes(_contentTypesXml())]),
    ZipEntry('_rels/.rels', [xmlPartBytes(_packageRelsXml())]),
    ZipEntry('docProps/core.xml', [
      xmlPartBytes(
        corePropertiesXml(title: ir.title, description: _description),
      ),
    ]),
    ZipEntry('docProps/app.xml', [
      xmlPartBytes(extendedPropertiesXml(pages: 1)),
    ]),
    ZipEntry('word/document.xml', _documentXml(ir)),
    ZipEntry('word/styles.xml', [xmlPartBytes(_stylesXml)]),
    ZipEntry('word/numbering.xml', [xmlPartBytes(_numberingXml)]),
    ZipEntry('word/settings.xml', [xmlPartBytes(_settingsXml)]),
    ZipEntry('word/_rels/document.xml.rels', [
      xmlPartBytes(_documentRelsXml()),
    ]),
  ];
  yield* writeZipBytes(entries, chunkSize: chunkSize);
}

String _contentTypesXml() => contentTypesXml([
  (partName: '/word/document.xml', contentType: _ctDocument),
  (partName: '/word/styles.xml', contentType: _ctStyles),
  (partName: '/word/numbering.xml', contentType: _ctNumbering),
  (partName: '/word/settings.xml', contentType: _ctSettings),
  (partName: '/docProps/core.xml', contentType: kContentTypeCore),
  (partName: '/docProps/app.xml', contentType: kContentTypeApp),
]);

String _packageRelsXml() => relationshipsXml([
  (id: 'rId1', type: kRelOfficeDocument, target: 'word/document.xml'),
  (id: 'rId2', type: kRelCoreProperties, target: 'docProps/core.xml'),
  (id: 'rId3', type: kRelExtendedProperties, target: 'docProps/app.xml'),
]);

String _documentRelsXml() => relationshipsXml([
  (id: 'rId1', type: _relStyles, target: 'styles.xml'),
  (id: 'rId2', type: _relNumbering, target: 'numbering.xml'),
  (id: 'rId3', type: _relSettings, target: 'settings.xml'),
]);

/// A single run holding [text], or nothing when the text is empty.
///
/// `xml:space="preserve"` keeps leading/trailing spaces and tabs; the shared
/// escaper keeps `&`, `<` and `>` intact. Line breaks are emitted as real
/// `<w:br/>` elements between text segments: Word displays a literal LF/CR
/// inside a single `w:t` as a space, while `<w:br/>` is the standard visible
/// line break spoken by Word, LibreOffice, python-docx and WPS. `\r\n`, lone
/// `\n` and lone `\r` each become one break. A run consisting only of breaks
/// emits no `w:t` at all (`<w:r><w:br/></w:r>`).
String _runXml(String text, String context, {bool bold = false}) {
  if (text.isEmpty) return '';
  final rPr = bold ? '<w:rPr><w:b/></w:rPr>' : '';
  if (!text.contains('\n') && !text.contains('\r')) {
    final escaped = escapeXmlText(text, context);
    return '<w:r>$rPr<w:t xml:space="preserve">$escaped</w:t></w:r>';
  }
  final out = StringBuffer('<w:r>$rPr');
  var start = 0;
  var i = 0;
  void emitText(int end) {
    if (end > start) {
      final escaped = escapeXmlText(text.substring(start, end), context);
      out.write('<w:t xml:space="preserve">$escaped</w:t>');
    }
  }

  while (i < text.length) {
    final unit = text.codeUnitAt(i);
    if (unit == 0x0D || unit == 0x0A) {
      emitText(i);
      out.write('<w:br/>');
      if (unit == 0x0D &&
          i + 1 < text.length &&
          text.codeUnitAt(i + 1) == 0x0A) {
        i++;
      }
      i++;
      start = i;
    } else {
      i++;
    }
  }
  emitText(text.length);
  out.write('</w:r>');
  return out.toString();
}

String _titleParagraphXml(String title) =>
    '<w:p><w:pPr><w:pStyle w:val="Title"/></w:pPr>'
    '${_runXml(title, 'DOCX标题', bold: true)}</w:p>';

String _paragraphXml(DocxParagraph paragraph) {
  final text = paragraph.text;
  switch (paragraph.style) {
    case 'body':
      final run = _runXml(text, 'DOCX段落');
      return run.isEmpty ? '<w:p/>' : '<w:p>$run</w:p>';
    case 'heading1':
      return '<w:p><w:pPr><w:pStyle w:val="Heading1"/></w:pPr>'
          '${_runXml(text, 'DOCX段落')}</w:p>';
    case 'bullet':
      return '<w:p><w:pPr><w:pStyle w:val="ListParagraph"/>'
          '<w:numPr><w:ilvl w:val="0"/><w:numId w:val="1"/></w:numPr></w:pPr>'
          '${_runXml(text, 'DOCX段落')}</w:p>';
    default:
      throw DocumentWriteException('DOCX段落样式不受支持: ${paragraph.style}');
  }
}

Iterable<List<int>> _documentXml(DocxIr ir) sync* {
  yield _utf8(
    '$kXmlDeclaration'
    '<w:document xmlns:w="$_wNs" xmlns:r="$_rNs"><w:body>',
  );
  yield _utf8(_titleParagraphXml(ir.title));
  for (final paragraph in ir.paragraphs) {
    // One paragraph per slice: the whole document is never assembled in
    // memory, and invalid characters are detected as soon as their paragraph
    // is reached.
    yield _utf8(_paragraphXml(paragraph));
  }
  yield _utf8(
    '<w:sectPr><w:pgSz w:w="11906" w:h="16838"/>'
    '<w:pgMar w:top="1440" w:right="1440" w:bottom="1440" w:left="1440" '
    'w:header="708" w:footer="708" w:gutter="0"/>'
    '<w:cols w:space="708"/><w:docGrid w:linePitch="360"/></w:sectPr>'
    '</w:body></w:document>',
  );
}

Uint8List _utf8(String text) => Uint8List.fromList(utf8.encode(text));

const String _stylesXml =
    '$kXmlDeclaration'
    '<w:styles xmlns:w="$_wNs">'
    '<w:docDefaults>'
    '<w:rPrDefault><w:rPr>'
    '<w:rFonts w:ascii="Calibri" w:hAnsi="Calibri" w:eastAsia="Microsoft YaHei" w:cs="Calibri"/>'
    '<w:sz w:val="22"/><w:szCs w:val="22"/>'
    '<w:lang w:val="en-US" w:eastAsia="zh-CN" w:bidi="ar-SA"/>'
    '</w:rPr></w:rPrDefault>'
    '<w:pPrDefault><w:pPr>'
    '<w:spacing w:after="120" w:line="300" w:lineRule="auto"/>'
    '</w:pPr></w:pPrDefault>'
    '</w:docDefaults>'
    '<w:style w:type="paragraph" w:default="1" w:styleId="Normal">'
    '<w:name w:val="Normal"/><w:qFormat/>'
    '<w:pPr><w:spacing w:after="120" w:line="300" w:lineRule="auto"/></w:pPr>'
    '<w:rPr><w:rFonts w:ascii="Calibri" w:hAnsi="Calibri" w:eastAsia="Microsoft YaHei" w:cs="Calibri"/>'
    '<w:sz w:val="22"/><w:szCs w:val="22"/></w:rPr>'
    '</w:style>'
    '<w:style w:type="paragraph" w:styleId="Title">'
    '<w:name w:val="Title"/><w:basedOn w:val="Normal"/><w:next w:val="Normal"/>'
    '<w:qFormat/>'
    '<w:pPr><w:spacing w:before="240" w:after="240" w:line="300" w:lineRule="auto"/>'
    '<w:jc w:val="left"/></w:pPr>'
    '<w:rPr><w:b/><w:bCs/><w:color w:val="18212F"/>'
    '<w:sz w:val="44"/><w:szCs w:val="44"/></w:rPr>'
    '</w:style>'
    '<w:style w:type="paragraph" w:styleId="Heading1">'
    '<w:name w:val="heading 1"/><w:basedOn w:val="Normal"/><w:next w:val="Normal"/>'
    '<w:qFormat/>'
    '<w:pPr><w:keepNext/><w:keepLines/>'
    '<w:spacing w:before="360" w:after="160" w:line="300" w:lineRule="auto"/>'
    '<w:outlineLvl w:val="0"/></w:pPr>'
    '<w:rPr><w:b/><w:bCs/><w:color w:val="1F3864"/>'
    '<w:sz w:val="32"/><w:szCs w:val="32"/></w:rPr>'
    '</w:style>'
    '<w:style w:type="paragraph" w:styleId="ListParagraph">'
    '<w:name w:val="List Paragraph"/><w:basedOn w:val="Normal"/><w:qFormat/>'
    '<w:pPr><w:spacing w:before="0" w:after="80" w:line="300" w:lineRule="auto"/>'
    '<w:ind w:left="720" w:hanging="360"/></w:pPr>'
    '</w:style>'
    '</w:styles>';

String _numberingXml = () {
  final out = StringBuffer(kXmlDeclaration)
    ..write('<w:numbering xmlns:w="$_wNs">')
    ..write(
      '<w:abstractNum w:abstractNumId="0">'
      '<w:multiLevelType w:val="hybridMultilevel"/>',
    );
  // Word expects the bullet definition to cover all nine outline levels; the
  // three classic bullet glyphs cycle per level.
  const levelChars = ['\u2022', '\u25E6', '\u25AA'];
  for (var level = 0; level < 9; level++) {
    final char = levelChars[level % levelChars.length];
    final left = 720 + level * 720;
    out.write(
      '<w:lvl w:ilvl="$level"><w:start w:val="1"/>'
      '<w:numFmt w:val="bullet"/>'
      '<w:lvlText w:val="$char"/>'
      '<w:lvlJc w:val="left"/>'
      '<w:pPr><w:ind w:left="$left" w:hanging="360"/></w:pPr>'
      '<w:rPr><w:rFonts w:ascii="Calibri" w:hAnsi="Calibri" w:hint="default"/></w:rPr>'
      '</w:lvl>',
    );
  }
  out
    ..write('</w:abstractNum>')
    ..write('<w:num w:numId="1"><w:abstractNumId w:val="0"/></w:num>')
    ..write('</w:numbering>');
  return out.toString();
}();

const String _settingsXml =
    '$kXmlDeclaration'
    '<w:settings xmlns:w="$_wNs">'
    '<w:zoom w:percent="100"/>'
    '<w:defaultTabStop w:val="720"/>'
    '<w:characterSpacingControl w:val="doNotCompress"/>'
    '<w:compat><w:compatSetting w:name="compatibilityMode" '
    'w:uri="http://schemas.microsoft.com/office/word" w:val="15"/></w:compat>'
    '</w:settings>';
