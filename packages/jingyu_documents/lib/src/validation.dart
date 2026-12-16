import 'dart:convert';

import 'errors.dart';
import 'ir.dart';

final RegExp _unsupportedXmlControls = RegExp(r'[\u0000-\u0008\u000B\u000C\u000E-\u001F]');
final RegExp _xlsxSheetReserved = RegExp(r'[\\/*?:[\]]');

/// ECMAScript `String.prototype.trim()` whitespace: includes U+FEFF but not
/// U+0085 (Dart's `String.trim()` trims U+0085 too, so it cannot be used to
/// mirror the reference non-empty checks).
final RegExp _jsBlank = RegExp(
  r'^[\u0009-\u000D\u0020\u00A0\u1680\u2000-\u200A\u2028\u2029\u202F\u205F\u3000\uFEFF]*$',
);

const List<String> _docxStyles = ['body', 'heading1', 'bullet'];

String _text(Object? value, String field, {bool allowEmpty = true}) {
  if (value is! String || (!allowEmpty && _jsBlank.hasMatch(value))) {
    throw DocumentValidationException.type(
      '$field必须是${allowEmpty ? '' : '非空'}字符串',
    );
  }
  if (value.length > maxDocumentText) {
    throw DocumentValidationException.range('$field内容过长');
  }
  if (_unsupportedXmlControls.hasMatch(value)) {
    throw DocumentValidationException.type('$field包含不支持的XML控制字符');
  }
  return value;
}

/// JS object-like check: arrays pass `typeof x === 'object'` and then fail on
/// their missing fields, while primitives fail the object check itself.
bool _isObjectLike(Object? value) => value is Map || value is List;

Object? _field(Object? object, String key) => object is Map ? object[key] : null;

/// Validates and normalizes any input accepted by the five-format engine.
///
/// Office formats keep the Work Modes `schemaVersion: 1` and `kind` contract.
/// HTML and Markdown are declared separately by this package. Throws
/// [DocumentValidationException] on the first invalid field, in the same
/// order and category as the reference validator.
DocumentIr validateDocumentIr(Object? input) {
  if (input is! Map) {
    throw const DocumentValidationException.type('文档IR必须是对象');
  }
  if (input['schemaVersion'] != 1) {
    throw const DocumentValidationException.range('文档IR版本不受支持');
  }
  final kind = input['kind'];
  switch (kind) {
    case 'docx':
      return _validateDocx(input);
    case 'xlsx':
      return _validateXlsx(input);
    case 'pptx':
      return _validatePptx(input);
    case 'html':
      return _validateHtml(input);
    case 'markdown':
      return _validateMarkdown(input);
    default:
      throw const DocumentValidationException.range('文档类型不受支持');
  }
}

DocxIr _validateDocx(Map<Object?, Object?> ir) {
  final title = _text(ir['title'], 'DOCX标题', allowEmpty: false);
  final rawParagraphs = ir['paragraphs'];
  if (rawParagraphs is! List || rawParagraphs.length > maxDocxParagraphs) {
    throw const DocumentValidationException.range(
      'DOCX段落必须是至多2000项的数组',
    );
  }
  final paragraphs = <DocxParagraph>[];
  for (final raw in rawParagraphs) {
    if (raw == null || !_isObjectLike(raw)) {
      throw const DocumentValidationException.type('DOCX段落格式无效');
    }
    final text = _text(_field(raw, 'text'), 'DOCX段落');
    final styleValue = _field(raw, 'style') ?? 'body';
    if (styleValue is! String || !_docxStyles.contains(styleValue)) {
      throw const DocumentValidationException.range('DOCX段落样式不受支持');
    }
    paragraphs.add(DocxParagraph(text: text, style: styleValue));
  }
  return DocxIr(title: title, paragraphs: List.unmodifiable(paragraphs));
}

XlsxIr _validateXlsx(Map<Object?, Object?> ir) {
  final rawSheets = ir['sheets'];
  if (rawSheets is! List ||
      rawSheets.isEmpty ||
      rawSheets.length > maxXlsxSheets) {
    throw const DocumentValidationException.range('XLSX必须包含1至16个工作表');
  }
  final names = <String>{};
  final sheets = <XlsxSheet>[];
  for (final rawSheet in rawSheets) {
    if (rawSheet == null || !_isObjectLike(rawSheet)) {
      throw const DocumentValidationException.type('工作表格式无效');
    }
    final name = _text(_field(rawSheet, 'name'), '工作表名称', allowEmpty: false);
    if (name.length > maxXlsxSheetName ||
        _xlsxSheetReserved.hasMatch(name) ||
        names.contains(name)) {
      throw const DocumentValidationException.range('工作表名称重复、过长或包含保留字符');
    }
    names.add(name);
    final rawRows = _field(rawSheet, 'rows');
    if (rawRows is! List || rawRows.length > maxXlsxRows) {
      throw const DocumentValidationException.range('工作表行数超出限制');
    }
    final rows = <List<XlsxCell>>[];
    for (final rawRow in rawRows) {
      if (rawRow is! List || rawRow.length > maxXlsxColumns) {
        throw const DocumentValidationException.range('工作表列数超出限制');
      }
      rows.add(
        List.unmodifiable([for (final cell in rawRow) _validateCell(cell)]),
      );
    }
    sheets.add(XlsxSheet(name: name, rows: List.unmodifiable(rows)));
  }
  return XlsxIr(sheets: List.unmodifiable(sheets));
}

