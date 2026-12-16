/// Versioned intermediate representation (IR) for the five document formats.
///
/// DOCX, XLSX and PPTX keep the exact `schemaVersion: 1` / `kind` shape of the
/// Work Modes browser reference (`docs/plugins/samples/work-modes/src/engine.js`).
/// HTML and Markdown are declared separately by this package: HTML uses a
/// restricted block structure (never raw HTML), Markdown carries source text.
library;

/// Text limits shared with the Work Modes reference.
const int maxDocumentText = 50000;
const int maxDocxParagraphs = 2000;
const int maxXlsxSheets = 16;
const int maxXlsxRows = 5000;
const int maxXlsxColumns = 256;
const int maxXlsxSheetName = 31;
const int maxPptxSlides = 100;
const int maxPptxBullets = 50;

/// Separate limits for the two newly declared formats.
const int maxRestrictedBlocks = 2000;
const int maxRestrictedListItems = 2000;
const int maxMarkdownCodeUnits = 2000000;
const int maxMarkdownUtf8Bytes = 4 * 1024 * 1024;

/// Base type for every validated document IR value.
sealed class DocumentIr {
  const DocumentIr();

  int get schemaVersion;
  String get kind;

  /// JSON-compatible view. The returned maps and lists are fresh copies.
  Map<String, Object?> toJson();
}

// ---------------------------------------------------------------------------
// DOCX
// ---------------------------------------------------------------------------

final class DocxParagraph {
  const DocxParagraph({required this.text, this.style = 'body'});

  final String text;

  /// One of `body`, `heading1`, `bullet`.
  final String style;

  Map<String, Object?> toJson() => {'text': text, 'style': style};
}

final class DocxIr extends DocumentIr {
  const DocxIr({
    required this.title,
    required this.paragraphs,
    this.schemaVersion = 1,
  });

  @override
  final int schemaVersion;

  @override
  String get kind => 'docx';

  final String title;
  final List<DocxParagraph> paragraphs;

  @override
  Map<String, Object?> toJson() => {
        'schemaVersion': schemaVersion,
        'kind': kind,
        'title': title,
        'paragraphs': [for (final paragraph in paragraphs) paragraph.toJson()],
      };
}

// ---------------------------------------------------------------------------
// XLSX
// ---------------------------------------------------------------------------

sealed class XlsxCell {
  const XlsxCell();
}

final class XlsxEmptyCell extends XlsxCell {
  const XlsxEmptyCell();

  @override
  bool operator ==(Object other) => other is XlsxEmptyCell;

  @override
  int get hashCode => 0;

  @override
  String toString() => "''";
}

final class XlsxTextCell extends XlsxCell {
  const XlsxTextCell(this.value);

  final String value;

  @override
  bool operator ==(Object other) => other is XlsxTextCell && other.value == value;

  @override
  int get hashCode => value.hashCode;

  @override
  String toString() => 'XlsxTextCell(${value.length} code units)';
}

final class XlsxNumberCell extends XlsxCell {
  const XlsxNumberCell(this.value);

  final num value;

  @override
  bool operator ==(Object other) => other is XlsxNumberCell && other.value == value;

  @override
  int get hashCode => value.hashCode;

  @override
  String toString() => 'XlsxNumberCell($value)';
}

final class XlsxFormulaCell extends XlsxCell {
  const XlsxFormulaCell(this.formula);

  /// Formula expression without a leading `=`, stored without a cached value.
  final String formula;

  @override
  bool operator ==(Object other) =>
      other is XlsxFormulaCell && other.formula == formula;

  @override
  int get hashCode => formula.hashCode;

  @override
  String toString() => 'XlsxFormulaCell($formula)';
}

final class XlsxSheet {
  const XlsxSheet({required this.name, required this.rows});

  final String name;

