import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:client_flutter/features/world/public_vrm_api.dart';
import 'package:client_flutter/features/world/public_vrm_service.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:jingyu_client_kit/jingyu_client_kit.dart';
import 'package:jingyu_core/jingyu_core.dart';
import 'package:jingyu_protocol/jingyu_protocol.dart';

import 'package:client_flutter/net/host_connection.dart';
import 'package:client_flutter/net/world_api.dart';

class FakeConnection extends HostConnection {
  FakeConnection() : super(Uri.parse('http://localhost:8080'), 'token');

  final List<Map<String, Object?>> requests = <Map<String, Object?>>[];
  Map<String, Object?> Function(String method, String path, Map<String, Object?>? body, Map<String, String>? query)? handler;

  @override
  Future<Map<String, Object?>> request(
    String method,
    String path, {
    Map<String, Object?>? body,
    Map<String, String>? query,
    bool retryAuthentication = true,
    bool allowEmptySuccess = false,
  }) async {
    requests.add(<String, Object?>{'method': method, 'path': path, 'body': body, 'query': query});
    return handler?.call(method, path, body, query) ?? <String, Object?>{};
  }

  @override
  Future<Map<String, Object?>> getBoundedJsonWithQuery(
    String path, {
    required Map<String, String> query,
    required int maxResponseBytes,
    HostReadCancellation? cancellation,
  }) async {
    requests.add(<String, Object?>{'method': 'GET', 'path': path, 'body': null, 'query': query});
    return handler?.call('GET', path, null, query) ?? <String, Object?>{};
  }
}

Map<String, Object?> assetJson(String assetId, String sha) => <String, Object?>{
      'assetId': assetId,
      'ownerId': 'owner-1',
      'sha256': sha,
      'sizeBytes': 4,
      'visibility': 'friends',
      'createdAt': '2026-12-11T00:00:00.000Z',
      'updatedAt': '2026-12-11T00:00:00.000Z',
      'displayName': 'alice.vrm',
    };

