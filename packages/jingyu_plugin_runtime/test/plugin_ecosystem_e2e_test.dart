import 'dart:convert';
import 'dart:io';

import 'package:crypto/crypto.dart';
import 'package:jingyu_client_kit/jingyu_client_kit.dart';
import 'package:jingyu_core/jingyu_core.dart';
import 'package:jingyu_net_guard/jingyu_net_guard.dart';
import 'package:jingyu_plugin_runtime/jingyu_plugin_runtime.dart';
import 'package:jingyu_plugin_runtime/plugin_ecosystem.dart';
import 'package:jingyu_plugin_runtime/plugin_ecosystem_io.dart';
import 'package:test/test.dart';

Future<Result<CheckedUrl>> _allowLoopback(String raw) async => Ok(
  CheckedUrl(
    uri: Uri.parse(raw),
    addresses: <InternetAddress>[InternetAddress.loopbackIPv4],
  ),
);

void main() {
  test(
    'loopback index and package complete inspect, approval and installed status',
    () async {
      final built = buildPluginPackage(
        manifest: <String, Object?>{
          'id': 'com.example.market.e2e',
          'name': 'Market E2E',
          'version': '1.0.0',
          'apiVersion': 1,
          'type': 'bundle',
          'platforms': <String>['android'],
          'plugins': <Object?>[
            <String, Object?>{
              'id': 'com.example.market.e2e.main',
              'runtime': 'webview',
              'entry': 'index.html',
            },
          ],
        },
        files: <String, List<int>>{
          'index.html': utf8.encode('<html>e2e</html>'),
        },
      );
      final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
      final base = 'http://127.0.0.1:${server.port}';
      var requests = 0;
      final subscription = server.listen((request) async {
        requests++;
        if (request.uri.path == '/catalog/index.json') {
          request.response.headers.contentType = ContentType.json;
          request.response.write(
            jsonEncode(<String, Object?>{
              'schemaVersion': 1,
              'entries': <Object?>[
                <String, Object?>{
                  'bundleId': 'com.example.market.e2e',
                  'name': 'Market E2E',
                  'version': '1.0.0',
                  'source': '$base/packages/demo.jingyu-plugin',
                  'sha256': sha256.convert(built.bytes).toString(),
                  'platforms': <String>['android'],
                  'engines': <String, Object?>{'jingyu': '>=0.1.0 <0.2.0'},
                },
              ],
            }),
          );
        } else if (request.uri.path == '/packages/demo.jingyu-plugin') {
          request.response.add(built.bytes);
        } else {
          request.response.statusCode = 404;
        }
        await request.response.close();
      });

      try {
        final transport = IoPluginHttpTransport(checker: _allowLoopback);
        final market = PluginMarketIndex(
          uri: Uri.parse('$base/catalog/index.json'),
          transport: transport,
          remoteEnabled: true,
          platform: 'android',
        );
        final discovered = await market.search();

        expect(discovered.ok, isTrue, reason: '${discovered.issue}');
        expect(
          discovered.entries.single.status,
          PluginMarketIndexStatus.available,
        );
        final entry = discovered.entries.single.entry;

        final manager = PluginManager(
          store: InMemoryPluginManagerStore(),
          platform: 'android',
        );
        final installer = PluginInstaller(
          manager: manager,
          reader: IoPluginSourceReader(httpTransport: transport),
          platform: 'android',
          installSource: PluginInstallSource.market,
        );
        final inspection = await installer.inspect(
          PluginInstallationSource.remotePackage(
            entry.sourceUri,
            expectedSha256Hex: entry.sha256Hex,
          ),
        );
        expect(inspection.ok, isTrue, reason: '${inspection.issue}');
        expect(inspection.bundle?.id, entry.bundleId);
        expect(inspection.bundle?.version.toString(), entry.version);

        final installed = await installer.install(
          inspection,
          userApproved: true,
          grantedPermissions: inspection.permissions,
        );
        expect(installed.ok, isTrue, reason: '${installed.issue}');
        expect(manager.installed.single.source, PluginInstallSource.market);

        final after = await market.search(installed: manager.installed);
        expect(after.ok, isTrue, reason: '${after.issue}');
        expect(after.entries.single.status, PluginMarketIndexStatus.installed);
        expect(after.usedCache, isTrue);
        expect(
          requests,
          2,
          reason: 'cached index must not trigger another fetch',
        );
      } finally {
        await subscription.cancel();
        await server.close(force: true);
      }
    },
  );
}
