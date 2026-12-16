import 'dart:convert';
import 'dart:io';

import 'package:jingyu_documents/jingyu_documents.dart';
import 'package:test/test.dart';

/// Expands the `$repeat` / `$repeatList` sentinels used by the machine-readable
/// reference fixtures so the 50,000-character boundary cases stay compact.
Object? expand(Object? value) {
  if (value is List) return [for (final item in value) expand(item)];
  if (value is Map) {
    final repeat = value[r'$repeat'];
    if (repeat is Map) {
      final text = repeat['text'] as String;
      final count = repeat['count'] as int;
      final prefix = (repeat['prefix'] as String?) ?? '';
      final suffix = (repeat['suffix'] as String?) ?? '';
      return '$prefix${text * count}$suffix';
    }
    final repeatList = value[r'$repeatList'];
    if (repeatList is Map) {
      final item = repeatList['item'];
      final count = repeatList['count'] as int;
      return [for (var i = 0; i < count; i++) expand(item)];
    }
    return {
      for (final entry in value.entries) entry.key: expand(entry.value),
    };
  }
  return value;
}

String categoryName(DocumentErrorCategory category) =>
    category == DocumentErrorCategory.type ? 'TypeError' : 'RangeError';

void runFixtures(String path, {bool skipOldEngineKinds = false}) {
  final root = jsonDecode(File(path).readAsStringSync()) as Map<String, Object?>;
  final cases = root['cases']! as List<Object?>;
  var checked = 0;
  for (final rawCase in cases) {
    final fixture = rawCase! as Map<String, Object?>;
    final id = fixture['id']! as String;
    var expectation = fixture['expect']! as String;
    if (skipOldEngineKinds &&
        (id == 'kind-html-old-engine' || id == 'kind-markdown-old-engine')) {
      // Dart-only extension: the old engine rejects html/markdown; the shared
      // package accepts them (extension-cases.json covers their semantics).
      expectation = 'accept';
    }
    final input = expand(fixture['input']);
    if (expectation == 'accept') {
      late DocumentIr ir;
      expect(
        () => ir = validateDocumentIr(input),
        returnsNormally,
        reason: '$id should be accepted',
      );
      expect(
        () => validateDocumentIr(ir.toJson()),
        returnsNormally,
        reason: '$id toJson should validate again',
      );
    } else {
      final error = fixture['error']! as Map<String, Object?>;
      expect(
        () => validateDocumentIr(input),
        throwsA(
          isA<DocumentValidationException>()
              .having(
                (e) => categoryName(e.category),
                'category',
                error['name'],
              )
              .having((e) => e.message, 'message', error['message']),
        ),
        reason: '$id should be rejected as ${error['name']}: ${error['message']}',
      );
    }
    checked++;
  }
  expect(checked, cases.length);
}

void main() {
  test('Office validation fixtures match engine.js category and message', () {
    runFixtures('reference/validation-cases.json', skipOldEngineKinds: true);
  });

  test('HTML/Markdown extension fixtures match the declared Dart contract', () {
    runFixtures('reference/extension-cases.json');
  });
}
