import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:client_flutter/features/model_center/local_model_catalog.dart';
import 'package:client_flutter/features/model_center/local_model_weights.dart';
import 'package:flutter_test/flutter_test.dart';

const _spec = LocalModelSpec(
  id: 'tiny-test',
  displayName: 'Tiny test model',
  url:
      'https://huggingface.co/example/tiny/resolve/'
      '0123456789abcdef/tiny.gguf',
  sizeBytes: 3,
  sha256: 'ba7816bf8f01cfea414140de5dae2223b00361a396177a9cb410ff61f20015ad',
  license: 'apache-2.0',
  contextSize: 2048,
  recommendedThreads: 4,
);

const _requiredFreeBytes = 3 + 128 * 1024 * 1024;

class _FakeTransport {
  _FakeTransport(this.chunks);

  final List<List<int>> chunks;
  var calls = 0;
  int? requestedFromByte;

  Future<Stream<List<int>>> call(
    LocalModelSpec spec, {
    int fromByte = 0,
  }) async {
    calls++;
    requestedFromByte = fromByte;
    return Stream<List<int>>.fromIterable(chunks);
  }
}

void main() {
  late Directory temporaryDirectory;
  late Directory root;

  setUp(() async {
    temporaryDirectory = await Directory.systemTemp.createTemp(
      'local-model-weight-store-test-',
    );
    root = Directory(
      '${temporaryDirectory.path}${Platform.pathSeparator}weights',
    );
  });

  tearDown(() async {
    if (await temporaryDirectory.exists()) {
      await temporaryDirectory.delete(recursive: true);
    }
  });

  GgufWeightStore store(
    WeightStreamFactory fetch, {
    int availableBytes = _requiredFreeBytes,
  }) => GgufWeightStore(
    root: root,
    fetch: fetch,
    freeSpace: (_) async => availableBytes,
    catalog: const [_spec],
  );

  File weightFile() =>
      File('${root.path}${Platform.pathSeparator}tiny-test.gguf');
  File partFile() =>
      File('${root.path}${Platform.pathSeparator}tiny-test.gguf.part');
  File oldFile() =>
      File('${root.path}${Platform.pathSeparator}tiny-test.gguf.old');
  File manifestFile() =>
      File('${root.path}${Platform.pathSeparator}manifest.json');

  test('install streams verifies and persists an exact manifest', () async {
    final transport = _FakeTransport([
      [97],
      [98, 99],
    ]);
    final progress = <(int, int)>[];

    final result = await store(transport.call).install(
      _spec,
      progress: (received, total) => progress.add((received, total)),
    );

    expect(transport.calls, 1);
    expect(transport.requestedFromByte, 0);
    expect(progress, [(1, 3), (3, 3)]);
    expect(result.sizeBytes, 3);
    expect(result.sha256, _spec.sha256);
    expect(await result.file.readAsBytes(), [97, 98, 99]);
    expect(result.file.path, weightFile().path);
    expect(await partFile().exists(), isFalse);
    expect(await oldFile().exists(), isFalse);
    expect(jsonDecode(await manifestFile().readAsString()), {
      'version': 1,
      'selectedModelId': null,
      'models': {
        'tiny-test': {
          'fileName': 'tiny-test.gguf',
          'sizeBytes': 3,
          'sha256': _spec.sha256,
        },
      },
    });

    final currentStore = store(transport.call);
    final state = await currentStore.state(_spec);
    expect(state.installed, isTrue);
    expect(state.selected, isFalse);
    expect(state.file?.path, weightFile().path);
    expect((await currentStore.states([_spec])).single.installed, isTrue);
  });

  test('select persists an installed model after the native canary', () async {
    final transport = _FakeTransport([
      [97, 98, 99],
    ]);
    final currentStore = store(transport.call);
    await expectLater(
      currentStore.select(_spec),
      throwsA(isA<WeightNotInstalledException>()),
    );

    await currentStore.install(_spec);
    expect((await currentStore.state(_spec)).selected, isFalse);
    await currentStore.select(_spec);

    final reloadedState = await store(transport.call).state(_spec);
    expect(reloadedState.installed, isTrue);
    expect(reloadedState.selected, isTrue);
  });

  test('clearSelection preserves the installed weight', () async {
    final transport = _FakeTransport([
      [97, 98, 99],
    ]);
    final currentStore = store(transport.call);
    await currentStore.install(_spec);
    await currentStore.select(_spec);

    await currentStore.clearSelection();

    final state = await store(transport.call).state(_spec);
    expect(state.installed, isTrue);
    expect(state.selected, isFalse);
    expect(await weightFile().readAsBytes(), [97, 98, 99]);
  });

  test(
    'install rejects same-size wrong bytes without selecting a model',
    () async {
      final transport = _FakeTransport([
        [97, 98, 100],
      ]);

      await expectLater(
        store(transport.call).install(_spec),
        throwsA(isA<WeightChecksumMismatchException>()),
      );

      expect(await weightFile().exists(), isFalse);
      expect(await partFile().exists(), isFalse);
      expect(await manifestFile().exists(), isFalse);
      final state = await store(transport.call).state(_spec);
      expect(state.installed, isFalse);
      expect(state.selected, isFalse);
    },
  );

  test('install rejects shorter and longer exact-size mismatches', () async {
    for (final bytes in [
      [97, 98],
      [97, 98, 99, 100],
    ]) {
      final transport = _FakeTransport([bytes]);
      await expectLater(
        store(transport.call).install(_spec),
        throwsA(
          isA<WeightSizeMismatchException>()
              .having((error) => error.expectedBytes, 'expectedBytes', 3)
              .having(
                (error) => error.actualBytes,
                'actualBytes',
                bytes.length,
              ),
        ),
      );
      expect(await weightFile().exists(), isFalse);
      expect(await partFile().exists(), isFalse);
      expect(await manifestFile().exists(), isFalse);
    }
  });

  test(
    'stops an oversized stream before writing beyond the catalog size',
    () async {
      // Break caught: hashing unlimited bytes and rejecting only at end-of-stream.
      var produced = 0;
      Stream<List<int>> oversized() async* {
        produced++;
        yield [97, 98, 99];
        produced++;
        yield [100];
        produced++;
        yield [100];
      }

      await expectLater(
        store((spec, {fromByte = 0}) async => oversized()).install(_spec),
        throwsA(
          isA<WeightSizeMismatchException>()
              .having((error) => error.expectedBytes, 'expectedBytes', 3)
              .having((error) => error.actualBytes, 'actualBytes', 4),
        ),
      );
      expect(produced, 2);
      expect(await partFile().exists(), isFalse);
    },
  );

  test(
    'selected but missing or corrupted weights stay selected and unavailable',
    () async {
      // Break caught: converting local corruption into silent remote routing.
      final transport = _FakeTransport([
        [97, 98, 99],
      ]);
      final currentStore = store(transport.call);
      await currentStore.install(_spec);
      await currentStore.select(_spec);

      await weightFile().writeAsBytes([97, 98, 100]);
      var state = await currentStore.state(_spec);
      expect(state.installed, isFalse);
      expect(state.selected, isTrue);

      await weightFile().delete();
      state = await currentStore.state(_spec);
      expect(state.installed, isFalse);
      expect(state.selected, isTrue);
    },
  );

  test('cancel leaves no selected model or partial file', () async {
    final controller = StreamController<List<int>>();
    final firstChunkWritten = Completer<void>();
    final token = LocalDownloadToken();
    final install = store((spec, {fromByte = 0}) async => controller.stream)
        .install(
          _spec,
          token: token,
          progress: (received, total) {
            if (received == 1 && !firstChunkWritten.isCompleted) {
              firstChunkWritten.complete();
            }
          },
        );
    final expectation = expectLater(
      install,
      throwsA(isA<WeightInstallCancelledException>()),
    );

    controller.add([97]);
    await firstChunkWritten.future;
    token.cancel();
    await expectation;
    await controller.close();

    expect(token.isCancelled, isTrue);
    expect(await weightFile().exists(), isFalse);
    expect(await partFile().exists(), isFalse);
    expect(await manifestFile().exists(), isFalse);
    final state = await store(
      (spec, {fromByte = 0}) async => const Stream<List<int>>.empty(),
    ).state(_spec);
    expect(state.installed, isFalse);
    expect(state.selected, isFalse);
  });

  test('cancel interrupts the fetch wait and cleans a late stream', () async {
    // Break caught: cancellation being ignored until response headers arrive.
    final fetch = Completer<Stream<List<int>>>();
    final token = LocalDownloadToken();
    final install = store((spec, {fromByte = 0}) => fetch.future)
        .install(_spec, token: token);
    final expectation = expectLater(
      install.timeout(const Duration(milliseconds: 100)),
      throwsA(isA<WeightInstallCancelledException>()),
    );

    token.cancel();
    await expectation;
    fetch.complete(const Stream<List<int>>.empty());

    expect(await partFile().exists(), isFalse);
    expect(await manifestFile().exists(), isFalse);
  });

  test('failed replacement preserves the old file and selection', () async {
    final good = _FakeTransport([
      [97, 98, 99],
    ]);
    await store(good.call).install(_spec);
    await store(good.call).select(_spec);
    final originalManifest = await manifestFile().readAsString();

    final corrupt = _FakeTransport([
      [97, 98, 100],
    ]);
    await expectLater(
      store(corrupt.call).install(_spec),
      throwsA(isA<WeightChecksumMismatchException>()),
    );

    expect(await weightFile().readAsBytes(), [97, 98, 99]);
    expect(await manifestFile().readAsString(), originalManifest);
    expect(await partFile().exists(), isFalse);
    expect(await oldFile().exists(), isFalse);
    final state = await store(good.call).state(_spec);
    expect(state.installed, isTrue);
    expect(state.selected, isTrue);
  });

  test('install preflights size plus 128 MiB before fetching', () async {
    final transport = _FakeTransport([
      [97, 98, 99],
    ]);

    await expectLater(
      store(
        transport.call,
        availableBytes: _requiredFreeBytes - 1,
      ).install(_spec),
      throwsA(
        isA<InsufficientWeightSpaceException>()
            .having(
              (error) => error.requiredBytes,
              'requiredBytes',
              _requiredFreeBytes,
            )
            .having(
              (error) => error.availableBytes,
              'availableBytes',
              _requiredFreeBytes - 1,
            ),
      ),
    );

    expect(transport.calls, 0);
    expect(await weightFile().exists(), isFalse);
    expect(await partFile().exists(), isFalse);
    expect(await manifestFile().exists(), isFalse);
  });

  test('remove deletes weight manifest and pending artifacts', () async {
    final transport = _FakeTransport([
      [97, 98, 99],
    ]);
    final currentStore = store(transport.call);
    await currentStore.install(_spec);
    await partFile().writeAsBytes([1]);
    await oldFile().writeAsBytes([2]);

    await currentStore.remove(_spec.id);

    expect(await weightFile().exists(), isFalse);
    expect(await manifestFile().exists(), isFalse);
    expect(await partFile().exists(), isFalse);
    expect(await oldFile().exists(), isFalse);
    final state = await currentStore.state(_spec);
    expect(state.installed, isFalse);
    expect(state.selected, isFalse);
  });

  test(
    'reconcile deletes stale part and old files but keeps installed weight',
    () async {
      final transport = _FakeTransport([
        [97, 98, 99],
      ]);
      final currentStore = store(transport.call);
      await currentStore.install(_spec);
      final staleFiles = [
        partFile(),
        oldFile(),
        File('${root.path}${Platform.pathSeparator}abandoned.part'),
        File('${root.path}${Platform.pathSeparator}abandoned.old'),
        File('${root.path}${Platform.pathSeparator}manifest.json.part'),
        File('${root.path}${Platform.pathSeparator}manifest.json.old'),
      ];
      for (final file in staleFiles) {
        await file.writeAsBytes([0]);
      }

      await currentStore.reconcile();

      for (final file in staleFiles) {
        expect(await file.exists(), isFalse, reason: file.path);
      }
      expect(await weightFile().readAsBytes(), [97, 98, 99]);
      expect(await manifestFile().exists(), isTrue);
      expect((await currentStore.state(_spec)).installed, isTrue);
    },
  );

  test(
    'reconcile restores recovery copies before deleting stale parts',
    () async {
      // Break caught: deleting the only valid weight/manifest after a crash window.
      final currentStore = store(
        _FakeTransport([
          [97, 98, 99],
        ]).call,
      );
      await currentStore.install(_spec);
      await currentStore.select(_spec);
      await weightFile().rename(oldFile().path);
      await manifestFile().rename('${manifestFile().path}.old');
      await partFile().writeAsBytes([1]);

      await currentStore.reconcile();

      final state = await currentStore.state(_spec);
      expect(state.installed, isTrue);
      expect(state.selected, isTrue);
      expect(await weightFile().exists(), isTrue);
      expect(await manifestFile().exists(), isTrue);
      expect(await partFile().exists(), isFalse);
      expect(await oldFile().exists(), isFalse);
      expect(await File('${manifestFile().path}.old').exists(), isFalse);
    },
  );

  test('strict manifest rejects unknown fields', () async {
    final transport = _FakeTransport([
      [97, 98, 99],
    ]);
    final currentStore = store(transport.call);
    await currentStore.install(_spec);
    final manifest =
        jsonDecode(await manifestFile().readAsString()) as Map<String, Object?>;
    manifest['unexpected'] = true;
    await manifestFile().writeAsString(jsonEncode(manifest));

    await expectLater(
      currentStore.state(_spec),
      throwsA(isA<WeightManifestException>()),
    );
  });
}
