/// Safe, bounded readers that turn the five document formats back into a
/// validated [DocumentIr].
///
/// `readDocument` accepts untrusted bytes for DOCX / XLSX / PPTX (OOXML), the
/// restricted static HTML subset and Markdown. It returns the same strongly
/// typed IR that [validateDocumentIr] produces, so [buildPreviewModel] and
/// [writeDocument] can be used directly on the result.
///
/// Every failure is reported as a [DocumentReadException] carrying one of the
/// [DocumentReadCategory] values; raw `FormatException`, `RangeError` or
/// `ZLibException` never escape this library. Reading is synchronous and
/// bounded by [DocumentReadLimits] (input bytes, ZIP metadata, decompression
/// size and ratio, cell count, XML node count/depth and a soft time budget).
///
/// See `docs/r3/d1/reader.md` for the threat model, the per-category rejection
/// points, the XLSX semantics decisions (G-14/G-15/G-16) and the ZIP reader
/// decisions (G-19).
library;

import 'dart:convert';
import 'dart:io' show ZLibDecoder;
import 'dart:typed_data';

import 'errors.dart';
import 'ir.dart';
import 'validation.dart';

part 'read/zip_reader.dart';
part 'read/xml_reader.dart';
part 'read/ooxml.dart';
part 'read/docx_reader.dart';
part 'read/xlsx_reader.dart';
part 'read/pptx_reader.dart';
part 'read/html_reader.dart';
part 'read/markdown_reader.dart';

/// Why a byte payload was rejected by [readDocument].
///
/// * [zip] — ZIP structure, unsafe/duplicate entry names, encryption, ZIP64,
///   unsupported compression method, CRC or size mismatch, missing EOCD.
/// * [xml] — malformed XML/HTML, invalid UTF-8, bad character/entity syntax,
///   malformed numeric values, missing required parts or broken relationships.
/// * [macro] — VBA/ActiveX parts, macro-enabled content types, macro-enabled
///   package extensions.
/// * [external] — external relationships, external links, OLE/embedded
///   objects, external connections, DOCX fields invoking external content,
///   external URLs/resources in HTML.
/// * [xxe] — any DTD/DOCTYPE/ENTITY/ELEMENT/ATTLIST/NOTATION marker or any
///   undeclared entity reference.
/// * [budget] — input bytes, ZIP entry count, per-entry/total declared or
///   actual uncompressed size, compression ratio, cell count, XML node/depth,
///   IR text/size limits and the soft time budget.
/// * [formula] — formula-level rejections: external workbook references,
///   UNC/URLs, DDE/WEBSERVICE/RTD/CALL/... external calls, shared/array/data
///   table formulas, empty formulas.
/// * [unsupported] — well-formed content outside the supported subset: error
///   (`t="e"` without a formula), boolean, ISO-date and unknown cell types,
///   DOCX tables/headings 2+, PPTX tables/charts/SmartArt, HTML elements or
///   attributes outside the restricted subset, Markdown control characters.
enum DocumentReadCategory {
  zip,
  xml,
  macro,
  external,
  xxe,
  budget,
  formula,
  unsupported,
}

/// The single exception type thrown by [readDocument] and the per-format
/// helpers.
final class DocumentReadException implements Exception {
  const DocumentReadException(this.category, this.message);

  final DocumentReadCategory category;
  final String message;

  @override
  String toString() => 'DocumentReadException(${category.name}): $message';
}

/// The five formats accepted by [readDocument].
enum DocumentReadFormat { docx, xlsx, pptx, html, markdown }

