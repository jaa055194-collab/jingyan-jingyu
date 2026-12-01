import 'package:jingyu_plugin_runtime/jingyu_plugin_runtime.dart';
import 'package:test/test.dart';

void main() {
  group('validatePluginConfigSchema', () {
    test('accepts a bounded object schema and resolves its fields', () {
      final schema = validatePluginConfigSchema(<String, Object?>{
        'type': 'object',
        'required': <Object?>['mode'],
        'properties': <String, Object?>{
          'mode': <String, Object?>{
            'type': 'string',
            'title': '模式',
            'default': 'quiet',
            'enum': <Object?>['quiet', 'loud'],
          },
          'limit': <String, Object?>{
            'type': 'integer',
            'default': 2,
            'minimum': 0,
            'maximum': 4,
          },
        },
      });

      expect(schema.fields.map((field) => field.key), ['mode', 'limit']);
      expect(schema.field('mode')!.required, isTrue);
      expect(schema.field('limit')!.required, isFalse);
      expect(schema.defaults, <String, Object?>{'mode': 'quiet', 'limit': 2});
      expect(schema.validate(schema.defaults), isEmpty);
    });

    test('accepts nullable type markers and default without schema type', () {
      final schema = validatePluginConfigSchema(<String, Object?>{
        'properties': <String, Object?>{
          'note': <String, Object?>{
            'type': <Object?>['string', 'null'],
          },
        },
      });
      expect(schema.validate(const <String, Object?>{'note': null}), isEmpty);
      expect(schema.validate(const <String, Object?>{'note': 'x'}), isEmpty);
    });

    test('required nullable fields allow an explicit null value', () {
      final schema = validatePluginConfigSchema(<String, Object?>{
        'required': const <String>['note'],
        'properties': <String, Object?>{
          'note': <String, Object?>{
            'type': const <String>['string', 'null'],
          },
        },
      });
      expect(schema.validate(const <String, Object?>{'note': null}), isEmpty);
      expect(schema.validate(const <String, Object?>{}), isNotEmpty);
    });

    test(
      'free-form object values remain JSON instead of being rejected as a map',
      () {
        final schema = validatePluginConfigSchema(<String, Object?>{
          'properties': <String, Object?>{
            'payload': <String, Object?>{
              'type': 'object',
              'default': const <String, Object?>{'enabled': true},
            },
          },
        });
        expect(
          schema.validate(const <String, Object?>{
            'payload': <String, Object?>{
              'items': <Object?>[1, true, 'x'],
            },
          }),
          isEmpty,
        );
      },
    );

    test('enum entries themselves must satisfy the declared field type', () {
      expect(
        () => validatePluginConfigSchema(<String, Object?>{
          'properties': <String, Object?>{
            'bad': <String, Object?>{
              'type': 'string',
              'enum': const <Object?>['ok', 1],
            },
          },
        }),
        throwsA(isA<PluginConfigSchemaException>()),
      );
    });

    test('rejects schemas outside the bounded config subset', () {
      for (final (label, schema) in const [
        ('properties 不是对象', <String, Object?>{'properties': 3}),
        (
          '未知类型',
          <String, Object?>{
            'properties': <String, Object?>{
              'x': <String, Object?>{'type': 'date'},
            },
          },
        ),
        (
          'enum 空',
          <String, Object?>{
            'properties': <String, Object?>{
              'x': <String, Object?>{'type': 'string', 'enum': <Object?>[]},
            },
          },
        ),
        (
          '多层嵌套',
          <String, Object?>{
            'properties': <String, Object?>{
              'x': <String, Object?>{
                'type': 'object',
                'properties': <String, Object?>{
                  'deep': <String, Object?>{'type': 'string'},
                },
              },
            },
          },
        ),
        (
          'default 类型不符',
          <String, Object?>{
            'properties': <String, Object?>{
              'x': <String, Object?>{'type': 'boolean', 'default': 'yes'},
            },
          },
        ),
      ]) {
        expect(
          () => validatePluginConfigSchema(schema),
          throwsA(isA<PluginConfigSchemaException>()),
          reason: label,
        );
      }
    });
  });

  group('PluginConfigSchema.validate', () {
    late PluginConfigSchema schema;
    setUp(() {
      schema = validatePluginConfigSchema(<String, Object?>{
        'type': 'object',
        'required': <Object?>['mode'],
        'properties': <String, Object?>{
          'mode': <String, Object?>{
            'type': 'string',
            'enum': <Object?>['quiet', 'loud'],
          },
          'limit': <String, Object?>{
            'type': 'integer',
            'minimum': 1,
            'maximum': 3,
          },
          'flags': <String, Object?>{
            'type': 'array',
            'minItems': 1,
            'maxItems': 2,
            'items': <String, Object?>{
              'type': 'string',
              'enum': <Object?>['a', 'b'],
            },
          },
        },
      });
    });

    test(
      'rejects missing required, wrong type, enum, range and item errors with paths',
      () {
        expect(
          schema
              .validate(const <String, Object?>{'mode': 'quiet'})
              .map((issue) => issue.path),
          isEmpty,
        );
        expect(schema.validate(const <String, Object?>{}).single.path, '/mode');
        expect(
          schema
              .validate(const <String, Object?>{'mode': 'quiet', 'limit': 1.2})
              .single
              .path,
          '/limit',
        );
        expect(
          schema
              .validate(const <String, Object?>{'mode': 'quiet', 'limit': 4})
              .single
              .path,
          '/limit',
        );
        expect(
          schema.validate(const <String, Object?>{'mode': 'x'}).single.path,
          '/mode',
        );
        expect(
          schema
              .validate(const <String, Object?>{
                'mode': 'quiet',
                'flags': <Object?>['a', 'c'],
              })
              .single
              .path,
          '/flags/1',
        );
        expect(
          schema
              .validate(const <String, Object?>{
                'mode': 'quiet',
                'flags': <Object?>[],
              })
              .single
              .path,
          '/flags',
        );
        expect(
          schema
              .validate(const <String, Object?>{'mode': 'quiet', 'extra': true})
              .single
              .path,
          '/extra',
        );
      },
    );
  });
}
