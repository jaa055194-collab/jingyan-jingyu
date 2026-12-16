import 'dart:async';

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
Stream<List<int>> writeDocument(
  DocumentIr ir, {
  DocumentCancelToken? cancel,
  int chunkSize = 65536,
}) async* {
  if (chunkSize < 1) {
    throw const DocumentWriteException('chunkSize must be positive');
  }
  cancel?.throwIfCancelled();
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
  for (final chunk in chunks) {
    cancel?.throwIfCancelled();
    if (chunk.isEmpty) continue;
    yield chunk;
    cancel?.throwIfCancelled();
  }
}
