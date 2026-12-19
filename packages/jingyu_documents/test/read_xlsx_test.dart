import 'package:jingyu_documents/jingyu_documents.dart';
import 'package:test/test.dart';

import 'read_support.dart';

String inlineCell(String ref, String text, {String attributes = ''}) =>
    '<c r="$ref" t="inlineStr"$attributes><is><t xml:space="preserve">'
    '${xmlEscape(text)}</t></is></c>';

XlsxIr readSingleSheet(
  String rows, {
  String? dimension = 'A1',
  String sheetName = 'Sheet1',
}) =>
    readXlsx(
      xlsxPackage(
        sheetXml: rows,
        dimension: dimension,
        sheetName: sheetName,
      ),
    );

void main() {
  group('A1 references and grid normalization (G-15)', () {
    test('lowercase and absolute references normalize into the A1 grid', () {
      final ir = readXlsx(
        xlsxPackage(
          dimension: 'a1:b2',
          sheetXml: '<row r="1"><c r="a1" t="inlineStr"><is><t>lower</t></is></c>'
              '</row><row r="2"><c r="\$b\$2"><v>7</v></c></row>',
        ),
      );
      final rows = ir.sheets.single.rows;
      expect(rows, hasLength(2));
      expect(rows[0], hasLength(2));
      expect(rows[0][0], const XlsxTextCell('lower'));
      expect(rows[0][1], const XlsxEmptyCell());
      expect(rows[1][0], const XlsxEmptyCell());
      expect(rows[1][1], const XlsxNumberCell(7));
    });

    test('omitted row/cell references are positional', () {
      final ir = readXlsx(
        xlsxPackage(
          dimension: null,
          sheetXml: '<row><c t="inlineStr"><is><t>a</t></is></c>'
              '<c t="inlineStr"><is><t>b</t></is></c></row>'
              '<row><c t="inlineStr"><is><t>c</t></is></c></row>',
        ),
      );
      final rows = ir.sheets.single.rows;
      expect(rows, hasLength(2));
      expect(rows[0], hasLength(2));
      expect((rows[0][0] as XlsxTextCell).value, 'a');
      expect((rows[0][1] as XlsxTextCell).value, 'b');
      expect((rows[1][0] as XlsxTextCell).value, 'c');
    });

    test('a dimension starting at B2 is normalized to A1 (deviation from JS)', () {
      final ir = readXlsx(
        xlsxPackage(
          dimension: 'B2:C3',
          sheetXml: '<row r="2"><c r="B2" t="inlineStr"><is><t>x</t></is></c></row>'
              '<row r="3"><c r="C3"><v>5</v></c></row>',
        ),
      );
      final rows = ir.sheets.single.rows;
      expect(rows, hasLength(3));
      expect(rows.every((row) => row.length == 3), isTrue);
      expect(rows[0], [const XlsxEmptyCell(), const XlsxEmptyCell(), const XlsxEmptyCell()]);
      expect(rows[1][1], const XlsxTextCell('x'));
      expect(rows[2][2], const XlsxNumberCell(5));
    });

    test('the extent is the union of dimension end and actual cells', () {
      final withDimension = readXlsx(
        xlsxPackage(
          dimension: 'A1:D4',
          sheetXml: inlineCell('A1', 'x'),
        ),
      );
      expect(withDimension.sheets.single.rows, hasLength(4));
      expect(withDimension.sheets.single.rows.every((r) => r.length == 4), isTrue);

      final beyondDimension = readXlsx(
        xlsxPackage(
          dimension: 'A1',
          sheetXml: '<row r="3"><c r="C3"><v>9</v></c></row>',
        ),
      );
      final rows = beyondDimension.sheets.single.rows;
      expect(rows, hasLength(3));
      expect(rows.every((r) => r.length == 3), isTrue);
      expect(rows[2][2], const XlsxNumberCell(9));
    });

    test('an empty sheet reads back as [[""]] (dimension omitted or A1)', () {
      expect(
        readXlsx(xlsxPackage(dimension: null, sheetXml: '')).sheets.single.rows,
        [
          [const XlsxEmptyCell()],
        ],
      );
      expect(
        readXlsx(xlsxPackage(dimension: 'A1', sheetXml: '')).sheets.single.rows,
        [
          [const XlsxEmptyCell()],
        ],
      );
    });

    test('rows and cells may appear out of order', () {
      final ir = readXlsx(
        xlsxPackage(
          dimension: 'A1:B3',
          sheetXml: '<row r="3"><c r="B3"><v>3</v></c></row>'
              '<row r="1"><c r="B1"><v>2</v></c><c r="A1"><v>1</v></c></row>',
        ),
      );
      final rows = ir.sheets.single.rows;
      expect(rows[0][0], const XlsxNumberCell(1));
      expect(rows[0][1], const XlsxNumberCell(2));
      expect(rows[2][1], const XlsxNumberCell(3));
    });

    test('a row without r continues after the previous row number', () {
      final ir = readXlsx(
        xlsxPackage(
          dimension: null,
          sheetXml: '<row r="2"><c r="A2" t="inlineStr"><is><t>two</t></is></c></row>'
              '<row><c t="inlineStr"><is><t>three</t></is></c></row>',
        ),
      );
      final rows = ir.sheets.single.rows;
      expect(rows, hasLength(3));
      expect((rows[1][0] as XlsxTextCell).value, 'two');
      expect((rows[2][0] as XlsxTextCell).value, 'three');
    });

    test('invalid / out-of-range references and dimensions', () {
      expectCategory(
        xlsxPackage(dimension: 'B2:A1', sheetXml: ''),
        DocumentReadFormat.xlsx,
        DocumentReadCategory.xml,
      );
      expectCategory(
        xlsxPackage(dimension: 'A0', sheetXml: ''),
        DocumentReadFormat.xlsx,
        DocumentReadCategory.xml,
      );
      expectCategory(
        xlsxPackage(dimension: 'A1:B2:C3', sheetXml: ''),
        DocumentReadFormat.xlsx,
        DocumentReadCategory.xml,
      );
      expectCategory(
        xlsxPackage(dimension: '', sheetXml: ''),
        DocumentReadFormat.xlsx,
        DocumentReadCategory.xml,
      );
      expectCategory(
        xlsxPackage(
          sheetRootXml: '$xmlDecl<worksheet xmlns="$nsX"><dimension/><sheetData/></worksheet>',
        ),
        DocumentReadFormat.xlsx,
        DocumentReadCategory.xml,
      );
      expectCategory(
        readXlsxPackageWithCell('A0'),
        DocumentReadFormat.xlsx,
        DocumentReadCategory.xml,
      );
      expectCategory(
        readXlsxPackageWithCell('A5001'),
        DocumentReadFormat.xlsx,
        DocumentReadCategory.budget,
      );
      expectCategory(
        readXlsxPackageWithCell('IW1'),
        DocumentReadFormat.xlsx,
        DocumentReadCategory.budget,
      );
      // Row 5001 and column 257 without explicit refs.
      expectCategory(
        xlsxPackage(
          dimension: null,
          sheetXml: '<row r="5001"><c r="A5001"><v>1</v></c></row>',
        ),
        DocumentReadFormat.xlsx,
        DocumentReadCategory.budget,
      );
      final twoFiftySevenCells = StringBuffer('<row>');
      for (var i = 0; i < 257; i++) {
        twoFiftySevenCells.write('<c><v>1</v></c>');
      }
      twoFiftySevenCells.write('</row>');
      expectCategory(
        xlsxPackage(dimension: null, sheetXml: twoFiftySevenCells.toString()),
        DocumentReadFormat.xlsx,
        DocumentReadCategory.budget,
      );
    });

    test('duplicate cells and row/reference mismatches are malformed XML', () {
      expectCategory(
        xlsxPackage(
          dimension: 'A1',
          sheetXml: '<row r="1"><c r="A1"><v>1</v></c><c r="A1"><v>2</v></c></row>',
        ),
        DocumentReadFormat.xlsx,
        DocumentReadCategory.xml,
      );
      expectCategory(
        xlsxPackage(
          dimension: 'A1',
          sheetXml: '<row r="1"><c r="B2"><v>1</v></c></row>',
        ),
        DocumentReadFormat.xlsx,
        DocumentReadCategory.xml,
      );
      expectCategory(
        xlsxPackage(
          dimension: null,
          sheetXml: '<row r="0"><c r="A1"><v>1</v></c></row>',
        ),
        DocumentReadFormat.xlsx,
        DocumentReadCategory.xml,
      );
    });
  });

  group('cell types and values (G-14)', () {
    test('numbers: integers, doubles, exponent forms and whitespace', () {
      final ir = readSingleSheet(
        '<row r="1">'
        '<c r="A1"><v>1</v></c>'
        '<c r="B1"><v>-3.5</v></c>'
        '<c r="C1"><v>1e+308</v></c>'
        '<c r="D1"><v>0.1</v></c>'
        '<c r="E1"><v> 42 </v></c>'
        '<c r="F1"><v>-0.0</v></c>'
        '<c r="G1"><v>1e2</v></c>'
        '</row>',
        dimension: 'A1:G1',
      );
      final row = ir.sheets.single.rows.single;
      expect(row[0], const XlsxNumberCell(1));
      expect(row[1], const XlsxNumberCell(-3.5));
      expect(row[2], const XlsxNumberCell(1e308));
      expect(row[3], const XlsxNumberCell(0.1));
      expect(row[4], const XlsxNumberCell(42));
      expect(row[5], const XlsxNumberCell(-0.0));
      expect(row[6], const XlsxNumberCell(100));
    });

    test('non-finite / malformed numeric values are rejected as xml', () {
      for (final raw in ['NaN', 'Infinity', '-Infinity', '1e999', 'abc', '0x10']) {
        expectCategory(
          xlsxPackage(
            dimension: 'A1',
            sheetXml: '<row r="1"><c r="A1"><v>$raw</v></c></row>',
          ),
          DocumentReadFormat.xlsx,
          DocumentReadCategory.xml,
          );
      }
    });

    test('empty cells: omitted <v>, empty <v> and bare <c>', () {
      final ir = readSingleSheet(
        '<row r="1"><c r="A1"/><c r="B1"><v></v></c>'
        '<c r="C1" t="n"/><c r="D1" t="str"/></row>',
        dimension: 'A1:D1',
      );
      expect(
        ir.sheets.single.rows.single,
        [
          const XlsxEmptyCell(),
          const XlsxEmptyCell(),
          const XlsxEmptyCell(),
          const XlsxEmptyCell(),
        ],
      );
    });

    test('t="str" without <f> is text, even when it starts with =', () {
      final ir = readSingleSheet(
        '<row r="1"><c r="A1" t="str"><v>=1+1</v></c>'
        '<c r="B1" t="str"><v>001</v></c>'
        '<c r="C1" t="str"><v xml:space="preserve">  x  </v></c></row>',
        dimension: 'A1:C1',
      );
      final row = ir.sheets.single.rows.single;
      expect((row[0] as XlsxTextCell).value, '=1+1');
      expect((row[1] as XlsxTextCell).value, '001');
      expect((row[2] as XlsxTextCell).value, '  x  ');
    });

    test('inline strings: direct <t>, rich-text <r> runs, skipped <rPh>', () {
      final ir = readSingleSheet(
        '<row r="1">'
        '<c r="A1" t="inlineStr"><is><t>plain</t></is></c>'
        '<c r="B1" t="inlineStr"><is><r><t>a</t></r><r><t>b</t></r></is></c>'
        '<c r="C1" t="inlineStr"><is><rPh sb="0" eb="1"><t>x</t></rPh>'
        '<t>kept</t></is></c>'
        '<c r="D1" t="inlineStr"><is><t xml:space="preserve">  lead  </t></is></c>'
        '<c r="E1" t="inlineStr"/></row>',
        dimension: 'A1:E1',
      );
      final rows = ir.sheets.single.rows.single;
      expect((rows[0] as XlsxTextCell).value, 'plain');
      expect((rows[1] as XlsxTextCell).value, 'ab');
      expect((rows[2] as XlsxTextCell).value, 'kept');
      expect((rows[3] as XlsxTextCell).value, '  lead  ');
      expect(rows[4], const XlsxEmptyCell());
    });

    test('shared strings: indices resolve; missing/out-of-range/malformed fail', () {
      final shared = '$xmlDecl<sst xmlns="$nsX" count="2" uniqueCount="2">'
          '<si><t>zero</t></si><si><r><t>o</t></r><r><t>ne</t></r></si></sst>';
      final ir = readXlsx(
        xlsxPackage(
          dimension: 'A1:B1',
          sharedStringsXml: shared,
          sheetXml: '<row r="1"><c r="A1" t="s"><v>0</v></c>'
              '<c r="B1" t="s"><v>1</v></c></row>',
        ),
      );
      final row = ir.sheets.single.rows.single;
      expect((row[0] as XlsxTextCell).value, 'zero');
      expect((row[1] as XlsxTextCell).value, 'one');

      // No sharedStrings part at all.
      expectCategory(
        xlsxPackage(
          dimension: 'A1',
          sheetXml: '<row r="1"><c r="A1" t="s"><v>0</v></c></row>',
        ),
        DocumentReadFormat.xlsx,
        DocumentReadCategory.xml,
      );
      // Out-of-range index.
      expectCategory(
        xlsxPackage(
          dimension: 'A1',
          sharedStringsXml: shared,
          sheetXml: '<row r="1"><c r="A1" t="s"><v>2</v></c></row>',
        ),
        DocumentReadFormat.xlsx,
        DocumentReadCategory.xml,
      );
      // Malformed / negative index, missing index.
      for (final cell in [
        '<c r="A1" t="s"><v>x</v></c>',
        '<c r="A1" t="s"><v>-1</v></c>',
        '<c r="A1" t="s"/>',
      ]) {
        expectCategory(
          xlsxPackage(
            dimension: 'A1',
            sharedStringsXml: shared,
            sheetXml: '<row r="1">$cell</row>',
          ),
          DocumentReadFormat.xlsx,
          DocumentReadCategory.xml,
        );
      }
    });

    test('t="e" / t="b" / t="d" / unknown types without <f> are unsupported', () {
      for (final cell in [
        '<c r="A1" t="e"><v>42</v></c>',
        '<c r="A1" t="e"><v>#DIV/0!</v></c>',
        '<c r="A1" t="b"><v>1</v></c>',
        '<c r="A1" t="b"><v>0</v></c>',
        '<c r="A1" t="d"><v>2024-01-01T00:00:00Z</v></c>',
        '<c r="A1" t="z"><v>x</v></c>',
      ]) {
        final error = readFailure(
          xlsxPackage(
            dimension: 'A1',
            sheetXml: '<row r="1">$cell</row>',
          ),
          DocumentReadFormat.xlsx,
        );
        expect(
          error.category,
          DocumentReadCategory.unsupported,
          reason: '$cell -> ${error.message}',
        );
      }
    });

    test('only explicit <f> is a formula; cached <v> and cached type are ignored',
        () {
      final ir = readSingleSheet(
        '<row r="1">'
        '<c r="A1"><f>SUM(B1:C1)</f><v>999</v></c>'
        '<c r="B1" t="e"><f>1+1</f><v>42</v></c>'
        '<c r="C1" t="b"><f>TRUE()</f><v>1</v></c>'
        '<c r="D1" t="str"><f>"x"&amp;"y"</f><v>xy</v></c>'
        '<c r="E1" t="n"><f>=A1*2</f></c>'
        '<c r="F1"><f>IF(A1&lt;5,"a&amp;b","c")</f></c>'
        '</row>',
        dimension: 'A1:F1',
      );
      final row = ir.sheets.single.rows.single;
      expect(row[0], const XlsxFormulaCell('SUM(B1:C1)'));
      expect(row[1], const XlsxFormulaCell('1+1'));
      expect(row[2], const XlsxFormulaCell('TRUE()'));
      expect(row[3], const XlsxFormulaCell('"x"&"y"'));
      expect(row[4], const XlsxFormulaCell('=A1*2'));
      expect(row[5], const XlsxFormulaCell('IF(A1<5,"a&b","c")'));
    });

    test('local formulas (same sheet, other sheet, quoted sheet) are accepted',
        () {
      for (final formula in [
        'A1+B1*2',
        'SUM(A1:B2)',
        "Sheet2!A1",
        "'表 2'!A1",
        'IF(A1<5,"a&b","c")',
        'ROUND(SUM(A1:A10)/COUNT(A1:A10),2)',
        'MAX(0,MIN(100,A1))',
      ]) {
        final ir = readSingleSheet(
          '<row r="1"><c r="A1"><f>${xmlEscape(formula)}</f></c></row>',
          dimension: 'A1',
        );
        expect(
          (ir.sheets.single.rows.single.single as XlsxFormulaCell).formula,
          formula,
        );
      }
    });

    test('formula rejections: external refs, URLs, UNC, DDE/WEBSERVICE and kinds',
        () {
      final cases = <String>[
        '[1]Sheet1!A1',
        "'[Book1.xlsx]Sheet1'!A1",
        'Table1[Column]',
        r"'\\server\share\x.xlsx'!A1",
        'WEBSERVICE("https://example.invalid/")',
        'DDE("cmd";"/c calc";"A1")',
        'CALL("kernel32";"GetTickCount")',
        'RTD("progid";"server";"topic")',
        'EXEC("cmd")',
        'HYPERLINK("http://example.invalid/")',
        'FILTERXML("http://example.invalid/","//x")',
        'http://example.invalid/',
        'file:///c:/x',
      ];
      for (final formula in cases) {
        final error = readFailure(
          xlsxPackage(
            dimension: 'A1',
            sheetXml:
                '<row r="1"><c r="A1"><f>${xmlEscape(formula)}</f></c></row>',
          ),
          DocumentReadFormat.xlsx,
        );
        expect(
          error.category,
          DocumentReadCategory.formula,
          reason: '$formula -> ${error.message}',
        );
      }
      // Non-normal formula kinds and empty formulas.
      for (final f in [
        '<f t="shared" ref="A1:A2" si="0">A1+1</f>',
        '<f t="shared" si="0"/>',
        '<f t="array" ref="A1">A1+1</f>',
        '<f t="dataTable" ref="A1"/>',
        '<f t="weird">A1</f>',
        '<f>   </f>',
        '<f/>',
      ]) {
        final error = readFailure(
          xlsxPackage(
            dimension: 'A1',
            sheetXml: '<row r="1"><c r="A1">$f</c></row>',
          ),
          DocumentReadFormat.xlsx,
        );
        expect(
          error.category,
          DocumentReadCategory.formula,
          reason: '$f -> ${error.message}',
        );
      }
    });

    test('text boundaries: 32767/32768/50000 accepted, 50001 budget', () {
      for (final length in [32767, 32768, 50000]) {
        final text = 'x' * length;
        final ir = readSingleSheet(
          '<row r="1"><c r="A1" t="inlineStr"><is><t>$text</t></is></c></row>',
          dimension: 'A1',
        );
        expect((ir.sheets.single.rows.single.single as XlsxTextCell).value.length,
            length);
      }
      expectCategory(
        xlsxPackage(
          dimension: 'A1',
          sheetXml:
              '<row r="1"><c r="A1" t="inlineStr"><is><t>${'x' * 50001}</t></is></c></row>',
        ),
        DocumentReadFormat.xlsx,
        DocumentReadCategory.budget,
      );
    });

    test('formula length: long formulas read up to the IR limit (50000)', () {
      final formula = 'A1+${'A1+' * 3000}1'; // 9005 characters
      final ir = readSingleSheet(
        '<row r="1"><c r="A1"><f>$formula</f></c></row>',
        dimension: 'A1',
      );
      expect((ir.sheets.single.rows.single.single as XlsxFormulaCell).formula,
          formula);
      expectCategory(
        xlsxPackage(
          dimension: 'A1',
          sheetXml: '<row r="1"><c r="A1"><f>${'A1+' * 17000}1</f></c></row>',
        ),
        DocumentReadFormat.xlsx,
        DocumentReadCategory.budget,
      );
    });
  });

  group('sheet names (G-15)', () {
    test('case-different names and trailing-space names are accepted', () {
      final ir = readXlsx(
        xlsxPackage(
          sheetName: 'S ',
          workbookExtra: '<sheet name="S" sheetId="2" r:id="rId2"/>'
              '<sheet name="s" sheetId="3" r:id="rId3"/>',
          workbookRelsExtra: '<Relationship Id="rId2" Type="$relBase/worksheet" '
              'Target="worksheets/sheet1.xml"/>'
              '<Relationship Id="rId3" Type="$relBase/worksheet" '
              'Target="worksheets/sheet1.xml"/>',
        ),
      );
      expect(ir.sheets.map((sheet) => sheet.name).toList(), ['S ', 'S', 's']);
    });

    test('U+0085 is not blank (JS trim semantics) and is preserved in names', () {
      final ir = readXlsx(xlsxPackage(sheetName: 'A\u0085'));
      expect(ir.sheets.single.name, 'A\u0085');
    });

    test('blank, reserved, too-long and exact-duplicate names are unsupported', () {
      for (final name in ['', ' ', '\t', '\uFEFF', 'a/b', r'a\b', 'a*b', 'a?b', 'a:b', 'a[b]', 'x' * 32]) {
        final error = readFailure(
          xlsxPackage(sheetName: name),
          DocumentReadFormat.xlsx,
        );
        expect(
          error.category,
          DocumentReadCategory.unsupported,
          reason: 'name=${name.codeUnits} -> ${error.message}',
        );
      }
      // 31 characters is fine.
      final longest = readXlsx(xlsxPackage(sheetName: 'x' * 31));
      expect(longest.sheets.single.name.length, 31);
      // Exact duplicates are rejected even when they point at the same part.
      expectCategory(
        xlsxPackage(
          workbookExtra: '<sheet name="Sheet1" sheetId="2" r:id="rId2"/>',
          workbookRelsExtra: '<Relationship Id="rId2" Type="$relBase/worksheet" '
              'Target="worksheets/sheet1.xml"/>',
        ),
        DocumentReadFormat.xlsx,
        DocumentReadCategory.unsupported,
      );
    });

    test('missing name / missing r:id / wrong rel type / missing target', () {
      expectCategory(
        xlsxPackage(
          workbookXml: '$xmlDecl<workbook xmlns="$nsX" xmlns:r="$nsR"><sheets>'
              '<sheet sheetId="1" r:id="rId1"/></sheets></workbook>',
        ),
        DocumentReadFormat.xlsx,
        DocumentReadCategory.unsupported,
      );
      expectCategory(
        xlsxPackage(
          workbookXml: '$xmlDecl<workbook xmlns="$nsX"><sheets>'
              '<sheet name="A" sheetId="1"/></sheets></workbook>',
        ),
        DocumentReadFormat.xlsx,
        DocumentReadCategory.xml,
      );
      expectCategory(
        xlsxPackage(
          workbookRelsXml: '$xmlDecl<Relationships xmlns="$nsPkgRel">'
              '<Relationship Id="rId1" Type="$relBase/styles" Target="styles.xml"/>'
              '</Relationships>',
        ),
        DocumentReadFormat.xlsx,
        DocumentReadCategory.xml,
      );
      expectCategory(
        xlsxPackage(
          workbookRelsExtra: '',
          workbookRelsXml: '$xmlDecl<Relationships xmlns="$nsPkgRel">'
              '<Relationship Id="rId1" Type="$relBase/worksheet" '
              'Target="worksheets/missing.xml"/></Relationships>',
        ),
        DocumentReadFormat.xlsx,
        DocumentReadCategory.xml,
      );
    });

    test('zero sheets is unsupported; 17 sheets exceeds the budget', () {
      expectCategory(
        xlsxPackage(
          workbookXml: '$xmlDecl<workbook xmlns="$nsX"><sheets/></workbook>',
        ),
        DocumentReadFormat.xlsx,
        DocumentReadCategory.unsupported,
      );
      final extraSheets = StringBuffer();
      final extraRels = StringBuffer();
      for (var i = 2; i <= 17; i++) {
        extraSheets.write('<sheet name="S$i" sheetId="$i" r:id="rId$i"/>');
        extraRels.write('<Relationship Id="rId$i" Type="$relBase/worksheet" '
            'Target="worksheets/sheet1.xml"/>');
      }
      expectCategory(
        xlsxPackage(
          workbookExtra: extraSheets.toString(),
          workbookRelsExtra: extraRels.toString(),
        ),
        DocumentReadFormat.xlsx,
        DocumentReadCategory.budget,
      );
    });
  });

  group('budgets and package structure', () {
    test('cell budget: maxCells is enforced across the grid', () {
      // A1:C2 = 6 cells.
      final six = xlsxPackage(dimension: 'A1:C2', sheetXml: '');
      expect(
        readXlsx(
          six,
          limits: const DocumentReadLimits(maxCells: 6),
        ).sheets.single.rows,
        hasLength(2),
      );
      final error = readFailure(
        six,
        DocumentReadFormat.xlsx,
        limits: const DocumentReadLimits(maxCells: 5),
      );
      expect(error.category, DocumentReadCategory.budget);
      // Default budget: A1:Z5000 = 130,000 cells > 100,000.
      expectCategory(
        xlsxPackage(dimension: 'A1:Z5000', sheetXml: ''),
        DocumentReadFormat.xlsx,
        DocumentReadCategory.budget,
      );
    });

    test('unknown worksheet elements are ignored (mergeCells etc.)', () {
      final ir = readXlsx(
        xlsxPackage(
          sheetRootXml: worksheetXml(
            'A1:B1',
            '<row r="1"><c r="A1"><v>1</v></c><c r="B1"><v>2</v></c></row>',
            extra:
                '<mergeCells count="1"><mergeCell ref="A1:B1"/></mergeCells>'
                '<ignoredErrors><ignoredError sqref="A1:B1"/></ignoredErrors>',
          ),
        ),
      );
      expect(ir.sheets.single.rows.single, [
        const XlsxNumberCell(1),
        const XlsxNumberCell(2),
      ]);
    });

    test('OLE/control/external elements in worksheet or workbook are rejected',
        () {
      expectCategory(
        xlsxPackage(
          sheetRootXml: worksheetXml(
            'A1',
            inlineCell('A1', 'x'),
            extra: '<oleObjects><oleObject r:id="rId1"/></oleObjects>',
          ),
        ),
        DocumentReadFormat.xlsx,
        DocumentReadCategory.external,
      );
      expectCategory(
        xlsxPackage(
          sheetRootXml: worksheetXml(
            'A1',
            inlineCell('A1', 'x'),
            extra: '<controls><control r:id="rId1"/></controls>',
          ),
        ),
        DocumentReadFormat.xlsx,
        DocumentReadCategory.macro,
      );
      expectCategory(
        xlsxPackage(
          workbookXml: '$xmlDecl<workbook xmlns="$nsX" xmlns:r="$nsR"><sheets>'
              '<sheet name="A" sheetId="1" r:id="rId1"/></sheets>'
              '<externalReferences><externalReference r:id="rId2"/>'
              '</externalReferences></workbook>',
        ),
        DocumentReadFormat.xlsx,
        DocumentReadCategory.external,
      );
    });

    test('malformed workbook / worksheet / missing main part', () {
      expectCategory(
        xlsxPackage(
          workbookXml: '$xmlDecl<workbook xmlns="$nsX"/>',
        ),
        DocumentReadFormat.xlsx,
        DocumentReadCategory.xml,
      );
      expectCategory(
        xlsxPackage(sheetRootXml: '$xmlDecl<notAWorksheet/>'),
        DocumentReadFormat.xlsx,
        DocumentReadCategory.xml,
      );
      // Root relationships point at a missing xl/workbook.xml.
      final missingMain = zipOf({
        '[Content_Types].xml': u8(
          '$xmlDecl<Types xmlns="$nsCt">'
          '<Default Extension="rels" ContentType="$ctRels"/>'
          '<Default Extension="xml" ContentType="application/xml"/></Types>',
        ),
        '_rels/.rels': u8(rootRelsXml('xl/workbook.xml')),
      });
      expectCategory(
        missingMain,
        DocumentReadFormat.xlsx,
        DocumentReadCategory.xml,
      );
    });
  });
}

/// A one-sheet XLSX whose single cell A1 has the given reference (usually an
/// invalid or out-of-range one).
List<int> readXlsxPackageWithCell(String reference) => xlsxPackage(
      dimension: 'A1',
      sheetXml: '<row r="1"><c r="$reference"><v>1</v></c></row>',
    );
