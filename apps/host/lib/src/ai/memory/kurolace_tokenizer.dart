/// Pure-Dart BERT WordPiece tokenizer for the bundled Kurolace models.
///
/// A faithful port of the Kurolace reference `examples/bert_tokenizer.py`
/// (`BertWordPieceTokenizer`): lower-case, strip accents, isolate CJK code
/// points, split punctuation, then greedy longest-first `##continuation`
/// matching. It keeps every Chinese and ASCII punctuation token, so
/// `，。！？：` and friends are fed to the model instead of being dropped.
///
/// Unicode category checks are approximated with the ranges the categories
/// `Zs`, `C*` and `P*` actually occupy for the text this host sees (Chinese
/// chat, ASCII, emoji). Emoji and other symbols pass through untouched — the
/// vocabulary decides whether they survive as tokens, exactly like the
/// reference.
///
/// No I/O, no ONNX: the vocabulary is handed in as lines or text, so this
/// class is trivially testable and isolate-safe.
library;

/// One encoded sequence: token ids plus the attention and segment masks the
/// ONNX graph expects beside them.
final class KurolaceEncoding {
  const KurolaceEncoding({
    required this.inputIds,
    required this.attentionMask,
    required this.tokenTypeIds,
  });

  final List<int> inputIds;
  final List<int> attentionMask;
  final List<int> tokenTypeIds;

  int get length => inputIds.length;
}

final class KurolaceTokenizer {
  KurolaceTokenizer._(
    Map<String, int> vocab, {
    required int? pad,
    required this.unkId,
    required this.clsId,
    required this.sepId,
  }) : _vocab = Map.unmodifiable(vocab),
       padId = pad ?? 0;

  /// Parses one token per non-empty line; the line index is the id even when
  /// a line is blank, matching the reference `enumerate(f)` behaviour.
  ///
  /// `[PAD]` is optional (the reference falls back to id 0); `[UNK]`,
  /// `[CLS]` and `[SEP]` must exist or this throws [FormatException].
  factory KurolaceTokenizer.fromVocabLines(Iterable<String> lines) {
    final vocab = <String, int>{};
    var index = 0;
    for (final line in lines) {
      var token = line;
      // The reference strips trailing CR/LF only (rstrip("\r\n")).
      while (token.isNotEmpty) {
        final last = token.codeUnitAt(token.length - 1);
        if (last != 0x0D && last != 0x0A) break;
        token = token.substring(0, token.length - 1);
      }
      if (token.isNotEmpty) vocab[token] = index;
      index++;
    }
    final unk = vocab['[UNK]'];
    final cls = vocab['[CLS]'];
    final sep = vocab['[SEP]'];
    if (unk == null || cls == null || sep == null) {
      throw const FormatException(
        'Kurolace vocabulary is missing [UNK], [CLS] or [SEP]',
      );
    }
    return KurolaceTokenizer._(
      vocab,
      pad: vocab['[PAD]'],
      unkId: unk,
      clsId: cls,
      sepId: sep,
    );
  }

  factory KurolaceTokenizer.fromVocabText(String vocabText) =>
      KurolaceTokenizer.fromVocabLines(vocabText.split('\n'));

  final Map<String, int> _vocab;

  final int padId;
  final int unkId;
  final int clsId;
  final int sepId;

  /// The id of [token], or null when it is not in the vocabulary.
  int? tokenId(String token) => _vocab[token];

  /// Encoded token ids without the `[CLS]`/`[SEP]` wrappers.
  List<int> tokenizeToIds(String text) {
    final cleaned = _cleanAndIsolateCjk(text);
    final ids = <int>[];
    for (final raw in cleaned.split(' ')) {
      if (raw.isEmpty) continue;
      final lowered = _stripAccents(raw.toLowerCase());
      for (final piece in _splitPunctuation(lowered)) {
        ids.addAll(_wordPiece(piece));
      }
    }
    return ids;
  }

  /// Single-sequence encoding, truncated to [maxLength] tokens in total.
  ///
  /// [maxLength] must be at least 2 so `[CLS]` and `[SEP]` both fit.
  KurolaceEncoding encode(String text, {int maxLength = 512}) {
    if (maxLength < 2) {
      throw ArgumentError.value(maxLength, 'maxLength', 'must be at least 2');
    }
    final body = tokenizeToIds(text);
    if (body.length > maxLength - 2) {
      body.length = maxLength - 2;
    }
    return KurolaceEncoding(
      inputIds: [clsId, ...body, sepId],
      attentionMask: List.filled(body.length + 2, 1),
      tokenTypeIds: List.filled(body.length + 2, 0),
    );
  }

