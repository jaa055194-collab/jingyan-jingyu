// Scratch feasibility probe: quds_office_engine 1.5.1 (MIT, pure Dart) builds
// DOCX / XLSX / PPTX with Chinese content. Measures VM/AOT time and RSS, checks
// ZIP structure and that the generated XML carries the Chinese text, and checks
// whether two consecutive builds are byte-identical.
import 'dart:convert';
import 'dart:io';

import 'package:archive/archive.dart';
import 'package:quds_office_engine/quds_office_engine.dart';

Object _docx() => (DocxDocumentBuilder()
      ..heading('项目汇报 <Q4> & 风险')
      ..paragraph('目标：完成安卓离线文档。')
      ..paragraph('进展：生成、修改、预览。')
      ..bulletList(['下一步：真机验收。', '第二项要点']))
    .build();

Object _xlsx() {
  final book = XlsxWorkbookBuilder();
  final sheet = book.addSheet('汇报');
  sheet.addRow(['事项', '负责人', '进度']);
  sheet.addRow(['插件包', '小明', 0.8]);
  sheet.addRow(['特殊字符 <&>', '小红', 1]);
  sheet.addRow(['前导零', '00123', 2]);
  return book.build();
}

Object _pptx() => (PptxDeckBuilder()
      ..addTitleBodySlide(
        title: '项目汇报 <Q4>',
        bullets: ['目标', '进展 & 风险', '下一步'],
      )
      ..addTitleBodySlide(title: '第二页', bullets: ['真机验收'])
      ..addTitleBodySlide(title: '第三页', bullets: ['多页中文样例']))
    .build();

bool _same(List<int> a, List<int> b) {
  if (a.length != b.length) return false;
  for (var i = 0; i < a.length; i++) {
    if (a[i] != b[i]) return false;
  }
  return true;
}

Map<String, Object?> _inspect(String name, List<int> bytes) {
  final archive = ZipDecoder().decodeBytes(bytes);
  final names = <String>[];
  var total = 0;
  final texts = <String, String>{};
  for (final file in archive) {
    if (file.isFile) {
      names.add(file.name);
      final content = file.content as List<int>;
      total += content.length;
      if (file.name.endsWith('.xml') || file.name.endsWith('.rels')) {
        texts[file.name] = utf8.decode(content, allowMalformed: true);
      }
    }
  }
  String findEntry(String prefix, String needle) {
    for (final entry in texts.entries) {
      if (entry.key.startsWith(prefix) && entry.value.contains(needle)) {
        return entry.key;
      }
    }
    return '';
  }

  return {
    'format': name,
    'bytes': bytes.length,
    'entries': names.length,
    'uncompressedBytes': total,
    'entryNames': names,
    'hasContentTypes': names.contains('[Content_Types].xml'),
    'hasRels': names.any((n) => n == '_rels/.rels'),
    'chineseTitleEntry': findEntry('', '项目汇报'),
    'chineseBodyEntry': findEntry('', '完成安卓离线文档'),
    'escapedTitle': findEntry('', '项目汇报 &lt;Q4&gt; &amp; 风险'),
  };
}

void main() {
  final rss0 = ProcessInfo.currentRss;
  final sw = Stopwatch()..start();
  final swDocx = Stopwatch()..start();
  final docx = _docx() as List<int>;
  final docxMs = swDocx.elapsedMilliseconds;
  final swXlsx = Stopwatch()..start();
  final xlsx = _xlsx() as List<int>;
  final xlsxMs = swXlsx.elapsedMilliseconds;
  final swPptx = Stopwatch()..start();
  final pptx = _pptx() as List<int>;
  final pptxMs = swPptx.elapsedMilliseconds;

  // Second build for byte-determinism.
  final docx2 = _docx() as List<int>;
  final xlsx2 = _xlsx() as List<int>;
  final pptx2 = _pptx() as List<int>;

  final rss1 = ProcessInfo.currentRss;

  final out = <String, Object?>{
    'runtime': Platform.isWindows ? 'windows' : Platform.operatingSystem,
    'mode': const bool.fromEnvironment('dart.vm.product') ? 'aot' : 'vm',
    'qudsVersion': '1.5.1',
    'totalMs': sw.elapsedMilliseconds,
    'ms': {'docx': docxMs, 'xlsx': xlsxMs, 'pptx': pptxMs},
    'rssBefore': rss0,
    'rssAfter': rss1,
    'rssDelta': rss1 - rss0,
    'deterministic': {
      'docx': _same(docx, docx2),
      'xlsx': _same(xlsx, xlsx2),
      'pptx': _same(pptx, pptx2),
    },
    'docx': _inspect('docx', docx),
    'xlsx': _inspect('xlsx', xlsx),
    'pptx': _inspect('pptx', pptx),
  };
  stdout.writeln(jsonEncode(out));

  final outDir = Directory('out')..createSync(recursive: true);
  File('${outDir.path}/quds-report.docx').writeAsBytesSync(docx);
  File('${outDir.path}/quds-report.xlsx').writeAsBytesSync(xlsx);
  File('${outDir.path}/quds-report.pptx').writeAsBytesSync(pptx);
}
