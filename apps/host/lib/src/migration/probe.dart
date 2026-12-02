/// Restored-data probe: proves the decrypted host database and its wrapped DEK
/// can actually be read, not merely that file hashes match.
library;

import 'dart:convert';
import 'dart:typed_data';

import '../storage/cipher.dart';
import 'database_summary.dart';
import 'migration_errors.dart';

/// Evidence produced by [probeHostDatabase].
final class ProbeResult {
  const ProbeResult({
    required this.integrityCheck,
    required this.userVersion,
    required this.schemaVersion,
    required this.migrationCount,
    required this.accountCount,
    required this.deviceCount,
    required this.messageCount,
    required this.attachmentCount,
    required this.keyStoreCount,
    required this.keyStoreUnwrapped,
    required this.messageBodyDecrypted,
    required this.probedMessageId,
    required this.probedBodyBytes,
  });

  final String integrityCheck;
  final int userVersion;
  final int schemaVersion;
  final int migrationCount;
  final int accountCount;
  final int deviceCount;
  final int messageCount;
  final int attachmentCount;
  final int keyStoreCount;
  final bool keyStoreUnwrapped;
  final bool messageBodyDecrypted;
  final String? probedMessageId;
  final int probedBodyBytes;

  /// True when the database is structurally sound and the key chain opened.
  bool get ok => integrityCheck == 'ok' && keyStoreUnwrapped;
}

/// Opens `key_store.wrapped_dek` with the package KEK, then decrypts one stored
/// message body. Throws [MigrationFailureKind.probeFailed] on any failure.
///
/// The message-body AAD rule mirrors
/// `apps/host/lib/src/messages/sqlite_message_store.dart`:
/// `messages:body:<messageId>`. That file is intentionally not modified.
Future<ProbeResult> probeHostDatabase({
  required String databasePath,
  required Uint8List kek,
}) async {
  if (kek.length != 32) {
    throw const MigrationException.probe('kek_invalid', '迁移包内 KEK 长度不是 32 字节');
  }
  final reader = HostDatabaseReader.open(
    databasePath,
    failureKind: MigrationFailureKind.probeFailed,
  );
  AesGcmColumnCipher? kekCipher;
  AesGcmColumnCipher? dekCipher;
  Uint8List? dek;
  try {
    final summary = reader.summarise(requireHostTables: true);
    final keyRows = reader.select(
      'SELECT wrapped_dek FROM key_store WHERE id = ? LIMIT 2',
      ['primary'],
    );
    if (keyRows.length != 1) {
      throw const MigrationException.probe(
        'key_store_invalid',
        'key_store 缺少唯一的 primary DEK',
      );
    }
    final wrapped = keyRows.single['wrapped_dek'];
    if (wrapped is! String || wrapped.isEmpty) {
      throw const MigrationException.probe(
        'key_store_invalid',
        'key_store.wrapped_dek 不是有效字符串',
      );
    }
    kekCipher = AesGcmColumnCipher(kek);
    final opened = kekCipher.decrypt(
      wrapped,
      aad: 'key_store:wrapped_dek:primary',
    );
    if (opened.isErr) {
      throw const MigrationException.probe(
        'key_unwrap_failed',
        '包内 KEK 无法解开数据库的 wrapped_dek（密钥与数据不匹配）',
      );
    }
    try {
      dek = Uint8List.fromList(base64Decode(opened.value));
    } on FormatException {
      throw const MigrationException.probe(
        'dek_invalid',
        'wrapped_dek 解密结果不是合法 base64',
      );
    }
    if (dek.length != 32) {
      throw const MigrationException.probe(
        'dek_invalid',
        'wrapped_dek 解密结果不是 32 字节 DEK',
      );
    }
    dekCipher = AesGcmColumnCipher(dek);

    var messageBodyDecrypted = false;
    String? probedMessageId;
    var probedBodyBytes = 0;
    if (reader.hasTable('messages') && summary.tableCounts['messages'] != 0) {
      final rows = reader.select(
        'SELECT message_id, body FROM messages ORDER BY rowid LIMIT 1',
      );
      if (rows.isNotEmpty) {
        final messageId = rows.single['message_id'];
        final body = rows.single['body'];
        if (messageId is! String || body is! String) {
          throw const MigrationException.probe(
            'message_row_invalid',
            '消息表样本行的加密字段类型非法',
          );
        }
        final bodyOpened = dekCipher.decrypt(
          body,
          aad: 'messages:body:$messageId',
        );
        if (bodyOpened.isErr) {
          throw const MigrationException.probe(
            'message_body_unreadable',
            '无法解密消息正文（DEK/AAD 规则不匹配或数据损坏）',
          );
        }
        final Object? decoded;
        try {
          decoded = jsonDecode(bodyOpened.value);
        } on FormatException {
          throw const MigrationException.probe(
            'message_body_unreadable',
            '消息正文解密后不是合法 JSON',
          );
        }
        if (decoded is! Map<String, dynamic>) {
          throw const MigrationException.probe(
            'message_body_unreadable',
            '消息正文解密后不是 JSON 对象',
          );
        }
        messageBodyDecrypted = true;
        probedMessageId = messageId;
        probedBodyBytes = bodyOpened.value.length;
      }
    }

    return ProbeResult(
      integrityCheck: summary.integrityCheck,
      userVersion: summary.userVersion,
      schemaVersion: summary.schemaVersion,
      migrationCount: summary.migrationCount,
      accountCount: summary.tableCounts['account'] ?? 0,
      deviceCount: summary.tableCounts['device'] ?? 0,
      messageCount: summary.tableCounts['messages'] ?? 0,
      attachmentCount: summary.tableCounts['attachments'] ?? 0,
      keyStoreCount: summary.tableCounts['key_store'] ?? 0,
      keyStoreUnwrapped: true,
      messageBodyDecrypted: messageBodyDecrypted,
      probedMessageId: probedMessageId,
      probedBodyBytes: probedBodyBytes,
    );
  } finally {
    kekCipher?.dispose();
    dekCipher?.dispose();
    if (dek != null) dek.fillRange(0, dek.length, 0);
    reader.close();
  }
}
