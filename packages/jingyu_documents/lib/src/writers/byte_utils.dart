/// Shared byte/text helpers for the streaming document writers.
///
/// Everything here is synchronous, deterministic and dependency free. Memory
/// use is bounded by the caller's chunk size and by the size of a single text
/// node handed in by the IR.
library;

import 'dart:convert';
import 'dart:typed_data';

import '../errors.dart';

/// Default output chunk size used by every writer.
const int kDefaultChunkSize = 65536;

/// Largest slice of entry content fed to the ZIP compressor / CRC at once.
///
/// One IR text node can be tens of thousands of characters long. Slicing it
/// keeps the compressor's input bounded and lets compressed output surface
/// (and therefore cancellation checks fire) while a single entry is written.
const int kContentSliceSize = 8192;

/// Throws [DocumentWriteException] unless [chunkSize] is positive.
///
/// The public `writeDocument` wrapper performs the same check before looking
/// at the IR; writers repeat it so they are safe to call directly.
void checkChunkSize(int chunkSize) {
  if (chunkSize < 1) {
    throw const DocumentWriteException('chunkSize must be positive');
  }
}

/// Re-chunks [parts] into lists of exactly [chunkSize] bytes.
///
/// The final list may be shorter; empty parts are ignored; no empty list is
/// ever produced. The yielded lists are freshly allocated and owned by the
/// consumer, so they can be retained without being overwritten by later
/// chunks.
Iterable<List<int>> rechunk(Iterable<List<int>> parts, int chunkSize) sync* {
  if (chunkSize < 1) {
    throw const DocumentWriteException('chunkSize must be positive');
  }
  var buffer = Uint8List(chunkSize);
  var used = 0;
  for (final part in parts) {
    var offset = 0;
    while (offset < part.length) {
      final take = (chunkSize - used) < (part.length - offset)
          ? (chunkSize - used)
          : (part.length - offset);
      if (part is Uint8List) {
        buffer.setRange(used, used + take, part, offset);
      } else {
        for (var i = 0; i < take; i++) {
          buffer[used + i] = part[offset + i];
        }
      }
      used += take;
      offset += take;
      if (used == chunkSize) {
        yield buffer;
        buffer = Uint8List(chunkSize);
        used = 0;
      }
    }
  }
  if (used > 0) {
    yield Uint8List.sublistView(buffer, 0, used);
  }
}

/// Splits [bytes] into views of at most [maxLength] bytes without copying.
Iterable<List<int>> sliceBytes(
  List<int> bytes, [
  int maxLength = kContentSliceSize,
]) sync* {
  if (bytes.isEmpty) return;
  if (bytes.length <= maxLength) {
    yield bytes;
    return;
  }
  for (var start = 0; start < bytes.length; start += maxLength) {
    final end = start + maxLength < bytes.length
        ? start + maxLength
        : bytes.length;
    yield bytes is Uint8List
        ? Uint8List.sublistView(bytes, start, end)
        : bytes.sublist(start, end);
  }
}

/// Encodes [value] as UTF-8, rejecting unpaired UTF-16 surrogates.
///
/// Dart's `utf8.encode` silently replaces lone surrogates with U+FFFD; that
/// would lose data, so the writers validate first and fail loudly instead.
/// Control characters are *not* rejected here: Markdown is preserved verbatim
/// and its validator owns the policy for control characters.
Uint8List utf8Strict(String value, String context) {
  _checkSurrogates(value, context);
  return Uint8List.fromList(utf8.encode(value));
}

/// Returns [value] escaped for use as XML character data, validating that it
/// only contains XML 1.0 `Char` code points.
///
/// `&`, `<` and `>` are escaped; a carriage return is emitted as `&#xD;` so
/// XML end-of-line normalization cannot silently rewrite it. Line feeds and
/// tabs stay literal in text (inside `xml:space="preserve"` elements) so
/// readers see the original characters.
String escapeXmlText(String value, String context) {
  _checkXmlChars(value, context);
  return _escape(value, attribute: false);
}

