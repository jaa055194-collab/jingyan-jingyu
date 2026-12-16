/// Streaming XLSX (SpreadsheetML) writer.
///
/// Emits a self-contained minimal OOXML package:
/// `[Content_Types].xml`, `_rels/.rels`, docProps, `xl/workbook.xml`,
/// `xl/_rels/workbook.xml.rels`, `xl/styles.xml` and one
/// `xl/worksheets/sheetN.xml` per sheet.
///
/// Cell model (matches the Work Modes reference):
/// * text → `<c t="inlineStr"><is><t xml:space="preserve">…</t></is></c>`, so
///   leading zeros, a leading `=`, or `<&` text stay exact strings;
/// * finite number → `<c><v>…</v></c>`;
/// * formula → `<c t="str"><f>…</f></c>` with **no** cached `<v>`
///   (Excel/Calc/SheetJS recalculate; `fullCalcOnLoad` asks them to). The
///   result type is declared `str` because SheetJS discards formula-only cells
///   that carry neither a result type nor a cached value; the real result type
///   is refreshed when the formula is recalculated;
/// * empty → cell omitted.
///
/// The dimension is computed like the reference: `A1` to the last row (a sheet
/// with no rows counts as row 1) and the last column holding a non-empty cell
/// (column A at minimum), collapsing to a single `A1` when the range is one
/// cell. Empty rows/columns are still covered by the range, so a sheet that is
/// empty or has trailing empty rows keeps a correct dimension plus a valid
/// `<sheetData>`.
library;

import 'dart:convert';
import 'dart:typed_data';

import '../errors.dart';
import '../ir.dart';
import '../zip_stream.dart';
import 'byte_utils.dart';
import 'ooxml_common.dart';

const String _mainNs =
    'http://schemas.openxmlformats.org/spreadsheetml/2006/main';
const String _rNs =
    'http://schemas.openxmlformats.org/officeDocument/2006/relationships';

const String _ctWorkbook =
    'application/vnd.openxmlformats-officedocument.spreadsheetml.sheet.main+xml';
const String _ctWorksheet =
    'application/vnd.openxmlformats-officedocument.spreadsheetml.worksheet+xml';
const String _ctStyles =
    'application/vnd.openxmlformats-officedocument.spreadsheetml.styles+xml';

const String _relWorksheet =
    'http://schemas.openxmlformats.org/officeDocument/2006/relationships/worksheet';
const String _relStyles =
    'http://schemas.openxmlformats.org/officeDocument/2006/relationships/styles';

const String _description =
    'Generated locally from the versioned Jingyu document IR.';

final RegExp _sheetNameReserved = RegExp(r'[\\/*?:\[\]]');

/// Excel's hard per-cell text limit, in UTF-16 code units (Dart `String.length`).
/// A longer inline string would make Excel report a corrupt workbook, so the
/// writer rejects it instead of truncating or emitting an invalid file.
const int kMaxExcelCellTextLength = 32767;

/// Excel's hard formula length limit, in UTF-16 code units.
const int kMaxExcelFormulaLength = 8192;

/// Builds the XLSX package for a validated [ir] as a lazy byte stream.
///
/// Every step after the eager chunk-size check happens while the returned
/// iterable is consumed.
Iterable<List<int>> writeXlsxArchive(
  XlsxIr ir, {
  required int chunkSize,
}) sync* {
  _validateSheets(ir.sheets);
  final entries = <ZipEntry>[
    ZipEntry('[Content_Types].xml', [
      xmlPartBytes(_contentTypesXml(ir.sheets)),
    ]),
    ZipEntry('_rels/.rels', [xmlPartBytes(_packageRelsXml())]),
    ZipEntry('docProps/core.xml', [
      xmlPartBytes(corePropertiesXml(description: _description)),
    ]),
    ZipEntry('docProps/app.xml', [xmlPartBytes(extendedPropertiesXml())]),
    ZipEntry('xl/workbook.xml', _workbookXml(ir.sheets)),
    ZipEntry('xl/_rels/workbook.xml.rels', [
      xmlPartBytes(_workbookRelsXml(ir.sheets)),
    ]),
    ZipEntry('xl/styles.xml', [xmlPartBytes(_stylesXml)]),
    for (var i = 0; i < ir.sheets.length; i++)
      ZipEntry('xl/worksheets/sheet${i + 1}.xml', _sheetXml(ir.sheets[i])),
  ];
  yield* writeZipBytes(entries, chunkSize: chunkSize);
}

