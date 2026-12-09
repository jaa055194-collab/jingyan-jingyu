import 'dart:io';

import 'package:crypto/crypto.dart';
import 'package:jingyu_host/src/app_update/directory_app_release_store.dart';
import 'package:test/test.dart';

List<int> _payload(int size, int seed) =>
    List<int>.generate(size, (index) => (index * 31 + seed) % 251);

Future<File> _writeApk(Directory directory, String name, List<int> bytes) async {
  final file = File('${directory.path}/$name');
  await file.writeAsBytes(bytes, flush: true);
  return file;
}

void main() {
  late Directory directory;

  setUp(() async {
    directory = await Directory.systemTemp.createTemp('jingyu-app-release-');
  });

  tearDown(() async {
    if (await directory.exists()) await directory.delete(recursive: true);
  });

  test('missing directory publishes nothing', () async {
    final store = DirectoryAppReleaseStore('${directory.path}/absent');
    expect(await store.latest(), isNull);
    expect(await store.byFileName('jingyu-1.0.2+3.apk'), isNull);
  });

  test('latest picks the highest version code, not the newest write', () async {
    final store = DirectoryAppReleaseStore(directory.path);
    await _writeApk(directory, 'jingyu-1.0.2+3.apk', _payload(2048, 1));
    final newerWrite = await _writeApk(
      directory,
      'jingyu-1.0.1+2.apk',
      _payload(2048, 2),
    );
    await newerWrite.setLastModified(DateTime.now().toUtc());
    final release = await store.latest();
    expect(release, isNotNull);
    expect(release!.fileName, 'jingyu-1.0.2+3.apk');
    expect(release.versionName, '1.0.2');
    expect(release.versionCode, 3);
    expect(release.sizeBytes, 2048);
    expect(release.publishedAt.isUtc, isTrue);
  });

  test('same version code falls back to the newest modification', () async {
    final store = DirectoryAppReleaseStore(directory.path);
    final older = await _writeApk(
      directory,
      'jingyu-1.0.2+3.apk',
      _payload(2048, 1),
    );
    await older.setLastModified(DateTime.utc(2026, 1, 1));
    await _writeApk(directory, 'jingyu-1.0.2-cn+3.apk', _payload(2048, 2));
    final release = await store.latest();
    expect(release!.fileName, 'jingyu-1.0.2-cn+3.apk');
  });

  test('ignores files outside the publish convention and empty placeholders', () async {
    final store = DirectoryAppReleaseStore(directory.path);
    await _writeApk(directory, 'app-release.apk', _payload(2048, 1));
    await _writeApk(directory, 'jingyu-1.0.2.apk', _payload(2048, 2));
    await _writeApk(directory, 'jingyu-1.0.3+4.apk', _payload(10, 3));
    await Directory('${directory.path}/nested').create();
    expect(await store.latest(), isNull);
  });

  test('manifest hash is the SHA-256 of the served file', () async {
    final bytes = _payload(4096, 7);
    await _writeApk(directory, 'jingyu-1.0.2+3.apk', bytes);
    final release = await DirectoryAppReleaseStore(directory.path).latest();
    expect(release!.sha256, sha256.convert(bytes).toString());
    expect(release.path, endsWith('jingyu-1.0.2+3.apk'));
  });

  test('hash cache refreshes when the file changes', () async {
    final store = DirectoryAppReleaseStore(directory.path);
    final file = await _writeApk(
      directory,
      'jingyu-1.0.2+3.apk',
      _payload(2048, 1),
    );
    final first = await store.latest();
    final replacement = _payload(4096, 9);
    await file.writeAsBytes(replacement, flush: true);
    final second = await store.latest();
    expect(second!.sizeBytes, 4096);
    expect(second.sha256, sha256.convert(replacement).toString());
    expect(second.sha256, isNot(first!.sha256));
  });

  test('byFileName resolves only published files inside the directory', () async {
    await _writeApk(directory, 'jingyu-1.0.2+3.apk', _payload(2048, 1));
    final store = DirectoryAppReleaseStore(directory.path);
    final release = await store.byFileName('jingyu-1.0.2+3.apk');
    expect(release, isNotNull);
    expect(release!.fileName, 'jingyu-1.0.2+3.apk');
    expect(await store.byFileName('jingyu-9.9.9+99.apk'), isNull);
    expect(await store.byFileName('app-release.apk'), isNull);
    expect(await store.byFileName('../jingyu-1.0.2+3.apk'), isNull);
    expect(await store.byFileName('..'), isNull);
    expect(await store.byFileName('${directory.path}/jingyu-1.0.2+3.apk'), isNull);
  });
}
