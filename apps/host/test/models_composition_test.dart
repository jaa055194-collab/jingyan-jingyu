import 'dart:io';

import 'package:jingyu_core/jingyu_core.dart';
import 'package:jingyu_host/src/composition/models_modules.dart';
import 'package:jingyu_host/src/models/budget_gate.dart';
import 'package:jingyu_host/src/security/url_guard.dart';
import 'package:jingyu_host/src/storage/storage_module.dart';
import 'package:test/test.dart';

void main() {
  late Directory dir;
  late StorageModule storage;
  late ModelsInputs inputs;
  final clock = FakeClock(DateTime.utc(2026, 11, 16));

  setUp(() async {
    dir = await Directory.systemTemp.createTemp('models-composition-');
    storage = StorageModule(databasePath: '${dir.path}/host.sqlite');
    inputs = (
      workerExecutable: null,
      workerPath: null,
      database: storage.database,
      cipher: storage.cipher,
      clock: clock,
      urlGuard: UrlGuard(),
      imageAttachments: null,
      references: null,
      shortTermP2: null,
    );
  });

  tearDown(() async {
    await dir.delete(recursive: true);
  });

  test(
    'composeModels keeps runtime and stateless chat disabled without a worker',
    () {
      final composition = composeModels(inputs);

      expect(composition.runtime, isNull);
      expect(composition.statelessChat, isNull);
      expect(composition.providerDiscoveryRequest, isNull);
      expect(composition.budgetGate, isA<BudgetGate>());
    },
  );

  test('composeModels rejects an incomplete worker configuration', () {
    final invalid = (
      workerExecutable: Platform.resolvedExecutable,
      workerPath: null,
      database: storage.database,
      cipher: storage.cipher,
      clock: clock,
      urlGuard: UrlGuard(),
      imageAttachments: null,
      references: null,
      shortTermP2: null,
    );

    expect(() => composeModels(invalid), throwsA(isA<ArgumentError>()));
  });

  test('composeModels builds stateless chat from the configured runtime', () {
    final configured = (
      workerExecutable: Platform.resolvedExecutable,
      workerPath: File('bin/http_worker.dart').absolute.path,
      database: storage.database,
      cipher: storage.cipher,
      clock: clock,
      urlGuard: UrlGuard(),
      imageAttachments: null,
      references: null,
      shortTermP2: null,
    );

    final composition = composeModels(configured);

    expect(composition.runtime, isNotNull);
    expect(composition.statelessChat, isNotNull);
    expect(composition.providerDiscoveryRequest, isNotNull);
  });
}