/// Returns [value] escaped for use inside a double- or single-quoted XML
/// attribute value, validating XML 1.0 characters.
///
/// Besides `&`, `<`, `>`, quotes and apostrophes, tab/line-feed/carriage-
/// return are emitted as character references because XML attribute-value
/// normalization would otherwise turn them into spaces.
String escapeXmlAttribute(String value, String context) {
  _checkXmlChars(value, context);
  return _escape(value, attribute: true);
}

/// Validates XML 1.0 characters in [value] and returns its UTF-8 encoding.
Uint8List xmlTextBytes(String value, String context) {
  final escaped = escapeXmlText(value, context);
  return Uint8List.fromList(utf8.encode(escaped));
}

/// Throws [DocumentWriteException] if [value] has an unpaired surrogate.
void _checkSurrogates(String value, String context) {
  final length = value.length;
  for (var i = 0; i < length; i++) {
    final unit = value.codeUnitAt(i);
    if (unit >= 0xD800 && unit <= 0xDBFF) {
      if (i + 1 >= length) {
        throw DocumentWriteException('$context包含无效Unicode（未配对的代理项）');
      }
      final low = value.codeUnitAt(i + 1);
      if (low < 0xDC00 || low > 0xDFFF) {
        throw DocumentWriteException('$context包含无效Unicode（未配对的代理项）');
      }
      i++;
    } else if (unit >= 0xDC00 && unit <= 0xDFFF) {
      throw DocumentWriteException('$context包含无效Unicode（未配对的代理项）');
    }
  }
}

/// Validates XML 1.0 `Char`: #x9 | #xA | #xD | [#x20-#xD7FF] |
/// [#xE000-#xFFFD] | [#x10000-#x10FFFF]. Surrogate pairs stand for code
/// points >= #x10000, which are always valid; lone surrogates are rejected.
void _checkXmlChars(String value, String context) {
  final length = value.length;
  for (var i = 0; i < length; i++) {
    final unit = value.codeUnitAt(i);
    if (unit >= 0xD800 && unit <= 0xDBFF) {
      if (i + 1 >= length) {
        throw DocumentWriteException('$context包含无效Unicode（未配对的代理项）');
      }
      final low = value.codeUnitAt(i + 1);
      if (low < 0xDC00 || low > 0xDFFF) {
        throw DocumentWriteException('$context包含无效Unicode（未配对的代理项）');
      }
      i++;
      continue;
    }
    if (unit >= 0xDC00 && unit <= 0xDFFF) {
      throw DocumentWriteException('$context包含无效Unicode（未配对的代理项）');
    }
    if (unit == 0x09 || unit == 0x0A || unit == 0x0D) continue;
    if (unit < 0x20 || unit == 0xFFFE || unit == 0xFFFF) {
      throw DocumentWriteException('$context包含不支持的XML字符');
    }
  }
}

bool _needsEscape(String value, bool attribute) {
  for (var i = 0; i < value.length; i++) {
    final unit = value.codeUnitAt(i);
    switch (unit) {
      case 0x26: // &
      case 0x3C: // <
      case 0x3E: // >
      case 0x0D: // CR
        return true;
      case 0x22: // "
      case 0x27: // '
      case 0x09: // tab
      case 0x0A: // LF
        if (attribute) return true;
      default:
        break;
    }
  }
  return false;
}

String _escape(String value, {required bool attribute}) {
  if (!_needsEscape(value, attribute)) return value;
  final out = StringBuffer();
  for (final rune in value.runes) {
    switch (rune) {
      case 0x26:
        out.write('&amp;');
      case 0x3C:
        out.write('&lt;');
      case 0x3E:
        out.write('&gt;');
      case 0x0D:
        out.write('&#xD;');
      case 0x22:
        if (attribute) {
          out.write('&quot;');
        } else {
          out.writeCharCode(rune);
        }
      case 0x27:
        if (attribute) {
          out.write('&apos;');
        } else {
          out.writeCharCode(rune);
        }
      case 0x09:
        if (attribute) {
          out.write('&#x9;');
        } else {
          out.writeCharCode(rune);
        }
      case 0x0A:
        if (attribute) {
          out.write('&#xA;');
        } else {
          out.writeCharCode(rune);
        }
      default:
        out.writeCharCode(rune);
    }
  }
  return out.toString();
}