XlsxCell _validateCell(Object? cell) {
  if (cell == null || cell == '') return const XlsxEmptyCell();
  if (cell is String) return XlsxTextCell(_text(cell, '单元格文本'));
  if (cell is num) {
    if (!cell.isFinite) {
      throw const DocumentValidationException.type('单元格数字必须有限');
    }
    return XlsxNumberCell(cell);
  }
  if (cell is Map) {
    if (cell.length != 1 || cell['formula'] is! String) {
      throw const DocumentValidationException.type(
        '单元格只支持文本、有限数字或{formula}对象',
      );
    }
    return XlsxFormulaCell(
      _text(cell['formula'], '单元格公式', allowEmpty: false),
    );
  }
  throw const DocumentValidationException.type(
    '单元格只支持文本、有限数字或{formula}对象',
  );
}

PptxIr _validatePptx(Map<Object?, Object?> ir) {
  final rawSlides = ir['slides'];
  if (rawSlides is! List || rawSlides.isEmpty) {    throw const DocumentValidationException.range('PPTX至少一张幻灯片');
  }
  if (rawSlides.length > maxPptxSlides) {
    throw const DocumentValidationException.range('PPTX幻灯片数量超出限制');
  }
  final slides = <PptxSlide>[];
  for (final raw in rawSlides) {
    if (raw == null || !_isObjectLike(raw)) {
      throw const DocumentValidationException.type('幻灯片格式无效');
    }
    final title = _text(_field(raw, 'title'), '幻灯片标题', allowEmpty: false);
    final rawBullets = _field(raw, 'bullets');
    if (rawBullets is! List || rawBullets.length > maxPptxBullets) {
      throw const DocumentValidationException.range('幻灯片要点数量超出限制');
    }
    final bullets = <String>[
      for (final bullet in rawBullets) _text(bullet, '幻灯片要点'),
    ];
    slides.add(
      PptxSlide(title: title, bullets: List.unmodifiable(bullets)),
    );
  }
  return PptxIr(slides: List.unmodifiable(slides));
}

HtmlIr _validateHtml(Map<Object?, Object?> ir) {
  final title = _text(ir['title'], 'HTML标题', allowEmpty: false);
  final rawBlocks = ir['blocks'];
  if (rawBlocks is! List) {
    throw const DocumentValidationException.type('HTML内容块必须是数组');
  }
  if (rawBlocks.length > maxRestrictedBlocks) {
    throw const DocumentValidationException.range('HTML内容块数量超出限制');
  }
  final blocks = <HtmlBlock>[];
  for (final raw in rawBlocks) {
    if (raw is! Map) {
      throw const DocumentValidationException.type('HTML内容块格式无效');
    }
    final type = raw['type'];
    switch (type) {
      case 'heading':
        final text = _text(raw['text'], 'HTML标题文本');
        final levelValue = raw['level'] ?? 1;
        if (levelValue is! int || levelValue < 1 || levelValue > 6) {
          throw const DocumentValidationException.range('HTML标题级别必须在1至6之间');
        }
        blocks.add(HtmlHeadingBlock(text: text, level: levelValue));
      case 'paragraph':
        blocks.add(HtmlParagraphBlock(text: _text(raw['text'], 'HTML段落文本')));
      case 'list':
        final rawItems = raw['items'];
        if (rawItems is! List) {
          throw const DocumentValidationException.type('HTML列表items必须是数组');
        }
        if (rawItems.length > maxRestrictedListItems) {
          throw const DocumentValidationException.range('HTML列表项数量超出限制');
        }
        final orderedValue = raw['ordered'] ?? false;
        if (orderedValue is! bool) {
          throw const DocumentValidationException.type('HTML列表ordered必须是布尔值');
        }
        blocks.add(
          HtmlListBlock(
            items: List.unmodifiable([
              for (final item in rawItems) _text(item, 'HTML列表项'),
            ]),
            ordered: orderedValue,
          ),
        );
      default:
        throw const DocumentValidationException.range('HTML内容块类型不受支持');
    }
  }
  return HtmlIr(title: title, blocks: List.unmodifiable(blocks));
}

MarkdownIr _validateMarkdown(Map<Object?, Object?> ir) {
  final raw = ir['text'];
  if (raw is! String) {
    throw const DocumentValidationException.type('Markdown原文必须是字符串');
  }
  if (raw.length > maxMarkdownCodeUnits) {
    throw const DocumentValidationException.range('Markdown原文内容过长');
  }
  if (_unsupportedXmlControls.hasMatch(raw)) {
    throw const DocumentValidationException.type('Markdown原文包含不支持的控制字符');
  }
  if (_hasIllFormedUtf16(raw)) {
    throw const DocumentValidationException.type('Markdown原文包含无效Unicode');
  }
  final encoded = utf8.encode(raw);
  if (encoded.length > maxMarkdownUtf8Bytes) {
    throw const DocumentValidationException.range('Markdown原文超过4MiB限制');
  }
  return MarkdownIr(text: raw);
}

/// True when [value] contains an unpaired UTF-16 surrogate. `utf8.encode`
/// would silently replace such code units with U+FFFD, so Markdown (which
/// promises byte-for-byte source preservation) rejects them explicitly.
bool _hasIllFormedUtf16(String value) {
  for (var i = 0; i < value.length; i++) {
    final unit = value.codeUnitAt(i);
    if (unit >= 0xD800 && unit <= 0xDBFF) {
      if (i + 1 >= value.length) return true;
      final next = value.codeUnitAt(i + 1);
      if (next < 0xDC00 || next > 0xDFFF) return true;
      i++;
    } else if (unit >= 0xDC00 && unit <= 0xDFFF) {
      return true;
    }
  }
  return false;
}
