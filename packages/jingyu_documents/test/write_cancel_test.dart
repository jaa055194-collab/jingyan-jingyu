import 'dart:typed_data';

import 'package:jingyu_documents/jingyu_documents.dart';
import 'package:jingyu_documents/src/writers.dart';
import 'package:test/test.dart';

Future<List<List<int>>> collect(Stream<List<int>> stream) async {
  final chunks = <List<int>>[];
  await for (final chunk in stream) {
    chunks.add(chunk);
  }
  return chunks;
}

Future<Uint8List> bytesOf(Stream<List<int>> stream) async {
  final builder = BytesBuilder(copy: false);
  await for (final chunk in stream) {
    builder.add(chunk);
  }
  return builder.takeBytes();
}

Map<String, Object?> bigDocxJson() => {
      'schemaVersion': 1,
      'kind': 'docx',
      'title': '大文档取消样例',
      'paragraphs': [
        for (var i = 0; i < 400; i++)
          {'text': '第$i段 ${'鲸言鲸语流式文档引擎中文长段落' * 20}'},
      ],
    };

void main() {
  final docx = validateDocumentIr(bigDocxJson()) as DocxIr;

  test('without a cancel token chunks are exact chunkSize except the last', () async {
    final chunks = await collect(writeDocument(docx, chunkSize: 4096));
    expect(chunks.length, greaterThan(1));
    for (var i = 0; i < chunks.length; i++) {
      expect(chunks[i], isNotEmpty);
      if (i < chunks.length - 1) {
        expect(chunks[i].length, 4096);
      } else {
        expect(chunks[i].length, inInclusiveRange(1, 4096));
      }
    }
    final direct = <int>[];
    for (final chunk in writeDocxBytes(docx)) {
      direct.addAll(chunk);
    }
    expect(
      chunks.expand((c) => c).toList(),
      direct,
      reason: 'streaming wrapper must not change bytes',
    );
  });

  test('invalid chunkSize is rejected as DocumentWriteException', () async {
    await expectLater(
      writeDocument(docx, chunkSize: 0).toList(),
      throwsA(isA<DocumentWriteException>()),
    );
    await expectLater(
      writeDocument(docx, chunkSize: -1).toList(),
      throwsA(isA<DocumentWriteException>()),
    );
  });

  test('pre-cancelled token emits no chunk and throws DocumentCancelledException',
      () async {
    final token = DocumentCancelToken()..cancel();
    final emitted = <int>[];
    var threw = false;
    try {
      await for (final chunk in writeDocument(docx, cancel: token)) {
        emitted.addAll(chunk);
      }
    } on DocumentCancelledException {
      threw = true;
    }
    expect(threw, isTrue);
    expect(emitted, isEmpty);
  });

  test('cancelling after the first chunk stops a large highly-compressible DOCX',
      () async {
    final token = DocumentCancelToken();
    final full = await bytesOf(writeDocument(docx, chunkSize: 65536));
    expect(full.length, greaterThan(4096));

    final chunks = <List<int>>[];
    var threw = false;
    try {
      await for (final chunk in writeDocument(
        docx,
        cancel: token,
        chunkSize: 65536,
      )) {
        chunks.add(chunk);
        if (chunks.length == 1) token.cancel();
      }
    } on DocumentCancelledException {
      threw = true;
    }
    expect(threw, isTrue, reason: 'cancelled token must surface an error');
    expect(chunks, hasLength(1));
    expect(chunks.single.length, lessThanOrEqualTo(512));
    final received = chunks.single.length;
    expect(
      received,
      lessThan(full.length),
      reason: 'incomplete output must not be a full document',
    );
    expect(token.isCancelled, isTrue);
  });

  test('small chunkSize below cancellation slice still caps chunks', () async {
    final token = DocumentCancelToken();
    final chunks = <List<int>>[];
    var threw = false;
    try {
      await for (final chunk in writeDocument(
        docx,
        cancel: token,
        chunkSize: 64,
      )) {
        chunks.add(chunk);
        if (chunks.length == 2) token.cancel();
      }
    } on DocumentCancelledException {
      threw = true;
    }
    expect(threw, isTrue);
    expect(chunks, hasLength(2));
    expect(chunks.every((c) => c.length <= 64), isTrue);
  });

  test('five formats produce the same bytes through the public stream', () async {
    final irs = <DocumentIr>[
      docx,
      validateDocumentIr({
        'schemaVersion': 1,
        'kind': 'xlsx',
        'sheets': [
          {
            'name': '表1',
            'rows': [
              ['a', 1, {'formula': 'SUM(B1:B1)'}],
            ],
          },
        ],
      }),
      validateDocumentIr({
        'schemaVersion': 1,
        'kind': 'pptx',
        'slides': [
          {
            'title': '标题',
            'bullets': ['要点'],
          },
        ],
      }),
      validateDocumentIr({
        'schemaVersion': 1,
        'kind': 'html',
        'title': '标题',
        'blocks': [
          {'type': 'paragraph', 'text': '<&>'},
        ],
      }),
      validateDocumentIr({
        'schemaVersion': 1,
        'kind': 'markdown',
        'text': '# 标题\n\n原文 <&> \r\n',
      }),
    ];
    for (final ir in irs) {
      final viaStream = await bytesOf(writeDocument(ir));
      final viaWriter = switch (ir) {
        DocxIr() => _collect(writeDocxBytes(ir)),
        XlsxIr() => _collect(writeXlsxBytes(ir)),
        PptxIr() => _collect(writePptxBytes(ir)),
        HtmlIr() => _collect(writeHtmlBytes(ir)),
        MarkdownIr() => _collect(writeMarkdownBytes(ir)),
      };
      expect(viaStream, viaWriter, reason: ir.kind);
      final again = await bytesOf(writeDocument(ir, chunkSize: 7));
      expect(again, viaStream, reason: '${ir.kind} chunk size independence');
    }
  });
}

List<int> _collect(Iterable<List<int>> chunks) {
  final out = <int>[];
  for (final chunk in chunks) {
    out.addAll(chunk);
  }
  return out;
}
