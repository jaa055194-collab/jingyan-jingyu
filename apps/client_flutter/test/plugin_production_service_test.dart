import 'dart:async';
import 'dart:convert';

import 'package:flutter_test/flutter_test.dart';
import 'package:jingyu_plugin_runtime/jingyu_plugin_runtime.dart';
import 'package:jingyu_plugin_runtime/plugin_ecosystem.dart';
import 'package:jingyu_plugin_runtime/plugin_signature.dart';
import 'package:client_flutter/features/plugins/plugin_production_service.dart';

import 'plugin_production_test_support.dart';
import 'plugin_test_support.dart';

void main() {
  test(
    'local inspection is unsigned by default and verifies a real envelope',
    () async {
      final rig = PluginTestRig(memory: true);
      addTearDown(rig.dispose);
      await rig.initialize();
      final built = buildTestPluginPackage();

      final unsigned = await rig.controller.production.inspectLocal(
        built.bytes,
      );
      expect(unsigned.ok, isTrue);
      expect(
        unsigned.inspection.signature?.status,
        PluginSignatureStatus.unsignedAllowed,
      );

      final signed = await signTestPackage(
        built.bytes,
        'jingyu.demo.plugin',
        '1.0.0',
      );
      rig.controller.configureTrust(trustedKeys: [signed.key]);
      final trusted = rig.controller.production;
      final verified = await trusted.inspectLocal(
        built.bytes,
        signatureEnvelope: signed.envelope,
      );
      expect(verified.ok, isTrue);
      expect(verified.inspection.signature?.isPublisherVerified, isTrue);

      signed.envelope['signature'] = '00' * 64;
      final rejected = await trusted.inspectLocal(
        built.bytes,
        signatureEnvelope: signed.envelope,
      );
      expect(rejected.ok, isFalse);
      expect(
        rejected.inspection.signature?.status,
        PluginSignatureStatus.invalidSignature,
      );
      expect(rig.manager.installed, isEmpty);
    },
  );

  test(
    'remote inspect apply downloads once and rejects index identity mismatch',
    () async {
      final rig = PluginTestRig(memory: true);
      addTearDown(rig.dispose);
      await rig.initialize();
      final built = buildTestPluginPackage(bundleId: 'jingyu.demo.remote');
      final signed = await signTestPackage(
        built.bytes,
        'jingyu.demo.remote',
        '1.0.0',
      );
      final packageUri = Uri.parse(
        'https://market.example/remote.jingyu-plugin',
      );
      final transport = FakePluginTransport({
        packageUri.toString(): built.bytes,
      });
      final service = PluginProductionService(
        manager: rig.manager,
        platform: 'android',
        httpTransport: transport,
        packageFiles: rig.packageFiles,
      );
      service.configureTrust(trustedKeys: [signed.key]);
      service.configureRemoteIndex(
        Uri.parse('https://market.example/index.json'),
        true,
      );
      final entry = PluginMarketIndexEntry(
        bundleId: 'jingyu.demo.remote',
        name: '索引声明的名称',
        version: '1.0.0',
        sourceUri: packageUri,
        sha256Hex: built.sha256Hex,
        platforms: const {'android'},
        permissions: const {'not-real'},
        signatureEnvelope: signed.envelope,
      );

      final prepared = await service.inspectRemote(entry);
      expect(prepared.ok, isTrue, reason: prepared.issue?.message);
      expect(prepared.inspection.permissions, contains('storage'));
      expect(transport.requests, [packageUri]);
      expect(rig.manager.installed, isEmpty);

      final result = await prepared.apply(userApproved: true);
      expect(result.ok, isTrue, reason: result.issue?.message);
      expect(transport.requests, [packageUri]);
      expect(rig.manager.installed.single.source, PluginInstallSource.market);
      expect(await rig.packageFiles.readPackage(built.sha256Hex), built.bytes);

      final wrong = PluginMarketIndexEntry(
        bundleId: 'jingyu.demo.other',
        name: '错误身份',
        version: '2.0.0',
        sourceUri: packageUri,
        sha256Hex: built.sha256Hex,
        platforms: const {'android'},
        permissions: const {},
        signatureEnvelope: signed.envelope,
      );
      final mismatch = await service.inspectRemote(wrong);
      expect(mismatch.ok, isFalse);
      expect(mismatch.issue?.code, PluginInstallationIssueCode.invalidSource);
      expect((await mismatch.apply(userApproved: true)).ok, isFalse);
    },
  );

  test(
    'disabled and re-enabled remote cannot apply a stale prepared package',
    () async {
      final rig = PluginTestRig(memory: true);
      addTearDown(rig.dispose);
      await rig.initialize();
      final built = buildTestPluginPackage(bundleId: 'jingyu.demo.remote');
      final signed = await signTestPackage(
        built.bytes,
        'jingyu.demo.remote',
        '1.0.0',
      );
      final packageUri = Uri.parse(
        'https://market.example/remote.jingyu-plugin',
      );
      final transport = FakePluginTransport({
        packageUri.toString(): built.bytes,
      });
      final service = PluginProductionService(
        manager: rig.manager,
        platform: 'android',
        httpTransport: transport,
        packageFiles: rig.packageFiles,
      );
      service.configureTrust(trustedKeys: [signed.key]);
      final entry = PluginMarketIndexEntry(
        bundleId: 'jingyu.demo.remote',
        name: '远程插件',
        version: '1.0.0',
        sourceUri: packageUri,
        sha256Hex: built.sha256Hex,
        platforms: const {'android'},
        permissions: const {'storage'},
        signatureEnvelope: signed.envelope,
      );

      final blocked = await service.inspectRemote(entry);
      expect(blocked.ok, isFalse);
      expect(transport.requests, isEmpty);

      final indexUri = Uri.parse('https://market.example/index.json');
      service.configureRemoteIndex(indexUri, true);
      final prepared = await service.inspectRemote(entry);
      expect(prepared.ok, isTrue);
      expect(transport.requests, [packageUri]);
      service.disableRemoteIndex();
      service.configureRemoteIndex(indexUri, true);

      final result = await prepared.apply(userApproved: true);
      expect(result.ok, isFalse);
      expect(result.issue?.code, PluginInstallationIssueCode.cancelled);
      expect(transport.requests, [packageUri]);
      expect(rig.manager.installed, isEmpty);
    },
  );

  test(
    'remote index is opt-in and disabling invalidates outstanding reads',
    () async {
      final rig = PluginTestRig(memory: true);
      addTearDown(rig.dispose);
      await rig.initialize();
      final transport = FakePluginTransport();
      final service = PluginProductionService(
        manager: rig.manager,
        platform: 'android',
        httpTransport: transport,
      );
      expect(service.remoteEnabled, isFalse);
      expect(
        (await service.searchRemote()).issue?.code,
        PluginMarketIndexIssueCode.remoteDisabled,
      );
      expect(transport.requests, isEmpty);

      final gate = Completer<void>();
      transport.onGet = (uri) async {
        await gate.future;
        return PluginHttpResponse(
          statusCode: 200,
          bytes: utf8.encode(
            jsonEncode(const {'schemaVersion': 1, 'entries': <Object?>[]}),
          ),
        );
      };
      service.configureRemoteIndex(
        Uri.parse('https://market.example/index.json'),
        true,
      );
      final pending = service.searchRemote();
      await Future<void>.delayed(Duration.zero);
      expect(transport.requests, hasLength(1));
      service.disableRemoteIndex();
      gate.complete();
      final page = await pending;
      expect(page.ok, isFalse);
      expect(page.issue?.code, PluginMarketIndexIssueCode.cancelled);
      expect(service.remoteEnabled, isFalse);
    },
  );

  test('remote unsigned package is rejected by the default required policy', () async {
    final rig = PluginTestRig(memory: true);
    addTearDown(rig.dispose);
    await rig.initialize();
    final built = buildTestPluginPackage(bundleId: 'jingyu.demo.remote');
    final packageUri = Uri.parse('https://market.example/remote.jingyu-plugin');
    final transport = FakePluginTransport({
      packageUri.toString(): built.bytes,
    });
    final service = PluginProductionService(
      manager: rig.manager,
      platform: 'android',
      httpTransport: transport,
      packageFiles: rig.packageFiles,
    );
    service.configureRemoteIndex(
      Uri.parse('https://market.example/index.json'),
      true,
    );
    final entry = PluginMarketIndexEntry(
      bundleId: 'jingyu.demo.remote',
      name: '未签名远程插件',
      version: '1.0.0',
      sourceUri: packageUri,
      sha256Hex: built.sha256Hex,
      platforms: const {'android'},
      permissions: const {},
    );

    final prepared = await service.inspectRemote(entry);
    expect(prepared.ok, isFalse);
    expect(
      prepared.inspection.signature?.status,
      PluginSignatureStatus.signatureRequired,
    );
    expect((await prepared.apply(userApproved: true)).ok, isFalse);
    expect(rig.manager.installed, isEmpty);

    // The local import path keeps its explicit unsigned downgrade.
    final local = await service.inspectLocal(built.bytes);
    expect(local.ok, isTrue);
    expect(
      local.inspection.signature?.status,
      PluginSignatureStatus.unsignedAllowed,
    );
  });
}
