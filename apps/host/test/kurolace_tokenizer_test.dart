import 'package:jingyu_host/src/ai/memory/kurolace_tokenizer.dart';
import 'package:test/test.dart';

// Deterministic fixture vocabulary; expected ids were checked against the
// Kurolace reference examples/bert_tokenizer.py on this exact vocabulary.
// Index == id, so appending at the end never changes earlier expectations.
const _vocab = <String>[
  '[PAD]',
  '[UNK]',
  '[CLS]',
  '[SEP]',
  '你',
  '好',
  '世',
  '界',
  '呀',
  '的',
  '吗',
  '真',
  '，',
  '。',
  '！',
  '？',
  '：',
  '；',
  '、',
  '（',
  '）',
  '《',
  '》',
  '【',
  '】',
  '"',
  "'",
  '—',
  '…',
  '·',
  'hello',
  'world',
  ',',
  '.',
  '!',
  '?',
  'cafe',
  'un',
  '##happy',
  '##ing',
  '##s',
  'a',
  'b',
  'c',
  'abc',
  '##def',
  '#',
];

final _x100 = 'x' * 100;
final _x101 = 'x' * 101;

KurolaceTokenizer _tokenizer() =>
    KurolaceTokenizer.fromVocabLines([..._vocab, _x100, _x101]);

