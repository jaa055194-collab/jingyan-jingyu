import 'dart:convert';
import 'dart:typed_data';

import 'package:archive/archive.dart';
import 'package:client_flutter/features/plugins/plugin_document.dart';
import 'package:flutter_test/flutter_test.dart';

const docxMime =
    'application/vnd.openxmlformats-officedocument.wordprocessingml.document';
const xlsxMime =
    'application/vnd.openxmlformats-officedocument.spreadsheetml.sheet';
const pptxMime =
    'application/vnd.openxmlformats-officedocument.presentationml.presentation';
const _defaultData = Object();

List<int> _ooxmlBytes(String mime) {
  final mainPart = switch (mime) {
    docxMime => 'word/document.xml',
    xlsxMime => 'xl/workbook.xml',
    pptxMime => 'ppt/presentation.xml',
    _ => throw ArgumentError(mime),
  };
  final archive = Archive()
    ..addFile(ArchiveFile('[Content_Types].xml', 4, utf8.encode('<xml>')))
    ..addFile(ArchiveFile('_rels/.rels', 4, utf8.encode('<xml>')))
    ..addFile(ArchiveFile(mainPart, 4, utf8.encode('<xml>')));
  return ZipEncoder().encode(archive)!;
}

String _ooxmlBase64(String mime) => base64Encode(_ooxmlBytes(mime));

Map<String, Object?> _params({
  Object? name = 'report.docx',
  String mime = docxMime,
  Object? dataBase64 = _defaultData,
  Object? previewTitle = 'Quarterly report',
  Object? previewLines = const <String>['Revenue', 'Costs'],
}) => <String, Object?>{
  'name': name,
  'mime': mime,
  'dataBase64': identical(dataBase64, _defaultData)
      ? _ooxmlBase64(mime)
      : dataBase64,
  'previewTitle': previewTitle,
  'previewLines': previewLines,
};

void main() {
  test('decodes each supported OOXML MIME with its matching extension', () {
    final cases = <(String, String)>[
      ('report.docx', docxMime),
      ('book.xlsx', xlsxMime),
      ('slides.pptx', pptxMime),
    ];
    for (final (name, mime) in cases) {
      final payload = PluginDocumentPayload.fromBridgeParams(
        _params(name: name, mime: mime),
      );
      expect(payload.name, name);
      expect(payload.mime, mime);
      expect(payload.bytes.take(4), <int>[0x50, 0x4b, 0x03, 0x04]);
      expect(payload.previewTitle, 'Quarterly report');
      expect(payload.previewLines, <String>['Revenue', 'Costs']);
    }
  });

  test('rejects path-like, empty and extensionless names', () {
    final names = <Object?>[
      '',
      'report',
      '../report.docx',
      'folder/report.docx',
      r'folder\report.docx',
      'C:report.docx',
      '.docx',
      'report.docx\n',
      null,
      7,
    ];
    for (final name in names) {
      expect(
        () => PluginDocumentPayload.fromBridgeParams(_params(name: name)),
        throwsArgumentError,
        reason: '$name',
      );
    }
  });

  test('rejects unsupported MIME and MIME extension mismatches', () {
    final cases = <(String, String)>[
      ('report.docx', 'application/pdf'),
      ('report.xlsx', docxMime),
      ('report.docx', xlsxMime),
      ('report.pptx', xlsxMime),
      ('report.xlsx', pptxMime),
    ];
    for (final (name, mime) in cases) {
      expect(
        () => PluginDocumentPayload.fromBridgeParams(
          _params(name: name, mime: mime),
        ),
        throwsArgumentError,
        reason: '$name / $mime',
      );
    }
  });

  test('rejects malformed or non-string base64', () {
    for (final value in <Object?>[
      'not base64!',
      null,
      42,
      <int>[1, 2],
    ]) {
      expect(
        () =>
            PluginDocumentPayload.fromBridgeParams(_params(dataBase64: value)),
        throwsArgumentError,
        reason: '$value',
      );
    }
  });

  test('accepts a valid OOXML package within 40 KiB and rejects other sizes', () {
    final valid = _ooxmlBytes(docxMime);
    final one = PluginDocumentPayload.fromBridgeParams(_params());
    expect(one.bytes, isNotEmpty);
    expect(one.bytes.length, lessThanOrEqualTo(40 * 1024));
    final padded = <int>[
      ...valid,
      ...List<int>.filled(40 * 1024 - valid.length, 0),
    ];
    final largest = PluginDocumentPayload.fromBridgeParams(
      _params(dataBase64: base64Encode(padded)),
    );
    expect(largest.bytes, hasLength(40 * 1024));

    for (final size in <int>[0, 40 * 1024 + 1]) {
      expect(
        () => PluginDocumentPayload.fromBridgeParams(
          _params(dataBase64: base64Encode(List<int>.filled(size, 1))),
        ),
        throwsArgumentError,
        reason: '$size bytes',
      );
    }
  });

  test('bounds preview title to 256 UTF-16 code units', () {
    expect(
      PluginDocumentPayload.fromBridgeParams(_params(previewTitle: 'x' * 256))
          .previewTitle,
      hasLength(256),
    );
    for (final value in <Object?>['x' * 257, null, 5]) {
      expect(
        () => PluginDocumentPayload.fromBridgeParams(
          _params(previewTitle: value),
        ),
        throwsArgumentError,
      );
    }
  });

  test('bounds preview lines to 200 strings and 16000 total code units', () {
    final atLineLimit = List<String>.filled(200, 'x');
    expect(
      PluginDocumentPayload.fromBridgeParams(_params(previewLines: atLineLimit))
          .previewLines,
      hasLength(200),
    );
    expect(
      PluginDocumentPayload.fromBridgeParams(
        _params(previewLines: <String>['x' * 8000, 'y' * 8000]),
      ).previewLines,
      hasLength(2),
    );

    final invalid = <Object?>[
      List<String>.filled(201, 'x'),
      <String>['x' * 8000, 'y' * 8001],
      <Object?>['valid', 7],
      'not a list',
      null,
    ];
    for (final value in invalid) {
      expect(
        () => PluginDocumentPayload.fromBridgeParams(
          _params(previewLines: value),
        ),
        throwsArgumentError,
      );
    }
  });

  test('decoded bytes and preview lines cannot mutate bridge-owned lists', () {
    final lines = <String>['first'];
    final payload = PluginDocumentPayload.fromBridgeParams(
      _params(previewLines: lines),
    );
    lines.add('second');
    expect(payload.previewLines, <String>['first']);
    expect(() => payload.previewLines.add('third'), throwsUnsupportedError);
    expect(() => payload.bytes[0] = 0, throwsUnsupportedError);
    expect(payload.bytes, isA<Uint8List>());
  });

  test('rejects arbitrary bytes and ZIPs missing required OOXML parts', () {
    expect(
      () => PluginDocumentPayload.fromBridgeParams(
        _params(dataBase64: base64Encode(<int>[1, 2, 3, 4])),
      ),
      throwsArgumentError,
    );
    final archive = Archive()
      ..addFile(ArchiveFile('other.txt', 4, utf8.encode('text')));
    final bytes = ZipEncoder().encode(archive)!;
    expect(
      () => PluginDocumentPayload.fromBridgeParams(
        _params(dataBase64: base64Encode(bytes)),
      ),
      throwsArgumentError,
    );
  });
}
