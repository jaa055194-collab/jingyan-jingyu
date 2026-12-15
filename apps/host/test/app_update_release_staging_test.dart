import 'dart:io';

import 'package:crypto/crypto.dart';
import 'package:jingyu_host/src/app_update/app_release.dart';
import 'package:jingyu_host/src/app_update/directory_app_release_store.dart';
import 'package:test/test.dart';

List<int> _payload(int size, int seed) =>
    List<int>.generate(size, (index) => (index * 31 + seed) % 251);

Future<File> _write(Directory directory, String name, List<int> bytes) async {
  final file = File('${directory.path}/$name');
  await file.writeAsBytes(bytes, flush: true);
  return file;
}

void main() {
  late Directory directory;

  setUp(() async {
    directory = await Directory.systemTemp.createTemp(
      'jingyu-app-release-stage-',
    );
  });

  tearDown(() async {
    if (await directory.exists()) await directory.delete(recursive: true);
  });

  test(
    'old + new versioned copies win over wrong names, .part files and placeholders',
    () async {
      final store = DirectoryAppReleaseStore(directory.path);
      final old = await _write(
        directory,
        'jingyu-1.1.0+7.apk',
        _payload(2048, 1),
      );
      await old.setLastModified(DateTime.utc(2026, 12, 14));
      final staged = await _write(
        directory,
        'jingyu-1.1.0+8.apk',
        _payload(2048, 2),
      );
      await staged.setLastModified(DateTime.utc(2026, 12, 15));
      // Newer wrong-named, in-flight and placeholder files must never outrank
      // the versioned copy the staging tool produced.
      final wrongName = await _write(
        directory,
        'app-release.apk',
        _payload(4096, 3),
      );
      await wrongName.setLastModified(DateTime.utc(2026, 12, 15, 1));
      final inFlight = await _write(
        directory,
        'jingyu-1.1.0+9.apk.part',
        _payload(4096, 4),
      );
      await inFlight.setLastModified(DateTime.utc(2026, 12, 15, 2));
      final placeholder = await _write(
        directory,
        'jingyu-1.2.0+10.apk',
        _payload(10, 5),
      );
      await placeholder.setLastModified(DateTime.utc(2026, 12, 15, 3));
      // The delivery manifest is an audit record, never a release candidate.
      await _write(
        directory,
        'app-update-manifest.json',
        List<int>.filled(64, 0x7B),
      );

      final latest = await store.latest();

      expect(latest, isNotNull);
      expect(latest!.fileName, 'jingyu-1.1.0+8.apk');
      expect(latest.versionName, '1.1.0');
      expect(latest.versionCode, 8);
      expect(latest.sha256, sha256.convert(_payload(2048, 2)).toString());
      expect(await store.byFileName('app-release.apk'), isNull);
      expect(await store.byFileName('jingyu-1.1.0+9.apk.part'), isNull);
      expect(
        await store.byFileName('jingyu-1.2.0+10.apk'),
        isNull,
        reason: 'files below the 1024-byte host floor are placeholders',
      );
      expect(
        (await store.byFileName('jingyu-1.1.0+7.apk'))!.versionCode,
        7,
      );
      expect(
        (await store.byFileName('jingyu-1.1.0+8.apk'))!.versionCode,
        8,
      );
    },
  );

  test(
    'atomic staging: .part is ignored until renamed, then becomes the latest release',
    () async {
      final store = DirectoryAppReleaseStore(directory.path);
      await _write(directory, 'jingyu-1.1.0+8.apk', _payload(2048, 1));
      final part = await _write(
        directory,
        'jingyu-1.1.0+9.apk.part',
        _payload(2048, 2),
      );

      expect((await store.latest())!.versionCode, 8);
      expect(await store.byFileName('jingyu-1.1.0+9.apk.part'), isNull);

      final finalFile = File('${directory.path}/jingyu-1.1.0+9.apk');
      await part.rename(finalFile.path);

      final latest = await store.latest();
      expect(latest!.fileName, 'jingyu-1.1.0+9.apk');
      expect(latest.versionCode, 9);
      expect(latest.sha256, sha256.convert(_payload(2048, 2)).toString());
    },
  );

  test(
    'same version code selects the newest modification, including a staged replacement',
    () async {
      final store = DirectoryAppReleaseStore(directory.path);
      final older = await _write(
        directory,
        'jingyu-1.1.0+8.apk',
        _payload(2048, 1),
      );
      await older.setLastModified(DateTime.utc(2026, 12, 14));
      final newer = await _write(
        directory,
        'jingyu-1.1.0-cn+8.apk',
        _payload(2048, 2),
      );
      await newer.setLastModified(DateTime.utc(2026, 12, 15));

      final latest = await store.latest();
      expect(latest!.fileName, 'jingyu-1.1.0-cn+8.apk');
      expect(latest.versionCode, 8);
      expect(latest.versionName, '1.1.0-cn');

      // Replacing the same version name atomically makes the rebuilt copy win.
      final part = await _write(
        directory,
        'jingyu-1.1.0+8.apk.part',
        _payload(4096, 3),
      );
      final finalFile = File('${directory.path}/jingyu-1.1.0+8.apk');
      await part.rename(finalFile.path);
      await finalFile.setLastModified(DateTime.utc(2026, 12, 16));

      final afterRebuild = await store.latest();
      expect(afterRebuild!.fileName, 'jingyu-1.1.0+8.apk');
      expect(
        afterRebuild.sha256,
        sha256.convert(_payload(4096, 3)).toString(),
      );
    },
  );

  test('host name parser mirrors the staging tool contract', () {
    expect(
      parseAppReleaseFileName('jingyu-1.1.0+8.apk'),
      (versionName: '1.1.0', versionCode: 8),
    );
    expect(
      parseAppReleaseFileName('jingyu-1.1.0-cn+8.apk'),
      (versionName: '1.1.0-cn', versionCode: 8),
    );
    expect(parseAppReleaseFileName('app-release.apk'), isNull);
    expect(parseAppReleaseFileName('jingyu-1.1.0+8.apk.part'), isNull);
    expect(parseAppReleaseFileName('jingyu-1.1.0+0.apk'), isNull);
  });
}
