import 'dart:typed_data';

import 'package:jingyu_documents/jingyu_documents.dart';
import 'package:test/test.dart';

import '../reference/malicious/zip_builder.dart';
import 'read_support.dart';

Uint8List docxWithZeros(int zeroBytes, {int? declaredSize}) => buildZipBytes([
      ZipSpec(
        '[Content_Types].xml',
        u8('$xmlDecl<Types xmlns="$nsCt">'
            '<Default Extension="rels" ContentType="$ctRels"/>'
            '<Default Extension="xml" ContentType="application/xml"/>'
            '<Override PartName="/word/document.xml" ContentType="$ctDocxMain"/>'
            '<Override PartName="/docProps/core.xml" ContentType="$ctCore"/>'
            '</Types>'),
      ),
      ZipSpec('_rels/.rels', u8(rootRelsXml('word/document.xml'))),
      ZipSpec(
        'word/document.xml',
        u8('$xmlDecl<w:document xmlns:w="$nsW"><w:body>'
            '${wPara(wRun('正文'))}</w:body></w:document>'),
      ),
      ZipSpec('word/_rels/document.xml.rels', u8('$xmlDecl<Relationships xmlns="$nsPkgRel"/>')),
      ZipSpec('docProps/core.xml', u8(coreXml('样例'))),
      ZipSpec(
        'extra/zeros.bin',
        Uint8List(zeroBytes),
        declaredUncompressedSize: declaredSize,
      ),
    ]);

