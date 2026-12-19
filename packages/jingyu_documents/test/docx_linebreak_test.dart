import 'dart:convert';
import 'dart:typed_data';

import 'package:archive/archive.dart';
import 'package:crypto/crypto.dart';
import 'package:jingyu_documents/jingyu_documents.dart';
import 'package:test/test.dart';

Future<List<int>> collect(Stream<List<int>> stream) async {
  final builder = BytesBuilder(copy: false);
  await for (final chunk in stream) {
    builder.add(chunk);
  }
  return builder.takeBytes();
}

String documentXml(List<int> bytes) {
  final archive = ZipDecoder().decodeBytes(bytes, verify: true);
  final file = archive.files.firstWhere((f) => f.name == 'word/document.xml');
  return utf8.decode(List<int>.from(file.content));
}

void main() {
  group('DOCX line breaks use <w:br/>', () {
    test('LF, CRLF and CR each become one break inside a single run', () async {
      final ir = const DocxIr(
        title: '多行',
        paragraphs: [
          DocxParagraph(text: '第一行\n第二行'),
          DocxParagraph(text: '甲\r\n乙\r丙'),
          DocxParagraph(text: '\n', style: 'bullet'),
          DocxParagraph(text: '尾随换行\n'),
          DocxParagraph(
            text: '  前导空格\n含 <&> 与 "引号"  ',
            style: 'heading1',
          ),
        ],
      );
      final bytes = await collect(writeDocument(ir));
      final xml = documentXml(bytes);

      expect(
        xml,
        contains(
          '<w:r><w:t xml:space="preserve">第一行</w:t><w:br/>'
          '<w:t xml:space="preserve">第二行</w:t></w:r>',
        ),
      );
      // CRLF is a single break; lone CR is also a break.
      expect(
        xml,
        contains(
          '<w:r><w:t xml:space="preserve">甲</w:t><w:br/>'
          '<w:t xml:space="preserve">乙</w:t><w:br/>'
          '<w:t xml:space="preserve">丙</w:t></w:r>',
        ),
      );
      // A break-only paragraph is a run with no w:t.
      expect(xml, contains('<w:r><w:br/></w:r>'));
      // A trailing break is preserved after the last text segment.
      expect(
        xml,
        contains(
          '<w:r><w:t xml:space="preserve">尾随换行</w:t><w:br/></w:r>',
        ),
      );
      // Leading/trailing spaces stay in xml:space="preserve" segments and the
      // heading style is still applied.
      expect(
        xml,
        contains(
          '<w:pStyle w:val="Heading1"/></w:pPr>'
          '<w:r><w:t xml:space="preserve">  前导空格</w:t><w:br/>'
          '<w:t xml:space="preserve">含 &lt;&amp;&gt; 与 "引号"  </w:t></w:r>',
        ),
      );
      // No literal control newline/CR survives inside the XML (they are all
      // represented as breaks or character references, never raw CR).
      expect(xml.contains('\r'), isFalse);
      expect(
        RegExp(r'<w:t[^>]*>[^<]*\n[^<]*</w:t>').hasMatch(xml),
        isFalse,
      );
    });

    test('deterministic and does not depend on chunk size', () async {
      final ir = const DocxIr(
        title: '标题',
        paragraphs: [
          DocxParagraph(text: '一\n二\n三'),
          DocxParagraph(text: '四\r\n五', style: 'bullet'),
        ],
      );
      final a = await collect(writeDocument(ir));
      final b = await collect(writeDocument(ir, chunkSize: 17));
      expect(a, b);
    });

    test('invalid XML characters after a break still fail with a controlled '
        'DocumentWriteException', () async {
      final ir = const DocxIr(
        title: '标题',
        paragraphs: [DocxParagraph(text: 'ok\nbad\u0001')],
      );
      await expectLater(
        collect(writeDocument(ir)),
        throwsA(isA<DocumentWriteException>()),
      );
    });

    test('text without line breaks keeps the D0 sample bytes unchanged',
        () async {
      // D0 sample DOCX (docs/r3/d0/decision.md §6), no newline in its text.
      final json = {
        'schemaVersion': 1,
        'kind': 'docx',
        'title': '鲸言鲸语 R3 文档引擎样件 <Q4> & 复核',
        'paragraphs': [
          {'text': '目标：离线生成并预览真实 OOXML 文档。', 'style': 'heading1'},
          {
            'text': '本周完成五格式 IR 校验、估算、流式字节输出与受限预览；'
                '中文长段落、特殊字符 <&> 与换行都按原文保留。',
            'style': 'body',
          },
          {
            'text': 'DOCX 使用最小 OOXML 模板，标题与列表可继续编辑。',
            'style': 'bullet',
          },
          {
            'text': '旧 RTF 保持原格式读取与下载，不改写为其他格式。',
            'style': 'bullet',
          },
          {'text': '下一步：在 Office / LibreOffice 与 Android 设备上复核。', 'style': 'body'},
        ],
      };
      final bytes = await collect(writeDocument(validateDocumentIr(json)));
      expect(
        sha256.convert(bytes).toString(),
        '1ead27a7e1b25ea42d53046e3415daf4dc346ae436958c0d050d5f168d2a217e',
      );
    });
  });
}