/// Budgets and safety limits applied while reading untrusted bytes.
///
/// All defaults are the D1 read-side values from `docs/r3/d1/reader.md`.
/// Negative values are rejected as a [DocumentReadCategory.budget] error; a
/// zero value is a valid strict budget (for example `timeBudget:
/// Duration.zero` makes the first checkpoint fail).
final class DocumentReadLimits {
  const DocumentReadLimits({
    this.maxInputBytes = 16 * 1024 * 1024,
    this.maxEntries = 512,
    this.maxEntryUncompressedBytes = 16 * 1024 * 1024,
    this.maxTotalUncompressedBytes = 64 * 1024 * 1024,
    this.maxCompressionRatio = 100,
    this.minCompressionRatioTotalBytes = 4 * 1024 * 1024,
    this.maxCells = 100000,
    this.maxXmlNodes = 500000,
    this.maxXmlDepth = 64,
    this.timeBudget = const Duration(seconds: 5),
  });

  /// Maximum input byte length (default 16 MiB, strictly `>` rejects).
  final int maxInputBytes;

  /// Maximum number of ZIP entries, directory entries included (default 512).
  final int maxEntries;

  /// Maximum declared or actual uncompressed size of one ZIP entry
  /// (default 16 MiB).
  final int maxEntryUncompressedBytes;

  /// Maximum sum of declared uncompressed sizes (default 64 MiB).
  final int maxTotalUncompressedBytes;

  /// Maximum `totalUncompressed / inputBytes` ratio (default 100).
  ///
  /// The ratio guard only applies once the declared total exceeds
  /// [minCompressionRatioTotalBytes], so a small, legitimate, highly
  /// repetitive document is not mistaken for a zip bomb; the absolute
  /// per-entry and total limits always apply.
  final int maxCompressionRatio;

  /// Minimum declared total uncompressed size before [maxCompressionRatio] is
  /// enforced (default 4 MiB).
  final int minCompressionRatioTotalBytes;

  /// Maximum number of XLSX grid cells (including empty filler cells) read
  /// across the whole workbook (default 100,000).
  final int maxCells;

  /// Maximum XML/HTML nodes (elements plus text runs) in one parsed part
  /// (default 500,000).
  final int maxXmlNodes;

  /// Maximum element nesting depth in one parsed part (default 64).
  final int maxXmlDepth;

  /// Soft time target for one read call (default 5 s on the Dart VM).
  ///
  /// Checked at the read entry and at ZIP/XML/HTML/cell checkpoints. It is a
  /// cooperative budget, not a hard real-time preemption: a single native
  /// inflate step may finish after the deadline before the next checkpoint
  /// throws [DocumentReadCategory.budget]. `Duration.zero` fails immediately.
  final Duration timeBudget;
}

/// Reads [bytes] as [format] and returns the validated IR.
///
/// When [format] is omitted it is sniffed: a ZIP container is opened as OOXML
/// and its main part selects DOCX/XLSX/PPTX; text that starts with
/// `<!doctype html` or `<html` (after whitespace) is HTML; every other text
/// input is Markdown. Empty input cannot be sniffed (pass `format:
/// DocumentReadFormat.markdown` for an empty Markdown document).
///
/// Throws [DocumentReadException] for every rejection; no other exception
/// type escapes.
DocumentIr readDocument(
  List<int> bytes, {
  DocumentReadFormat? format,
  DocumentReadLimits limits = const DocumentReadLimits(),
}) {
  final context = _ReadContext(limits);
  try {
    context.validateLimits();
    context.checkTime();
    final data = _toBytes(bytes, context);
    if (format == DocumentReadFormat.markdown) return _readMarkdown(data, context);
    if (format == DocumentReadFormat.html) return _readHtml(data, context);
    if (format == null) {
      if (data.isEmpty) {
        throw const DocumentReadException(
          DocumentReadCategory.unsupported,
          '空输入无法自动识别格式；空Markdown请显式指定 format: DocumentReadFormat.markdown',
        );
      }
      if (_looksLikeZip(data)) return _readOoxml(data, context, null);
      final sniffed = _sniffTextFormat(data);
      return sniffed == DocumentReadFormat.html
          ? _readHtml(data, context)
          : _readMarkdown(data, context);
    }
    if (data.isEmpty) {
      throw const DocumentReadException(
        DocumentReadCategory.zip,
        '字节为空，不是有效的ZIP/OOXML包',
      );
    }
    switch (format) {
      case DocumentReadFormat.docx:
      case DocumentReadFormat.xlsx:
      case DocumentReadFormat.pptx:
        return _readOoxml(data, context, format);
      case DocumentReadFormat.html:
        return _readHtml(data, context);
      case DocumentReadFormat.markdown:
        return _readMarkdown(data, context);
    }
  } on DocumentReadException {
    rethrow;
  } catch (error) {
    // Defence in depth: the contract is that callers only ever see a
    // DocumentReadException, never FormatException/RangeError/StateError.
    throw DocumentReadException(
      DocumentReadCategory.unsupported,
      '读取失败（受控兜底：${error.runtimeType}）',
    );
  }
}

