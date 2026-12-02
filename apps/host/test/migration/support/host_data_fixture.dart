/// Synthetic host data directory for migration tests.
///
/// Only fake fixed key material and fake credentials are used.
library;

import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:jingyu_host/src/accounts/accounts_migrations.dart';
import 'package:jingyu_host/src/messages/messages_migrations.dart';
import 'package:jingyu_host/src/migration/kek_codec.dart';
import 'package:jingyu_host/src/migration/migration_errors.dart';
import 'package:jingyu_host/src/storage/cipher.dart';
import 'package:jingyu_host/src/storage/migrations.dart';
import 'package:jingyu_host/src/storage/sqlite_database.dart';

/// Migrations needed to build a representative host database.
const List<Migration> fixtureMigrations = [
  ...allMigrations,
  ...accountsMigrations,
  ...messagesMigrations,
];

/// Deterministic fake 32-byte KEK (never a real secret).
Uint8List fakeKek([int seed = 7]) => Uint8List.fromList(
  List<int>.generate(32, (index) => (index * seed + 11) % 256),
);

/// Deterministic fake 32-byte DEK (never a real secret).
Uint8List fakeDek([int seed = 13]) => Uint8List.fromList(
  List<int>.generate(32, (index) => (index * seed + 5) % 256),
);

final class TestHostData {
  TestHostData({
    required this.dataDir,
    required this.kek,
    required this.dek,
    required this.messageId,
  });

  final Directory dataDir;
  final Uint8List kek;
  final Uint8List dek;
  final String messageId;

  String get databasePath => '${dataDir.path}/host.sqlite';
}

/// Creates a synthetic `<root>/host-data` directory.
///
/// Layout mirrors production: host.sqlite (+ optional non-empty WAL), media/**,
/// host.env, voice-vendor.json, logs/** and a top-level *.log file.
Future<TestHostData> createTestHostData(
  Directory root, {
  Uint8List? kek,
  Uint8List? dek,
  bool withMessage = true,
  bool withMedia = true,
  bool withEnv = true,
  bool withVoiceVendor = true,
  bool withLogs = true,
  bool withTopLevelLog = true,
}) async {
  final kekBytes = kek ?? fakeKek();
  final dekBytes = dek ?? fakeDek();
  final dataDir = Directory('${root.path}/host-data');
  await dataDir.create(recursive: true);
  final databasePath = '${dataDir.path}/host.sqlite';
  final database = await SqliteDatabase.open(
    databasePath,
    migrations: fixtureMigrations,
  );
  const messageId = 'msg-fixture-0001';
  final kekCipher = AesGcmColumnCipher(kekBytes);
  final dekCipher = AesGcmColumnCipher(dekBytes);
  try {
    await database
        .execute('INSERT INTO key_store (id, wrapped_dek) VALUES (?, ?)', [
          'primary',
          kekCipher.encrypt(
            base64Encode(dekBytes),
            aad: 'key_store:wrapped_dek:primary',
          ),
        ]);
    await database.execute(
      'INSERT INTO account '
      '(id, display_name, kind, is_admin, disabled, password_hash, '
      'failed_passwords, locked_until) VALUES (?, ?, ?, ?, ?, ?, ?, ?)',
      ['acc-owner', 'Fixture Owner', 'human', 1, 0, 'fake-password-hash', 0, 0],
    );
    await database.execute(
      'INSERT INTO account '
      '(id, display_name, kind, is_admin, disabled, password_hash, '
      'failed_passwords, locked_until) VALUES (?, ?, ?, ?, ?, ?, ?, ?)',
      ['acc-ai', 'Fixture AI', 'ai', 0, 0, null, 0, 0],
    );
    await database.execute(
      'INSERT INTO device '
      '(id, account_id, device_name, access_hash, access_expires, last_used_at) '
      'VALUES (?, ?, ?, ?, ?, ?)',
      [
        'dev-fixture-1',
        'acc-owner',
        'Fixture Device',
        'fake-access-hash',
        0,
        0,
      ],
    );
    if (withMessage) {
      await database.execute(
        'INSERT INTO message_heads (conversation_id, seq) VALUES (?, ?)',
        ['conv-fixture', 1],
      );
      await database.execute(
        'INSERT INTO messages '
        '(message_id, conversation_id, seq, sender_id, client_msg_id, kind, '
        'body, sent_at) VALUES (?, ?, ?, ?, ?, ?, ?, ?)',
        [
          messageId,
          'conv-fixture',
          1,
          'acc-owner',
          'client-fixture-1',
          'text',
          dekCipher.encrypt(
            jsonEncode({'text': 'fixture message body'}),
            aad: 'messages:body:$messageId',
          ),
          '2026-12-03T00:00:00.000Z',
        ],
      );
    }
  } finally {
    kekCipher.dispose();
    dekCipher.dispose();
    await database.close();
  }

  if (withMedia) {
    final ownerDir = Directory('${dataDir.path}/media/acc-owner');
    await ownerDir.create(recursive: true);
    await File(
      '${ownerDir.path}/att-fixture-1',
    ).writeAsBytes(List<int>.generate(2048, (index) => index % 256));
    final nested = Directory('${ownerDir.path}/nested');
    await nested.create(recursive: true);
    await File(
      '${nested.path}/att-fixture-2',
    ).writeAsBytes(List<int>.generate(17, (index) => 255 - index));
  }
  if (withEnv) {
    await File(
      '${dataDir.path}/host.env',
    ).writeAsString('JINGYU_FIXTURE_MARKER=fake-value\n');
  }
  if (withVoiceVendor) {
    await File(
      '${dataDir.path}/voice-vendor.json',
    ).writeAsString('{"provider":"fixture","note":"fake vendor config"}\n');
  }
  if (withLogs) {
    final logs = Directory('${dataDir.path}/logs');
    await logs.create(recursive: true);
    await File(
      '${logs.path}/2026-12-03-host.log',
    ).writeAsString('fixture log line\n');
  }
  if (withTopLevelLog) {
    await File(
      '${dataDir.path}/init-server.out.log',
    ).writeAsString('fixture init log\n');
  }

  return TestHostData(
    dataDir: dataDir,
    kek: kekBytes,
    dek: dekBytes,
    messageId: messageId,
  );
}

/// In-memory KEK codec used by semantic tests (no DPAPI/0600 involvement).
final class FakeKekCodec implements HostKekCodec {
  FakeKekCodec({Map<String, List<int>>? keys}) : _keys = {...?keys};

  final Map<String, List<int>> _keys;
  final List<String> reads = [];
  final List<({String path, Uint8List bytes})> writes = [];

  void register(String path, List<int> kek) {
    _keys[_key(path)] = List<int>.of(kek);
  }

  @override
  Future<Uint8List> read(String path) async {
    reads.add(path);
    final key = _keys[_key(path)];
    if (key == null) {
      throw const MigrationException.usage('kek_missing', '测试夹具未注册 KEK');
    }
    return Uint8List.fromList(key);
  }

  @override
  Future<void> write(String path, Uint8List kek) async {
    writes.add((path: path, bytes: Uint8List.fromList(kek)));
    _keys[_key(path)] = List<int>.of(kek);
  }

  static String _key(String path) {
    final absolute = File(path).absolute.path;
    // Dart's File.absolute does not normalize separators; exports build paths
    // with Platform.pathSeparator, so compare native separators on Windows.
    return Platform.isWindows ? absolute.replaceAll('/', r'\') : absolute;
  }
}
