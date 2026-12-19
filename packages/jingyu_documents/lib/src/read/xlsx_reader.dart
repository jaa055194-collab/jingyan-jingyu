part of '../read.dart';

// ---------------------------------------------------------------------------
// XLSX → XlsxIr
//
// Decisions (G-14/G-15/G-16, recorded in docs/r3/d1/reader.md):
// * A cell with an explicit <f> is a formula cell; cached <v> is discarded,
//   regardless of the cached result type (SheetJS writes t="e" on formulas).
// * Without <f>: t="e" (error), t="b" (boolean) and t="d" (ISO date) are
//   rejected as unsupported; they are never read as numbers or text.
// * Text cells (inlineStr / shared string / t="str") are always text, even
//   when they begin with = + - @ or a tab; only <f> creates a formula.
// * The read grid is normalised to start at A1; the extent is the union of
//   the <dimension> end and the actual cells, with empty cells filled with
//   ""; an empty sheet reads back as [[""]].
// ---------------------------------------------------------------------------

/// Excel functions that reach outside the workbook or execute commands; any
/// formula mentioning one of them is rejected as [DocumentReadCategory.formula].
const List<String> _blockedFormulaFunctions = [
  'DDE',
  'DDEAUTO',
  'WEBSERVICE',
  'RTD',
  'CALL',
  'REGISTER.ID',
  'REGISTER',
  'EXEC',
  'RUN',
  'FOPEN',
  'FREAD',
  'FWRITE',
  'FCLOSE',
  'SENDKEYS',
  'IMPORTXML',
  'IMPORTHTML',
  'IMPORTDATA',
  'IMPORTRANGE',
  'CUBEVALUE',
  'CUBEMEMBER',
  'CUBESET',
  'CUBERANKEDMEMBER',
  'CUBEKPIMEMBER',
  'CUBEMEMBERPROPERTY',
  'CUBESETCOUNT',
];

final RegExp _xlsxReservedSheetName = RegExp(r'[\\/*?:\[\]]');
final RegExp _xlsxCellReferencePattern =
    RegExp(r'^\$?([A-Za-z]{1,3})\$?([1-9][0-9]*)$');
final RegExp _xlsxNumberPattern =
    RegExp(r'^[+-]?(\d+(\.\d*)?|\.\d+)([eE][+-]?\d+)?$');

