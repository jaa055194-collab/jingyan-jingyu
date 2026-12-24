import 'dart:convert';
import 'dart:typed_data';

import 'package:archive/archive.dart';
import 'package:client_flutter/features/lifecycle/import_package_flow.dart';
import 'package:client_flutter/net/host_connection.dart';
import 'package:client_flutter/net/lifecycle_api.dart';
import 'package:crypto/crypto.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:jingyu_core/jingyu_core.dart';

import 'support/import_package_fixtures.dart';

void main() {
  ImportPackageFlow flowOf(FakeImportPackageTransport transport) =>
      ImportPackageFlow(transport: transport, chunkBytes: 8);

  test('loadPackage verifies manifest, SHA256SUMS and every file locally', () {
    final fixture = buildImportPackageZipFixture();
    final flow = flowOf(FakeImportPackageTransport(fixture));
    final package = flow.loadPackage(fixture.zipBytes);

    expect(package.packageId, 'exp-import-fixture-1');
    expect(package.totalBytes, fixture.totalBytes);
    expect(package.files.keys, contains('persona.json'));
    // Declared-missing entries are metadata, not blockers.
    expect(package.declaredMissing, isNotEmpty);
    expect(
      (package.manifest['coverage'] as Map)['completeAccountExport'],
      true,
    );
    // The raw manifest text is forwarded byte-exact on register.
    expect(package.manifestText, utf8.decode(fixture.manifestBytes));
  });

  test(
    'loadPackage rejects a file whose digest disagrees with the manifest',
    () {
      final fixture = buildImportPackageZipFixture(
        swapFileShaPath: 'persona.json',
      );
      final flow = flowOf(FakeImportPackageTransport(fixture));
      expect(
        () => flow.loadPackage(fixture.zipBytes),
        throwsA(
          isA<ImportPackageException>()
              .having((e) => e.kind, 'kind', ImportPackageFailure.integrity)
              .having((e) => e.message, 'message', contains('SHA-256')),
        ),
      );
    },
  );

  test('loadPackage rejects a manifest-listed file missing from the zip', () {
    // The manifest lists attachments/att-1 but the zip omits the bytes: a
    // manifest-listed missing file is a blocker, unlike declaredMissing.
    final fixture = buildImportPackageZipFixture();
    final rebuilt = _zipWithout(fixture.zipBytes, 'attachments/att-1');
    final flow = flowOf(FakeImportPackageTransport(fixture));
    expect(
      () => flow.loadPackage(rebuilt),
      throwsA(
        isA<ImportPackageException>().having(
          (e) => e.message,
          'message',
          contains('声明缺件是阻断项'),
        ),
      ),
    );
  });

  test('loadPackage rejects SHA256SUMS mismatch', () {
    final fixture = buildImportPackageZipFixture(
      sumsDigestPath: 'persona.json',
    );
    final flow = flowOf(FakeImportPackageTransport(fixture));
    expect(
      () => flow.loadPackage(fixture.zipBytes),
      throwsA(
        isA<ImportPackageException>()
            .having((e) => e.kind, 'kind', ImportPackageFailure.integrity)
            .having((e) => e.message, 'message', contains('SHA256SUMS')),
      ),
    );
  });

  test('loadPackage rejects undeclared zip entries and unsafe paths', () {
    final fixture = buildImportPackageZipFixture(addUndeclaredEntry: true);
    final flow = flowOf(FakeImportPackageTransport(fixture));
    expect(
      () => flow.loadPackage(fixture.zipBytes),
      throwsA(
        isA<ImportPackageException>().having(
          (e) => e.message,
          'message',
          contains('未在 manifest 中声明'),
        ),
      ),
    );
  });

  test('register on a v1-only host shows the exact legacy notice (404)', () {
    final fixture = buildImportPackageZipFixture();
    final transport = FakeImportPackageTransport(fixture)
      ..registerError = const HostRequestException(
        Failure(FailureCode.notFound, '宿主请求失败 (404)'),
      );
    final flow = flowOf(transport);
    final package = flow.loadPackage(fixture.zipBytes);
    expect(
      () => flow.register(package),
      throwsA(
        isA<ImportPackageException>()
            .having((e) => e.kind, 'kind', ImportPackageFailure.legacyHost)
            .having((e) => e.message, 'message', '当前宿主仅支持旧版账号包，请升级后导入'),
      ),
    );
  });

  test('register on a host answering 405 also shows the legacy notice', () {
    final fixture = buildImportPackageZipFixture();
    final transport = FakeImportPackageTransport(fixture)
      ..registerError = const HostRequestException(
        Failure(FailureCode.unavailable, '宿主请求失败 (405)'),
      );
    final flow = flowOf(transport);
    final package = flow.loadPackage(fixture.zipBytes);
    expect(
      () => flow.register(package),
      throwsA(
        isA<ImportPackageException>().having(
          (e) => e.message,
          'message',
          '当前宿主仅支持旧版账号包，请升级后导入',
        ),
      ),
    );
  });

  test('register sends the raw manifest text for byte-exact digest', () async {
    final fixture = buildImportPackageZipFixture();
    final transport = FakeImportPackageTransport(fixture);
    final flow = flowOf(transport);
    final package = flow.loadPackage(fixture.zipBytes);
    await flow.register(package);
    expect(
      transport.registerRequests.single.manifestText,
      utf8.decode(fixture.manifestBytes),
    );
    expect(transport.registerRequests.single.sha256sums, isNotEmpty);
  });

  test(
    'uploadAll sends every chunk with the right offset and digest',
    () async {
      final fixture = buildImportPackageZipFixture();
      final transport = FakeImportPackageTransport(fixture);
      final flow = flowOf(transport);
      final package = flow.loadPackage(fixture.zipBytes);
      final batch = await flow.register(package);
      await flow.uploadAll(package, batch);

      final totalChunks = fixture.fileList.fold<int>(
        0,
        (sum, file) => sum + (file['chunkCount']! as int),
      );
      expect(transport.uploadRequests, hasLength(totalChunks));
      // Chunks are re-read and re-digested from the locally verified bytes.
      final persona = fixture.fileBytes('persona.json');
      final firstPersonaCall = transport.uploadRequests.firstWhere(
        (request) => request.path == 'persona.json',
      );
      expect(firstPersonaCall.offset, 0);
      expect(firstPersonaCall.sha256, cryptoSha256Of(persona.sublist(0, 8)));
    },
  );

  test(
    'uploadAll resumes the same batch and skips already verified chunks',
    () async {
      final fixture = buildImportPackageZipFixture();
      final transport = FakeImportPackageTransport(fixture);
      // Pretend persona.json (24 bytes → 3 chunks) was fully uploaded earlier.
      transport.preUploaded['persona.json'] = fixture
          .fileBytes('persona.json')
          .length;
      final flow = flowOf(transport);
      final package = flow.loadPackage(fixture.zipBytes);
      final batch = await flow.register(package);
      expect(
        batch.files.firstWhere((file) => file.path == 'persona.json').verified,
        isTrue,
      );

      await flow.uploadAll(package, batch);
      expect(
        transport.uploadRequests.where(
          (request) => request.path == 'persona.json',
        ),
        isEmpty,
      );
      final totalChunks = fixture.fileList.fold<int>(
        0,
        (sum, file) => sum + (file['chunkCount']! as int),
      );
      final personaChunks = (fixture.fileBytes('persona.json').length + 7) ~/ 8;
      expect(transport.uploadRequests, hasLength(totalChunks - personaChunks));
      expect(transport.registerCalls, 1);
    },
  );

  test(
    'uploadAll stops on a 409 conflict without losing the batchId',
    () async {
      final fixture = buildImportPackageZipFixture();
      final transport = FakeImportPackageTransport(fixture)
        ..chunkErrorOn[1] = const HostRequestException(
          Failure(FailureCode.conflict, 'chunk conflict'),
        );
      final flow = flowOf(transport);
      final package = flow.loadPackage(fixture.zipBytes);
      final batch = await flow.register(package);
      await expectLater(
        flow.uploadAll(package, batch),
        throwsA(
          isA<ImportPackageException>()
              .having((e) => e.kind, 'kind', ImportPackageFailure.conflict)
              .having((e) => e.message, 'message', contains('同一批次')),
        ),
      );
      // The batch object is untouched: the caller can retry the same batch.
      expect(batch.batchId, FakeImportPackageTransport.batchId);
      expect(transport.registerCalls, 1);
    },
  );

  test('mapping validation is fail-closed', () async {
    final fixture = buildImportPackageZipFixture();
    final transport = FakeImportPackageTransport(fixture);
    final flow = flowOf(transport);
    final package = flow.loadPackage(fixture.zipBytes);
    final batch = await flow.register(package);
    await flow.uploadAll(package, batch);
    final preflight = await flow.preflight(batch.batchId);

    final src = preflight.sourceAiProfiles.firstWhere(
      (profile) => profile.sourceAiProfileId == 'profile-src',
    );
    final old = preflight.sourceAiProfiles.firstWhere(
      (profile) => profile.sourceAiProfileId == 'profile-old',
    );

    // Missing mapping.
    expect(flow.mappingProblem(preflight, {}), contains('未选择映射目标'));
    // Duplicate target.
    expect(
      flow.mappingProblem(preflight, {
        'profile-src': const ImportMappingChoice.existing('ai-target-1'),
        'profile-old': const ImportMappingChoice.existing('ai-target-1'),
      }),
      contains('同一个目标 AI'),
    );
    // Mixed existing + create is valid.
    expect(
      flow.mappingProblem(preflight, {
        'profile-src': const ImportMappingChoice.existing('ai-target-1'),
        'profile-old': const ImportMappingChoice.create(),
      }),
      isNull,
    );
    expect(src.label, '小鲸');
    expect(old.sourceAiAccountId, 'ai-old');
  });

  test(
    'freezeMapping sends the exact wire shape for both choice kinds',
    () async {
      final fixture = buildImportPackageZipFixture();
      final transport = FakeImportPackageTransport(fixture);
      final flow = flowOf(transport);
      final package = flow.loadPackage(fixture.zipBytes);
      final batch = await flow.register(package);
      await flow.uploadAll(package, batch);

      final frozen = await flow.freezeMapping(batch.batchId, {
        'profile-src': const ImportMappingChoice.existing('ai-target-1'),
        'profile-old': const ImportMappingChoice.create(),
      });
      expect(transport.mappingRequests.single, {
        'profile-src': {'targetAiProfileId': 'ai-target-1'},
        'profile-old': {'create': true},
      });
      expect(frozen.mappingVersion, 1);
      expect(frozen.createdProfiles, hasLength(1));
      expect(frozen.createdProfiles.single.sourceAiProfileId, 'profile-old');
    },
  );

  test('commit returns the receipt; repeating returns it again', () async {
    final fixture = buildImportPackageZipFixture();
    final transport = FakeImportPackageTransport(fixture);
    final flow = flowOf(transport);
    final package = flow.loadPackage(fixture.zipBytes);
    final batch = await flow.register(package);
    await flow.uploadAll(package, batch);
    await flow.freezeMapping(batch.batchId, {
      'profile-src': const ImportMappingChoice.create(),
      'profile-old': const ImportMappingChoice.create(),
    });

    final first = await flow.commit(batch.batchId);
    expect(first.receiptSaved, isTrue);
    expect(first.imported['messages'], 2);
    expect(first.memorySourceMissing, 1);
    expect(first.memoryWatermarkHits, 2);
    expect(first.conflicts.single.kind, 'conversation');

    final second = await flow.commit(batch.batchId);
    expect(second.batchId, first.batchId);
    expect(second.memorySourceMissing, first.memorySourceMissing);
    expect(transport.lastCommittedBatchId, batch.batchId);
    expect(transport.commitCalls, 2);
    // No new batch, no new register.
    expect(transport.registerCalls, 1);
  });

  test('commit failure keeps the batchId and classifies the error', () async {
    final fixture = buildImportPackageZipFixture();
    final transport = FakeImportPackageTransport(fixture)
      ..commitError = const HostRequestException(
        Failure(FailureCode.unavailable, '宿主暂不可用'),
      );
    final flow = flowOf(transport);
    final package = flow.loadPackage(fixture.zipBytes);
    final batch = await flow.register(package);
    await expectLater(
      flow.commit(batch.batchId),
      throwsA(
        isA<ImportPackageException>()
            .having((e) => e.kind, 'kind', ImportPackageFailure.unavailable)
            .having((e) => e.message, 'message', contains('同一批次')),
      ),
    );
    expect(batch.batchId, FakeImportPackageTransport.batchId);
  });

  test('status reports published state and receipt presence', () async {
    final fixture = buildImportPackageZipFixture();
    final transport = FakeImportPackageTransport(fixture);
    final flow = flowOf(transport);
    final status = await flow.status(FakeImportPackageTransport.batchId);
    expect(status.state, 'staged');
    expect(status.hasReceipt, isFalse);
    expect(status.mappingVersion, 0);
  });

  test('Q5: register at a new version without confirm creates NO batch', () async {
    final fixture = buildImportPackageZipFixture();
    final transport = FakeImportPackageTransport(fixture)..maxFrozenVersion = 1;
    final flow = flowOf(transport);
    final package = flow.loadPackage(fixture.zipBytes);
    await expectLater(
      flow.register(package, mappingVersion: 2),
      throwsA(
        isA<ImportPackageException>()
            .having((e) => e.kind, 'kind', ImportPackageFailure.copyRequired)
            .having((e) => e.message, 'message', contains('显式确认创建新副本'))
            .having((e) => e.suggestedMappingVersion, 'suggested', 2),
      ),
    );
    // The host created no batch: nothing to upload into, default batch absent.
    expect(transport.createdBatchIds, isEmpty);
    expect(transport.uploadRequests, isEmpty);
    expect(transport.registerRequests.single.mappingVersion, 2);
    expect(transport.registerRequests.single.confirmCreateCopy, isFalse);
  });

  test(
    'Q5: explicit confirm creates a copy batch and the flow continues',
    () async {
      final fixture = buildImportPackageZipFixture();
      final transport = FakeImportPackageTransport(fixture)
        ..maxFrozenVersion = 1;
      final flow = flowOf(transport);
      final package = flow.loadPackage(fixture.zipBytes);

      final copy = await flow.register(
        package,
        mappingVersion: 2,
        confirmCreateCopy: true,
      );
      expect(copy.mappingVersion, 2);
      expect(copy.newCopy, isTrue);
      expect(copy.copyOf, FakeImportPackageTransport.batchId);
      expect(transport.createdBatchIds, [copy.batchId]);

      // Repeat the same explicit request: idempotent, no extra batch.
      final again = await flow.register(
        package,
        mappingVersion: 2,
        confirmCreateCopy: true,
      );
      expect(again.batchId, copy.batchId);
      expect(transport.createdBatchIds, [copy.batchId]);

      // The same upload → preflight → mapping → commit flow runs on the copy.
      await flow.uploadAll(package, copy);
      expect(
        transport.uploadRequests.every((r) => r.batchId == copy.batchId),
        isTrue,
      );
      final preflight = await flow.preflight(copy.batchId);
      await flow.freezeMapping(copy.batchId, {
        'profile-src': const ImportMappingChoice.create(),
        'profile-old': const ImportMappingChoice.create(),
      });
      final result = await flow.commit(copy.batchId);
      expect(result.batchId, copy.batchId);
      expect(preflight.mappingVersion, 2);
      expect(transport.registerRequests.length, 2);
    },
  );

  test('Q5: next copy version prefers the host suggestion over knownMax', () {
    expect(nextCopyMappingVersion(hostSuggested: 5, knownMax: 2), 5);
    expect(nextCopyMappingVersion(hostSuggested: null, knownMax: 2), 3);
    expect(nextCopyMappingVersion(hostSuggested: null, knownMax: 0), 1);
    expect(nextCopyMappingVersion(hostSuggested: 0, knownMax: 0), 1);
  });
}

String cryptoSha256Of(List<int> bytes) => sha256.convert(bytes).toString();

/// Builds a zip that contains `manifest.json` + `SHA256SUMS` verbatim from
/// [source] minus one entry. The manifest still lists the removed file, so
/// the flow must catch the missing bytes.
Uint8List _zipWithout(Uint8List source, String path) {
  final archive = ZipDecoder().decodeBytes(source);
  final rebuilt = Archive();
  for (final file in archive.files) {
    if (!file.isFile || file.name == path) continue;
    rebuilt.addFile(
      ArchiveFile(
        file.name,
        file.size,
        Uint8List.fromList(file.content as List<int>),
      ),
    );
  }
  return Uint8List.fromList(ZipEncoder().encode(rebuilt)!);
}
