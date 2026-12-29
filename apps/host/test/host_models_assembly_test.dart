import 'dart:io';
import 'package:jingyu_core/jingyu_core.dart';

import 'package:jingyu_host/jingyu_host.dart';
import 'package:jingyu_host/src/storage/database.dart';
import 'package:jingyu_host/src/models/model_runtime.dart';
import 'package:jingyu_host/src/models/models_module.dart';
import 'package:jingyu_host_kit/jingyu_host_kit.dart';
import 'package:jingyu_protocol/jingyu_protocol.dart';
import 'package:test/test.dart';

void main() {
  test(
    'trusted process worker configuration assembles runtime without starting a child',
    () async {
      final worker = File('bin/http_worker.dart').absolute.path;
      final envConfig = HostConfig.fromEnvironment({
        'JINGYU_MODEL_WORKER_EXECUTABLE': Platform.resolvedExecutable,
        'JINGYU_MODEL_WORKER_PATH': worker,
      });
      expect(envConfig.modelWorkerPath, worker);
      expect(
        () => defaultModules(
          const HostConfig(modelWorkerPath: 'missing'),
          const SystemClock(),
        ),
        throwsArgumentError,
      );
      final configured = defaultModules(
        envConfig,
        const SystemClock(),
      ).whereType<ModelsModule>().single;
      expect(configured.providerDiscoveryRequest, isNotNull);
      final offline = defaultModules(
        const HostConfig(),
        const SystemClock(),
      ).whereType<ModelsModule>().single;
      expect(offline.providerDiscoveryRequest, isNull);
      final dir = await Directory.systemTemp.createTemp(
        'jingyu-model-runtime-assembly-',
      );
      final host = await buildHost(
        config: HostConfig(
          dataDir: dir.path,
          modelWorkerExecutable: envConfig.modelWorkerExecutable,
          modelWorkerPath: worker,
        ),
      );
      addTearDown(() async {
        await host.shutdown();
        await dir.delete(recursive: true);
      });
      expect(host.registry.services.maybeGet<ModelRuntime>(), isNotNull);
    },
  );

  test(
    'default host assembles provider and AI identity migrations and authenticated routes',
    () async {
      final dir = await Directory.systemTemp.createTemp(
        'jingyu-model-assembly-',
      );
      final host = await buildHost(config: HostConfig(dataDir: dir.path));
      addTearDown(() async {
        await host.shutdown();
        await dir.delete(recursive: true);
      });
      final db = host.registry.services.get<Database>();
      expect(
        (await db.query(
          'SELECT version FROM schema_migrations ORDER BY version',
        )).map((row) => row['version']),
        [
          1,
          100,
          101,
          102,
          200,
          205,
          206,
          207,
          208,
          209,
          210,
          211,
          212,
          213,
          214,
          215,
          216,
          217,
          218,
          219,
          220,
          221,
          222,
          300,
          301,
          302,
          303,
          304,
          305,
          306,
          307,
          310,
          311,
          312,
          313,
          320,
          321,
          322,
          323,
          330,
          331,
          500,
          501,
          502,
          503,
          504,
          505,
          506,
          507,
          508,
          509,
          600,
          601,
          602,
          603,
          604,
          605,
          606,
          607,
          608,
          609,
          610,
          611,
          612,
          613,
          614,
          615,
          616,
          617,
          618,
          619,
          620,
          621,
          622,
          623,
          624,
          625,
          626,
          627,
          628,
          629,
          630,
          632,
          633,
          634,
          635,
          636,
          637,
          638,
          639,
          700,
          701,
          702,
          703,
          710,
          720,
          721,
          800,
          801,
          802,
          803,
          804,
          805,
          806,
          807,
          808,
          809,
          810,
          811,
          812,
          813,
          900,
          901,
          902,
          903,
          904,
          905,
          906,
          907,
          908,
          909,
          910,
          911,
          912,
          913,
          914,
          915,
          916,
          917,
          918,
          1200,
          1201,
          1202,
          1203,
          1204,
          1205,
          1206,
          1300,
          1301,
          1302,
          1303,
          1304,
          1305,
          1306,
          1307,
          1308,
          1309,
          1310,
          1311,
          1312,
          1313,
          1314,
          1315,
          1316,
          1317,
          1318,
          1319,
          1320,
          1321,
          1322,
          1323,
          1324,
          1325,
          1326,
          1327,
          1329,
          1330,
          1331,
          1332,
          1333,
          1334,
          1335,
          1336,
          1337,
          1338,
        ],
      );
      expect(
        await db.query(
          'SELECT name FROM sqlite_master WHERE type = ? AND name IN (?, ?)',
          ['table', 'providers', 'ai_profile'],
        ),
        hasLength(2),
      );
      final result = await host.pipeline.handle(
        HostRequest(method: 'GET', path: Routes.modelProviders),
      );
      expect(result.status, 401);
      expect(
        (await host.pipeline.handle(
          HostRequest(
            method: 'GET',
            path: Routes.modelProviderModels.replaceFirst(
              '{providerId}',
              'fixture',
            ),
          ),
        )).status,
        401,
      );
      expect(
        (await host.pipeline.handle(
          HostRequest(
            method: 'GET',
            path: Routes.groupTopics.replaceFirst('{conversationId}', 'group'),
          ),
        )).status,
        401,
      );
      expect(
        (await host.pipeline.handle(
          HostRequest(
            method: 'GET',
            path: Routes.topicReferences.replaceFirst('{topicId}', 'topic'),
          ),
        )).status,
        401,
      );
      expect(
        host.registry.router.describe().any(
          (route) => route.contains(Routes.modelProvider),
        ),
        isTrue,
      );
      expect(
        host.registry.router.describe(),
        anyElement(startsWith('GET ${Routes.aiImageGenerationSettings}')),
      );
      expect(
        host.registry.router.describe(),
        anyElement(startsWith('POST ${Routes.aiImageGenerations}')),
      );
    },
  );
}
