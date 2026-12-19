import 'dart:convert';
import 'dart:io';

import 'package:archive/archive.dart';
import 'package:jingyu_documents/jingyu_documents.dart';
import 'package:test/test.dart';

import '../reference/malicious/zip_builder.dart';
import 'read_support.dart';

void main() {
  final samples = loadManifestSamples();
  final byFile = {for (final sample in samples) sample.file: sample};

  void verifyCrc(ArchiveFile file) {
    expect(
      crc32(file.content),
      file.crc32,
      reason: 'CRC mismatch on ${file.name}',
    );
  }

  group('independent package:archive cross-check (dev dependency only)', () {
    test('archive decodes the writer DOCX; my reader matches IR and entries',
        () async {
      final data = <String, Object?>{
        'schemaVersion': 1,
        'kind': 'docx',
        'title': '对照 <&>',
        'paragraphs': [
          {'text': '正文'},
          {'text': '一级', 'style': 'heading1'},
          {'text': '要点', 'style': 'bullet'},
        ],
      };
      final ir = validateDocumentIr(data);
      final bytes = await writeBytes(ir);
      final zip = ZipDecoder().decodeBytes(bytes);
      expect(zip.files, hasLength(9));
      for (final file in zip.files) {
        verifyCrc(file);
        expect(file.name.contains('..'), isFalse);
      }
      final my = readDocx(bytes);
      expect(my.toJson(), ir.toJson());
      // Independent raw XML evidence: title/heading/bullet styles are present.
      final document = utf8.decode(
        zip.firstWhere((file) => file.name == 'word/document.xml').content,
      );
      expect(document, contains('w:val="Title"'));
      expect(document, contains('w:val="Heading1"'));
      expect(document, contains('<w:numPr>'));
    });

    test('archive sees SheetJS t="e" formulas; reader returns formulas', () {
      final bytes =
          File('reference/samples/xlsx/edge-cells.xlsx').readAsBytesSync();
      final zip = ZipDecoder().decodeBytes(bytes);
      for (final file in zip.files) {
        verifyCrc(file);
      }
      final sheet = utf8.decode(
        zip.firstWhere((file) => file.name == 'xl/worksheets/sheet1.xml').content,
      );
      expect(sheet, contains('t="e"><f>'));
      final my = readXlsx(bytes);
      expect(my.sheets.single.rows[1][0], const XlsxFormulaCell('SUM(A1:B1)'));
      expect(my.sheets.single.rows[1][1], const XlsxFormulaCell('=SUM(A1:B1)'));
    });

    test('archive exposes the raw Zip Slip / duplicate entry names', () {
      final slipBytes = byFile['reject/zip-slip.docx']!.readBytes();
      final slipZip = ZipDecoder().decodeBytes(slipBytes);
      expect(slipZip.files.map((file) => file.name), contains('../evil.txt'));
      expectCategory(
        slipBytes,
        DocumentReadFormat.docx,
        DocumentReadCategory.zip,
      );

      final duplicateBytes = byFile['reject/zip-duplicate.docx']!.readBytes();
      final duplicateZip = ZipDecoder().decodeBytes(duplicateBytes);
      // package:archive (like JSZip) collapses same-name entries to one; the
      // raw central directory still holds two records, which is why the
      // reader checks duplicates before any name normalisation/collapsing.
      expect(
        duplicateZip.files
            .where((file) => file.name == 'word/document.xml')
            .length,
        1,
      );
      expectCategory(
        duplicateBytes,
        DocumentReadFormat.docx,
        DocumentReadCategory.zip,
      );
    });

    test('archive confirms the bomb ratio and total that trigger the budget',
        () {
      final bombBytes = byFile['reject/zip-bomb-ratio.docx']!.readBytes();
      final zip = ZipDecoder().decodeBytes(bombBytes);
      var totalUncompressed = 0;
      for (final file in zip.files) {
        if (!file.isFile) continue;
        totalUncompressed += file.size;
      }
      expect(totalUncompressed, greaterThan(4 * 1024 * 1024));
      expect(totalUncompressed / bombBytes.length, greaterThan(100));
      final error = readFailure(bombBytes, DocumentReadFormat.docx);
      expect(error.category, DocumentReadCategory.budget);
      expect(error.message, contains('压缩比'));

      final singleBytes =
          byFile['reject/zip-bomb-single-entry.docx']!.readBytes();
      final singleZip = ZipDecoder().decodeBytes(singleBytes);
      expect(
        singleZip.files
            .firstWhere((file) => file.name == 'extra/big.bin')
            .size,
        greaterThan(16 * 1024 * 1024),
      );
      expectCategory(
        singleBytes,
        DocumentReadFormat.docx,
        DocumentReadCategory.budget,
      );
    });

    test('archive reads stored entries; my reader matches on deflate+stored',
        () {
      final stored = docxPackage(
        body: wPara(wRun('stored正文')),
        title: '存储',
        compress: false,
      );
      final zip = ZipDecoder().decodeBytes(stored);
      for (final file in zip.files) {
        verifyCrc(file);
      }
      expect(readDocx(stored).title, '存储');
      final deflated = docxPackage(
        body: wPara(wRun('deflated正文')),
        title: '压缩',
      );
      final zipDeflated = ZipDecoder().decodeBytes(deflated);
      for (final file in zipDeflated.files) {
        verifyCrc(file);
      }
      expect(readDocx(deflated).paragraphs.single.text, 'deflated正文');
    });
  });
}