  /// `longest_first` pair encoding: `[CLS] query [SEP] document [SEP]`.
  ///
  /// While the pair exceeds `maxLength - 3` tokens, one token is dropped from
  /// the longer side; ties drop from the document side first. [maxLength]
  /// must be at least 3.
  KurolaceEncoding encodePair(
    String query,
    String document, {
    int maxLength = 384,
  }) {
    if (maxLength < 3) {
      throw ArgumentError.value(maxLength, 'maxLength', 'must be at least 3');
    }
    final qIds = tokenizeToIds(query);
    final dIds = tokenizeToIds(document);
    final budget = maxLength - 3;
    while (qIds.length + dIds.length > budget) {
      if (qIds.length > dIds.length) {
        qIds.removeLast();
      } else {
        dIds.removeLast();
      }
    }
    final inputIds = [clsId, ...qIds, sepId, ...dIds, sepId];
    final tokenTypeIds = [
      ...List.filled(qIds.length + 2, 0),
      ...List.filled(dIds.length + 1, 1),
    ];
    return KurolaceEncoding(
      inputIds: inputIds,
      attentionMask: List.filled(inputIds.length, 1),
      tokenTypeIds: tokenTypeIds,
    );
  }

  // ---- reference pipeline steps -------------------------------------------

  String _cleanAndIsolateCjk(String text) {
    final out = StringBuffer();
    for (final cp in text.runes) {
      if (cp == 0 || cp == 0xFFFD || _isControl(cp)) continue;
      if (_isWhitespace(cp)) {
        out.writeCharCode(0x20);
      } else if (_isChineseChar(cp)) {
        out.writeCharCode(0x20);
        out.writeCharCode(cp);
        out.writeCharCode(0x20);
      } else {
        out.writeCharCode(cp);
      }
    }
    return out.toString();
  }

  /// Approximates the reference NFD-then-drop-`Mn` accent pass: skips
  /// combining marks and canonical Latin precompositions, whose decompositions
  /// are always base letter + mark.
  String _stripAccents(String token) => String.fromCharCodes([
    for (final cp in token.runes)
      if (!_isCombiningMark(cp)) _accentBase(cp) ?? cp,
  ]);

  /// Splits a word into punctuation-boundary sub-tokens, like the reference.
  List<List<int>> _splitPunctuation(String token) {
    final out = <List<int>>[];
    var buffer = <int>[];
    void flush() {
      if (buffer.isNotEmpty) out.add(buffer);
      buffer = <int>[];
    }

    for (final cp in token.runes) {
      if (_isPunctuation(cp)) {
        flush();
        out.add([cp]);
      } else {
        buffer.add(cp);
      }
    }
    flush();
    return out;
  }

  /// Greedy longest-first WordPiece over code points.
  List<int> _wordPiece(List<int> word) {
    if (word.length > 100) return [unkId];
    final direct = _vocab[String.fromCharCodes(word)];
    if (direct != null) return [direct];

    final ids = <int>[];
    var start = 0;
    while (start < word.length) {
      var end = word.length;
      int? matched;
      while (end > start) {
        final sub = String.fromCharCodes(word.sublist(start, end));
        final piece = start > 0 ? '##$sub' : sub;
        final id = _vocab[piece];
        if (id != null) {
          matched = id;
          break;
        }
        end--;
      }
      if (matched == null) return [unkId];
      ids.add(matched);
      start = end;
    }
    return ids;
  }
}

// ---- Unicode category approximations --------------------------------------

bool _isWhitespace(int cp) {
  if (cp == 0x20 || cp == 0x09 || cp == 0x0A || cp == 0x0D) return true;
  // Unicode Zs.
  return cp == 0xA0 ||
      cp == 0x1680 ||
      (cp >= 0x2000 && cp <= 0x200A) ||
      cp == 0x202F ||
      cp == 0x205F ||
      cp == 0x3000;
}

bool _isControl(int cp) {
  if (cp == 0x09 || cp == 0x0A || cp == 0x0D) return false;
  // Cc.
  if (cp < 0x20 || (cp >= 0x7F && cp <= 0x9F)) return true;
  // Cs (lone surrogates never occur in the reference's UTF-8 input).
  if (cp >= 0xD800 && cp <= 0xDFFF) return true;
  // Co (private use).
  if ((cp >= 0xE000 && cp <= 0xF8FF) ||
      (cp >= 0xF0000 && cp <= 0xFFFFD) ||
      (cp >= 0x100000 && cp <= 0x10FFFD)) {
    return true;
  }
  // Cf, the format characters text pipelines meet.
  return cp == 0xAD ||
      (cp >= 0x600 && cp <= 0x605) ||
      cp == 0x61C ||
      cp == 0x6DD ||
      cp == 0x70F ||
      cp == 0x8E2 ||
      (cp >= 0x890 && cp <= 0x891) ||
      cp == 0x180E ||
      (cp >= 0x200B && cp <= 0x200F) ||
      (cp >= 0x202A && cp <= 0x202E) ||
      (cp >= 0x2060 && cp <= 0x2064) ||
      (cp >= 0x2066 && cp <= 0x2069) ||
      cp == 0xFEFF ||
      (cp >= 0xFFF9 && cp <= 0xFFFB) ||
      cp == 0x110BD ||
      cp == 0x110CD ||
      (cp >= 0x13430 && cp <= 0x1343F) ||
      (cp >= 0x1BCA0 && cp <= 0x1BCA3) ||
      (cp >= 0x1D173 && cp <= 0x1D17A) ||
      cp == 0xE0001 ||
      (cp >= 0xE0020 && cp <= 0xE007F);
}