XlsxIr _readXlsx(_OoxmlReader reader, String mainPart) {
  final context = reader.context;
  final workbook = reader.xmlPart(mainPart);
  if (workbook.localName != 'workbook') {
    throw DocumentReadException(
      DocumentReadCategory.xml,
      '$mainPart的根元素不是workbook',
    );
  }
  _rejectDangerousElements(workbook);
  final sheetsElement = workbook.firstChild('sheets');
  if (sheetsElement == null) {
    throw const DocumentReadException(
      DocumentReadCategory.xml,
      '工作簿缺少sheets元素',
    );
  }
  final sheetElements = sheetsElement.childrenNamed('sheet');
  if (sheetElements.isEmpty) {
    throw const DocumentReadException(
      DocumentReadCategory.unsupported,
      '工作簿不包含任何工作表',
    );
  }
  if (sheetElements.length > maxXlsxSheets) {
    throw DocumentReadException(
      DocumentReadCategory.budget,
      '工作表数量 ${sheetElements.length} 超出上限 $maxXlsxSheets',
    );
  }
  final sharedStrings = _readSharedStrings(reader, mainPart);
  final rawSheets = <Map<String, Object?>>[];
  final seenNames = <String>{};
  var totalCells = 0;
  for (final sheetElement in sheetElements) {
    context.checkTime();
    final name = sheetElement.attribute('name') ?? '';
    // D0/G-15 sheet-name rules: non-blank, at most 31 UTF-16 units, no
    // reserved characters, exact-case uniqueness. Excel-specific stricter
    // rules (case-insensitive uniqueness, leading/trailing apostrophe, ...)
    // are deliberately not added so every IR the writer accepts round-trips.
    if (name.isEmpty || _readJsBlank.hasMatch(name)) {
      throw const DocumentReadException(
        DocumentReadCategory.unsupported,
        '工作表名称必须是非空字符串',
      );
    }
    if (name.length > maxXlsxSheetName) {
      throw DocumentReadException(
        DocumentReadCategory.unsupported,
        '工作表名称超过 $maxXlsxSheetName 个UTF-16单元：$name',
      );
    }
    if (_xlsxReservedSheetName.hasMatch(name)) {
      throw DocumentReadException(
        DocumentReadCategory.unsupported,
        '工作表名称包含保留字符：$name',
      );
    }
    if (!seenNames.add(name)) {
      throw DocumentReadException(
        DocumentReadCategory.unsupported,
        '工作表名称重复：$name',
      );
    }
    final relId = _relationshipId(sheetElement);
    if (relId == null) {
      throw DocumentReadException(
        DocumentReadCategory.xml,
        '工作表"$name"缺少r:id属性',
      );
    }
    final sheetPart = reader.targetForRel(
      mainPart,
      relId,
      typeSuffix: '/worksheet',
    );
    final sheet = reader.xmlPart(sheetPart);
    if (sheet.localName != 'worksheet') {
      throw DocumentReadException(
        DocumentReadCategory.xml,
        '$sheetPart的根元素不是worksheet',
      );
    }
    _rejectDangerousElements(sheet);
    final remaining = context.limits.maxCells - totalCells;
    final parsed = _readWorksheet(
      reader,
      sheet,
      sheetPart,
      name,
      sharedStrings,
      remaining,
    );
    totalCells += parsed.cellCount;
    rawSheets.add({'name': name, 'rows': parsed.rows});
  }
  final ir = _validateRead(
    {
      'schemaVersion': 1,
      'kind': 'xlsx',
      'sheets': rawSheets,
    },
    context,
    'XLSX',
  );
  return ir as XlsxIr;
}

final class _SharedStrings {
  _SharedStrings(this.items);

  final List<_XmlElement> items;

  int get length => items.length;

  String textAt(int index) => _richText(items[index]);
}

_SharedStrings? _readSharedStrings(_OoxmlReader reader, String mainPart) {
  String? part = reader.targetForRelType(mainPart, const ['/sharedstrings']);
  if (part == null) {
    final slash = mainPart.lastIndexOf('/');
    final fallback = slash >= 0
        ? '${mainPart.substring(0, slash)}/sharedStrings.xml'
        : 'sharedStrings.xml';
    final entry = reader.entry(fallback);
    if (entry != null) part = entry.name;
  }
  if (part == null) return null;
  final root = reader.xmlPart(part);
  if (root.localName != 'sst') {
    throw DocumentReadException(
      DocumentReadCategory.xml,
      '$part的根元素不是sst',
    );
  }
  return _SharedStrings(root.childrenNamed('si'));
}

/// Concatenates the visible text of a shared/inline string: direct `<t>`
/// children and `<t>` inside rich-text `<r>` runs; phonetic runs (`<rPh>`)
/// and run properties are ignored.
String _richText(_XmlElement container) {
  final out = StringBuffer();

  void walk(_XmlElement element) {
    for (final child in element.children) {
      if (child is! _XmlElement) continue;
      switch (child.localName) {
        case 't':
          out.write(child.text);
        case 'r':
          walk(child);
        case 'rPh':
        case 'phoneticPr':
        case 'rPr':
          break;
        default:
          break;
      }
    }
  }

  walk(container);
  return out.toString();
}

final class _ParsedWorksheet {
  _ParsedWorksheet(this.rows, this.cellCount);

  final List<List<Object?>> rows;
  final int cellCount;
}

