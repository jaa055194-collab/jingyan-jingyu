import 'package:jingyu_documents/jingyu_documents.dart';
import 'package:test/test.dart';

void main() {
  group('buildPreviewModel', () {
    test('keeps malicious text as plain data, never pre-rendered HTML', () {
      final xlsx = validateDocumentIr({
        'schemaVersion': 1,
        'kind': 'xlsx',
        'sheets': [
          {
            'name': '<img src=x onerror=alert(1)>',
            'rows': [
              ['<script>alert(1)</script>'],
            ],
          },
        ],
      });
      final model = buildPreviewModel(xlsx);
      final sheets = model['sheets']! as List<Object?>;
      final sheet = sheets.single! as Map<String, Object?>;
      expect(sheet['name'], '<img src=x onerror=alert(1)>');
      final rows = sheet['rows']! as List<Object?>;
      expect((rows.single! as List<Object?>).single, '<script>alert(1)</script>');
      expect(model.containsKey('html'), isFalse);

      final html = validateDocumentIr({
        'schemaVersion': 1,
        'kind': 'html',
        'title': '<script>alert(1)</script>',
        'blocks': [
          {'type': 'paragraph', 'text': '<img src=x onerror=alert(2)>'},
        ],
      });
      final htmlModel = buildPreviewModel(html);
      expect(htmlModel['title'], '<script>alert(1)</script>');
      final blocks = htmlModel['blocks']! as List<Object?>;
      expect(
        (blocks.single! as Map<String, Object?>)['text'],
        '<img src=x onerror=alert(2)>',
      );
      expect(htmlModel.containsKey('html'), isFalse);
    });

    test('workbook preview keeps formula objects and normalizes empty cells', () {
      final xlsx = validateDocumentIr({
        'schemaVersion': 1,
        'kind': 'xlsx',
        'sheets': [
          {
            'name': 'S',
            'rows': [
              ['事项', '', null, 0.5, {'formula': 'SUM(A1:A2)'}],
            ],
          },
        ],
      });
      final model = buildPreviewModel(xlsx);
      final sheets = model['sheets']! as List<Object?>;
      final rows = (sheets.single! as Map<String, Object?>)['rows']! as List<Object?>;
      expect(rows.single, [
        '事项',
        '',
        '',
        0.5,
        {'formula': 'SUM(A1:A2)'},
      ]);
    });

    test('docx, pptx, html and markdown previews mirror validated IR', () {
      final docx = validateDocumentIr({
        'schemaVersion': 1,
        'kind': 'docx',
        'title': '标题',
        'paragraphs': [
          {'text': '正文', 'style': 'body'},
          {'text': '要点', 'style': 'bullet'},
        ],
      });
      expect(buildPreviewModel(docx), {
        'schemaVersion': 1,
        'kind': 'docx',
        'title': '标题',
        'paragraphs': [
          {'text': '正文', 'style': 'body'},
          {'text': '要点', 'style': 'bullet'},
        ],
      });

      final pptx = validateDocumentIr({
        'schemaVersion': 1,
        'kind': 'pptx',
        'slides': [
          {
            'title': '一页',
            'bullets': ['甲', '乙'],
          },
        ],
      });
      expect(buildPreviewModel(pptx), {
        'schemaVersion': 1,
        'kind': 'pptx',
        'slides': [
          {
            'title': '一页',
            'bullets': ['甲', '乙'],
          },
        ],
      });

      final html = validateDocumentIr({
        'schemaVersion': 1,
        'kind': 'html',
        'title': 'H',
        'blocks': [
          {'type': 'heading', 'text': '标题', 'level': 2},
          {'type': 'paragraph', 'text': '正文'},
        ],
      });
      expect(buildPreviewModel(html), {
        'schemaVersion': 1,
        'kind': 'html',
        'title': 'H',
        'blocks': [
          {'type': 'heading', 'text': '标题', 'level': 2},
          {'type': 'paragraph', 'text': '正文'},
        ],
      });

      final markdown = validateDocumentIr({
        'schemaVersion': 1,
        'kind': 'markdown',
        'text': '# 标题\n\n正文',
      });
      expect(buildPreviewModel(markdown), {
        'schemaVersion': 1,
        'kind': 'markdown',
        'text': '# 标题\n\n正文',
      });
    });
  });

  group('estimateDocument', () {
    test('markdown is exact UTF-8 bytes', () {
      const text = '# 标题\n\n中文 & <tag>\r\n';
      final md = validateDocumentIr({
        'schemaVersion': 1,
        'kind': 'markdown',
        'text': text,
      });
      final estimate = estimateDocument(md);
      expect(estimate.exact, isTrue);
      expect(estimate.estimatedBytes, greaterThan(text.length));
      expect(estimate.upperBoundBytes, estimate.estimatedBytes);
    });

    test('office and html estimates are positive, monotonic and bounded', () {
      final small = validateDocumentIr({
        'schemaVersion': 1,
        'kind': 'docx',
        'title': 'T',
        'paragraphs': [
          {'text': '短'},
        ],
      });
      final large = validateDocumentIr({
        'schemaVersion': 1,
        'kind': 'docx',
        'title': 'T',
        'paragraphs': [
          for (var i = 0; i < 100; i++) {'text': '较长的中文段落 $i' * 10},
        ],
      });
      final smallEstimate = estimateDocument(small);
      final largeEstimate = estimateDocument(large);
      expect(smallEstimate.estimatedBytes, greaterThan(0));
      expect(largeEstimate.estimatedBytes,
          greaterThan(smallEstimate.estimatedBytes));
      expect(largeEstimate.upperBoundBytes,
          greaterThanOrEqualTo(largeEstimate.estimatedBytes));

      final xlsx = validateDocumentIr({
        'schemaVersion': 1,
        'kind': 'xlsx',
        'sheets': [
          {
            'name': 'S',
            'rows': [
              ['a', 1, {'formula': 'SUM(A1:B1)'}],
            ],
          },
        ],
      });
      final pptx = validateDocumentIr({
        'schemaVersion': 1,
        'kind': 'pptx',
        'slides': [
          {
            'title': 'T',
            'bullets': ['a', 'b'],
          },
        ],
      });
      final html = validateDocumentIr({
        'schemaVersion': 1,
        'kind': 'html',
        'title': 'T',
        'blocks': [
          {'type': 'paragraph', 'text': 'x'},
        ],
      });
      for (final ir in [xlsx, pptx, html]) {
        final estimate = estimateDocument(ir);
        expect(estimate.estimatedBytes, greaterThan(0));
        expect(estimate.upperBoundBytes,
            greaterThanOrEqualTo(estimate.estimatedBytes));
      }
    });
  });
}
