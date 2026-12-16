// Verifies reference/extension-cases.json against the Dart package's own
// HTML/Markdown declaration (Dart-only extension; NOT engine.js semantics).
//
// Run from packages/jingyu_documents:
//   dart reference/tools/verify_extensions.dart
//
// The script imports the source files directly so it does not depend on the
// package's library entry point or on generated test files.
import 'dart:convert';
import 'dart:io';

import 'package:jingyu_documents/src/errors.dart';
import 'package:jingyu_documents/src/validation.dart';

final _scriptFile = File.fromUri(Platform.script);
File _findFixture() {
  final candidates = <File>[
    File.fromUri(_scriptFile.parent.parent.uri.resolve('extension-cases.json')),
    File('reference/extension-cases.json'),
    File('packages/jingyu_documents/reference/extension-cases.json'),
  ];
  for (final file in candidates) {
    if (file.existsSync()) return file;
  }
  stderr.writeln('extension-cases.json not found; run from packages/jingyu_documents');
  exit(2);
}

Object? _clone(Object? value) {
  if (value is Map) {
    return <String, Object?>{
      for (final entry in value.entries) entry.key as String: _clone(entry.value),
    };
  }
  if (value is List) return [for (final item in value) _clone(item)];
  return value;
}

Object? _expand(Object? value) {
  if (value is Map) {
    final keys = value.keys.toList();
    if (keys.length == 1 && keys.single == r'$repeat') {
      final spec = value[r'$repeat'] as Map;
      final text = spec['text'] as String;
      final count = spec['count'] as int;
      final prefix = (spec['prefix'] as String?) ?? '';
      final suffix = (spec['suffix'] as String?) ?? '';
      return prefix + List.filled(count, text).join() + suffix;
    }
    if (keys.length == 1 && keys.single == r'$repeatList') {
      final spec = value[r'$repeatList'] as Map;
      final count = spec['count'] as int;
      final item = _expand(spec['item']);
      return [for (var i = 0; i < count; i++) _clone(item)];
    }
    return <String, Object?>{
      for (final entry in value.entries) entry.key as String: _expand(entry.value),
    };
  }
  if (value is List) return [for (final item in value) _expand(item)];
  return value;
}

bool _deepEquals(Object? a, Object? b) {
  if (a is Map && b is Map) {
    if (a.length != b.length) return false;
    for (final key in a.keys) {
      if (!b.containsKey(key) || !_deepEquals(a[key], b[key])) return false;
    }
    return true;
  }
  if (a is List && b is List) {
    if (a.length != b.length) return false;
    for (var i = 0; i < a.length; i++) {
      if (!_deepEquals(a[i], b[i])) return false;
    }
    return true;
  }
  return a == b;
}

String _short(Object? value) {
  final text = jsonEncode(value);
  return text.length <= 160 ? text : '${text.substring(0, 160)}...';
}

var _checks = 0;
var _passed = 0;
final _failures = <String>[];

void _check(String label, void Function() body) {
  _checks++;
  try {
    body();
    _passed++;
  } on Object catch (error) {
    _failures.add('$label: $error');
  }
}

void _expectAccept(String label, Map<String, dynamic> entry, bool roundTrip) {
  final input = _expand(entry['input']);
  final expected = _expand(entry['output']);
  late final Object? actual;
  try {
    final ir = validateDocumentIr(input);
    actual = ir.toJson();
    if (roundTrip) {
      final again = validateDocumentIr(actual).toJson();
      if (!_deepEquals(again, actual)) {
        throw StateError('round-trip mismatch: ${_short(again)} != ${_short(actual)}');
      }
    }
  } on DocumentValidationException catch (error) {
    throw StateError('unexpected validation error (${error.category.name}): ${error.message}');
  }
  if (!_deepEquals(actual, expected)) {
    throw StateError('output mismatch:\n  actual   ${_short(actual)}\n  expected ${_short(expected)}');
  }
}

void _expectReject(String label, Map<String, dynamic> entry) {
  final input = _expand(entry['input']);
  final error = entry['error'] as Map;
  final expectedName = error['name'] as String;
  final expectedMessage = error['message'] as String;
  final expectedCategory = expectedName == 'TypeError'
      ? DocumentErrorCategory.type
      : DocumentErrorCategory.range;
  try {
    validateDocumentIr(input);
  } on DocumentValidationException catch (caught) {
    if (caught.category != expectedCategory || caught.message != expectedMessage) {
      throw StateError(
        'error mismatch: actual ${caught.category.name}("${caught.message}") '
        '!= expected ${expectedCategory.name}("$expectedMessage")',
      );
    }
    return;
  } on Object catch (other) {
    throw StateError('wrong exception type: ${other.runtimeType}: $other');
  }
  throw StateError('expected $expectedName("$expectedMessage") but validation accepted the input');
}

void main() {
  final fixture = jsonDecode(_findFixture().readAsStringSync()) as Map<String, dynamic>;

  for (final sample in (fixture['samples'] as List).cast<Map<String, dynamic>>()) {
    _check('sample/${sample['id']}', () => _expectAccept('sample/${sample['id']}', sample, true));
  }
  for (final item in (fixture['cases'] as List).cast<Map<String, dynamic>>()) {
    final id = item['id'] as String;
    _check('case/$id', () {
      if (item['expect'] == 'accept') {
        _expectAccept('case/$id', item, true);
      } else {
        _expectReject('case/$id', item);
      }
    });
  }

  stdout.writeln(
    'extension fixtures verified against Dart validation.dart: '
    '$_passed/$_checks checks passed, ${_failures.length} failed',
  );
  for (final failure in _failures) {
    stdout.writeln('  FAIL $failure');
  }
  if (_failures.isNotEmpty) exitCode = 1;
}