({int row, int col}) _parseCellReference(String raw) {
  final match = _xlsxCellReferencePattern.firstMatch(raw);
  if (match == null) {
    throw DocumentReadException(
      DocumentReadCategory.xml,
      '无效的单元格引用："$raw"',
    );
  }
  final letters = match.group(1)!.toUpperCase();
  var column = 0;
  for (final unit in letters.codeUnits) {
    column = column * 26 + (unit - 0x40);
  }
  final row = int.tryParse(match.group(2)!);
  if (row == null) {
    throw DocumentReadException(
      DocumentReadCategory.xml,
      '无效的单元格引用："$raw"',
    );
  }
  if (row > maxXlsxRows) {
    throw DocumentReadException(
      DocumentReadCategory.budget,
      '单元格行号 $row 超出 $maxXlsxRows 行限制："$raw"',
    );
  }
  if (column > maxXlsxColumns) {
    throw DocumentReadException(
      DocumentReadCategory.budget,
      '单元格列号 $column 超出 $maxXlsxColumns 列限制："$raw"',
    );
  }
  return (row: row, col: column);
}

int _parseRowNumber(String raw) {
  if (!RegExp(r'^[1-9][0-9]*$').hasMatch(raw)) {
    throw DocumentReadException(
      DocumentReadCategory.xml,
      '无效的行号："$raw"',
    );
  }
  final row = int.tryParse(raw);
  if (row == null) {
    throw DocumentReadException(
      DocumentReadCategory.xml,
      '无效的行号："$raw"',
    );
  }
  if (row > maxXlsxRows) {
    throw DocumentReadException(
      DocumentReadCategory.budget,
      '行号 $row 超出 $maxXlsxRows 行限制',
    );
  }
  return row;
}

({int endRow, int endCol}) _parseDimensionRef(String ref) {
  if (ref.isEmpty) {
    throw const DocumentReadException(
      DocumentReadCategory.xml,
      'dimension的ref为空',
    );
  }
  final parts = ref.split(':');
  if (parts.length > 2) {
    throw DocumentReadException(
      DocumentReadCategory.xml,
      '无效的dimension范围："$ref"',
    );
  }
  final start = _parseCellReference(parts[0]);
  final end = parts.length == 2 ? _parseCellReference(parts[1]) : start;
  if (start.row > end.row || start.col > end.col) {
    throw DocumentReadException(
      DocumentReadCategory.xml,
      'dimension范围起止颠倒："$ref"',
    );
  }
  return (endRow: end.row, endCol: end.col);
}