void main() {
  group('vocabulary parsing', () {
    test('assigns one id per line and exposes the special tokens', () {
      final t = KurolaceTokenizer.fromVocabText(_vocab.join('\n'));
      expect(t.padId, 0);
      expect(t.unkId, 1);
      expect(t.clsId, 2);
      expect(t.sepId, 3);
      expect(t.tokenId('hello'), 30);
      expect(t.tokenId('##happy'), 38);
      expect(t.tokenId('not-in-vocab'), isNull);
    });

    test('keeps reference ids across blank lines and CRLF line endings', () {
      final t = KurolaceTokenizer.fromVocabText(
        '[PAD]\r\n[UNK]\r\n\r\n[CLS]\r\n[SEP]\r\nhello\r\n',
      );
      // The blank third line still consumes an id, as enumerate(f) does.
      expect(t.clsId, 3);
      expect(t.sepId, 4);
      expect(t.tokenId('hello'), 5);
    });

    test('missing UNK/CLS/SEP throws, PAD falls back to id zero', () {
      expect(
        () => KurolaceTokenizer.fromVocabLines(const ['hello']),
        throwsFormatException,
      );
      expect(
        () => KurolaceTokenizer.fromVocabLines(const ['[UNK]', '[CLS]', 'a']),
        throwsFormatException,
      );
      final noPad = KurolaceTokenizer.fromVocabLines(const [
        '[UNK]',
        '[CLS]',
        '[SEP]',
        'hello',
      ]);
      expect(noPad.padId, 0);
      expect(noPad.unkId, 0);
    });
  });

  group('CJK isolation and punctuation preservation', () {
    test('isolates Chinese characters and keeps Chinese punctuation', () {
      final t = _tokenizer();
      expect(t.tokenizeToIds('你好，世界！'), [4, 5, 12, 6, 7, 14]);
      expect(t.tokenizeToIds('真的吗？'), [11, 9, 10, 15]);
      expect(t.tokenizeToIds('（你好）《世界》'), [19, 4, 5, 20, 21, 6, 7, 22]);
      expect(t.tokenizeToIds('，。！？：；、'), [12, 13, 14, 15, 16, 17, 18]);
    });

    test('splits ASCII punctuation into its own tokens', () {
      final t = _tokenizer();
      expect(t.tokenizeToIds('hello, world!'), [30, 32, 31, 34]);
      expect(t.tokenizeToIds('a!b?c.'), [41, 34, 42, 35, 43, 33]);
    });

    test('keeps fullwidth punctuation beside Latin words', () {
      final t = _tokenizer();
      expect(t.tokenizeToIds('hello，世界'), [30, 12, 6, 7]);
      expect(t.tokenizeToIds('a，b。'), [41, 12, 42, 13]);
    });

    test('treats ideographic space and newlines as whitespace', () {
      final t = _tokenizer();
      expect(t.tokenizeToIds('a　b'), [41, 42]);
      expect(t.tokenizeToIds('a\nb'), [41, 42]);
      expect(t.tokenizeToIds(' \t\n '), isEmpty);
    });

    test('isolates supplementary-plane CJK characters', () {
      final t = _tokenizer();
      expect(t.tokenizeToIds('a\u{20000}b'), [41, 1, 42]);
    });
  });

  group('lowercasing and accent stripping', () {
    test('lowercases Latin text', () {
      final t = _tokenizer();
      expect(t.tokenizeToIds('HELLO World'), [30, 31]);
      expect(t.tokenizeToIds('UNHAPPY'), [37, 38]);
    });

    test('strips precomposed accents like the reference NFD pass', () {
      final t = _tokenizer();
      expect(t.tokenizeToIds('café'), [36]);
    });

    test('strips combining marks from decomposed input', () {
      final t = _tokenizer();
      expect(t.tokenizeToIds('cafe\u0301'), [36]);
    });
  });

  group('WordPiece', () {
    test('greedily matches the longest continuations', () {
      final t = _tokenizer();
      expect(t.tokenizeToIds('unhappy'), [37, 38]);
      expect(t.tokenizeToIds('unhappys'), [37, 38, 40]);
      expect(t.tokenizeToIds('abcdef'), [44, 45]);
      expect(t.tokenizeToIds('abc'), [44]);
    });

    test('returns one unknown id when no split matches', () {
      final t = _tokenizer();
      expect(t.tokenizeToIds('zzz'), [1]);
      expect(t.tokenizeToIds('unhappiness'), [1]);
      expect(t.tokenizeToIds('你好😀世界'), [4, 5, 1, 6, 7]);
    });

    test('uses the reference 100 code point word limit', () {
      final t = _tokenizer();
      final id100 = t.tokenId(_x100)!;
      expect(t.tokenizeToIds(_x100), [id100]);
      // A 101 code point word is unknown even though it is in the vocabulary.
      expect(t.tokenId(_x101), isNotNull);
      expect(t.tokenizeToIds(_x101), [1]);
    });

    test('drops control characters but keeps whitespace boundaries', () {
      final t = _tokenizer();
      expect(t.tokenizeToIds('你\u0000好'), [4, 5]);
      expect(t.tokenizeToIds('你\uFFFD好'), [4, 5]);
      expect(t.tokenizeToIds('你\u00AD好'), [4, 5]); // soft hyphen (Cf)
      expect(t.tokenizeToIds('你\u200B好'), [4, 5]); // zero width space (Cf)
    });
  });

  group('encode', () {
    test('wraps ids with cls/sep, full attention and zero segment types', () {
      final t = _tokenizer();
      final encoded = t.encode('你好');
      expect(encoded.inputIds, [2, 4, 5, 3]);
      expect(encoded.attentionMask, [1, 1, 1, 1]);
      expect(encoded.tokenTypeIds, [0, 0, 0, 0]);
      expect(encoded.length, 4);
    });

    test('truncates the body to maxLength minus the two special tokens', () {
      final t = _tokenizer();
      final encoded = t.encode('你' * 600, maxLength: 512);
      expect(encoded.length, 512);
      expect(encoded.inputIds.first, 2);
      expect(encoded.inputIds.last, 3);
      expect(encoded.inputIds.sublist(1, 511).every((id) => id == 4), isTrue);
      expect(encoded.attentionMask.length, 512);
      expect(encoded.tokenTypeIds.length, 512);
      // The truncated prefix is exactly the reference body slice.
      expect(encoded.inputIds, [2, ...t.tokenizeToIds('你' * 600).take(510), 3]);
    });

    test('accepts the minimum length of two', () {
      final t = _tokenizer();
      expect(t.encode('你好', maxLength: 2).inputIds, [2, 3]);
    });

    test('rejects maxLength below two', () {
      final t = _tokenizer();
      expect(() => t.encode('你好', maxLength: 1), throwsArgumentError);
      expect(() => t.encode('你好', maxLength: 0), throwsArgumentError);
    });

    test('encodes whitespace-only text as cls sep', () {
      final t = _tokenizer();
      expect(t.encode(' \t\n ').inputIds, [2, 3]);
      expect(t.encode('').inputIds, [2, 3]);
    });
  });

  group('encodePair', () {
    test('builds cls query sep document sep with segment types', () {
      final t = _tokenizer();
      final encoded = t.encodePair('你好', '世界!', maxLength: 8);
      expect(encoded.inputIds, [2, 4, 5, 3, 6, 7, 34, 3]);
      expect(encoded.attentionMask, List.filled(8, 1));
      expect(encoded.tokenTypeIds, [0, 0, 0, 0, 1, 1, 1, 1]);
    });

    test('truncates longest first and pops the document on ties', () {
      final t = _tokenizer();
      final encoded = t.encodePair('你好世界呀', '你你你你你', maxLength: 10);
      expect(encoded.inputIds, [2, 4, 5, 6, 7, 3, 4, 4, 4, 3]);
      expect(encoded.tokenTypeIds, [0, 0, 0, 0, 0, 0, 1, 1, 1, 1]);
    });

    test('truncates a single long side to the budget', () {
      final t = _tokenizer();
      final encoded = t.encodePair('你' * 20, '好', maxLength: 10);
      expect(encoded.length, 10);
      expect(encoded.inputIds, [2, 4, 4, 4, 4, 4, 4, 3, 5, 3]);
      expect(encoded.tokenTypeIds, [0, 0, 0, 0, 0, 0, 0, 0, 1, 1]);
    });

    test('never exceeds maxLength and keeps three special positions', () {
      final t = _tokenizer();
      for (final maxLength in [3, 4, 5, 12, 33]) {
        final encoded = t.encodePair('你' * 25, '好' * 30, maxLength: maxLength);
        expect(encoded.length, lessThanOrEqualTo(maxLength));
        expect(encoded.length, greaterThanOrEqualTo(3));
        expect(encoded.inputIds.first, 2);
        expect(encoded.inputIds.last, 3);
        expect(encoded.inputIds.where((id) => id == 2), [2]);
      }
    });

    test('rejects maxLength below three', () {
      final t = _tokenizer();
      expect(() => t.encodePair('你好', '世界', maxLength: 2), throwsArgumentError);
      expect(() => t.encodePair('你好', '世界', maxLength: 0), throwsArgumentError);
    });
  });
}