void _validateSheets(List<XlsxSheet> sheets) {
  if (sheets.isEmpty || sheets.length > maxXlsxSheets) {
    throw const DocumentWriteException('XLSX必须包含1至16个工作表');
  }
  final names = <String>{};
  for (final sheet in sheets) {
    final name = sheet.name;
    if (name.isEmpty) {
      throw const DocumentWriteException('工作表名称不能为空');
    }
    if (name.length > maxXlsxSheetName) {
      throw const DocumentWriteException('工作表名称过长');
    }
    if (_sheetNameReserved.hasMatch(name)) {
      throw const DocumentWriteException('工作表名称包含保留字符');
    }
    if (!names.add(name)) {
      throw const DocumentWriteException('工作表名称重复');
    }
  }
}

String _contentTypesXml(List<XlsxSheet> sheets) {
  final overrides = <ContentTypeOverride>[
    (partName: '/xl/workbook.xml', contentType: _ctWorkbook),
    (partName: '/xl/styles.xml', contentType: _ctStyles),
    for (var i = 0; i < sheets.length; i++)
      (partName: '/xl/worksheets/sheet${i + 1}.xml', contentType: _ctWorksheet),
    (partName: '/docProps/core.xml', contentType: kContentTypeCore),
    (partName: '/docProps/app.xml', contentType: kContentTypeApp),
  ];
  return contentTypesXml(overrides);
}

String _packageRelsXml() => relationshipsXml([
  (id: 'rId1', type: kRelOfficeDocument, target: 'xl/workbook.xml'),
  (id: 'rId2', type: kRelCoreProperties, target: 'docProps/core.xml'),
  (id: 'rId3', type: kRelExtendedProperties, target: 'docProps/app.xml'),
]);

String _workbookRelsXml(List<XlsxSheet> sheets) {
  final relationships = <Relationship>[
    for (var i = 0; i < sheets.length; i++)
      (
        id: 'rId${i + 1}',
        type: _relWorksheet,
        target: 'worksheets/sheet${i + 1}.xml',
      ),
    (id: 'rId${sheets.length + 1}', type: _relStyles, target: 'styles.xml'),
  ];
  return relationshipsXml(relationships);
}

Iterable<List<int>> _workbookXml(List<XlsxSheet> sheets) sync* {
  final out = StringBuffer(kXmlDeclaration)
    ..write('<workbook xmlns="$_mainNs" xmlns:r="$_rNs">')
    ..write(
      '<bookViews><workbookView xWindow="0" yWindow="0" '
      'windowWidth="24000" windowHeight="12000" activeTab="0"/></bookViews>',
    )
    ..write('<sheets>');
  for (var i = 0; i < sheets.length; i++) {
    final name = escapeXmlAttribute(sheets[i].name, '工作表名称');
    out.write('<sheet name="$name" sheetId="${i + 1}" r:id="rId${i + 1}"/>');
  }
  out
    ..write('</sheets>')
    // No cached formula results are written; ask spreadsheet apps to recalc.
    ..write('<calcPr calcId="191029" fullCalcOnLoad="1"/>')
    ..write('</workbook>');
  yield Uint8List.fromList(utf8.encode(out.toString()));
}

Iterable<List<int>> _sheetXml(XlsxSheet sheet) sync* {
  final rows = sheet.rows;
  if (rows.length > maxXlsxRows) {
    throw const DocumentWriteException('工作表行数超出限制');
  }
  var lastColumn = 0;
  for (final row in rows) {
    if (row.length > maxXlsxColumns) {
      throw const DocumentWriteException('工作表列数超出限制');
    }
    for (var column = 0; column < row.length; column++) {
      if (row[column] is! XlsxEmptyCell && column > lastColumn) {
        lastColumn = column;
      }
    }
  }
  // Mirrors the reference range (SheetJS `encode_range`): start A1, end = last
  // row index / last non-empty column found above. A single-cell range
  // collapses to just "A1", so a sheet with zero rows still has a valid
  // dimension (A1) plus a valid (empty) <sheetData>.
  final lastRow = rows.isEmpty ? 0 : rows.length - 1;
  final dimension = (lastRow == 0 && lastColumn == 0)
      ? 'A1'
      : 'A1:${_cellReference(lastRow, lastColumn)}';

  yield Uint8List.fromList(
    utf8.encode(
      '$kXmlDeclaration<worksheet xmlns="$_mainNs">'
      '<dimension ref="$dimension"/>'
      '<sheetViews><sheetView workbookViewId="0"/></sheetViews>'
      '<sheetFormatPr defaultRowHeight="15"/>'
      '<sheetData>',
    ),
  );

  for (var rowIndex = 0; rowIndex < rows.length; rowIndex++) {
    final row = rows[rowIndex];
    if (row.isEmpty) continue;
    final buffer = StringBuffer();
    var hasCell = false;
    for (var column = 0; column < row.length; column++) {
      final cell = row[column];
      if (cell is XlsxEmptyCell) continue;
      hasCell = true;
      buffer.write(_cellXml(cell, rowIndex, column));
    }
    if (!hasCell) continue;
    // One row per slice keeps memory bounded to a single row's XML.
    yield Uint8List.fromList(
      utf8.encode('<row r="${rowIndex + 1}">$buffer</row>'),
    );
  }

  yield Uint8List.fromList(
    utf8.encode(
      '</sheetData>'
      '<pageMargins left="0.7" right="0.7" top="0.75" bottom="0.75" '
      'header="0.3" footer="0.3"/>'
      '</worksheet>',
    ),
  );
}