_ParsedWorksheet _readWorksheet(
  _OoxmlReader reader,
  _XmlElement sheet,
  String sheetPart,
  String sheetName,
  _SharedStrings? sharedStrings,
  int remainingCells,
) {
  final context = reader.context;
  var maxRow = 0;
  var maxCol = 0;
  final dimension = sheet.firstChild('dimension');
  if (dimension != null) {
    final ref = dimension.attribute('ref');
    if (ref == null) {
      throw const DocumentReadException(
        DocumentReadCategory.xml,
        'dimension缺少ref属性',
      );
    }
    final ends = _parseDimensionRef(ref);
    if (ends.endRow > maxRow) maxRow = ends.endRow;
    if (ends.endCol > maxCol) maxCol = ends.endCol;
  }

  final cells = <int, Map<int, Object?>>{};
  final sheetData = sheet.firstChild('sheetData');
  if (sheetData != null) {
    var implicitRow = 0;
    for (final rowElement in sheetData.childrenNamed('row')) {
      context.checkTime();
      final rowAttribute = rowElement.attribute('r');
      final int rowNumber;
      if (rowAttribute == null) {
        rowNumber = implicitRow + 1;
      } else {
        rowNumber = _parseRowNumber(rowAttribute);
      }
      implicitRow = rowNumber;
      if (rowNumber > maxXlsxRows) {
        throw DocumentReadException(
          DocumentReadCategory.budget,
          '行号 $rowNumber 超出 $maxXlsxRows 行限制',
        );
      }
      var implicitColumn = 0;
      for (final cellElement in rowElement.childrenNamed('c')) {
        context.checkTime();
        final reference = cellElement.attribute('r');
        final int cellRow;
        final int column;
        if (reference == null) {
          cellRow = rowNumber;
          column = implicitColumn + 1;
          if (column > maxXlsxColumns) {
            throw DocumentReadException(
              DocumentReadCategory.budget,
              '列号 $column 超出 $maxXlsxColumns 列限制',
            );
          }
        } else {
          final parsed = _parseCellReference(reference);
          cellRow = parsed.row;
          column = parsed.col;
        }
        implicitColumn = column;
        if (cellRow != rowNumber) {
          throw DocumentReadException(
            DocumentReadCategory.xml,
            '单元格引用"$reference"与所在行$rowNumber不一致',
          );
        }
        final rowMap = cells.putIfAbsent(cellRow, () => <int, Object?>{});
        if (rowMap.containsKey(column)) {
          throw DocumentReadException(
            DocumentReadCategory.xml,
            '重复的单元格引用：$sheetName!$reference',
          );
        }
        rowMap[column] = _readXlsxCell(
          cellElement,
          sharedStrings,
          '$sheetName!${reference ?? 'R${cellRow}C$column'}',
        );
        if (cellRow > maxRow) maxRow = cellRow;
        if (column > maxCol) maxCol = column;
      }
    }
  }
  if (maxRow == 0) maxRow = 1;
  if (maxCol == 0) maxCol = 1;
  final cellCount = maxRow * maxCol;
  if (cellCount > remainingCells) {
    throw DocumentReadException(
      DocumentReadCategory.budget,
      '读取单元格总数超出预算（累计上限 ${context.limits.maxCells}，'
      '工作表"$sheetName"需要 $cellCount）',
    );
  }
  final rows = <List<Object?>>[];
  for (var row = 1; row <= maxRow; row++) {
    context.checkTime();
    final rowMap = cells[row];
    rows.add([
      for (var column = 1; column <= maxCol; column++)
        rowMap?[column] ?? '',
    ]);
  }
  return _ParsedWorksheet(rows, cellCount);
}

/// Returns null for an empty cell, a String for text, an int/double for a
/// finite number, or `{formula: ...}` for a formula cell.
Object? _readXlsxCell(
  _XmlElement cell,
  _SharedStrings? sharedStrings,
  String where,
) {
  final type = cell.attribute('t');
  final formulaElement = cell.firstChild('f');
  final valueElement = cell.firstChild('v');

  if (formulaElement != null) {
    // Explicit <f> is the only thing that makes a formula. A cached <v> is
    // discarded; t="e"/"b"/"d" on a formula cell only describe the cached
    // result (SheetJS writes t="e" on formula cells) and are never read.
    final formulaType = formulaElement.attribute('t') ?? 'normal';
    if (formulaType != 'normal') {
      throw DocumentReadException(
        DocumentReadCategory.formula,
        '单元格公式类型"$formulaType"不受支持（仅支持普通公式）：$where',
      );
    }
    final formula = formulaElement.text;
    if (_readJsBlank.hasMatch(formula)) {
      throw DocumentReadException(
        DocumentReadCategory.formula,
        '单元格公式为空：$where',
      );
    }
    _checkXlsxFormulaSafety(formula, where);
    return {'formula': formula};
  }

  switch (type) {
    case null:
    case 'n':
      if (valueElement == null) return null;
      final raw = valueElement.text.trim();
      if (raw.isEmpty) return null;
      return _parseXlsxNumber(raw, where);
    case 'str':
      // String result / legacy text cell (SheetJS writes plain text cells as
      // t="str" with <v>); always text, never a formula or number.
      if (valueElement == null) return null;
      return valueElement.text;
    case 'inlineStr':
      final inline = cell.firstChild('is');
      if (inline != null) return _richText(inline);
      if (valueElement != null) return valueElement.text;
      return null;
    case 's':
      if (valueElement == null) {
        throw DocumentReadException(
          DocumentReadCategory.xml,
          '共享字符串单元格缺少索引：$where',
        );
      }
      final index = int.tryParse(valueElement.text.trim());
      if (index == null || index < 0) {
        throw DocumentReadException(
          DocumentReadCategory.xml,
          '共享字符串索引无效：$where',
        );
      }
      if (sharedStrings == null) {
        throw DocumentReadException(
          DocumentReadCategory.xml,
          '单元格引用共享字符串但缺少sharedStrings部件：$where',
        );
      }
      if (index >= sharedStrings.length) {
        throw DocumentReadException(
          DocumentReadCategory.xml,
          '共享字符串索引 $index 越界（共 ${sharedStrings.length} 项）：$where',
        );
      }
      return sharedStrings.textAt(index);
    case 'b':
      throw DocumentReadException(
        DocumentReadCategory.unsupported,
        '布尔单元格t="b"不受支持（不得静默转为数字或文本）：$where',
      );
    case 'e':
      throw DocumentReadException(
        DocumentReadCategory.unsupported,
        '错误单元格t="e"不受支持（不得读成数字；无缓存结果可供安全表达）：$where',
      );
    case 'd':
      throw DocumentReadException(
        DocumentReadCategory.unsupported,
        'ISO日期单元格t="d"不受支持（不做日期/序列号转换）：$where',
      );
    default:
      throw DocumentReadException(
        DocumentReadCategory.unsupported,
        '不支持的单元格类型t="$type"：$where',
      );
  }
}

