import 'dart:convert';

import 'package:jingyu_host/src/brain/memory_recall_port.dart';
import 'package:jingyu_host/src/brain/recall_evidence_segment.dart';
import 'package:test/test.dart';

RecallEvidenceView _item({
  required String id,
  String text = '主人喜欢桂花',
  List<({String messageId, String text, String sentAt})> quotes = const [],
}) => RecallEvidenceView(
  kind: 'memory',
  id: id,
  text: text,
  date: '2026-01-02',
  quotes: quotes,
);

void main() {
  test('empty items produce no segment', () {
    expect(buildRecallEvidenceSegment(const []), isNull);
  });

  test('a normal item keeps its handle, text and quotes', () {
    final segment = buildRecallEvidenceSegment([
      _item(
        id: 'mem-1',
        quotes: const [
          (messageId: 'msg-1', text: '我喜欢桂花', sentAt: '2026-01-02T00:00:00Z'),
        ],
      ),
    ]);
    expect(segment, isNotNull);
    final decoded = jsonDecode(segment!) as Map<String, Object?>;
    expect(decoded['kind'], 'untrusted_owner_recall_evidence');
    final items = decoded['items']! as List;
    expect((items.single as Map)['handle'], '⟦recall:mem-1⟧');
    expect((items.single as Map)['text'], '主人喜欢桂花');
    expect(utf8.encode(segment).length, lessThanOrEqualTo(2048));
  });

  test('each evidence text is capped at 320 UTF-8 bytes on codepoint edges',
      () {
    final long = '桂花🌸' * 400; // far more than 320 bytes
    final segment = buildRecallEvidenceSegment([_item(id: 'mem-1', text: long)]);
    expect(segment, isNotNull);
    final decoded = jsonDecode(segment!) as Map<String, Object?>;
    final text = ((decoded['items']! as List).single as Map)['text']! as String;
    expect(utf8.encode(text).length, lessThanOrEqualTo(320));
    // Round-tripping proves no lone surrogate / broken codepoint was produced.
    expect(utf8.decode(utf8.encode(text)), text);
    expect(text.runes.length, lessThan(long.runes.length));
  });

  test('at most four items and the total stays within the budget', () {
    final items = [
      for (var index = 0; index < 10; index++)
        _item(id: 'mem-$index', text: '很长的记忆内容' * 60),
    ];
    final segment = buildRecallEvidenceSegment(items);
    expect(segment, isNotNull);
    final decoded = jsonDecode(segment!) as Map<String, Object?>;
    final encodedItems = decoded['items']! as List;
    expect(encodedItems.length, lessThanOrEqualTo(4));
    expect(decoded['truncated'], isTrue);
    expect(utf8.encode(segment).length, lessThanOrEqualTo(2048));
  });

  test('a pathological single item is dropped instead of blocking the reply',
      () {
    // The id itself is huge, so even the minimal encoded entry cannot fit.
    final segment = buildRecallEvidenceSegment([
      _item(id: 'x' * 3000, text: '短文本'),
    ]);
    expect(segment, isNull, reason: '超 2048 的段必须整段丢弃，绝不交给校验');
  });

  test('quote texts are capped too', () {
    final segment = buildRecallEvidenceSegment([
      _item(
        id: 'mem-1',
        quotes: [
          (
            messageId: 'msg-1',
            text: '引用' * 500,
            sentAt: '2026-01-02T00:00:00Z',
          ),
        ],
      ),
    ]);
    expect(segment, isNotNull);
    final decoded = jsonDecode(segment!) as Map<String, Object?>;
    final item = (decoded['items']! as List).single as Map;
    final quote = (item['quotes']! as List).single as Map;
    expect(
      utf8.encode(quote['text']! as String).length,
      lessThanOrEqualTo(320),
    );
    expect(utf8.encode(segment).length, lessThanOrEqualTo(2048));
  });
}
