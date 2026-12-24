/// R3/E2 每日一致性快照服务（FR-64）。
///
/// 流程（全部 fail-closed，真实失败原因写入台账，绝不回退明文）：
/// 0. 证据同步闸门：`evidence_checkpoint.synced_seq == MAX(evidence_outbox.seq)`
///    （可注入同步端口先同步）；不同步 → `failed('evidence_not_synced')`。
/// 1. 一致性快照：独立只读连接对活库执行 `VACUUM INTO`（WAL 安全，单语句一致
///    前缀；宿主可继续写入）；结果不得带 `-wal/-shm`，并做 `integrity_check`。
/// 2. 同一时点媒体清单：从**快照库**枚举附件 + 已上传 VRM 索引；读取字节前
///    登记 A4 持有；字节复制进暂存并重算大小/SHA-256；缺失记 `missing[]`，
///    与索引不一致 → `failed('media_mismatch')` 不发布。
/// 3. tar（严格成员白名单，确定性 ustar）→ 4. age 加密（注入加密端口；缺失/
///    失败 → `age_unavailable`/`age_failed`，无明文回退）→ 5. 发布到第二磁盘
///    （卷守卫；同卷 → `second_disk_required`，显式覆盖写台账）→ 6. 注入的
///    隔离验证端口（`BackupVerifyPort`；未注入则保持 `created`，不是轮转前置）
///    → 7. 可选远端：只推密文并回读核对 SHA-256。
///
/// 同一 UTC 日已有 `verified` 快照时再次运行是无操作；`failed`/`created` 允许
/// 重试（新 id），绝不覆盖已 `verified` 的快照。
library;

import 'dart:convert';
import 'dart:io';
import 'dart:isolate';
import 'dart:math';

import 'package:crypto/crypto.dart';
import 'package:jingyu_core/jingyu_core.dart';
import 'package:sqlite3/sqlite3.dart' as sqlite;

import '../storage/database.dart';
import 'backup_config.dart';
import 'backup_encryptor.dart';
import 'backup_media_manifest.dart';
import 'backup_models.dart';
import 'backup_remote_sink.dart';
import 'backup_tar.dart';
import 'backup_volume.dart';

/// 每日快照服务。
class BackupSnapshotService {
  BackupSnapshotService({
    required Database database,
    required BackupConfig config,
    required BackupEncryptorPort encryptor,
    Clock clock = const SystemClock(),
    BackupHoldPort? holds,
    BackupVerifyPort? verify,
    BackupRemoteSink? remote,
    BackupEvidenceSyncPort? evidenceSync,
    BackupVolumeProbe? volumeProbe,
    String? stagingRoot,
    Random? random,
  }) : _database = database,
       _config = config,
       _encryptor = encryptor,
       _clock = clock,
       _holds = holds,
       _verify = verify,
       _remote = remote,
       _evidenceSync = evidenceSync,
       _volumeProbe = volumeProbe ?? const DefaultBackupVolumeProbe(),
       _stagingRoot = stagingRoot,
       _random = random ?? Random.secure();

  final Database _database;
  final BackupConfig _config;
  final BackupEncryptorPort _encryptor;
  final Clock _clock;
  final BackupHoldPort? _holds;
  final BackupVerifyPort? _verify;
  final BackupRemoteSink? _remote;
  final BackupEvidenceSyncPort? _evidenceSync;
  final BackupVolumeProbe _volumeProbe;
  final String? _stagingRoot;
  final Random _random;

  /// 当前配置（只读）。
  BackupConfig get config => _config;

  /// 台账里的快照（新→旧）。
  Future<List<BackupSnapshot>> listSnapshots({int limit = 100}) async {
    final rows = await _database.query(
      'SELECT * FROM backup_snapshots ORDER BY created_at DESC, id DESC LIMIT ?',
      [limit],
    );
    return [for (final row in rows) BackupSnapshot.fromRow(row)];
  }

