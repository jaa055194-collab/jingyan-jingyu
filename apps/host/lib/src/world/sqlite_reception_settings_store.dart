/// FR-37 接待开关的 SQLite 实现：落在 `world_reception_settings`（迁移 907）。
///
/// 与内存实现语义一致：未配置过的主人读取到默认值「AI 接待开」；`set` 用
/// upsert 持久化，重开数据库后仍然生效（持久接待开关）。
library;

import 'package:jingyu_core/jingyu_core.dart';

import '../storage/database.dart';
import 'reception.dart';

class SqliteReceptionSettingsStore implements ReceptionSettingsStore {
  SqliteReceptionSettingsStore({
    required this.database,
    this.clock = const SystemClock(),
  });

  final Database database;
  final Clock clock;

  @override
  Future<Result<ReceptionSettings>> get(String ownerId) async {
    try {
      validateId(ownerId, kind: 'owner');
    } on FormatException {
      return err(FailureCode.invalidArgument, 'bad owner id');
    }
    final rows = await database.query(
      'SELECT ai_receives_while_absent, updated_at FROM world_reception_settings '
      'WHERE owner_id = ?',
      [ownerId],
    );
    if (rows.isEmpty) {
      return Ok(
        ReceptionSettings(
          ownerId: ownerId,
          aiReceivesWhileAbsent: true,
          updatedAt: clock.now().toUtc(),
        ),
      );
    }
    final row = rows.single;
    final enabled = row['ai_receives_while_absent'] as int?;
    final updatedAt = DateTime.tryParse(row['updated_at'] as String? ?? '');
    if (enabled == null || updatedAt == null) {
      return err(FailureCode.internal, 'corrupt reception settings row');
    }
    return Ok(
      ReceptionSettings(
        ownerId: ownerId,
        aiReceivesWhileAbsent: enabled != 0,
        updatedAt: updatedAt.toUtc(),
      ),
    );
  }

  @override
  Future<Result<ReceptionSettings>> set({
    required String ownerId,
    required bool aiReceivesWhileAbsent,
  }) async {
    try {
      validateId(ownerId, kind: 'owner');
    } on FormatException {
      return err(FailureCode.invalidArgument, 'bad owner id');
    }
    final now = clock.now().toUtc();
    await database.execute(
      'INSERT INTO world_reception_settings('
      'owner_id, ai_receives_while_absent, updated_at'
      ') VALUES(?,?,?) '
      'ON CONFLICT(owner_id) DO UPDATE SET '
      'ai_receives_while_absent=excluded.ai_receives_while_absent, '
      'updated_at=excluded.updated_at',
      [ownerId, aiReceivesWhileAbsent ? 1 : 0, now.toIso8601String()],
    );
    return Ok(
      ReceptionSettings(
        ownerId: ownerId,
        aiReceivesWhileAbsent: aiReceivesWhileAbsent,
        updatedAt: now,
      ),
    );
  }
}
