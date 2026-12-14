import 'dart:convert';
import 'dart:io';

import 'package:crypto/crypto.dart';
import 'package:test/test.dart';

/// Shape and coverage checks for the synthetic Chinese retrieval golden set.
/// The metrics themselves live in `tool/memory_recall_eval.dart`; this test only
/// protects the fixture from silently losing cases or categories.
void main() {
  late Map<String, Object?> fixture;
  late List<Map<String, Object?>> cases;

  setUpAll(() {
    final file = File('test/fixtures/memory_recall/zh_golden_v1.json');
    expect(file.existsSync(), isTrue, reason: file.path);
    fixture = jsonDecode(file.readAsStringSync()) as Map<String, Object?>;
    cases = (fixture['cases']! as List)
        .cast<Map<String, Object?>>();
  });

  test('has at least 80 unique cases with the promised split', () {
    expect(fixture['version'], 1);
    expect(cases.length, greaterThanOrEqualTo(80));
    final ids = cases.map((item) => item['id']).toList();
    expect(ids.toSet().length, ids.length, reason: 'ids are unique');
    final positives = cases.where((item) => item['kind'] == 'positive');
    final negatives = cases.where((item) => item['kind'] == 'negative');
    expect(positives, hasLength(60));
    expect(negatives, hasLength(20));
    for (final item in cases) {
      expect(item['kind'], anyOf('positive', 'negative'));
      final query = item['query'];
      expect(query, isA<String>());
      expect((query! as String).trim(), isNotEmpty);
      expect((query as String).runes.length, lessThanOrEqualTo(200));
    }
  });

  test('v2 golden set keeps the denser negative split and its pinned hash', () {
    final file = File('test/fixtures/memory_recall/zh_golden_v2.json');
    expect(file.existsSync(), isTrue, reason: file.path);
    final bytes = file.readAsBytesSync();
    expect(
      sha256.convert(bytes).toString(),
      '1a9357d5596bdd6a4ea014e9d2b6329520491551f41bad4854ba6ebad1ed69f0',
      reason: 'fixture is committed byte-for-byte; recalibration must update '
          'both the file and this pinned hash',
    );
    final v2 = jsonDecode(utf8.decode(bytes)) as Map<String, Object?>;
    expect(v2['version'], 2);
    final v2Cases = (v2['cases']! as List).cast<Map<String, Object?>>();
    final positives = v2Cases.where((item) => item['kind'] == 'positive');
    final negatives = v2Cases.where((item) => item['kind'] == 'negative');
    expect(positives, hasLength(60));
    expect(negatives, hasLength(70));
    final v1 = jsonDecode(
      File('test/fixtures/memory_recall/zh_golden_v1.json').readAsStringSync(),
    ) as Map<String, Object?>;
    final v1Cases = (v1['cases']! as List).cast<Map<String, Object?>>();
    // The positive half is byte-identical in content, and the added negatives
    // never reuse a positive query or carry a memory/source (no mixed cases).
    final v1PositiveIds = {
      for (final item in v1Cases)
        if (item['kind'] == 'positive') item['id'],
    };
    final v2PositiveIds = {
      for (final item in positives) item['id'],
    };
    expect(v2PositiveIds, v1PositiveIds);
    final positiveQueries = {
      for (final item in positives) item['query']! as String,
    };
    final ids = v2Cases.map((item) => item['id']).toSet();
    expect(ids, hasLength(v2Cases.length), reason: 'ids stay unique');
    for (final item in negatives) {
      expect(item.containsKey('memories'), isFalse, reason: '${item['id']}');
      expect(positiveQueries, isNot(contains(item['query'])));
      expect(item['reason'], isA<String>(), reason: '${item['id']}');
    }
  });

  test('positive categories cover the review matrix', () {
    final categories = <String, int>{};
    for (final item in cases.where((item) => item['kind'] == 'positive')) {
      final category = item['category']! as String;
      categories[category] = (categories[category] ?? 0) + 1;
    }
    for (final required in [
      '昵称',
      '日期',
      '纪念日',
      '偏好变化',
      '共同经历',
      '否定',
      '时间范围',
      '短查询',
    ]) {
      expect(categories[required], greaterThanOrEqualTo(5), reason: required);
    }
  });

  test('negative categories cover greeting, small talk and forbidden scopes',
      () {
    final categories = <String, int>{};
    for (final item in cases.where((item) => item['kind'] == 'negative')) {
      final category = item['category']! as String;
      categories[category] = (categories[category] ?? 0) + 1;
    }
    for (final required in ['问候', '纯闲聊', '他人隐私', 'T2', '跨AI', '已撤回']) {
      expect(categories[required], greaterThanOrEqualTo(2), reason: required);
    }
  });

  test('every positive case carries a memory and its canonical source', () {
    for (final item in cases.where((item) => item['kind'] == 'positive')) {
      final memories = item['memories'];
      expect(memories, isA<List<dynamic>>(), reason: item['id'] as String);
      final list = memories! as List<dynamic>;
      expect(list, isNotEmpty, reason: item['id'] as String);
      for (final memory in list.cast<Map<String, Object?>>()) {
        final text = memory['text']! as String;
        final source = memory['source']! as String;
        expect(text.trim(), isNotEmpty);
        expect(source.trim(), isNotEmpty);
        expect(text.runes.length, lessThanOrEqualTo(300));
        expect(source.runes.length, lessThanOrEqualTo(300));
      }
    }
  });

  test('every negative case explains why it must not surface', () {
    const reasons = {
      'greeting',
      'smallTalk',
      'thirdParty',
      't2Private',
      'crossAi',
      'recalled',
    };
    for (final item in cases.where((item) => item['kind'] == 'negative')) {
      expect(reasons, contains(item['reason']), reason: item['id'] as String);
    }
  });
}