  /// 最新一条 `verified` 快照；没有返回 null。
  Future<BackupSnapshot?> latestVerified() async {
    final rows = await _database.query(
      "SELECT * FROM backup_snapshots WHERE state = 'verified' "
      'ORDER BY created_at DESC, id DESC LIMIT 1',
    );
    return rows.isEmpty ? null : BackupSnapshot.fromRow(rows.single);
  }

  /// 运行一次每日快照（幂等：同 UTC 日已有 verified → no-op）。
  Future<BackupSnapshotRunReport> runDaily({
    bool allowSameVolumeOverride = false,
  }) async {
    final now = _clock.now().toUtc();
    if (!_config.enabled) {
      return const BackupSnapshotRunReport(
        noop: true,
        failureReason: 'disabled',
      );
    }
    final id = _newSnapshotId(now);
    var evidenceSeq = 0;
    var sameVolumeOverrideUsed = false;

    Future<BackupSnapshotRunReport> fail(
      String reason, {
      BackupManifest? manifest,
      String dbSha = '',
      String tarSha = '',
      String ageSha = '',
      String path = '',
    }) async {
      final manifestJson = <String, Object?>{
        if (manifest != null) ...manifest.summaryJson(),
        'sameVolumeOverride': sameVolumeOverrideUsed,
      };
      final snapshot = BackupSnapshot(
        id: id,
        createdAt: now,
        dbSha256: dbSha,
        tarSha256: tarSha,
        ageSha256: ageSha,
        manifestJson: manifestJson,
        target: BackupTarget.local,
        evidenceSeq: evidenceSeq,
        state: BackupState.failed,
        failureReason: reason,
        remoteVerified: false,
        path: path,
      );
      await _insertSnapshot(snapshot);
      return BackupSnapshotRunReport(
        noop: false,
        snapshot: snapshot,
        failureReason: reason,
        sameVolumeOverride: sameVolumeOverrideUsed,
      );
    }

    final problems = _config.problems();
    if (problems.isNotEmpty) {
      return fail('config_invalid');
    }

    // 同一 UTC 日已有 verified 快照：不重复、不覆盖。
    final existing = await _verifiedOnDay(now);
    if (existing != null) {
      return BackupSnapshotRunReport(noop: true, snapshot: existing);
    }

    // 第二物理磁盘守卫（同卷拒绝，除非显式覆盖并记账）。
    final sameVolume =
        _volumeProbe.volumeIdOf(_config.dataDir) ==
        _volumeProbe.volumeIdOf(_config.backupRoot);
    sameVolumeOverrideUsed =
        sameVolume &&
        (allowSameVolumeOverride || _config.allowSameVolumeOverride);
    if (_config.requireSecondDisk && sameVolume && !sameVolumeOverrideUsed) {
      return fail('second_disk_required');
    }

    // 0) 证据同步闸门。
    final gate = await _evidenceGate();
    if (!gate.ok) {
      return fail(gate.reason);
    }
    evidenceSeq = gate.maxSeq;

    Directory? staging;
    try {
      final root = _stagingRoot ?? Directory.systemTemp.path;
      await Directory(root).create(recursive: true);
      staging = await Directory(root).createTemp('jingyu-backup-');
      final stagingPath = staging.path;

      // 1) 一致性快照（VACUUM INTO，WAL 安全）。
      final stagedDb = File('$stagingPath/$backupDatabaseMember');
      try {
        await _vacuumInto(stagedDb.path);
      } on _SnapshotFailure catch (failure) {
        return await fail(failure.reason);
      } catch (_) {
        return await fail('snapshot_failed');
      }
      for (final suffix in ['-wal', '-shm', '-journal']) {
        if (await File('${stagedDb.path}$suffix').exists()) {
          return await fail('snapshot_sidecar');
        }
      }
      final String dbSha;
      try {
        dbSha = await _sha256File(stagedDb);
      } catch (_) {
        return await fail('snapshot_failed');
      }

      _StagedSnapshot? reader;
      try {
        reader = await _StagedSnapshot.open(stagedDb.path);
      } on _SnapshotFailure catch (failure) {
        return await fail(failure.reason);
      } catch (_) {
        return await fail('snapshot_failed');
      }

      late final BackupManifest manifest;
      late final bool hasKek;
      try {
        // KEK 文件随归档（受保护密钥文件；不含明文口令/身份）。
        final kekPath = '${_config.resolvedDatabasePath}.kek';
        hasKek = await File(kekPath).exists();
        if (hasKek) {
          await File(kekPath).copy('$stagingPath/$backupKeyMember');
        }
        final builder = BackupMediaManifestBuilder(
          reader: reader,
          mediaDir: _config.resolvedMediaDir,
          vrmDir: _config.resolvedVrmDir,
          holds: _holds,
          holdTtl: _config.holdTtl,
          includeVrm: _config.includeVrm,
          excludeVrmFlagged: _config.excludeVrmFlagged,
          stagingDir: stagingPath,
        );
        try {
          manifest = await builder.build(
            snapshotId: id,
            at: now,
            keyMemberIncluded: hasKek,
          );
        } on BackupManifestException catch (error) {
          final reason = switch (error.reason) {
            'hold_failed' => 'hold_failed',
            'schema_missing' => 'manifest_schema_missing',
            'unsafe_media_id' => 'unsafe_media_id',
            'unsafe_media_path' => 'unsafe_media_path',
            _ => 'manifest_failed',
          };
          return await fail(reason, dbSha: dbSha);
        } catch (_) {
          return await fail('manifest_failed', dbSha: dbSha);
        }
        if (manifest.mismatch.isNotEmpty) {
          return await fail('media_mismatch', manifest: manifest, dbSha: dbSha);
        }

        // 3) tar（严格白名单，确定性顺序）。
        final manifestBytes = utf8.encode(jsonEncode(manifest.toJson()));
        final members = <BackupTarMember>[
          BackupTarMember.file(backupDatabaseMember, stagedDb),
          if (hasKek)
            BackupTarMember.file(
              backupKeyMember,
              File('$stagingPath/$backupKeyMember'),
            ),
          BackupTarMember.bytes(backupManifestMember, manifestBytes),
          for (final entry in manifest.entries)
            BackupTarMember.file(
              entry.member,
              entry.kind == 'attachment'
                  ? File('$stagingPath/media/${entry.id}')
                  : File('$stagingPath/vrm/${entry.storagePath}'),
            ),
        ];
        final tarFile = File('$stagingPath/snapshot.tar');
        try {
          await writeBackupTar(tarFile, members);
        } on BackupTarException catch (error) {
          return await fail(
            error.reason == 'archive_members' ? 'tar_member_invalid' : 'tar_failed',
            manifest: manifest,
            dbSha: dbSha,
          );
        } catch (_) {
          return await fail('tar_failed', manifest: manifest, dbSha: dbSha);
        }
        final archiveProblems = await checkArchiveAgainstManifest(
          archive: tarFile,
          manifest: manifest,
        );
        if (archiveProblems.isNotEmpty) {
          return await fail(
            'archive_selfcheck_failed',
            manifest: manifest,
            dbSha: dbSha,
          );
        }
        final String tarSha;
        try {
          tarSha = await _sha256File(tarFile);
        } catch (_) {
          return await fail('tar_failed', manifest: manifest, dbSha: dbSha);
        }

        // 4) age 加密：只产出密文；失败是真实失败，无明文回退。
        final cipherFile = File('$stagingPath/snapshot.tar.age');
        final BackupEncryptResult encrypted;
        try {
          encrypted = await _encryptor.encrypt(
            plaintextTar: tarFile,
            ciphertextOutput: cipherFile,
          );
        } on BackupCryptoException catch (error) {
          return await fail(
            error.reason,
            manifest: manifest,
            dbSha: dbSha,
            tarSha: tarSha,
          );
        } catch (_) {
          return await fail(
            'encrypt_failed',
            manifest: manifest,
            dbSha: dbSha,
            tarSha: tarSha,
          );
        }
        // 明文 tar 不再需要：发布前先删除。
        try {
          if (await tarFile.exists()) await tarFile.delete();
        } catch (_) {
          // 暂存目录随后整体清理。
        }

        // 5) 发布到第二磁盘（临时文件 → flush → 原子改名 → 摘要核对）。
        final target = File(
          '${_config.snapshotsDir}${Platform.pathSeparator}$id.tar.age',
        );
        final publishFailure = await _publish(
          source: cipherFile,
          target: target,
          expectedSha256: encrypted.sha256,
        );
        if (publishFailure != null) {
          return await fail(
            publishFailure,
            manifest: manifest,
            dbSha: dbSha,
            tarSha: tarSha,
            ageSha: encrypted.sha256,
          );
        }
        var snapshot = BackupSnapshot(
          id: id,
          createdAt: now,
          dbSha256: dbSha,
          tarSha256: tarSha,
          ageSha256: encrypted.sha256,
          manifestJson: {
            ...manifest.summaryJson(),
            'sameVolumeOverride': sameVolumeOverrideUsed,
          },
          target: BackupTarget.local,
          evidenceSeq: evidenceSeq,
          state: BackupState.created,
          remoteVerified: false,
          path: target.path,
        );
        await _insertSnapshot(snapshot);

        // 6) 隔离验证（注入端口）：仅通过才是 verified；未注入保持 created。
        var finalState = BackupState.created;
        String? failure;
        RestoreVerifyReport? verifyReport;
        if (_verify == null) {
          failure = 'verification_unavailable';
        } else {
          try {
            verifyReport = await _verify.verify(
              BackupVerifyRequest(
                archivePath: target.path,
                expectedSha256: encrypted.sha256,
                snapshotId: id,
                evidenceSeq: evidenceSeq,
                workDir: '$stagingPath/verify',
              ),
            );
          } catch (_) {
            failure = 'verify_error';
            finalState = BackupState.failed;
          }
          if (verifyReport != null) {
            switch (verifyReport.outcome) {
              case RestoreOutcome.verified:
                finalState = BackupState.verified;
                failure = null;
              case RestoreOutcome.pendingVerification:
                finalState = BackupState.created;
                failure = 'pending_verification';
              case RestoreOutcome.failed:
                finalState = BackupState.failed;
                failure = verifyReport.failureReason ?? 'verify_failed';
            }
          }
        }

        // 7) 可选远端：只推密文并回读核对 SHA-256（仅对已验证归档）。
        var remoteVerified = false;
        final remote = _remote;
        if (finalState == BackupState.verified &&
            remote != null &&
            remote.configured) {
          final key = 'snapshots/$id.tar.age';
          try {
            final push = await remote.pushCiphertext(
              key: key,
              ciphertext: target,
              expectedSha256: encrypted.sha256,
            );
            if (push.ok &&
                push.verified &&
                push.remoteSha256 == encrypted.sha256) {
              remoteVerified = true;
            } else {
              finalState = BackupState.failed;
              failure = push.reason == 'remote_sha256_mismatch'
                  ? 'remote_sha256_mismatch'
                  : 'remote_push_failed';
            }
          } catch (_) {
            finalState = BackupState.failed;
            failure = 'remote_push_failed';
          }
        }

        await _updateSnapshot(
          id,
          state: finalState,
          failureReason: failure,
          clearFailure: failure == null,
          remoteVerified: remoteVerified,
        );
        snapshot = snapshot.copyWith(
          state: finalState,
          failureReason: failure,
          clearFailure: failure == null,
          remoteVerified: remoteVerified,
        );
        return BackupSnapshotRunReport(
          noop: false,
          snapshot: snapshot,
          failureReason: failure,
          verifyReport: verifyReport,
          sameVolumeOverride: sameVolumeOverrideUsed,
        );
      } finally {
        reader.close();
      }
    } finally {
      final directory = staging;
      if (directory != null) {
        try {
          await directory.delete(recursive: true);
        } catch (_) {
          // 暂存清理失败不改变已记录的真实结果。
        }
      }
    }
  }

