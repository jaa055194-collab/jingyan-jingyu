import 'dart:convert';

import 'ir.dart';

/// Approximate output size for a validated document, used by previews and
/// budget checks before generating bytes.
///
/// [estimatedBytes] is a heuristic expected ZIP/text size. [upperBoundBytes]
/// is conservative: actual output for the built-in writers does not exceed it
/// (uncompressed content plus fixed package overhead). For Markdown both values
/// are exact UTF-8 byte lengths.
final class DocumentEstimate {
  const DocumentEstimate({
    required this.kind,
    required this.estimatedBytes,
    required this.upperBoundBytes,
    required this.exact,
  });

  final String kind;
  final int estimatedBytes;
  final int upperBoundBytes;
  final bool exact;

  @override
  String toString() =>
      'DocumentEstimate($kind, estimated=$estimatedBytes, '
      'upperBound=$upperBoundBytes, exact=$exact)';
}

int _utf8Bytes(String value) => utf8.encode(value).length;

int _c0(String value) => utf8.encode(value).length;

/// Escaped XML text is slightly larger than UTF-8; 6 bytes per code unit is a
/// safe upper bound for any character after escaping (`&amp;` etc.).
int _xmlUpperBytes(String value) => value.length * 6;

DocumentEstimate estimateDocument(DocumentIr ir) {
  switch (ir) {
    case MarkdownIr():
      final bytes = _utf8Bytes(ir.text);
      return DocumentEstimate(
        kind: ir.kind,
        estimatedBytes: bytes,
        upperBoundBytes: bytes,
        exact: true,
      );
    case HtmlIr():
      final bytes = _utf8Bytes(ir.title);
      var contentBytes = 0;
      var markupBytes = 1720; // head/CSS/body scaffold
      for (final block in ir.blocks) {
        switch (block) {
          case HtmlHeadingBlock(:final text, :final level):
            markupBytes += 12 + level;
            contentBytes += _utf8Bytes(text);
          case HtmlParagraphBlock(:final text):
            markupBytes += 8;
            contentBytes += _utf8Bytes(text);
          case HtmlListBlock(:final items):
            markupBytes += 10 + items.length * 10;
            for (final item in items) {
              contentBytes += _utf8Bytes(item);
            }
        }
      }
      // The title appears in <title> and the document header; escaped text
      // can expand up to 5x UTF-8 bytes (for & < > and CR).
      final estimated = markupBytes + bytes * 2 + contentBytes;
      final upperBound = 1720 +
          bytes * 5 * 2 +
          _htmlContentUpper(ir.blocks);
      return DocumentEstimate(
        kind: ir.kind,
        estimatedBytes: estimated,
        upperBoundBytes: upperBound,
        exact: false,
      );
    case DocxIr():
      final content = _utf8Bytes(ir.title) +
          ir.paragraphs.fold<int>(
            0,
            (sum, paragraph) => sum + _c0(paragraph.text),
          );
      final entries = ir.paragraphs.length + 1;
      // Fixed parts (content types, rels, styles, numbering, properties,
      // document wrapper, ZIP headers + central directory) are ~6 KiB for a
      // small document and grow slightly with paragraph tags.
      const fixedOverhead = 6144;
      final estimated = (fixedOverhead * 0.55).ceil() +
          (entries * 70) +
          (content * 0.45).ceil() +
          400;
      return DocumentEstimate(
        kind: ir.kind,
        estimatedBytes: estimated,
        upperBoundBytes:
            fixedOverhead + entries * 700 + _xmlUpperBytes(ir.title) +
                ir.paragraphs.fold<int>(
                  0,
                  (sum, p) => sum + _xmlUpperBytes(p.text),
                ),
        exact: false,
      );
    case XlsxIr():
      var textBytes = 0;
      var cells = 0;
      var nonEmpty = 0;
      var formulaBytes = 0;
      for (final sheet in ir.sheets) {
        textBytes += _utf8Bytes(sheet.name);
        for (final row in sheet.rows) {
          cells += row.length;
          for (final cell in row) {
            switch (cell) {
              case XlsxEmptyCell():
                break;
              case XlsxTextCell(:final value):
                nonEmpty++;
                textBytes += _c0(value);
              case XlsxNumberCell():
                nonEmpty++;
                textBytes += 20;
              case XlsxFormulaCell(:final formula):
                nonEmpty++;
                formulaBytes += _c0(formula);
            }
          }
        }
      }
      const fixedOverhead = 4096;
      final sheetOverhead = 1024 * ir.sheets.length;
      // Inline string cell markup is about 60 bytes per text cell.
      final uncompressed = fixedOverhead +
          sheetOverhead +
          nonEmpty * 80 +
          textBytes * 2 +
          formulaBytes * 2 +
          cells * 12;
      final estimated = (fixedOverhead * 0.45).ceil() +
          (sheetOverhead * 0.3).ceil() +
          (nonEmpty * 28) +
          (textBytes * 0.45).ceil() +
          (formulaBytes * 0.45).ceil() +
          300;
      return DocumentEstimate(
        kind: ir.kind,
        estimatedBytes: estimated,
        upperBoundBytes: uncompressed,
        exact: false,
      );
    case PptxIr():
      var textBytes = 0;
      var bullets = 0;
      for (final slide in ir.slides) {
        textBytes += _utf8Bytes(slide.title);
        for (final bullet in slide.bullets) {
          bullets++;
          textBytes += _c0(bullet);
        }
      }
      const fixedOverhead = 12288;
      final slideOverhead = 1400 * ir.slides.length;
      final uncompressed = fixedOverhead +
          slideOverhead +
          bullets * 200 +
          textBytes * 2 +
          4096;
      final estimated = (fixedOverhead * 0.5).ceil() +
          (slideOverhead * 0.3).ceil() +
          bullets * 70 +
          (textBytes * 0.45).ceil() +
          500;
      return DocumentEstimate(
        kind: ir.kind,
        estimatedBytes: estimated,
        upperBoundBytes: uncompressed +
            ir.slides.fold<int>(
              0,
              (sum, slide) =>
                  sum +
                  _xmlUpperBytes(slide.title) +
                  slide.bullets.fold<int>(
                    0,
                    (inner, bullet) => inner + _xmlUpperBytes(bullet),
                  ),
            ),
        exact: false,
      );
  }
}

int _htmlContentUpper(List<HtmlBlock> blocks) {
  var bound = 0;
  for (final block in blocks) {
    switch (block) {
      case HtmlHeadingBlock(:final text, :final level):
        bound += 20 + level + _utf8Bytes(text) * 5;
      case HtmlParagraphBlock(:final text):
        bound += 16 + _utf8Bytes(text) * 5;
      case HtmlListBlock(:final items):
        bound += 20 + items.length * 20;
        for (final item in items) {
          bound += _utf8Bytes(item) * 5;
        }
    }
  }
  return bound;
}
