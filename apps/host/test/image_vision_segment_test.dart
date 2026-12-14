import 'dart:convert';

import 'package:jingyu_host/src/brain/image_vision_context_port.dart';
import 'package:jingyu_host/src/brain/owner_ai_direct_reply_observer.dart';
import 'package:test/test.dart';

ImageEvidenceView _view(String id, String description) => ImageEvidenceView(
  sourceMessageId: id,
  description: description,
  evidence: 'unverified',
);

/// True when the string survives a UTF-8 round trip and holds no lone
/// surrogate, i.e. it can be encoded and sent safely.
bool _wellFormed(String text) {
  for (var i = 0; i < text.length; i++) {
    final unit = text.codeUnitAt(i);
    if (unit >= 0xd800 && unit <= 0xdbff) {
      if (++i >= text.length) return false;
      final low = text.codeUnitAt(i);
      if (low < 0xdc00 || low > 0xdfff) return false;
    } else if (unit >= 0xdc00 && unit <= 0xdfff) {
      return false;
    }
  }
  return utf8.decode(utf8.encode(text)) == text;
}

void main() {
  test('an oversized description is truncated on a code-point boundary', () {
    final long = '图' * 4000;
    final segment = buildImageEvidenceSegment([_view('m1', long)])!;
    final decoded = jsonDecode(segment) as Map<String, Object?>;
    final row = (decoded['items']! as List<Object?>).single as Map;
    final description = row['description']! as String;
    expect(utf8.encode(description).length, lessThanOrEqualTo(320));
    expect(_wellFormed(description), isTrue);
    expect(description, isNot(contains('\u{FFFD}')));
  });

  test('a surrogate-pair description stays well formed', () {
    final long = '\u{1F600}' * 2000;
    final segment = buildImageEvidenceSegment([_view('m1', long)])!;
    final row =
        ((jsonDecode(segment) as Map<String, Object?>)['items']! as List<Object?>)
            .single
        as Map;
    final description = row['description']! as String;
    expect(utf8.encode(description).length, lessThanOrEqualTo(320));
    expect(_wellFormed(description), isTrue);
  });

  test('many descriptions are capped and the segment stays under 2048 bytes', () {
    final items = [
      for (var i = 0; i < 12; i++) _view('m$i', '描述' * 900),
    ];
    final segment = buildImageEvidenceSegment(items)!;
    expect(utf8.encode(segment).length, lessThanOrEqualTo(2048));
    final decoded = jsonDecode(segment) as Map<String, Object?>;
    expect(decoded['kind'], 'untrusted_owner_image_evidence');
    expect((decoded['items']! as List<Object?>).length, lessThanOrEqualTo(4));
    expect(decoded['truncated'], true);
  });

  test('the facade validation would accept the built segment', () {
    final segment = buildImageEvidenceSegment([
      for (var i = 0; i < 12; i++) _view('m$i', 'x' * 5000),
    ])!;
    final bytes = utf8.encode(segment).length;
    expect(bytes, lessThanOrEqualTo(2048));
    final decoded = jsonDecode(segment) as Map<String, Object?>;
    expect(decoded['items'], isA<List<Object?>>());
  });

  test('no evidence means no segment at all', () {
    expect(buildImageEvidenceSegment(const []), isNull);
  });

  test('a pathological item set is dropped instead of blocking the reply', () {
    // Every row is rejected by the byte budget, so nothing is injected and the
    // turn is answered without images rather than rejected by the facade.
    final huge = _view('m1', 'x' * 200000);
    final segment = buildImageEvidenceSegment([huge]);
    expect(segment == null || utf8.encode(segment).length <= 2048, isTrue);
  });
}