Object _parseXlsxNumber(String raw, String where) {
  if (!_xlsxNumberPattern.hasMatch(raw)) {
    throw DocumentReadException(
      DocumentReadCategory.xml,
      '无效的数字单元格值"$raw"：$where',
    );
  }
  final integral = !raw.contains('.') && !raw.contains('e') && !raw.contains('E');
  if (integral) {
    final value = int.tryParse(raw);
    if (value != null) return value;
  }
  final value = double.tryParse(raw);
  if (value == null || !value.isFinite) {
    throw DocumentReadException(
      DocumentReadCategory.xml,
      '数字单元格值不是有限数"$raw"：$where',
    );
  }
  return value;
}

/// Rejects formulas that reach external workbooks, UNC/URL resources or
/// command/external-call functions. Local cell/sheet references are allowed.
void _checkXlsxFormulaSafety(String formula, String where) {
  if (formula.contains('[') || formula.contains(']')) {
    throw DocumentReadException(
      DocumentReadCategory.formula,
      '公式包含外部工作簿引用或结构化引用（[]），拒绝：$where',
    );
  }
  if (formula.contains('\\')) {
    throw DocumentReadException(
      DocumentReadCategory.formula,
      '公式包含反斜杠路径（UNC/本地路径），拒绝：$where',
    );
  }
  if (formula.contains('://') || formula.contains('//')) {
    throw DocumentReadException(
      DocumentReadCategory.formula,
      '公式包含URL或UNC风格地址，拒绝：$where',
    );
  }
  final lower = formula.toLowerCase();
  for (final scheme in const [
    'http:',
    'https:',
    'ftp:',
    'file:',
    'mailto:',
    'data:',
    'smb:',
  ]) {
    if (lower.contains(scheme)) {
      throw DocumentReadException(
        DocumentReadCategory.formula,
        '公式包含外部地址方案"$scheme"，拒绝：$where',
      );
    }
  }
  final upper = formula.toUpperCase();
  for (final name in _blockedFormulaFunctions) {
    final pattern = RegExp(
      '(^|[^A-Z0-9_.])${RegExp.escape(name)}([^A-Z0-9_.]|\$)',
    );
    if (pattern.hasMatch(upper)) {
      throw DocumentReadException(
        DocumentReadCategory.formula,
        '公式包含外部调用/命令函数$name，拒绝：$where',
      );
    }
  }
}
