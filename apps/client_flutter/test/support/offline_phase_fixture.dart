import 'dart:convert';
import 'dart:io';

import 'package:client_flutter/data/vault_blob_store.dart';

/// In-memory stand-in for the Android Keystore-backed record store, matching
/// the fake used by `test/runtime_offline_attachment_test.dart`.
class MemoryVault implements VaultRecordStore {
  final records = <String, Map<String, Object?>>{};

  @override
  Future<Map<String, Object?>?> readRecord(String scope) async =>
      records[scope] == null
      ? null
      : Map<String, Object?>.from(records[scope]!);

  @override
  Future<void> writeRecord(String scope, Map<String, Object?> record) async =>
      records[scope] = Map<String, Object?>.from(record);

  @override
  Future<void> removeRecord(String scope) async => records.remove(scope);
}

/// `Fixture.reply` only serializes maps, but `FriendsApi` and `OwnAiApi` read
/// bare JSON arrays. This writes any JSON entity with the same content type.
Future<void> replyJson(
  HttpRequest request,
  Object? body, {
  int status = 200,
}) async {
  request.response.statusCode = status;
  request.response.headers.contentType = ContentType.json;
  request.response.write(jsonEncode(body));
  await request.response.close();
}