void main() {
  // The host's create receipt and the list both carry unfinished assets: the
  // row exists before any chunk is sent (sha256 '' and sizeBytes 0).
  final draft = <String, Object?>{
    ...assetJson('a', ''),
    'sizeBytes': 0,
    'displayName': null,
    'backupExcluded': true,
  };

  test('publicVrmAssets keeps completed assets and skips unfinished drafts', () async {
    final connection = FakeConnection();
    final ready = assetJson('b', vrmSha256Hex([1, 2, 3, 4]));
    connection.handler = (_, _, _, _) => <String, Object?>{'assets': [draft, ready]};
    final assets = await WorldApi(connection).publicVrmAssets();
    expect(assets.single.assetId, 'b');
    expect(assets.single.sizeBytes, 4);

    connection.handler = (_, _, _, _) => <String, Object?>{'assets': [{...draft, 'sizeBytes': 4}]};
    await expectLater(WorldApi(connection).publicVrmAssets(), throwsFormatException);
  });

  test('createPublicVrmAsset accepts the host draft ack and validates it', () async {
    final connection = FakeConnection();
    final api = WorldApi(connection);
    connection.handler = (_, _, _, _) => draft;
    await api.createPublicVrmAsset(assetId: 'a', displayName: 'alice.vrm');

    connection.handler = (_, _, _, _) => {...draft, 'sha256': vrmSha256Hex([1, 2, 3, 4])};
    await expectLater(api.createPublicVrmAsset(assetId: 'a'), throwsFormatException);
  });

  test('PublicVrmService uploads through the real WorldApi chain with a draft create receipt', () async {
    final connection = FakeConnection();
    final bytes = Uint8List.fromList([1, 2, 3, 4]);
    final temp = await Directory.systemTemp.createTemp('vrm-upload-chain');
    addTearDown(() => temp.delete(recursive: true));
    connection.handler = (_, path, body, _) {
      if (path == Routes.vrmAssets) return draft;
      if (path.endsWith('/chunks/0')) return <String, Object?>{'ok': true};
      return assetJson('a', vrmSha256Hex(bytes));
    };
    final service = PublicVrmService(
      accountId: 'owner-1',
      api: WorldPublicVrmApi(WorldApi(connection)),
      cacheDir: temp,
    );
    final asset = await service.upload(bytes: bytes, assetId: 'a', displayName: 'alice.vrm');
    expect(asset.sha256, vrmSha256Hex(bytes));
    expect(asset.sizeBytes, 4);
    expect(connection.requests.map((request) => request['path']), [
      Routes.vrmAssets,
      Routes.vrmAssetChunks.replaceFirst('{assetId}', 'a').replaceFirst('{index}', '0'),
      Routes.vrmAssetComplete.replaceFirst('{assetId}', 'a'),
    ]);
    expect(connection.requests[1]['body'], <String, Object?>{'dataBase64': base64Encode(bytes)});
  });

  test('publicVrmAssets parses the host list', () async {
    final connection = FakeConnection();
    final api = WorldApi(connection);
    final sha = vrmSha256Hex([1, 2, 3, 4]);
    connection.handler = (_, _, _, _) => <String, Object?>{'assets': [assetJson('a', sha)]};
    final assets = await api.publicVrmAssets();
    expect(assets.single.assetId, 'a');
    expect(assets.single.sha256, sha);
    expect(connection.requests.single['path'], Routes.vrmAssets);
    expect(connection.requests.single['method'], 'GET');
  });

  test('createPublicVrmAsset posts only assetId/displayName', () async {
    final connection = FakeConnection();
    final api = WorldApi(connection);
    connection.handler = (_, _, _, _) => draft;
    await api.createPublicVrmAsset(assetId: 'a', displayName: 'alice.vrm');
    expect(connection.requests.single['method'], 'POST');
    expect(connection.requests.single['path'], Routes.vrmAssets);
    expect(connection.requests.single['body'], <String, Object?>{'assetId': 'a', 'displayName': 'alice.vrm'});
    expect(api.createPublicVrmAsset(assetId: 'bad id'), throwsFormatException);
  });

  test('uploadPublicVrmChunk targets the indexed chunk route with base64 bytes', () async {
    final connection = FakeConnection();
    final api = WorldApi(connection);
    await api.uploadPublicVrmChunk(assetId: 'a', index: 2, bytes: <int>[1, 2, 3]);
    expect(connection.requests.single['path'], Routes.vrmAssetChunks.replaceFirst('{assetId}', 'a').replaceFirst('{index}', '2'));
    expect(connection.requests.single['body'], <String, Object?>{'dataBase64': base64Encode(<int>[1, 2, 3])});
    await expectLater(
      api.uploadPublicVrmChunk(assetId: 'a', index: 0, bytes: Uint8List(VrmPublicLimits.chunkBytes + 1)),
      throwsFormatException,
    );
  });

  test('completePublicVrmAsset sends sha256 and sizeBytes and validates the returned meta', () async {
    final connection = FakeConnection();
    final api = WorldApi(connection);
    final sha = vrmSha256Hex([9, 9, 9, 9]);
    connection.handler = (_, _, _, _) => assetJson('a', sha);
    final asset = await api.completePublicVrmAsset(assetId: 'a', sha256: sha, sizeBytes: 4);
    expect(asset.sha256, sha);
    expect(connection.requests.single['path'], Routes.vrmAssetComplete.replaceFirst('{assetId}', 'a'));
    expect(connection.requests.single['body'], <String, Object?>{'sha256': sha, 'sizeBytes': 4});
    await expectLater(api.completePublicVrmAsset(assetId: 'a', sha256: 'bad', sizeBytes: 4), throwsFormatException);
  });

  test('delete/visibility hit the exact host routes', () async {
    final connection = FakeConnection();
    final api = WorldApi(connection);
    await api.deletePublicVrmAsset('a');
    await api.setPublicVrmVisibility('a', VrmAssetVisibility.private);
    expect(connection.requests[0]['method'], 'DELETE');
    expect(connection.requests[0]['path'], Routes.vrmAsset.replaceFirst('{assetId}', 'a'));
    expect(connection.requests[1]['method'], 'PUT');
    expect(connection.requests[1]['path'], Routes.vrmAssetVisibility.replaceFirst('{assetId}', 'a'));
    expect(connection.requests[1]['body'], <String, Object?>{'visibility': 'private'});
  });

  test('downloadPublicVrm decodes friend bytes and returns null on 404', () async {
    final connection = FakeConnection();
    final api = WorldApi(connection);
    final bytes = Uint8List.fromList([7, 8, 9]);
    connection.handler = (_, _, _, _) => <String, Object?>{'assetId': 'a', 'ownerId': 'friend', 'sizeBytes': 3, 'dataBase64': base64Encode(bytes)};
    expect(await api.downloadPublicVrm(ownerId: 'friend', assetId: 'a'), bytes);
    expect(connection.requests.single['path'], Routes.vrmAssetBytes.replaceFirst('{assetId}', 'a'));
    expect(connection.requests.single['query'], <String, Object?>{'owner': 'friend'});

    connection.handler = (_, _, _, _) {
      throw HostRequestException(const Failure(FailureCode.notFound, 'not found'));
    };
    expect(await api.downloadPublicVrm(ownerId: 'stranger', assetId: 'a'), isNull);
  });
}
