import 'dart:convert';

import 'package:jingyu_protocol/jingyu_protocol.dart';
import 'package:test/test.dart';

void main() {
  const sample = ClientDiagnosticEvent(
    atMs: 1798545600123,
    module: 'app',
    code: 'ready',
    version: '1.3.1+14',
  );

  test('minimal and complete events round-trip without free text', () {
    for (final payload in [
      sample.toJson(),
      {...sample.toJson(), 'elapsedMs': 0, 'location': 'bootstrap'},
      {...sample.toJson(), 'elapsedMs': 86400000, 'location': 'official_agent'},
    ]) {
      final parsed = ClientDiagnosticEvent.tryParse(
        jsonDecode(jsonEncode(payload)),
      );
      expect(parsed?.toJson(), payload);
    }
  });

  test('upload contract contains only the five approved fields', () {
    final payload =
        jsonDecode(jsonEncode(sample.toUploadJson())) as Map<String, Object?>;
    expect(payload, {'module': 'app', 'code': 'ready', 'version': '1.3.1+14'});
    final parsed = ClientDiagnosticEvent.tryParseUpload(
      payload,
      atMs: sample.atMs,
    );
    expect(parsed?.toUploadJson(), payload);
    expect(
      ClientDiagnosticEvent.tryParseUpload({
        ...payload,
        'atMs': sample.atMs,
      }, atMs: sample.atMs),
      isNull,
      reason: 'local event time must never cross the upload boundary',
    );
  });

  test(
    'reject invalid types, extra fields, stack fragments and arbitrary strings',
    () {
      for (final override in <Map<String, Object?>>[
        {'accountId': 'someone'},
        {'text': 'private'},
        {'stack': 'ignored?'},
        {'module': 'app\n'},
        {'code': 'raw message'},
        {'atMs': '123'},
        {'atMs': -1},
        {'atMs': 1.5},
        {'version': '1.2.3+4\n'},
        {'version': '1.2.3+4/debug'},
        {'version': '1.2.3+12345678901'},
        {'elapsedMs': -1},
        {'elapsedMs': 86400001},
        {'elapsedMs': 1.0},
        {'elapsedMs': null},
        {'location': null},
        {'location': 'lib/path.dart:1'},
        {
          'location': ['app'],
        },
      ]) {
        expect(
          ClientDiagnosticEvent.tryParse({...sample.toJson(), ...override}),
          isNull,
          reason: override.keys.join(),
        );
      }
      for (final invalid in [
        null,
        true,
        'x',
        [],
        {},
        {1: 'a'},
      ]) {
        expect(ClientDiagnosticEvent.tryParse(invalid), isNull);
      }
    },
  );
}
