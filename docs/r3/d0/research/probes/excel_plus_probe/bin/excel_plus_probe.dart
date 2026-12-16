// Scratch feasibility probe: excel_plus 2.29.4 (MIT, Dart) writes XLSX with
// Chinese text, a leading-zero string, a number, and a formula. Inspects the
// generated worksheet XML (string storage, formula cached value), reads the
// bytes back with the same library, checks determinism, timing and RSS.
import 'dart:convert';
import 'dart:io';

import 'package:archive/archive.dart';
import 'package:excel_plus/excel_plus.dart';

List<int> build() {
  final excel = Excel.createExcel();
  excel.rename('Sheet1', '汇报');
  final sheet = excel['汇报'];
  sheet.updateCell(CellIndex.indexByString('A1'), TextCellValue('事项'));
  sheet.updateCell(CellIndex.indexByString('B1'), TextCellValue('负责人'));
  sheet.updateCell(CellIndex.indexByString('C1'), TextCellValue('进度'));
  sheet.updateCell(CellIndex.indexByString('A2'), TextCellValue('插件包'));
  sheet.updateCell(CellIndex.indexByString('B2'), TextCellValue('小明'));
  sheet.updateCell(CellIndex.indexByString('C2'), DoubleCellValue(0.8));
  sheet.updateCell(CellIndex.indexByString('A3'), TextCellValue('特殊字符 <&>'));
  sheet.updateCell(CellIndex.indexByString('B3'), TextCellValue('小红'));
  sheet.updateCell(CellIndex.indexByString('C3'), DoubleCellValue(1));
  sheet.updateCell(CellIndex.indexByString('A4'), TextCellValue('前导零'));
  sheet.updateCell(CellIndex.indexByString('B4'), TextCellValue('00123'));
  sheet.updateCell(CellIndex.indexByString('C4'), DoubleCellValue(2));
  sheet.updateCell(CellIndex.indexByString('D4'), FormulaCellValue('SUM(C2:C3)'));
  return excel.save() ?? const <int>[];
}

bool same(List<int> a, List<int> b) {
  if (a.length != b.length) return false;
  for (var i = 0; i < a.length; i++) {
    if (a[i] != b[i]) return false;
  }
  return true;
}

String? snippet(String xml, String marker, [int before = 20, int after = 220]) {
  final index = xml.indexOf(marker);
  if (index < 0) return null;
  final start = index - before < 0 ? 0 : index - before;
  final end = index + after > xml.length ? xml.length : index + after;
  return xml.substring(start, end);
}

void main() {
  final rss0 = ProcessInfo.currentRss;
  final sw = Stopwatch()..start();
  final bytes = build();
  final firstMs = sw.elapsedMilliseconds;
  final bytes2 = build();
  final secondMs = sw.elapsedMilliseconds - firstMs;

  // Read back through the library.
  final readSw = Stopwatch()..start();
  final excel = Excel.decodeBytes(bytes);
  final readBack = <String, Object?>{};
  for (final name in excel.tables.keys) {
    final rows = <List<Object?>>[];
    for (final row in excel[name]!.rows) {
      rows.add([for (final cell in row) cell?.value.toString()]);
    }
    readBack[name] = rows;
  }
  final readMs = readSw.elapsedMilliseconds;
  final rss1 = ProcessInfo.currentRss;

  // Inspect the package entries and worksheet XML with archive.
  final archive = ZipDecoder().decodeBytes(bytes);
  final names = <String>[];
  String sheetXml = '';
  String sharedXml = '';
  for (final file in archive) {
    if (!file.isFile) continue;
    names.add(file.name);
    if (file.name == 'xl/worksheets/sheet1.xml') {
      sheetXml = utf8.decode(file.content as List<int>, allowMalformed: true);
    }
    if (file.name == 'xl/sharedStrings.xml') {
      sharedXml = utf8.decode(file.content as List<int>, allowMalformed: true);
    }
  }
  final d4 = sheetXml.indexOf('r="D4"');
  final d4End = d4 < 0 ? -1 : sheetXml.indexOf('</c>', d4);

  stdout.writeln(jsonEncode({
    'runtime': Platform.isWindows ? 'windows' : Platform.operatingSystem,
    'mode': const bool.fromEnvironment('dart.vm.product') ? 'aot' : 'vm',
    'excelPlusVersion': '2.29.4',
    'bytes': bytes.length,
    'firstMs': firstMs,
    'secondMs': secondMs,
    'readMs': readMs,
    'rssBefore': rss0,
    'rssAfter': rss1,
    'rssDelta': rss1 - rss0,
    'deterministic': same(bytes, bytes2),
    'hasContentTypes': names.contains('[Content_Types].xml'),
    'hasWorkbook': names.contains('xl/workbook.xml'),
    'hasSheet': names.contains('xl/worksheets/sheet1.xml'),
    'hasSharedStrings': names.contains('xl/sharedStrings.xml'),
    'entryCount': names.length,
    'entries': names,
    'sharedStringsSnippet': sharedXml.length > 700
        ? sharedXml.substring(0, 700)
        : sharedXml,
    'chineseInSheet': sheetXml.contains('事项') || sharedXml.contains('事项'),
    'spacePreserve': sheetXml.contains('xml:space="preserve"'),
    'cellB4': snippet(sheetXml, 'r="B4"', 10, 140),
    'cellC2': snippet(sheetXml, 'r="C2"', 10, 140),
    'cellD4': d4 < 0 ? null : sheetXml.substring(d4 - 10 < 0 ? 0 : d4 - 10, d4End + 4),
    'd4HasCachedValue': d4 < 0 ? false : sheetXml.substring(d4, d4End).contains('<v>'),
    'readBackSheetNames': excel.tables.keys.toList(),
    'readBack': readBack,
  }));

  final outDir = Directory('out')..createSync(recursive: true);
  File('${outDir.path}/excel_plus.xlsx').writeAsBytesSync(bytes);
}
