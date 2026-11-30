import 'dart:convert';

import 'package:client_flutter/features/ai_config/persona_card_import.dart';
import 'package:client_flutter/features/ai_config/persona_card_v2.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:jingyu_core/jingyu_core.dart';

Map<String, Object?> sample(int index) => {
  'user': '用户第 $index 句',
  'ai': '她第 $index 句',
};

Map<String, Object?> v2Json({
  int samples = 5,
  List<String> habits = const ['句尾常带“嗯”'],
  List<String> avoid = const ['作为一个 AI'],
  String routine = '07:30–08:30 起床，23:00 左右睡',
  List<Map<String, Object?>> hobbies = const [
    {'name': '养多肉', 'unit': '株'},
  ],
  List<String> places = const ['楼下的咖啡馆'],
  List<String> smallThings = const ['楼下的猫又来了'],
  int closeness = 3,
  List<String> rememberWhen = const ['下雨天'],
  String policy = 'judge',
  bool force = true,
}) => {
  'version': 2,
  'voice': {
    'samples': [for (var i = 0; i < samples; i++) sample(i)],
    'habits': habits,
    'avoid': avoid,
  },
  'life': {
    'routine': routine,
    'hobbies': hobbies,
    'places': places,
    'small_things': smallThings,
  },
  'proactive': {'closeness': closeness, 'remember_when': rememberWhen},
  'reply': {'policy': policy, 'force_after_skips': force},
};

Map<String, Object?> legacyCard({
  Map<String, Object?> p0 = const {'name': 'Nora'},
  Map<String, Object?>? p1,
  Map<String, Object?>? p2,
}) => {
  'format': personaCardFormat,
  'p0': p0,
  'p1': p1 ?? const {'style': 'warm'},
  'p2': p2 ?? const {'mood': 'calm'},
};

void main() {
  group('PersonaCardV2Document', () {
    test('parses v2 with all fields and keeps legacy layers', () {
      final doc = PersonaCardV2Document.parseText(
        jsonEncode({...legacyCard(), 'v2': v2Json()}),
      );
      expect(doc.hasLegacy, isTrue);
      expect(doc.hasV2, isTrue);
      expect(doc.legacy!.p0, {'name': 'Nora'});
      final v2 = doc.v2!;
      expect(v2.voice!.samples, hasLength(5));
      expect(v2.voice!.habits, ['句尾常带“嗯”']);
      expect(v2.life!.routine, contains('07:30'));
      expect(v2.life!.hobbies.single.unit, '株');
      expect(v2.proactive!.closeness, 3);
      expect(v2.reply.policy, ReplyPolicy.judge);
      expect(v2.reply.forceAfterSkips, isTrue);
      expect(doc.toJson()['format'], isNull);
      expect(doc.toJson()['v2'], isNotNull);
    });

    test('old card without v2 still parses and round-trips', () {
      final doc = PersonaCardV2Document.parseText(jsonEncode(legacyCard()));
      expect(doc.hasV2, isFalse);
      expect(doc.legacy!.p1, {'style': 'warm'});
      final text = doc.toJsonText();
      expect(text, contains('"p0"'));
      expect(text, isNot(contains('"v2"')));
    });

    test('host-storage form p0/p1/p2/v2 without format parses', () {
      final doc = PersonaCardV2Document.parseText(
        jsonEncode({
          'p0': {'name': 'Nora'},
          'p1': {'style': 'warm'},
          'p2': {'mood': 'calm'},
          'v2': v2Json(),
        }),
      );
      expect(doc.hasLegacy, isTrue);
      expect(doc.v2!.life!.smallThings, ['楼下的猫又来了']);
    });

    test('v2-only document is accepted for JSON fallback editing', () {
      final doc = PersonaCardV2Document.parseText(
        jsonEncode({'v2': v2Json()}),
      );
      expect(doc.hasLegacy, isFalse);
      expect(doc.v2, isNotNull);
      expect(doc.toJson().keys, ['v2']);
    });

    test('accepts minimal v2 subobjects exposed by the shared model', () {
      final doc = PersonaCardV2Document.parseText(
        jsonEncode({
          'p0': {'name': 'Nora'},
          'p1': {'style': 'warm'},
          'p2': {'mood': 'calm'},
          'v2': {
            'version': 2,
            'reply': {'policy': 'always'},
          },
        }),
      );
      expect(doc.v2!.voice, isNull);
      expect(doc.v2!.reply.policy, ReplyPolicy.always);
      expect(doc.v2!.reply.forceAfterSkips, isTrue);
    });

    test('rejects fewer than 5 or more than 20 dialogue samples', () {
      for (final count in [0, 4, 21]) {
        expect(
          () => PersonaCardV2Document.parseText(
            jsonEncode({...legacyCard(), 'v2': v2Json(samples: count)}),
          ),
          throwsA(isA<FormatException>()),
          reason: 'samples=$count',
        );
      }
    });

    test('rejects invalid values, unknown fields and wrong version', () {
      final invalid = <Map<String, Object?>>[
        {...legacyCard(), 'v2': {...v2Json(), 'version': 1}},
        {...legacyCard(), 'v2': {...v2Json(), 'unknown': true}},
        {
          ...legacyCard(),
          'v2': {
            ...v2Json(),
            'proactive': {'closeness': 6, 'remember_when': <String>[]},
          },
        },
        {
          ...legacyCard(),
          'v2': {
            ...v2Json(),
            'reply': {'policy': 'sometimes', 'force_after_skips': true},
          },
        },
        {
          ...legacyCard(),
          'v2': {
            ...v2Json(),
            'voice': {
              'samples': [sample(0)],
              'habits': <String>[],
              'avoid': <String>[],
            },
          },
        },
        {...legacyCard(), 'v2': v2Json()..['life'] = {'routine': 'x', 'hobbies': 'no'}},
        {...legacyCard(), 'extra': true},
      ];
      for (final value in invalid) {
        expect(
          () => PersonaCardV2Document.parseText(jsonEncode(value)),
          throwsA(isA<FormatException>()),
          reason: '$value',
        );
      }
    });

    test('rejects duplicate keys, BOM, invalid UTF-8 and oversize input', () {
      final duplicate =
          '{"format":"$personaCardFormat","p0":{"a":"1","a":"2"},'
          '"p1":{"a":"b"},"p2":{"a":"b"}}';
      expect(
        () => PersonaCardV2Document.parseText(duplicate),
        throwsA(isA<FormatException>()),
      );
      expect(
        () => PersonaCardV2Document.parseBytes([
          0xEF, 0xBB, 0xBF, ...utf8.encode(jsonEncode(legacyCard())),
        ]),
        throwsA(isA<FormatException>()),
      );
      expect(
        () => PersonaCardV2Document.parseBytes([0xFF, 0xFE]),
        throwsA(isA<FormatException>()),
      );
      expect(
        () => PersonaCardV2Document.parseBytes(
          List<int>.filled(personaV2MaxBytes + 1, 0x20),
        ),
        throwsA(isA<FormatException>()),
      );
    });

    test('never echoes persona content in failure messages', () {
      try {
        PersonaCardV2Document.parseText(
          jsonEncode({
            ...legacyCard(),
            'v2': {
              ...v2Json(),
              'proactive': {'closeness': 9, 'remember_when': 'secret-sentinel'},
            },
          }),
        );
        fail('expected rejection');
      } on FormatException catch (error) {
        expect(error.message, isNot(contains('secret-sentinel')));
      }
    });
  });
}