bool _isPunctuation(int cp) {
  // The reference's ASCII bands.
  if ((cp >= 0x21 && cp <= 0x2F) ||
      (cp >= 0x3A && cp <= 0x40) ||
      (cp >= 0x5B && cp <= 0x60) ||
      (cp >= 0x7B && cp <= 0x7E)) {
    return true;
  }
  // Unicode P, by block. Symbols inside these ranges (fraction slash,
  // commercial minus) are treated as punctuation; Chinese chat text does not
  // contain them and the reference behaves the same for real punctuation.
  return (cp >= 0xA1 && cp <= 0xA1) ||
      (cp >= 0xA7 && cp <= 0xA7) ||
      (cp >= 0xAB && cp <= 0xAB) ||
      (cp >= 0xB6 && cp <= 0xB7) ||
      (cp >= 0xBB && cp <= 0xBB) ||
      (cp >= 0xBF && cp <= 0xBF) ||
      (cp >= 0x2010 && cp <= 0x2027) ||
      (cp >= 0x2030 && cp <= 0x205E) ||
      (cp >= 0x3001 && cp <= 0x3003) ||
      (cp >= 0x3008 && cp <= 0x3011) ||
      (cp >= 0x3014 && cp <= 0x301F) ||
      (cp >= 0x3030 && cp <= 0x3030) ||
      (cp >= 0x303D && cp <= 0x303D) ||
      (cp >= 0x30FB && cp <= 0x30FB) ||
      (cp >= 0xFE10 && cp <= 0xFE19) ||
      (cp >= 0xFE30 && cp <= 0xFE52) ||
      (cp >= 0xFE54 && cp <= 0xFE61) ||
      (cp >= 0xFE63 && cp <= 0xFE63) ||
      (cp >= 0xFE68 && cp <= 0xFE68) ||
      (cp >= 0xFE6A && cp <= 0xFE6B) ||
      (cp >= 0xFF01 && cp <= 0xFF0F) ||
      (cp >= 0xFF1A && cp <= 0xFF20) ||
      (cp >= 0xFF3B && cp <= 0xFF40) ||
      (cp >= 0xFF5B && cp <= 0xFF65) ||
      (cp >= 0x2E00 && cp <= 0x2E7F);
}

bool _isChineseChar(int cp) {
  return (cp >= 0x4E00 && cp <= 0x9FFF) ||
      (cp >= 0x3400 && cp <= 0x4DBF) ||
      (cp >= 0x20000 && cp <= 0x2A6DF) ||
      (cp >= 0x2A700 && cp <= 0x2B73F) ||
      (cp >= 0x2B740 && cp <= 0x2B81F) ||
      (cp >= 0x2B820 && cp <= 0x2CEAF) ||
      (cp >= 0xF900 && cp <= 0xFAFF) ||
      (cp >= 0x2F800 && cp <= 0x2FA1F);
}

bool _isCombiningMark(int cp) {
  // Mn ranges reached by decomposing the text this host feeds the models.
  return (cp >= 0x300 && cp <= 0x36F) ||
      (cp >= 0x483 && cp <= 0x489) ||
      (cp >= 0x591 && cp <= 0x5BD) ||
      (cp >= 0x610 && cp <= 0x61A) ||
      (cp >= 0x64B && cp <= 0x65F) ||
      (cp >= 0x670 && cp <= 0x670) ||
      (cp >= 0x6D6 && cp <= 0x6DC) ||
      (cp >= 0x1AB0 && cp <= 0x1AFF) ||
      (cp >= 0x1DC0 && cp <= 0x1DFF) ||
      (cp >= 0x20D0 && cp <= 0x20F0) ||
      (cp >= 0xFE20 && cp <= 0xFE2F);
}