String _cellXml(XlsxCell cell, int rowIndex, int columnIndex) {
  final reference = _cellReference(rowIndex, columnIndex);
  switch (cell) {
    case XlsxEmptyCell():
      // Callers skip empty cells; kept for exhaustiveness.
      return '';
    case XlsxTextCell(:final value):
      if (value.length > kMaxExcelCellTextLength) {
        throw const DocumentWriteException('单元格文本超过Excel的32767字符上限');
      }
      final escaped = escapeXmlText(value, '单元格文本');
      return '<c r="$reference" t="inlineStr"><is>'
          '<t xml:space="preserve">$escaped</t></is></c>';
    case XlsxNumberCell(:final value):
      if (value is double && !value.isFinite) {
        throw const DocumentWriteException('单元格数字必须有限');
      }
      // int keeps its exact decimal digits; double uses Dart's shortest
      // round-trippable representation (XML Schema double accepts e-notation).
      return '<c r="$reference"><v>$value</v></c>';
    case XlsxFormulaCell(:final formula):
      if (formula.length > kMaxExcelFormulaLength) {
        throw const DocumentWriteException('单元格公式超过Excel的8192字符上限');
      }
      final escaped = escapeXmlText(formula, '单元格公式');
      // No fabricated cached value: the cell has <f> only. `t="str"` declares
      // the (unknown, to-be-recalculated) result type; without a result type
      // SheetJS silently drops formula-only cells when reading, which would
      // lose formulas in the reference readWorkbook/updateWorkbookCell path.
      // openpyxl still reports data_type 'f', and Excel/Calc recalculate on
      // load thanks to fullCalcOnLoad in xl/workbook.xml. No `t="e"` quirk.
      return '<c r="$reference" t="str"><f>$escaped</f></c>';
  }
}

/// 0-based column index → spreadsheet letters: 0 → A, 25 → Z, 26 → AA.
String _columnLetters(int columnIndex) {
  var n = columnIndex + 1;
  final units = <int>[];
  while (n > 0) {
    final remainder = (n - 1) % 26;
    units.add(0x41 + remainder);
    n = (n - 1) ~/ 26;
  }
  return String.fromCharCodes(units.reversed);
}

String _cellReference(int rowIndex, int columnIndex) =>
    '${_columnLetters(columnIndex)}${rowIndex + 1}';

const String _stylesXml =
    '$kXmlDeclaration'
    '<styleSheet xmlns="$_mainNs">'
    '<fonts count="1"><font><sz val="11"/><name val="Calibri"/><family val="2"/></font></fonts>'
    '<fills count="2">'
    '<fill><patternFill patternType="none"/></fill>'
    '<fill><patternFill patternType="gray125"/></fill>'
    '</fills>'
    '<borders count="1"><border><left/><right/><top/><bottom/><diagonal/></border></borders>'
    '<cellStyleXfs count="1"><xf numFmtId="0" fontId="0" fillId="0" borderId="0"/></cellStyleXfs>'
    '<cellXfs count="1"><xf numFmtId="0" fontId="0" fillId="0" borderId="0" xfId="0"/></cellXfs>'
    '<cellStyles count="1"><cellStyle name="Normal" xfId="0" builtinId="0"/></cellStyles>'
    '<dxfs count="0"/>'
    '<tableStyles count="0" defaultTableStyle="TableStyleMedium2" defaultPivotStyle="PivotStyleLight16"/>'
    '</styleSheet>';