  /// Rows of cells. An empty cell is represented by [XlsxEmptyCell]; the
  /// reference's `null`, `undefined` and `''` all normalize to this value.
  final List<List<XlsxCell>> rows;

  Map<String, Object?> toJson() => {
        'name': name,
        'rows': [
          for (final row in rows)
            [
              for (final cell in row)
                switch (cell) {
                  XlsxEmptyCell() => '',
                  XlsxTextCell(:final value) => value,
                  XlsxNumberCell(:final value) => value,
                  XlsxFormulaCell(:final formula) => {'formula': formula},
                },
            ],
        ],
      };
}

final class XlsxIr extends DocumentIr {
  const XlsxIr({
    required this.sheets,
    this.schemaVersion = 1,
  });

  @override
  final int schemaVersion;

  @override
  String get kind => 'xlsx';

  final List<XlsxSheet> sheets;

  @override
  Map<String, Object?> toJson() => {
        'schemaVersion': schemaVersion,
        'kind': kind,
        'sheets': [for (final sheet in sheets) sheet.toJson()],
      };
}

// ---------------------------------------------------------------------------
// PPTX
// ---------------------------------------------------------------------------

final class PptxSlide {
  const PptxSlide({required this.title, required this.bullets});

  final String title;
  final List<String> bullets;

  Map<String, Object?> toJson() => {'title': title, 'bullets': [...bullets]};
}

final class PptxIr extends DocumentIr {
  const PptxIr({
    required this.slides,
    this.schemaVersion = 1,
  });

  @override
  final int schemaVersion;

  @override
  String get kind => 'pptx';

  final List<PptxSlide> slides;

  @override
  Map<String, Object?> toJson() => {
        'schemaVersion': schemaVersion,
        'kind': kind,
        'slides': [for (final slide in slides) slide.toJson()],
      };
}

// ---------------------------------------------------------------------------
// HTML (restricted block structure; never raw HTML)
// ---------------------------------------------------------------------------

sealed class HtmlBlock {
  const HtmlBlock();

  Map<String, Object?> toJson();
}

final class HtmlHeadingBlock extends HtmlBlock {
  const HtmlHeadingBlock({required this.text, this.level = 1});

  final String text;

  /// Heading level 1..6.
  final int level;

  @override
  Map<String, Object?> toJson() => {'type': 'heading', 'text': text, 'level': level};
}

final class HtmlParagraphBlock extends HtmlBlock {
  const HtmlParagraphBlock({required this.text});

  final String text;

  @override
  Map<String, Object?> toJson() => {'type': 'paragraph', 'text': text};
}

final class HtmlListBlock extends HtmlBlock {
  const HtmlListBlock({required this.items, this.ordered = false});

  final List<String> items;
  final bool ordered;

  @override
  Map<String, Object?> toJson() => {
        'type': 'list',
        'ordered': ordered,
        'items': [...items],
      };
}

final class HtmlIr extends DocumentIr {
  const HtmlIr({
    required this.title,
    required this.blocks,
    this.schemaVersion = 1,
  });

  @override
  final int schemaVersion;

  @override
  String get kind => 'html';

  final String title;
  final List<HtmlBlock> blocks;

  @override
  Map<String, Object?> toJson() => {
        'schemaVersion': schemaVersion,
        'kind': kind,
        'title': title,
        'blocks': [for (final block in blocks) block.toJson()],
      };
}

// ---------------------------------------------------------------------------
// Markdown (source text, UTF-8, preserved verbatim)
// ---------------------------------------------------------------------------

final class MarkdownIr extends DocumentIr {
  const MarkdownIr({required this.text, this.schemaVersion = 1});

  @override
  final int schemaVersion;

  @override
  String get kind => 'markdown';

  /// Original Markdown source. Preserved byte-for-byte after UTF-8 encoding.
  final String text;

  @override
  Map<String, Object?> toJson() => {
        'schemaVersion': schemaVersion,
        'kind': kind,
        'text': text,
      };
}
