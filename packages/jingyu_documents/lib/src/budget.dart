/// Aggregate generation budgets for the five document formats.
///
/// Per-structure limits (2,000 DOCX paragraphs, 16 XLSX sheets, 5,000 rows,
/// 256 columns, 100 PPTX slides, 50 bullets per slide, 50,000 code units per
/// text field) are enforced by `validateDocumentIr`. This library adds the
/// cross-cutting limits agreed in the D0 decision record (§4):
///
/// * XLSX total cells (including empty cells covered by rows) ≤ 100,000;
/// * total text ≤ 2,000,000 UTF-16 code units for DOCX / HTML / PPTX /
///   Markdown (Markdown already has its own 2,000,000 code unit / 4 MiB
///   validation limits; XLSX is governed by total cells, the per-cell Excel
///   limits and the output byte budget);
/// * output bytes ≤ 16 MiB, enforced on the actual streamed output;
/// * write time budget (default 5 s, soft target measured on the working
///   machine: AOT ≤ 2 s, VM ≤ 5 s for the maximum inputs).
///
/// Unpacked-size limits for reading untrusted packages (64 MiB total, 16 MiB
/// per entry) are declared here as shared constants; the safe reader enforces
/// them when it is available.
library;

import 'ir.dart';

/// Maximum total number of XLSX cells (`sum of row lengths` over all sheets).
const int kMaxDocumentCells = 100000;

/// Maximum total text in UTF-16 code units for DOCX / HTML / PPTX / Markdown.
const int kMaxDocumentTextCodeUnits = 2000000;

/// Maximum generated output size per document, in bytes.
const int kMaxDocumentOutputBytes = 16 * 1024 * 1024;

/// Maximum total unpacked size of an untrusted package, in bytes.
const int kMaxDocumentUnpackedBytes = 64 * 1024 * 1024;

/// Maximum unpacked size of a single package entry, in bytes.
const int kMaxDocumentEntryBytes = 16 * 1024 * 1024;

/// Default wall-clock write budget. The D0 measurements put the largest
/// supported inputs far below this (AOT ≤ 0.7 s, VM ≤ 0.95 s on the working
/// machine); callers on slower devices can pass a larger [DocumentBudgets].
const Duration kDefaultWriteTimeBudget = Duration(seconds: 5);

/// Which aggregate budget was exceeded.
enum DocumentBudgetKind {
  totalCells,
  totalTextCodeUnits,
  outputBytes,
  writeTime,
}

/// Thrown when a validated document exceeds an aggregate budget.
///
/// For byte and time budgets the limit is checked while the stream is
/// generated; no complete document is produced and the caller must discard
/// any chunks already received.
class DocumentBudgetException implements Exception {
  const DocumentBudgetException({
    required this.budget,
    required this.limit,
    this.actual,
    this.detail,
  });

  final DocumentBudgetKind budget;

  /// Limit in the budget's unit (cells, code units, bytes or milliseconds).
  final int limit;

  /// Observed value when it is known at the time of rejection.
  final int? actual;

  final String? detail;

  String get message {
    final unit = switch (budget) {
      DocumentBudgetKind.totalCells => 'cells',
      DocumentBudgetKind.totalTextCodeUnits => 'UTF-16 code units',
      DocumentBudgetKind.outputBytes => 'bytes',
      DocumentBudgetKind.writeTime => 'ms',
    };
    final observed = actual == null ? '' : ' (actual $actual $unit)';
    final extra = detail == null ? '' : ': $detail';
    return 'document exceeded ${budget.name} budget of $limit $unit$observed$extra';
  }

  @override
  String toString() => 'DocumentBudgetException: $message';
}

/// Configurable aggregate budgets for `writeDocument` / `enforceDocumentBudgets`.
class DocumentBudgets {
  const DocumentBudgets({
    this.maxTotalCells = kMaxDocumentCells,
    this.maxTotalTextCodeUnits = kMaxDocumentTextCodeUnits,
    this.maxOutputBytes = kMaxDocumentOutputBytes,
    this.writeTimeBudget = kDefaultWriteTimeBudget,
  });

  /// The D1 defaults.
  static const DocumentBudgets defaults = DocumentBudgets();