/// Convenience wrapper around [readDocument] for DOCX bytes.
DocxIr readDocx(
  List<int> bytes, {
  DocumentReadLimits limits = const DocumentReadLimits(),
}) =>
    readDocument(bytes, format: DocumentReadFormat.docx, limits: limits)
        as DocxIr;

/// Convenience wrapper around [readDocument] for XLSX bytes.
XlsxIr readXlsx(
  List<int> bytes, {
  DocumentReadLimits limits = const DocumentReadLimits(),
}) =>
    readDocument(bytes, format: DocumentReadFormat.xlsx, limits: limits)
        as XlsxIr;

/// Convenience wrapper around [readDocument] for PPTX bytes.
PptxIr readPptx(
  List<int> bytes, {
  DocumentReadLimits limits = const DocumentReadLimits(),
}) =>
    readDocument(bytes, format: DocumentReadFormat.pptx, limits: limits)
        as PptxIr;

/// Convenience wrapper around [readDocument] for restricted static HTML bytes.
HtmlIr readHtml(
  List<int> bytes, {
  DocumentReadLimits limits = const DocumentReadLimits(),
}) =>
    readDocument(bytes, format: DocumentReadFormat.html, limits: limits)
        as HtmlIr;

/// Convenience wrapper around [readDocument] for Markdown bytes.
MarkdownIr readMarkdown(
  List<int> bytes, {
  DocumentReadLimits limits = const DocumentReadLimits(),
}) =>
    readDocument(bytes, format: DocumentReadFormat.markdown, limits: limits)
        as MarkdownIr;

// ---------------------------------------------------------------------------
// Shared read context and small helpers
// ---------------------------------------------------------------------------

/// JS `trim()` whitespace: U+FEFF counts as blank, U+0085 does not.
final RegExp _readJsBlank = RegExp(
  r'^[\u0009-\u000D\u0020\u00A0\u1680\u2000-\u200A\u2028\u2029\u202F\u205F\u3000\uFEFF]*$',
);

final class _ReadContext {
  _ReadContext(this.limits) : _watch = Stopwatch()..start();

  final DocumentReadLimits limits;
  final Stopwatch _watch;

  void validateLimits() {
    final invalid = limits.maxInputBytes < 0 ||
        limits.maxEntries < 0 ||
        limits.maxEntryUncompressedBytes < 0 ||
        limits.maxTotalUncompressedBytes < 0 ||
        limits.maxCompressionRatio < 0 ||
        limits.minCompressionRatioTotalBytes < 0 ||
        limits.maxCells < 0 ||
        limits.maxXmlNodes < 0 ||
        limits.maxXmlDepth < 0 ||
        limits.timeBudget.isNegative;
    if (invalid) {
      throw const DocumentReadException(
        DocumentReadCategory.budget,
        '读取预算配置无效：预算与上限不能为负数',
      );
    }
  }

  void checkTime() {
    if (_watch.elapsed > limits.timeBudget) {
      throw DocumentReadException(
        DocumentReadCategory.budget,
        '读取超出时间预算（${limits.timeBudget.inMicroseconds} µs）',
      );
    }
  }
}