void main() {
  final base = docxPackage(body: wPara(wRun('正文')), title: '样例');

  group('default limits', () {
    test('match the documented D1 values', () {
      const limits = DocumentReadLimits();
      expect(limits.maxInputBytes, 16 * 1024 * 1024);
      expect(limits.maxEntries, 512);
      expect(limits.maxEntryUncompressedBytes, 16 * 1024 * 1024);
      expect(limits.maxTotalUncompressedBytes, 64 * 1024 * 1024);
      expect(limits.maxCompressionRatio, 100);
      expect(limits.minCompressionRatioTotalBytes, 4 * 1024 * 1024);
      expect(limits.maxCells, 100000);
      expect(limits.maxXmlNodes, 500000);
      expect(limits.maxXmlDepth, 64);
      expect(limits.timeBudget, const Duration(seconds: 5));
    });

    test('negative limits are rejected as a budget error', () {
      for (final limits in <DocumentReadLimits>[
        const DocumentReadLimits(maxInputBytes: -1),
        const DocumentReadLimits(maxEntries: -1),
        const DocumentReadLimits(maxEntryUncompressedBytes: -1),
        const DocumentReadLimits(maxTotalUncompressedBytes: -1),
        const DocumentReadLimits(maxCompressionRatio: -1),
        const DocumentReadLimits(minCompressionRatioTotalBytes: -1),
        const DocumentReadLimits(maxCells: -1),
        const DocumentReadLimits(maxXmlNodes: -1),
        const DocumentReadLimits(maxXmlDepth: -1),
        const DocumentReadLimits(timeBudget: Duration(milliseconds: -1)),
      ]) {
        final error = readFailure(base, DocumentReadFormat.docx, limits: limits);
        expect(error.category, DocumentReadCategory.budget);
        expect(error.message, contains('预算'));
      }
    });
  });

  group('input and resource budgets', () {
    test('input byte limit is strict and applies before ZIP parsing', () {
      final exact = readDocx(
        base,
        limits: DocumentReadLimits(maxInputBytes: base.length),
      );
      expect(exact.title, '样例');
      final error = readFailure(
        base,
        DocumentReadFormat.docx,
        limits: DocumentReadLimits(maxInputBytes: base.length - 1),
      );
      expect(error.category, DocumentReadCategory.budget);
      expect(error.message, contains('输入字节'));

      // Default 16 MiB limit: 16 MiB + 1 is a budget error, exactly 16 MiB is
      // not (it proceeds to ZIP parsing and fails as a ZIP error).
      final tooLarge = readFailure(
        Uint8List(16 * 1024 * 1024 + 1),
        DocumentReadFormat.docx,
      );
      expect(tooLarge.category, DocumentReadCategory.budget);
      final exactLimit = readFailure(
        Uint8List(16 * 1024 * 1024),
        DocumentReadFormat.docx,
      );
      expect(exactLimit.category, DocumentReadCategory.zip);
    });

    test('entry count includes directory entries', () {
      final directoryVariant = buildZipBytes([
        for (final spec in _docxSpecs())
          ZipSpec(spec.name, spec.data, compress: spec.compress),
        ZipSpec('word/', const <int>[], compress: false),
      ]);
      expect(
        readDocx(
          directoryVariant,
          limits: const DocumentReadLimits(maxEntries: 6),
        ).title,
        '样例',
      );
      final error = readFailure(
        directoryVariant,
        DocumentReadFormat.docx,
        limits: const DocumentReadLimits(maxEntries: 5),
      );
      expect(error.category, DocumentReadCategory.budget);
      expect(error.message, contains('条目数'));
    });

    test('per-entry and total uncompressed size limits', () {
      final smallEntry = readFailure(
        base,
        DocumentReadFormat.docx,
        limits: const DocumentReadLimits(maxEntryUncompressedBytes: 10),
      );
      expect(smallEntry.category, DocumentReadCategory.budget);
      expect(smallEntry.message, contains('单条解压'));

      final smallTotal = readFailure(
        base,
        DocumentReadFormat.docx,
        limits: const DocumentReadLimits(maxTotalUncompressedBytes: 10),
      );
      expect(smallTotal.category, DocumentReadCategory.budget);
      expect(smallTotal.message, contains('总解压'));
    });

    test('ratio applies only above the total-size floor (dual threshold)', () {
      // 512 KiB of zeros: ratio >> 100, but the declared total stays below the
      // default 4 MiB floor, so the default limits accept the package.
      final smallBomb = docxWithZeros(512 * 1024);
      final ir = readDocx(smallBomb);
      expect(ir.title, '样例');
      // With the floor disabled the same package is rejected by the ratio.
      final error = readFailure(
        smallBomb,
        DocumentReadFormat.docx,
        limits: const DocumentReadLimits(minCompressionRatioTotalBytes: 0),
      );
      expect(error.category, DocumentReadCategory.budget);
      expect(error.message, contains('压缩比'));
      // 5 MiB of zeros exceeds the floor and the ratio.
      final bigBomb = docxWithZeros(5 * 1024 * 1024);
      final bigError = readFailure(bigBomb, DocumentReadFormat.docx);
      expect(bigError.category, DocumentReadCategory.budget);
      expect(bigError.message, contains('压缩比'));
    });

    test('time budget: Duration.zero fails at the first checkpoint', () {
      for (final format in DocumentReadFormat.values) {
        final bytes = format == DocumentReadFormat.markdown
            ? u8('# x\n')
            : format == DocumentReadFormat.html
                ? u8(restrictedHtml())
                : base;
        final error = readFailure(
          bytes,
          format,
          limits: const DocumentReadLimits(timeBudget: Duration.zero),
        );
        expect(error.category, DocumentReadCategory.budget);
        expect(error.message, contains('时间预算'));
      }
      // A generous budget succeeds.
      expect(
        readDocx(
          base,
          limits: const DocumentReadLimits(timeBudget: Duration(minutes: 1)),
        ).title,
        '样例',
      );
    });

    test('input bytes: List<int>, non-Uint8List and out-of-range values', () {
      final list = List<int>.of(base);
      expect(readDocx(list).title, '样例');
      expectCategory(
        <int>[...base, 256],
        DocumentReadFormat.docx,
        DocumentReadCategory.unsupported,
        limits: DocumentReadLimits(maxInputBytes: base.length + 10),
      );
      expectCategory(
        <int>[-1, ...base],
        DocumentReadFormat.docx,
        DocumentReadCategory.unsupported,
        limits: DocumentReadLimits(maxInputBytes: base.length + 10),
      );
    });
  });

  group('ZIP structure details', () {
    test('stored (method 0) entries are accepted', () {
      final stored = docxPackage(
        body: wPara(wRun('stored正文')),
        title: '存储',
        compress: false,
      );
      final ir = readDocx(stored);
      expect(ir.title, '存储');
      expect(ir.paragraphs.single.text, 'stored正文');
    });

    test('a declared ZIP64 extra field in the local header is rejected', () {
      final bytes = buildZipBytes([
        for (final spec in _docxSpecs())
          ZipSpec(
            spec.name,
            spec.data,
            compress: spec.compress,
            zip64ExtraInLocal: spec.name == 'word/document.xml',
          ),
      ]);
      final error = readFailure(bytes, DocumentReadFormat.docx);
      expect(error.category, DocumentReadCategory.zip);
      expect(error.message, contains('ZIP64'));
    });

    test('EOCD entry count must match the central directory', () {
      final tooMany = buildZipBytes(
        _docxSpecs(),
        declaredEntryCount: _docxSpecs().length + 1,
      );
      expect(readFailure(tooMany, DocumentReadFormat.docx).category,
          DocumentReadCategory.zip);
      final tooFew = buildZipBytes(
        _docxSpecs(),
        declaredEntryCount: _docxSpecs().length - 1,
      );
      expect(readFailure(tooFew, DocumentReadFormat.docx).category,
          DocumentReadCategory.zip);
    });

    test('trailing garbage after the EOCD is rejected', () {
      final bytes = Uint8List.fromList([...base, 0x00]);
      expect(
        readFailure(bytes, DocumentReadFormat.docx).category,
        DocumentReadCategory.zip,
      );
    });

    test('an empty ZIP archive is not an OOXML document', () {
      final empty = buildZipBytes(<ZipSpec>[]);
      final error = readFailure(empty, DocumentReadFormat.docx);
      expect(error.category, DocumentReadCategory.unsupported);
    });

    test('duplicate directory names and directory entries with data', () {
      final duplicateDirs = buildZipBytes([
        for (final spec in _docxSpecs())
          ZipSpec(spec.name, spec.data, compress: spec.compress),
        ZipSpec('dir/', const <int>[], compress: false),
        ZipSpec('DIR/', const <int>[], compress: false),
      ]);
      final duplicateError =
          readFailure(duplicateDirs, DocumentReadFormat.docx);
      expect(duplicateError.category, DocumentReadCategory.zip);
      expect(duplicateError.message, contains('重复'));

      final dirWithData = buildZipBytes([
        for (final spec in _docxSpecs())
          ZipSpec(spec.name, spec.data, compress: spec.compress),
        ZipSpec('dir/', u8('data'), compress: false),
      ]);
      final dataError = readFailure(dirWithData, DocumentReadFormat.docx);
      expect(dataError.category, DocumentReadCategory.zip);
      expect(dataError.message, contains('目录'));
    });
  });

  group('exception contract', () {
    test('read failures are always DocumentReadException with a category name',
        () {
      final cases = <List<int>>[
        Uint8List(0),
        u8('not a zip'),
        u8('<html>'),
        u8('<!doctype html>'),
        base.sublist(0, base.length ~/ 2),
        Uint8List.fromList([...base, 1, 2, 3]),
      ];
      for (final bytes in cases) {
        try {
          readDocument(bytes, format: DocumentReadFormat.docx);
          fail('expected a DocumentReadException');
        } on DocumentReadException catch (error) {
          expect(error.message, isNotEmpty);
          expect(error.toString(), contains(error.category.name));
        } catch (error) {
          fail('non-DocumentReadException escaped: ${error.runtimeType}');
        }
      }
    });

    test('no raw FormatException/RangeError escapes for every format', () {
      final weird = <List<int>>[
        [0xFF, 0xFE, 0x00],
        [0x00, 0x01, 0x02, 0x03],
        [0x50, 0x4B, 0x03, 0x04],
        List<int>.filled(100, 0x7F),
      ];
      for (final format in DocumentReadFormat.values) {
        for (final bytes in weird) {
          try {
            readDocument(bytes, format: format);
          } on DocumentReadException catch (error) {
            expect(error.message, isNotEmpty);
          } catch (error) {
            fail(
              '$format: raw ${error.runtimeType} escaped for $bytes: $error',
            );
          }
        }
      }
    });
  });
}

List<ZipSpec> _docxSpecs() => [
      ZipSpec(
        '[Content_Types].xml',
        u8('$xmlDecl<Types xmlns="$nsCt">'
            '<Default Extension="rels" ContentType="$ctRels"/>'
            '<Default Extension="xml" ContentType="application/xml"/>'
            '<Override PartName="/word/document.xml" ContentType="$ctDocxMain"/>'
            '<Override PartName="/docProps/core.xml" ContentType="$ctCore"/>'
            '</Types>'),
      ),
      ZipSpec('_rels/.rels', u8(rootRelsXml('word/document.xml'))),
      ZipSpec(
        'word/document.xml',
        u8('$xmlDecl<w:document xmlns:w="$nsW"><w:body>'
            '${wPara(wRun('正文'))}</w:body></w:document>'),
      ),
      ZipSpec(
        'word/_rels/document.xml.rels',
        u8('$xmlDecl<Relationships xmlns="$nsPkgRel"/>'),
      ),
      ZipSpec('docProps/core.xml', u8(coreXml('样例'))),
    ];
