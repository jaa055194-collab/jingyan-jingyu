import 'dart:convert';
import 'dart:io';

import 'package:jingyu_client_kit/jingyu_client_kit.dart';
import 'package:test/test.dart';

void main() {
  late Directory temp;
  final modelId = 'a' * 40;

  setUp(() async {
    temp = await Directory.systemTemp.createTemp('vrm-store-test-');
  });

  tearDown(() async {
    try {
      await temp.delete(recursive: true);
    } on FileSystemException {
      // Windows can keep a file open for a moment; the test is done anyway.
    }
  });

  Future<VrmFileStore> open() => VrmFileStore.open(temp.path);

  group('open', () {
    test('creates the store and starts empty', () async {
      final store = await open();
      expect(store.models, isEmpty);
      expect(store.activeModelId, isNull);
      expect(Directory('${temp.path}${Platform.pathSeparator}models').existsSync(), isTrue);
    });

    test('rejects a relative root', () async {
      expect(
        () => VrmFileStore.open('relative/vrm'),
        throwsArgumentError,
      );
    });

    test('rejects an unreadable models.json', () async {
      await File('${temp.path}${Platform.pathSeparator}models.json')
          .writeAsString('{"schemaVersion":2}');
      expect(open, throwsFormatException);
    });
  });

  group('importModel', () {
    test('stores the file and lists the model', () async {
      final store = await open();
      final entry = await store.importModel(
        modelId: modelId,
        displayName: '  我的 VRM  ',
        bytes: const [1, 2, 3],
      );
      expect(entry.id, modelId);
      expect(entry.displayName, '我的 VRM');
      expect(store.models.single.id, modelId);
      expect(File(store.modelFile(modelId)).readAsBytesSync(), [1, 2, 3]);
      expect(store.activeModelId, isNull);
    });

    test('rejects empty bytes', () async {
      final store = await open();
      expect(
        () => store.importModel(modelId: modelId, displayName: 'x', bytes: const []),
        throwsFormatException,
      );
    });

    test('rejects an invalid model ID', () async {
      final store = await open();
      expect(
        () => store.importModel(
          modelId: '../escape',
          displayName: 'x',
          bytes: const [1],
        ),
        throwsFormatException,
      );
    });

    test('refuses a duplicate without replace', () async {
      final store = await open();
      await store.importModel(modelId: modelId, displayName: 'a', bytes: const [1]);
      expect(
        () => store.importModel(modelId: modelId, displayName: 'b', bytes: const [2]),
        throwsStateError,
      );
    });

    test('refuses an ID that differs only in case', () async {
      final store = await open();
      await store.importModel(modelId: modelId, displayName: 'a', bytes: const [1]);
      expect(
        () => store.importModel(
          modelId: modelId.toUpperCase(),
          displayName: 'b',
          bytes: const [2],
        ),
        throwsStateError,
      );
    });

    test('replacing keeps the old selection clear', () async {
      final store = await open();
      await store.importModel(modelId: modelId, displayName: 'a', bytes: const [1]);
      await store.setActive(modelId);
      await store.importModel(
        modelId: modelId,
        displayName: 'b',
        bytes: const [2, 2],
        replace: true,
      );
      expect(store.activeModelId, isNull);
      expect(File(store.modelFile(modelId)).readAsBytesSync(), [2, 2]);
    });
  });

  group('active selection', () {
    test('setActive requires a known model', () async {
      final store = await open();
      expect(() => store.setActive(modelId), throwsStateError);
    });

    test('setActive and clearActive persist', () async {
      final store = await open();
      await store.importModel(modelId: modelId, displayName: 'a', bytes: const [1, 2]);
      await store.setActive(modelId);
      final reopened = await open();
      expect(reopened.activeModelId, modelId);
      await reopened.clearActive();
      expect((await open()).activeModelId, isNull);
    });

    test('open clears an active model whose file vanished', () async {
      final store = await open();
      await store.importModel(modelId: modelId, displayName: 'a', bytes: const [1, 2]);
      await store.setActive(modelId);
      File(store.modelFile(modelId)).deleteSync();
      final reopened = await open();
      expect(reopened.activeModelId, isNull);
      expect(reopened.models, isEmpty);
    });
  });

  group('delete', () {
    test('removes the model and clears the selection', () async {
      final store = await open();
      await store.importModel(modelId: modelId, displayName: 'a', bytes: const [1]);
      await store.setActive(modelId);
      expect(await store.delete(modelId), isTrue);
      expect(store.models, isEmpty);
      expect(store.activeModelId, isNull);
      expect(Directory('${temp.path}${Platform.pathSeparator}models${Platform.pathSeparator}$modelId').existsSync(), isFalse);
      expect(await store.delete(modelId), isFalse);
    });
  });

  group('rollback', () {
    test('removes a leftover pending directory and keeps the committed one', () async {
      final store = await open();
      await store.importModel(modelId: modelId, displayName: 'a', bytes: const [1, 2]);
      final dir = Directory(
        '${temp.path}${Platform.pathSeparator}models${Platform.pathSeparator}$modelId',
      );
      Directory('${dir.path}.pending').createSync();
      final reopened = await open();
      expect(reopened.models.single.id, modelId);
      expect(Directory('${dir.path}.pending').existsSync(), isFalse);
    });

    test('rolls back a replace interrupted after the old rename', () async {
      final store = await open();
      await store.importModel(modelId: modelId, displayName: 'a', bytes: const [1, 2]);
      final dir = Directory(
        '${temp.path}${Platform.pathSeparator}models${Platform.pathSeparator}$modelId',
      );
      // Simulate: the old files were renamed to .old, then the swap died
      // before the new directory replaced them.
      dir.renameSync('${dir.path}.old');
      final reopened = await open();
      expect(reopened.models.single.id, modelId);
      expect(Directory(dir.path).existsSync(), isTrue);
      expect(File(reopened.modelFile(modelId)).readAsBytesSync(), [1, 2]);
      expect(Directory('${dir.path}.old').existsSync(), isFalse);
    });

    test('drops an index entry whose directory is gone', () async {
      final bytes = utf8.encode(
        jsonEncode({
          'schemaVersion': 1,
          'activeModelId': null,
          'models': [
            {'id': modelId, 'displayName': 'ghost', 'importedAt': DateTime.utc(2026).toIso8601String()},
          ],
        }),
      );
      await File('${temp.path}${Platform.pathSeparator}models.json').writeAsBytes(bytes);
      final store = await open();
      expect(store.models, isEmpty);
      final index = jsonDecode(
        File('${temp.path}${Platform.pathSeparator}models.json').readAsStringSync(),
      ) as Map<String, Object?>;
      expect(index['models'], isEmpty);
    });
  });
}