  // -------------------------------------------------------------------------

  Future<({bool ok, int maxSeq, String reason})> _evidenceGate() async {
    final sync = _evidenceSync;
    if (sync != null) {
      try {
        await sync.sync(timeout: _config.evidenceSyncTimeout);
      } catch (_) {
        // 同步失败不掩盖：下面按检查点真实状态判定。
      }
    }
    try {
      final maxRows = await _database.query(
        'SELECT COALESCE(MAX(seq), 0) AS m FROM evidence_outbox',
      );
      final maxSeq = (maxRows.single['m']! as num).toInt();
      final checkpoint = await _database.query(
        'SELECT synced_seq FROM evidence_checkpoint WHERE id = 1',
      );
      final synced = checkpoint.isEmpty
          ? -1
          : (checkpoint.single['synced_seq']! as num).toInt();
      if (synced != maxSeq) {
        return (ok: false, maxSeq: maxSeq, reason: 'evidence_not_synced');
      }
      return (ok: true, maxSeq: maxSeq, reason: '');
    } catch (_) {
      return (ok: false, maxSeq: 0, reason: 'evidence_gate_failed');
    }
  }

  Future<BackupSnapshot?> _verifiedOnDay(DateTime now) async {
    final dayStart = DateTime.utc(now.year, now.month, now.day);
    final dayEnd = dayStart.add(const Duration(days: 1));
    final rows = await _database.query(
      "SELECT * FROM backup_snapshots WHERE state = 'verified' "
      'AND created_at >= ? AND created_at < ? '
      'ORDER BY created_at DESC, id DESC LIMIT 1',
      [backupIso(dayStart), backupIso(dayEnd)],
    );
    return rows.isEmpty ? null : BackupSnapshot.fromRow(rows.single);
  }

