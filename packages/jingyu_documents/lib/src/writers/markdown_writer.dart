/// Streaming Markdown writer.
///
/// Markdown is a plain-text format in this IR: the writer emits the UTF-8
/// encoding of [MarkdownIr.text] verbatim. There is no BOM, no newline
/// rewriting, no trailing-newline injection and no escaping. The text is
/// encoded in bounded slices (never splitting a surrogate pair) and then
/// re-chunked to the requested output size.
library;

import '../ir.dart';
import 'byte_utils.dart';

/// Largest number of UTF-16 code units encoded at once. Kept modest so a
/// multi-megabyte Markdown source is still produced incrementally.
const int _textSliceCodeUnits = 8192;

/// Returns the verbatim UTF-8 bytes of [ir] as chunks of [chunkSize] bytes
/// (the final chunk may be shorter). Empty text yields no chunks.
Iterable<List<int>> writeMarkdownArchive(
  MarkdownIr ir, {
  required int chunkSize,
}) {
  return rechunk(_markdownParts(ir.text), chunkSize);
}

Iterable<List<int>> _markdownParts(String text) sync* {
  final length = text.length;
  var start = 0;
  while (start < length) {
    var end = start + _textSliceCodeUnits;
    if (end >= length) {
      end = length;
    } else if (_isHighSurrogate(text.codeUnitAt(end - 1)) &&
        _isLowSurrogate(text.codeUnitAt(end))) {
      // Never split a surrogate pair across slices; move the boundary back.
      end -= 1;
    }
    yield utf8Strict(text.substring(start, end), 'Markdown原文');
    start = end;
  }
}

bool _isHighSurrogate(int unit) => unit >= 0xD800 && unit <= 0xDBFF;
bool _isLowSurrogate(int unit) => unit >= 0xDC00 && unit <= 0xDFFF;
