import 'dart:io';
import 'package:jingyu_host/src/http_server.dart';
import 'package:jingyu_host/src/storage/migrations.dart';
import 'package:jingyu_host/src/storage/sqlite_database.dart';
import 'package:jingyu_host/src/world/sqlite_vrm_asset_store.dart';
import 'package:jingyu_host/src/world/vrm_module.dart';
import 'package:jingyu_host_kit/jingyu_host_kit.dart';
import 'package:jingyu_host/src/world/world_migrations.dart';
import 'dart:convert';

Future<void> main() async {
  final root = await Directory.systemTemp.createTemp('vrm-http-');
  final db = await SqliteDatabase.open(
    '${root.path}/host.db',
    migrations: [...allMigrations, ...worldMigrations],
  );
  final store = SqliteVrmAssetStore(
    database: db,
    rootDirectory: Directory.fromUri(root.uri.resolve('models')),
  );
  final router = Router();
  VrmAssetModule(store: store).mount(router);
  final pipeline = Pipeline(
    router: router,
    authenticate: (request) async {
      final header = request.headers['authorization'];
      if (header == 'Bearer test') {
        return const Principal(accountId: 'owner_a', deviceId: 'd1');
      }
      return null;
    },
  );

  final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
  final serving = serve(server, pipeline);
  stdout.writeln(server.port);
  try {
    await for (final line
        in stdin.transform(utf8.decoder).transform(const LineSplitter())) {
      if (line == 'stop') break;
      stdout.writeln(
        jsonEncode([
          (await store.ownerCount('owner_a')).value,
          (await store.ownerBytes('owner_a')).value,
        ]),
      );
    }
  } finally {
    await server.close(force: true);
    await serving;
    await db.close();
    await root.delete(recursive: true);
  }
}