  Future<void> _vacuumInto(String targetPath) async {
    final livePath = _config.resolvedDatabasePath;
    if (!await File(livePath).exists()) {
      throw const _SnapshotFailure('snapshot_source_missing');
    }
    // 独立只读连接放到后台 isolate：VACUUM INTO 的读事务在 SQLite 层一致，
    // 且不会阻塞宿主主 isolate 的事件循环（WAL 下写者继续提交）。
    final String? failure;
    try {
      failure = await Isolate.run(() => _vacuumIntoIsolate(livePath, targetPath));
    } catch (_) {
      throw const _SnapshotFailure('snapshot_failed');
    }
    if (failure != null) throw _SnapshotFailure(failure);
  }

  Future<String?> _publish({
    required File source,
    required File target,
    required String expectedSha256,
  }) async {
    File? temp;
    try {
      await target.parent.create(recursive: true);
      temp = File(
        '${target.path}.tmp-${DateTime.now().microsecondsSinceEpoch}',
      );
      final input = await source.open(mode: FileMode.read);
      final output = await temp.open(mode: FileMode.writeOnly);
      try {
        while (true) {
          final chunk = await input.read(1 << 20);
          if (chunk.isEmpty) break;
          await output.writeFrom(chunk, 0, chunk.length);
        }
        await output.flush();
      } finally {
        await input.close();
        await output.close();
      }
      if (await target.exists()) await target.delete();
      await temp.rename(target.path);
      temp = null;
    } on FileSystemException catch (error) {
      await _cleanupTemp(temp);
      return _isDiskFull(error) ? 'disk_full' : 'publish_failed';
    } catch (_) {
      await _cleanupTemp(temp);
      return 'publish_failed';
    }
    final String actual;
    try {
      actual = await _sha256File(target);
    } catch (_) {
      await _cleanupTemp(target);
      return 'publish_digest_mismatch';
    }
    if (actual != expectedSha256) {
      await _cleanupTemp(target);
      return 'publish_digest_mismatch';
    }
    return null;
  }

