import 'dart:io';

import 'package:jingyu_core/jingyu_core.dart';
import 'package:jingyu_host/src/composition/host_dependencies.dart';
import 'package:jingyu_host/src/composition/models_modules.dart';
import 'package:jingyu_host/src/config.dart';
import 'package:jingyu_host/src/models/budget_gate.dart';
import 'package:jingyu_host/src/security/url_guard.dart';
import 'package:jingyu_host/src/storage/storage_module.dart';
import 'package:test/test.dart';

void main() {
  late Directory dir;
  late StorageModule storage;
  late HostDependencies dependencies;
  final clock = FakeClock(DateTime.utc(2026, 11, 16));

  setUp(() async {
    dir = await Directory.systemTemp.createTemp('models-composition-');
    storage = StorageModule(databasePath: '${dir.path}/host.sqlite');
    dependencies = HostDependencies(
      config: HostConfig(dataDir: dir.path),
      clock: clock,
      storage: storage,
      urlGuard: UrlGuard(),
    );
  });

  tearDown(() async {
    await dir.delete(recursive: true);
  });

  test('dependencies are read-only adapters over the same storage objects', () {
    expect(dependencies.database, same(storage.database));
    expect(dependencies.cipher, same(storage.cipher));
    expect(dependencies.auditLog, same(storage.auditLog));
  });

  test('composeModels keeps model runtime disabled without a worker', () {
    final composition = composeModels(dependencies);

    expect(composition.runtime, isNull);
    expect(composition.budgetGate, isA<BudgetGate>());
  });

  test('composeModels rejects an incomplete worker configuration', () {
    final invalid = HostDependencies(
      config: HostConfig(
        dataDir: dir.path,
        modelWorkerExecutable: Platform.resolvedExecutable,
      ),
      clock: clock,
      storage: storage,
      urlGuard: UrlGuard(),
    );

    expect(() => composeModels(invalid), throwsA(isA<ArgumentError>()));
  });
}
