import 'dart:convert';

import 'package:archive/archive.dart';
import 'package:client_flutter/features/lifecycle/export_package_flow.dart';
import 'package:flutter_test/flutter_test.dart';

import 'support/export_package_fixtures.dart';

List<int> _contentOf(ArchiveFile file) {
  final content = file.content;
  if (content == null) return const <int>[];
  return content as List<int>;
}

void main() {
  group('ExportPackageFlow', () {
    test('happy path: multi-chunk binary, zero-length file and missing model', () async {
      final fixture = buildExportPackageFixture();
      final transport = FakeExportPackageTransport(fixture);
      final store = FakeBackupPackageStore();
      final flow = ExportPackageFlow(transport: transport, store: store);
      final events = <ExportPackageProgress>[];

      final result = await flow.run(onProgress: events.add);

      expect(result.saved, isNotNull);
      expect(result.saved!.name, 'jingyu-account-package-2026-12-24.zip');
      expect(result.saved!.bytes, result.zipBytes);
      expect(result.entryCount, fixture.files.length + 2);
      expect(
        transport.downloadCalls,
        fixture.package.files.fold<int>(0, (sum, file) => sum + file.chunkCount),
      );
      expect(transport.preflightCalls, 1);
      expect(transport.createCalls, 1);
      expect(store.calls, 1);
      expect(store.lastName, 'jingyu-account-package-2026-12-24.zip');
      expect(store.lastBytes, isNotNull);

      // Progress: preflight first, save last, multi-chunk and empty-file steps.
      expect(events.first.phase, ExportPackagePhase.preflight);
      expect(events.last.phase, ExportPackagePhase.save);
      final downloads = events
          .where((event) => event.phase == ExportPackagePhase.download)
          .toList();
      expect(
        downloads.any(
          (event) =>
              event.chunkCount > 1 && event.chunkIndex == event.chunkCount,
        ),
        isTrue,
      );
      expect(downloads.any((event) => event.chunkCount == 0), isTrue);
      expect(downloads.any((event) => event.fileIndex > 0), isTrue);

      // The zip holds manifest + SHA256SUMS + every host data file, byte-exact.
      final archive = ZipDecoder().decodeBytes(store.lastBytes!);
      final expectedNames = <String>{
        'manifest.json',
        'SHA256SUMS',
        ...fixture.files.keys,
      };
      expect(archive.files.map((file) => file.name).toSet(), expectedNames);
      for (final file in archive.files) {
        final content = _contentOf(file);
        if (file.name == 'manifest.json') {
          // Exactly the host manifest bytes (re-encoded in host key order).
          expect(content, fixture.manifestBytes);
        } else if (file.name == 'SHA256SUMS') {
          expect(utf8.decode(content), fixture.package.sha256sums);
        } else {
          expect(content, fixture.files[file.name], reason: file.name);
        }
      }
      final empty = archive.files.singleWhere(
        (file) => file.name == 'attachments/att-empty',
      );
      expect(empty.size, 0);
      expect(_contentOf(empty), isEmpty);

      // Missing VRM assets are reported by the package, not hidden.
      expect(result.package.missingModels.single.label, '旧模型');
      expect(result.preflight.domain('aiProviders')!.state, 'excluded');
    });

    test('chunk sha256 mismatch is an explicit failure and writes nothing', () async {
      final fixture = buildExportPackageFixture(
        chunkSizeBytes: 16,
        binarySize: 40,
        modelSize: 40,
      );
      final transport = FakeExportPackageTransport(fixture)
        ..corruptOnDownload = 0;
      final store = FakeBackupPackageStore();
      final flow = ExportPackageFlow(transport: transport, store: store);

      await expectLater(
        flow.run(),
        throwsA(
          isA<ExportPackageException>()
              .having((error) => error.kind, 'kind', ExportPackageFailure.integrity)
              .having((error) => error.message, 'message', contains('分块 sha256')),
        ),
      );
      expect(transport.downloadCalls, 1);
      expect(store.calls, 0);
      expect(store.lastBytes, isNull);
    });

    test('final file sha256 mismatch is rejected even when chunks are intact', () async {
      final fixture = buildExportPackageFixture(
        chunkSizeBytes: 16,
        binarySize: 40,
        modelSize: 40,
        tamperFileShaPath: 'attachments/att-big',
      );
      final transport = FakeExportPackageTransport(fixture);
      final store = FakeBackupPackageStore();
      final flow = ExportPackageFlow(transport: transport, store: store);

      await expectLater(
        flow.run(),
        throwsA(
          isA<ExportPackageException>()
              .having((error) => error.kind, 'kind', ExportPackageFailure.integrity)
              .having((error) => error.message, 'message', contains('文件 sha256')),
        ),
      );
      // Every chunk through the end of that file was fetched, then the
      // whole-file check failed; no later file or save was attempted.
      final target = fixture.package.file('attachments/att-big')!;
      final expectedCalls = fixture.package.files
              .takeWhile((file) => file.path != target.path)
              .fold<int>(0, (sum, file) => sum + file.chunkCount) +
          target.chunkCount;
      expect(transport.downloadCalls, expectedCalls);
      expect(store.calls, 0);
    });

    test('409 conflict maps to the stale notice and is never retried', () async {
      final fixture = buildExportPackageFixture(
        chunkSizeBytes: 16,
        binarySize: 40,
        modelSize: 40,
      );
      final transport = FakeExportPackageTransport(fixture)
        ..conflictOnDownload = 0;
      final store = FakeBackupPackageStore();
      final flow = ExportPackageFlow(transport: transport, store: store);

      await expectLater(
        flow.run(),
        throwsA(
          isA<ExportPackageException>()
              .having((error) => error.kind, 'kind', ExportPackageFailure.stale)
              .having(
                (error) => error.message,
                'message',
                exportPackageStaleMessage,
              ),
        ),
      );
      expect(transport.downloadCalls, 1);
      expect(transport.createCalls, 1);
      expect(transport.preflightCalls, 1);
      expect(store.calls, 0);
    });

    test('404 not found maps to the recreate notice and writes nothing', () async {
      final fixture = buildExportPackageFixture(
        chunkSizeBytes: 16,
        binarySize: 40,
        modelSize: 40,
      );
      final transport = FakeExportPackageTransport(fixture)
        ..notFoundOnDownload = 0;
      final store = FakeBackupPackageStore();
      final flow = ExportPackageFlow(transport: transport, store: store);

      await expectLater(
        flow.run(),
        throwsA(
          isA<ExportPackageException>()
              .having((error) => error.kind, 'kind', ExportPackageFailure.notFound)
              .having(
                (error) => error.message,
                'message',
                exportPackageNotFoundMessage,
              ),
        ),
      );
      expect(transport.downloadCalls, 1);
      expect(store.calls, 0);
    });

    test('over-budget packages are refused without truncation or a save', () async {
      final fixture = buildExportPackageFixture(
        chunkSizeBytes: 16,
        binarySize: 40,
        modelSize: 40,
      );
      final transport = FakeExportPackageTransport(fixture);
      final store = FakeBackupPackageStore();
      final flow = ExportPackageFlow(
        transport: transport,
        store: store,
        maxPackageBytes: 10,
      );

      await expectLater(
        flow.run(),
        throwsA(
          isA<ExportPackageException>()
              .having((error) => error.kind, 'kind', ExportPackageFailure.budget)
              .having((error) => error.message, 'message', contains('超过本机导出上限'))
              .having((error) => error.message, 'message', contains('不会截断')),
        ),
      );
      expect(transport.createCalls, 1);
      expect(transport.downloadCalls, 0);
      expect(store.calls, 0);
      expect(store.lastBytes, isNull);
    });

    test('cancelling the platform dialog is not reported as saved', () async {
      final fixture = buildExportPackageFixture(
        chunkSizeBytes: 16,
        binarySize: 40,
        modelSize: 40,
      );
      final transport = FakeExportPackageTransport(fixture);
      final store = FakeBackupPackageStore()..cancel = true;
      final flow = ExportPackageFlow(transport: transport, store: store);

      final result = await flow.run();
      expect(result.canceled, isTrue);
      expect(result.saved, isNull);
      expect(result.zipBytes, greaterThan(0));
      expect(store.calls, 1);
      expect(store.lastBytes, isNotNull);
    });

    test('store failure is an explicit save failure', () async {
      final fixture = buildExportPackageFixture(
        chunkSizeBytes: 16,
        binarySize: 40,
        modelSize: 40,
      );
      final transport = FakeExportPackageTransport(fixture);
      final store = FakeBackupPackageStore()
        ..error = StateError(r'C:\private\account-package.zip failed');
      final flow = ExportPackageFlow(transport: transport, store: store);

      await expectLater(
        flow.run(),
        throwsA(
          isA<ExportPackageException>()
              .having((error) => error.kind, 'kind', ExportPackageFailure.save)
              .having((error) => error.message, 'message', contains('保存失败')),
        ),
      );
      expect(store.calls, 1);
    });

    test('zip entries are written for every file including empty ones', () async {
      final fixture = buildExportPackageFixture(
        chunkSizeBytes: 16,
        binarySize: 40,
        modelSize: 40,
      );
      final transport = FakeExportPackageTransport(fixture);
      final store = FakeBackupPackageStore();
      final flow = ExportPackageFlow(transport: transport, store: store);

      await flow.run();
      final archive = ZipDecoder().decodeBytes(store.lastBytes!);
      for (final file in fixture.package.files) {
        final entry = archive.files.where((value) => value.name == file.path);
        expect(entry, hasLength(1), reason: file.path);
        expect(
          _contentOf(entry.single).length,
          file.size,
          reason: file.path,
        );
        if (file.size == 0) {
          expect(_contentOf(entry.single), isEmpty);
        } else {
          expect(_contentOf(entry.single), fixture.files[file.path]);
        }
      }
      expect(
        archive.files.length,
        fixture.package.files.length + 2,
      );
    });
  });

  group('suggestedPackageFileName', () {
    test('uses the host generatedAt day and a zip extension', () {
      final fixture = buildExportPackageFixture(
        chunkSizeBytes: 16,
        binarySize: 40,
        modelSize: 40,
      );
      expect(
        suggestedPackageFileName(fixture.package),
        'jingyu-account-package-2026-12-24.zip',
      );
    });
  });
}