  static Future<void> _cleanupTemp(File? file) async {
    if (file == null) return;
    try {
      if (await file.exists()) await file.delete();
    } catch (_) {}
  }

  static bool _isDiskFull(FileSystemException error) {
    final code = error.osError?.errorCode;
    if (code == 28 || code == 39 || code == 112) return true;
    final text = '${error.osError?.message ?? ''} ${error.message}'.toLowerCase();
    return text.contains('no space left') ||
        text.contains('disk full') ||
        text.contains('not enough space');
  }

  Future<void> _insertSnapshot(BackupSnapshot snapshot) async {
    final row = snapshot.toRow();
    await _database.execute(
      'INSERT INTO backup_snapshots(id, created_at, db_sha256, tar_sha256, '
      'age_sha256, manifest_json, target, evidence_seq, state, failure_reason, '
      'remote_verified, path) VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?)',
      [
        row['id'],
        row['created_at'],
        row['db_sha256'],
        row['tar_sha256'],
        row['age_sha256'],
        row['manifest_json'],
        row['target'],
        row['evidence_seq'],
        row['state'],
        row['failure_reason'],
        row['remote_verified'],
        row['path'],
      ],
    );
  }

  Future<void> _updateSnapshot(
    String id, {
    required BackupState state,
    String? failureReason,
    required bool clearFailure,
    required bool remoteVerified,
  }) async {
    await _database.execute(
      'UPDATE backup_snapshots SET state = ?, failure_reason = ?, '
      'remote_verified = ? WHERE id = ?',
      [
        state.name,
        clearFailure ? null : failureReason,
        remoteVerified ? 1 : 0,
        id,
      ],
    );
  }

