/// Pure-Dart streaming byte writers for the five document formats.
///
/// Each function returns a synchronous lazy [Iterable] of byte chunks. The
/// chunks are exactly [chunkSize] bytes except for the final chunk, which may
/// be shorter; no empty chunks are emitted. chunkSize must be positive
/// ([DocumentWriteException] otherwise).
///
/// * DOCX / XLSX / PPTX are real, self-contained OOXML packages built with the
///   streaming ZIP writer in `zip_stream.dart` (raw DEFLATE, fixed timestamps,
///   stable entry order, UTF-8 names) and per-format XML. The output is
///   deterministic: the same IR and chunk size always produce the same bytes.
/// * HTML is a complete static document with a script-free Content-Security-
///   Policy; Markdown is the verbatim UTF-8 encoding of the IR text.
///
/// Writers are synchronous and do not import `dart:async`; cancellation is
/// handled by the caller between chunks (see `write.dart`). They deliberately
/// perform no IR validation beyond what is needed to emit well-formed output,
/// with one exception: XML 1.0-invalid characters (C0 controls other than
/// tab/LF/CR, U+FFFE/U+FFFF, unpaired surrogates) are rejected with
/// [DocumentWriteException] because a validator that mirrors the browser
/// reference may not have caught them. Errors are raised lazily while the
/// iterable is consumed, except for the chunk-size check.
library;

import 'errors.dart';
import 'ir.dart';
import 'writers/byte_utils.dart';
import 'writers/docx_writer.dart';
import 'writers/html_writer.dart';
import 'writers/markdown_writer.dart';
import 'writers/pptx_writer.dart';
import 'writers/xlsx_writer.dart';

// Excel hard limits enforced by the XLSX writer (rejection instead of
// truncation / invalid output). Re-exported so tests and callers can assert
// the exact boundaries.
export 'writers/xlsx_writer.dart'
    show kMaxExcelCellTextLength, kMaxExcelFormulaLength;

/// Streams a DOCX package for [ir] as UTF-8 bytes.
Iterable<List<int>> writeDocxBytes(
  DocxIr ir, {
  int chunkSize = kDefaultChunkSize,
}) {
  checkChunkSize(chunkSize);
  return writeDocxArchive(ir, chunkSize: chunkSize);
}

/// Streams an XLSX package for [ir] as UTF-8 bytes.
Iterable<List<int>> writeXlsxBytes(
  XlsxIr ir, {
  int chunkSize = kDefaultChunkSize,
}) {
  checkChunkSize(chunkSize);
  return writeXlsxArchive(ir, chunkSize: chunkSize);
}

/// Streams a PPTX package for [ir] as UTF-8 bytes.
Iterable<List<int>> writePptxBytes(
  PptxIr ir, {
  int chunkSize = kDefaultChunkSize,
}) {
  checkChunkSize(chunkSize);
  return writePptxArchive(ir, chunkSize: chunkSize);
}

/// Streams a complete static HTML document for [ir] as UTF-8 bytes.
Iterable<List<int>> writeHtmlBytes(
  HtmlIr ir, {
  int chunkSize = kDefaultChunkSize,
}) {
  checkChunkSize(chunkSize);
  return writeHtmlArchive(ir, chunkSize: chunkSize);
}

/// Streams the verbatim UTF-8 Markdown source for [ir].
Iterable<List<int>> writeMarkdownBytes(
  MarkdownIr ir, {
  int chunkSize = kDefaultChunkSize,
}) {
  checkChunkSize(chunkSize);
  return writeMarkdownArchive(ir, chunkSize: chunkSize);
}
