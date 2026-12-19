import 'dart:async';

import 'budget.dart';
import 'errors.dart';
import 'ir.dart';
import 'writers.dart';

/// Cooperative cancellation token for [writeDocument].
///
/// Calling [cancel] from any turn (for example a timer, a UI cancel button or
/// a stream listener after receiving a chunk) makes the generator throw
/// [DocumentCancelledException] at the next chunk boundary and stop early.
final class DocumentCancelToken {
  bool _cancelled = false;

  bool get isCancelled => _cancelled;

  void cancel() => _cancelled = true;

  void throwIfCancelled() {
    if (_cancelled) throw const DocumentCancelledException();
  }
}

/// Writes a validated document as a cancellable stream of byte chunks.
///
/// The same IR, chunk size and format always produce the same bytes. Without
/// [cancel], chunks are exactly [chunkSize] bytes except the last (which is
/// 1..[chunkSize]); when a token is supplied, generation uses smaller
/// cancellation slices (at most 512 bytes) so a cancelled token is observed
/// promptly after the first chunk even for highly compressible documents.
/// Chunk boundaries are not part of the format.
///
/// Cancelling [cancel] or leaving the `await for` loop stops generation; no
/// complete document is produced. A cancelled token surfaces
/// [DocumentCancelledException] at the next slice/chunk boundary.
///
/// Aggregate budgets ([DocumentBudgets]) are enforced in addition to the
/// per-field validation limits:
///
/// * total cells (XLSX) and total text (DOCX / HTML / PPTX / Markdown) are
///   checked before any byte is produced and reject with
///   [DocumentBudgetException];
/// * the output byte budget is checked before each chunk is yielded, so the
///   total bytes handed to the consumer never exceed `maxOutputBytes`;
/// * the write-time budget is measured while generating (time spent paused in
///   the consumer between chunks is not counted) and checked at every chunk
///   boundary. A generator blocked inside one compression step can only be
///   interrupted at the next boundary; pair the budget with [cancel] when
///   hard pre-emption is required.
///
/// On a budget exception no complete document is produced; callers must
/// discard any chunks already received (for example delete the partial file).
Stream<List<int>> writeDocument(
  DocumentIr ir, {
  DocumentCancelToken? cancel,
  int chunkSize = 65536,
  DocumentBudgets budgets = DocumentBudgets.defaults,
}) async* {
  if (chunkSize < 1) {
    throw const DocumentWriteException('chunkSize must be positive');
  }
  if (budgets.maxOutputBytes < 0) {
    throw const DocumentWriteException('maxOutputBytes must not be negative');
  }
  cancel?.throwIfCancelled();
  enforceDocumentBudgets(ir, budgets: budgets);

  final timeBudget = budgets.writeTimeBudget;
  final Stopwatch? stopwatch =
      timeBudget == null ? null : (Stopwatch()..start());

  void checkTime() {
    if (stopwatch == null || timeBudget == null) return;
    if (stopwatch.elapsed > timeBudget) {
      throw DocumentBudgetException(
        budget: DocumentBudgetKind.writeTime,
        limit: timeBudget.inMilliseconds,
        actual: stopwatch.elapsedMilliseconds,
      );
    }
  }

  const cancelSlice = 512;
  final effectiveChunkSize = cancel != null && chunkSize > cancelSlice
      ? cancelSlice
      : chunkSize;
  final Iterable<List<int>> chunks = switch (ir) {
    DocxIr() => writeDocxBytes(ir, chunkSize: effectiveChunkSize),
    XlsxIr() => writeXlsxBytes(ir, chunkSize: effectiveChunkSize),
    PptxIr() => writePptxBytes(ir, chunkSize: effectiveChunkSize),
    HtmlIr() => writeHtmlBytes(ir, chunkSize: effectiveChunkSize),
    MarkdownIr() => writeMarkdownBytes(ir, chunkSize: effectiveChunkSize),
  };
  var emitted = 0;
  for (final chunk in chunks) {
    cancel?.throwIfCancelled();
    checkTime();
    if (chunk.isEmpty) continue;
    final next = emitted + chunk.length;
    if (next > budgets.maxOutputBytes) {
      throw DocumentBudgetException(
        budget: DocumentBudgetKind.outputBytes,
        limit: budgets.maxOutputBytes,
        actual: next,
      );
    }
    emitted = next;
    if (stopwatch != null) {
      // Do not charge the consumer's time between chunks to the write budget.
      stopwatch.stop();
      yield chunk;
      stopwatch.start();
    } else {
      yield chunk;
    }
    cancel?.throwIfCancelled();
    checkTime();
  }
}