  String _newSnapshotId(DateTime now) {
    String two(int value) => value.toString().padLeft(2, '0');
    final bytes = List<int>.generate(3, (_) => _random.nextInt(256));
    final hex = bytes
        .map((value) => value.toRadixString(16).padLeft(2, '0'))
        .join();
    return 'snap-${now.year.toString().padLeft(4, '0')}${two(now.month)}'
        '${two(now.day)}T${two(now.hour)}${two(now.minute)}${two(now.second)}Z'
        '-$hex';
  }

  static Future<String> _sha256File(File file) async {
    final digest = await sha256.bind(file.openRead()).single;
    return digest.toString();
  }
}

class _SnapshotFailure implements Exception {
  const _SnapshotFailure(this.reason);

  final String reason;
}

/// 在后台 isolate 里对活库执行 `VACUUM INTO`；成功返回 null，否则返回失败类别。
///
/// 顶层函数（不捕获不可发送对象）：参数只有两个路径字符串。
String? _vacuumIntoIsolate(String livePath, String targetPath) {
  sqlite.Database? db;
  try {
    db = sqlite.sqlite3.open(livePath);
    db.execute('PRAGMA busy_timeout=10000');
    final escaped = targetPath.replaceAll("'", "''");
    db.execute("VACUUM INTO '$escaped'");
    return null;
  } on sqlite.SqliteException catch (error) {
    if (error.resultCode == 5 || error.resultCode == 6) return 'snapshot_busy';
    return 'snapshot_failed';
  } catch (_) {
    return 'snapshot_failed';
  } finally {
    db?.close();
  }
}

/// 快照库只读访问（完整性检查 + 清单查询）。
class _StagedSnapshot implements BackupSnapshotReader {
  _StagedSnapshot(this._db);

  final sqlite.Database _db;

  static Future<_StagedSnapshot> open(String path) async {
    final db = sqlite.sqlite3.open(path, mode: sqlite.OpenMode.readOnly);
    try {
      final rows = db.select('PRAGMA integrity_check');
      final text = rows
          .map((row) => row.values.first?.toString() ?? '')
          .join('\n');
      if (text != 'ok') {
        throw const _SnapshotFailure('snapshot_integrity');
      }
      return _StagedSnapshot(db);
    } catch (_) {
      db.close();
      rethrow;
    }
  }

  @override
  Future<List<Map<String, Object?>>> query(
    String sql, [
    List<Object?> args = const [],
  ]) async => [
    for (final row in _db.select(sql, args)) Map<String, Object?>.from(row),
  ];

  void close() => _db.close();
}