  /// Disables the wall-clock budget while keeping the structural budgets.
  const DocumentBudgets.withoutTimeLimit({
    this.maxTotalCells = kMaxDocumentCells,
    this.maxTotalTextCodeUnits = kMaxDocumentTextCodeUnits,
    this.maxOutputBytes = kMaxDocumentOutputBytes,
  }) : writeTimeBudget = null;

  final int maxTotalCells;
  final int maxTotalTextCodeUnits;
  final int maxOutputBytes;

  /// `null` disables the time check.
  final Duration? writeTimeBudget;
}

/// Measured document size against the aggregate budgets.
class DocumentUsage {
  const DocumentUsage({
    required this.totalCells,
    required this.totalTextCodeUnits,
  });

  /// Total cells over all XLSX sheets; zero for the other formats.
  final int totalCells;

  /// Total text in UTF-16 code units: title + paragraphs / blocks / slides /
  /// sheet names and cell payloads / Markdown source.
  final int totalTextCodeUnits;
}

/// Measures [ir] against the aggregate budgets without generating bytes.
///
/// The result is cheap (linear in the IR, no encoding) and can be used to
/// pre-flight a request before calling [writeDocument].
DocumentUsage measureDocumentUsage(DocumentIr ir) {
  switch (ir) {
    case MarkdownIr():
      return DocumentUsage(totalCells: 0, totalTextCodeUnits: ir.text.length);
    case HtmlIr():
      var total = ir.title.length;
      for (final block in ir.blocks) {
        switch (block) {
          case HtmlHeadingBlock(:final text):
            total += text.length;
          case HtmlParagraphBlock(:final text):
            total += text.length;
          case HtmlListBlock(:final items):
            for (final item in items) {
              total += item.length;
            }
        }
      }
      return DocumentUsage(totalCells: 0, totalTextCodeUnits: total);
    case DocxIr():
      var total = ir.title.length;
      for (final paragraph in ir.paragraphs) {
        total += paragraph.text.length;
      }
      return DocumentUsage(totalCells: 0, totalTextCodeUnits: total);
    case PptxIr():
      var total = 0;
      for (final slide in ir.slides) {
        total += slide.title.length;
        for (final bullet in slide.bullets) {
          total += bullet.length;
        }
      }
      return DocumentUsage(totalCells: 0, totalTextCodeUnits: total);
    case XlsxIr():
      var cells = 0;
      var total = 0;
      for (final sheet in ir.sheets) {
        total += sheet.name.length;
        for (final row in sheet.rows) {
          cells += row.length;
          for (final cell in row) {
            switch (cell) {
              case XlsxEmptyCell():
                break;
              case XlsxTextCell(:final value):
                total += value.length;
              case XlsxNumberCell():
                // Numbers are encoded as short ASCII; count a fixed allowance
                // so that text usage stays meaningful for diagnostics.
                total += 20;
              case XlsxFormulaCell(:final formula):
                total += formula.length;
            }
          }
        }
      }
      return DocumentUsage(totalCells: cells, totalTextCodeUnits: total);
  }
}

/// Checks [ir] against the aggregate cell / text budgets.
///
/// Throws [DocumentBudgetException] for the first exceeded budget. The output
/// byte and write-time budgets are enforced while streaming in
/// `writeDocument`, because they depend on the generated bytes.
void enforceDocumentBudgets(
  DocumentIr ir, {
  DocumentBudgets budgets = DocumentBudgets.defaults,
}) {
  final usage = measureDocumentUsage(ir);
  if (ir is XlsxIr && usage.totalCells > budgets.maxTotalCells) {
    throw DocumentBudgetException(
      budget: DocumentBudgetKind.totalCells,
      limit: budgets.maxTotalCells,
      actual: usage.totalCells,
    );
  }
  if (ir is! XlsxIr &&
      usage.totalTextCodeUnits > budgets.maxTotalTextCodeUnits) {
    throw DocumentBudgetException(
      budget: DocumentBudgetKind.totalTextCodeUnits,
      limit: budgets.maxTotalTextCodeUnits,
      actual: usage.totalTextCodeUnits,
    );
  }
}