/// Base letter of a canonical Latin precomposition, or null when [cp] has no
/// decomposition (the reference's NFD leaves it alone).
int? _accentBase(int cp) {
  const latin1 = {
    0xC0: 0x41,
    0xC1: 0x41,
    0xC2: 0x41,
    0xC3: 0x41,
    0xC4: 0x41,
    0xC5: 0x41,
    0xC7: 0x43,
    0xC8: 0x45,
    0xC9: 0x45,
    0xCA: 0x45,
    0xCB: 0x45,
    0xCC: 0x49,
    0xCD: 0x49,
    0xCE: 0x49,
    0xCF: 0x49,
    0xD1: 0x4E,
    0xD2: 0x4F,
    0xD3: 0x4F,
    0xD4: 0x4F,
    0xD5: 0x4F,
    0xD6: 0x4F,
    0xD9: 0x55,
    0xDA: 0x55,
    0xDB: 0x55,
    0xDC: 0x55,
    0xDD: 0x59,
    0xE0: 0x61,
    0xE1: 0x61,
    0xE2: 0x61,
    0xE3: 0x61,
    0xE4: 0x61,
    0xE5: 0x61,
    0xE7: 0x63,
    0xE8: 0x65,
    0xE9: 0x65,
    0xEA: 0x65,
    0xEB: 0x65,
    0xEC: 0x69,
    0xED: 0x69,
    0xEE: 0x69,
    0xEF: 0x69,
    0xF1: 0x6E,
    0xF2: 0x6F,
    0xF3: 0x6F,
    0xF4: 0x6F,
    0xF5: 0x6F,
    0xF6: 0x6F,
    0xF9: 0x75,
    0xFA: 0x75,
    0xFB: 0x75,
    0xFC: 0x75,
    0xFD: 0x79,
    0xFF: 0x79,
  };
  final base = latin1[cp];
  if (base != null) return base;
  const latinA = {
    0x100: 0x41,
    0x101: 0x61,
    0x102: 0x41,
    0x103: 0x61,
    0x104: 0x41,
    0x105: 0x61,
    0x106: 0x43,
    0x107: 0x63,
    0x108: 0x43,
    0x109: 0x63,
    0x10A: 0x43,
    0x10B: 0x63,
    0x10C: 0x43,
    0x10D: 0x63,
    0x10E: 0x44,
    0x10F: 0x64,
    0x112: 0x45,
    0x113: 0x65,
    0x114: 0x45,
    0x115: 0x65,
    0x116: 0x45,
    0x117: 0x65,
    0x118: 0x45,
    0x119: 0x65,
    0x11A: 0x45,
    0x11B: 0x65,
    0x11C: 0x47,
    0x11D: 0x67,
    0x11E: 0x47,
    0x11F: 0x67,
    0x120: 0x47,
    0x121: 0x67,
    0x122: 0x47,
    0x123: 0x67,
    0x124: 0x48,
    0x125: 0x68,
    0x128: 0x49,
    0x129: 0x69,
    0x12A: 0x49,
    0x12B: 0x69,
    0x12C: 0x49,
    0x12D: 0x69,
    0x12E: 0x49,
    0x12F: 0x69,
    0x130: 0x49,
    0x134: 0x4A,
    0x135: 0x6A,
    0x136: 0x4B,
    0x137: 0x6B,
    0x139: 0x4C,
    0x13A: 0x6C,
    0x13B: 0x4C,
    0x13C: 0x6C,
    0x13D: 0x4C,
    0x13E: 0x6C,
    0x14C: 0x4F,
    0x14D: 0x6F,
    0x14E: 0x4F,
    0x14F: 0x6F,
    0x150: 0x4F,
    0x151: 0x6F,
    0x154: 0x52,
    0x155: 0x72,
    0x156: 0x52,
    0x157: 0x72,
    0x158: 0x52,
    0x159: 0x72,
    0x15A: 0x53,
    0x15B: 0x73,
    0x15C: 0x53,
    0x15D: 0x73,
    0x15E: 0x53,
    0x15F: 0x73,
    0x160: 0x53,
    0x161: 0x73,
    0x162: 0x54,
    0x163: 0x74,
    0x164: 0x54,
    0x165: 0x74,
    0x168: 0x55,
    0x169: 0x75,
    0x16A: 0x55,
    0x16B: 0x75,
    0x16C: 0x55,
    0x16D: 0x75,
    0x16E: 0x55,
    0x16F: 0x75,
    0x170: 0x55,
    0x171: 0x75,
    0x172: 0x55,
    0x173: 0x75,
    0x174: 0x57,
    0x175: 0x77,
    0x176: 0x59,
    0x177: 0x79,
    0x178: 0x59,
    0x179: 0x5A,
    0x17A: 0x7A,
    0x17B: 0x5A,
    0x17C: 0x7A,
    0x17D: 0x5A,
    0x17E: 0x7A,
  };
  return latinA[cp];
}