Uint8List _toBytes(List<int> bytes, _ReadContext context) {
  if (bytes.length > context.limits.maxInputBytes) {
    throw DocumentReadException(
      DocumentReadCategory.budget,
      '输入字节 ${bytes.length} 超出上限 ${context.limits.maxInputBytes}',
    );
  }
  if (bytes is Uint8List) return bytes;
  final copy = Uint8List(bytes.length);
  for (var i = 0; i < bytes.length; i++) {
    final value = bytes[i];
    if (value < 0 || value > 255) {
      throw const DocumentReadException(
        DocumentReadCategory.unsupported,
        '输入字节列表包含0..255之外的值',
      );
    }
    copy[i] = value;
  }
  return copy;
}

bool _looksLikeZip(Uint8List data) {
  if (data.length < 4) return false;
  if (data[0] != 0x50 || data[1] != 0x4B) return false;
  final third = data[2];
  final fourth = data[3];
  final local = third == 0x03 && fourth == 0x04;
  final empty = third == 0x05 && fourth == 0x06;
  final spanned = third == 0x07 && fourth == 0x08;
  return local || empty || spanned;
}

/// Sniffs HTML vs Markdown for explicit-format-free calls.
DocumentReadFormat _sniffTextFormat(Uint8List data) {
  final String text;
  try {
    text = utf8.decode(_stripUtf8Bom(data));
  } catch (_) {
    throw const DocumentReadException(
      DocumentReadCategory.xml,
      '文本输入不是有效的UTF-8',
    );
  }
  final trimmed = text.replaceFirst(RegExp(r'^\s+'), '').toLowerCase();
  if (trimmed.startsWith('<!doctype html') || trimmed.startsWith('<html')) {
    return DocumentReadFormat.html;
  }
  return DocumentReadFormat.markdown;
}

Uint8List _stripUtf8Bom(Uint8List data) {
  if (data.length >= 3 &&
      data[0] == 0xEF &&
      data[1] == 0xBB &&
      data[2] == 0xBF) {
    return Uint8List.sublistView(data, 3);
  }
  return data;
}

bool _isUtf16Bom(Uint8List data) =>
    data.length >= 2 &&
    ((data[0] == 0xFF && data[1] == 0xFE) ||
        (data[0] == 0xFE && data[1] == 0xFF));

/// Decodes UTF-8 strictly. XML/HTML callers strip a leading UTF-8 BOM;
/// Markdown callers pass [preserveBom] so the source bytes round-trip.
String _decodeUtf8Strict(
  Uint8List bytes,
  String what, {
  bool preserveBom = false,
}) {
  if (_isUtf16Bom(bytes)) {
    throw DocumentReadException(
      DocumentReadCategory.xml,
      '$what不是UTF-8编码（检测到UTF-16 BOM），不受支持',
    );
  }
  final hasBom = bytes.length >= 3 &&
      bytes[0] == 0xEF &&
      bytes[1] == 0xBB &&
      bytes[2] == 0xBF;
  final String text;
  try {
    text = utf8.decode(bytes);
  } catch (_) {
    throw DocumentReadException(
      DocumentReadCategory.xml,
      '$what不是有效的UTF-8',
    );
  }
  if (preserveBom && hasBom) return '\uFEFF$text';
  return text;
}

/// Runs the D0 validator on the raw map built by a format reader and maps a
/// validation failure to a [DocumentReadException].
///
/// Text/size/count limits become [DocumentReadCategory.budget]; structural
/// content that the reader cannot represent becomes
/// [DocumentReadCategory.unsupported].
DocumentIr _validateRead(
  Map<String, Object?> raw,
  _ReadContext context,
  String what,
) {
  context.checkTime();
  try {
    return validateDocumentIr(raw);
  } on DocumentValidationException catch (error) {
    final message = error.message;
    final budget = message.contains('内容过长') ||
        message.contains('超出限制') ||
        message.contains('数量超出') ||
        message.contains('超过4MiB') ||
        message.contains('至多2000项') ||
        message.contains('行数超出') ||
        message.contains('列数超出');
    throw DocumentReadException(
      budget ? DocumentReadCategory.budget : DocumentReadCategory.unsupported,
      '$what读取结果不符合文档IR约束：$message',
    );
  }
}
