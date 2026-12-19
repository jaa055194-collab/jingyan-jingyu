/// 鲸言鲸语共享文档引擎（D0 样件）。
///
/// Public surface has four responsibilities only:
/// - [validateDocumentIr] — structural validation and normalization (5 formats)
/// - [estimateDocument] — approximate size and conservative upper bound
/// - [writeDocument] — cancellable stream of output bytes (5 formats)
/// - [buildPreviewModel] — bounded plain-text preview model from the same IR
library;

export 'src/budget.dart'
    show
        DocumentBudgetException,
        DocumentBudgetKind,
        DocumentBudgets,
        DocumentUsage,
        enforceDocumentBudgets,
        kDefaultWriteTimeBudget,
        kMaxDocumentCells,
        kMaxDocumentEntryBytes,
        kMaxDocumentOutputBytes,
        kMaxDocumentTextCodeUnits,
        kMaxDocumentUnpackedBytes,
        measureDocumentUsage;
export 'src/errors.dart'
    show
        DocumentCancelledException,
        DocumentErrorCategory,
        DocumentValidationException,
        DocumentWriteException;
export 'src/estimate.dart' show DocumentEstimate, estimateDocument;
export 'src/ir.dart';
export 'src/preview.dart' show buildPreviewModel;
export 'src/validation.dart' show validateDocumentIr;
export 'src/write.dart' show DocumentCancelToken, writeDocument;
// R3/D1 read side: safe bytes → IR readers. See docs/r3/d1/reader.md.
export 'src/read.dart'
    show
        DocumentReadCategory,
        DocumentReadException,
        DocumentReadFormat,
        DocumentReadLimits,
        readDocx,
        readDocument,
        readHtml,
        readMarkdown,
        readPptx,
        readXlsx;
