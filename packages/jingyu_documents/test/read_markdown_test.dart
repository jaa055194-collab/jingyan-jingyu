import 'dart:convert';

import 'package:jingyu_documents/jingyu_documents.dart';
import 'package:test/test.dart';

import 'read_support.dart';

void main() {
  group('Markdown source preservation', () {
    test('source is returned verbatim and re-encodes to the same bytes',
        () async {
      const text = '# 标题\r\n\r\n- 项  \n  续行\t制表\n\n```dart\nfinal x = 1;\n```\n';
      final ir = validateDocumentIr({
        'schemaVersion': 1,
        'kind': 'markdown',
        'text': text,
      });
      final bytes = await writeBytes(ir);
      final read = readMarkdown(bytes);
      expect(read.toJson(), ir.toJson());
      expect(read.text, text);
      expect(utf8.encode(read.text), bytes);
      expect(readDocument(bytes).kind, 'markdown');
      expect(buildPreviewModel(read), buildPreviewModel(ir));
    });

    test('Markdown syntax and HTML-like text are never interpreted', () {
      const text = '<script>alert(1)</script> & <img src=x> *bold* '
          '[link](javascript:alert(1)) <div>raw</div>\n\n- list\n';
      final read = readMarkdown(u8(text));
      expect(read.text, text);
      final ir = validateDocumentIr({
        'schemaVersion': 1,
        'kind': 'markdown',
        'text': text,
      });
      expect(read.toJson(), ir.toJson());
    });

    test('BOM is preserved as U+FEFF and round-trips to the BOM bytes', () async {
      final bytes = <int>[0xEF, 0xBB, 0xBF, ...u8('# 带BOM\n')];
      final read = readMarkdown(bytes);
      expect(read.text, '\uFEFF# 带BOM\n');
      expect(utf8.encode(read.text), bytes);
      // A JSON IR with a leading U+FEFF encodes back to the same bytes.
      final ir = validateDocumentIr({
        'schemaVersion': 1,
        'kind': 'markdown',
        'text': '\uFEFF# 带BOM\n',
      });
      expect(await writeBytes(ir), bytes);
    });

    test('U+0085, U+FFFE, emoji and empty source are allowed', () {
      const text = 'a\u0085b \uFFFEC 😀\n';
      final read = readMarkdown(u8(text));
      expect(read.text, text);
      expect(utf8.encode(read.text), u8(text));
      expect(readMarkdown(const <int>[]).text, '');
      expect(
        (readDocument(const <int>[], format: DocumentReadFormat.markdown)
                as MarkdownIr)
            .text,
        '',
      );
    });
  });

  group('Markdown rejections', () {
    test('invalid UTF-8 and UTF-16 BOM are xml errors', () {
      for (final bytes in <List<int>>[
        [0x80],
        [0xC0, 0xAF],
        [0xED, 0xA0, 0x80],
        [0xE4, 0xB8],
        [...u8('# ok\n'), 0xFF],
        [0xFF, 0xFE, 0x23, 0x00],
        [0xFE, 0xFF, 0x00, 0x23],
      ]) {
        final error = readFailure(bytes, DocumentReadFormat.markdown);
        expect(error.category, DocumentReadCategory.xml, reason: '$bytes');
        expect(error.message, contains('UTF-8'));
      }
    });

    test('C0 control characters are unsupported; tab/LF/CR are allowed', () {
      for (final text in ['a\u0000b', 'a\u0001b', 'a\u0008b', 'a\u000Bb', 'a\u000Cb', 'a\u001Fb']) {
        final error = readFailure(u8(text), DocumentReadFormat.markdown);
        expect(
          error.category,
          DocumentReadCategory.unsupported,
          reason: text.codeUnits.toString(),
        );
        expect(error.message, contains('控制字符'));
      }
      expect(readMarkdown(u8('a\tb\nc\rd')).text, 'a\tb\nc\rd');
    });

    test('over 2,000,000 UTF-16 code units is a budget error', () {
      final max = 'x' * 2000000;
      expect(readMarkdown(u8(max)).text.length, 2000000);
      final error = readFailure(
        u8('x' * 2000001),
        DocumentReadFormat.markdown,
      );
      expect(error.category, DocumentReadCategory.budget);
      expect(error.message, contains('过长'));
    });

    test('over 4 MiB UTF-8 (within 2M units) is a budget error', () {
      // 1,398,101 CJK chars = 4,194,303 bytes; + 'a' = exactly 4 MiB.
      final exact = '${'中' * 1398101}a';
      expect(utf8.encode(exact).length, 4 * 1024 * 1024);
      expect(readMarkdown(u8(exact)).text, exact);
      final over = '${exact}a';
      expect(utf8.encode(over).length, 4 * 1024 * 1024 + 1);
      final error = readFailure(u8(over), DocumentReadFormat.markdown);
      expect(error.category, DocumentReadCategory.budget);
      expect(error.message, contains('4MiB'));
      // 2,000,000 CJK chars are within the unit limit but 6,000,000 bytes.
      final tooManyBytes = '中' * 2000000;
      final byteError = readFailure(
        u8(tooManyBytes),
        DocumentReadFormat.markdown,
      );
      expect(byteError.category, DocumentReadCategory.budget);
    });

    test('input, node and time budgets apply before format parsing', () {
      final bytes = u8('# 标题\n');
      final inputError = readFailure(
        bytes,
        DocumentReadFormat.markdown,
        limits: DocumentReadLimits(maxInputBytes: bytes.length - 1),
      );
      expect(inputError.category, DocumentReadCategory.budget);
      final timeError = readFailure(
        bytes,
        DocumentReadFormat.markdown,
        limits: const DocumentReadLimits(timeBudget: Duration.zero),
      );
      expect(timeError.category, DocumentReadCategory.budget);
    });
  });
}
