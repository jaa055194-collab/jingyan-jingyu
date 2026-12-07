/// FR-51「关于我档案」：称呼、生日、喜好、禁忌、重要纪念日、作息与时区。
///
/// 规则（docs/modules/M06-ai-core.md、v4.2 §12）：
/// * 档案只能由 owner（AI 的 operator）显式修改；AI 只能通过 [propose] 提议，
///   提议进入统一收件箱，owner 同意后才生效（FR-56）。
/// * 每次修改都写一条不可变历史（字段名 diff + 加密全量快照），可按修订回滚。
/// * 全文只会保存在加密列里；对外只返回解密后的档案；审计只记录动作与修订号。
/// * [summaryForPrompt] 每轮只给 ≤120 字摘要（FR-51），全文走单独的读取接口。
library;

import 'dart:convert';

import 'package:jingyu_core/jingyu_core.dart';

import '../../storage/cipher.dart';
import '../../storage/database.dart';
import 'companion_support.dart';

/// 关于我档案（一条 owner+AI 对一条）。
final class AboutMeProfile {
  const AboutMeProfile({
    this.addressTerm,
    this.birthday,
    this.likes,
    this.taboos,
    this.routine,
    this.importantDays = const <ImportantDay>[],
    this.timezoneOffsetMinutes = 480,
  });

  /// 空档案：尚未填写，时区用 +08:00 兜底（需求方所在时区）。
  static const AboutMeProfile empty = AboutMeProfile();

  final String? addressTerm;
  final String? birthday;
  final String? likes;
  final String? taboos;
  final String? routine;
  final List<ImportantDay> importantDays;
  final int timezoneOffsetMinutes;

  bool get isEmpty =>
      addressTerm == null &&
      birthday == null &&
      likes == null &&
      taboos == null &&
      routine == null &&
      importantDays.isEmpty;

  Map<String, Object?> toJson() => <String, Object?>{
    'addressTerm': addressTerm,
    'birthday': birthday,
    'likes': likes,
    'taboos': taboos,
    'routine': routine,
    'importantDays': [for (final day in importantDays) day.toJson()],
    'timezoneOffsetMinutes': timezoneOffsetMinutes,
  };

  static const Set<String> allowedFields = <String>{
    'addressTerm',
    'birthday',
    'likes',
    'taboos',
    'routine',
    'importantDays',
    'timezoneOffsetMinutes',
  };

  /// 宽容读取已存档案：单个字段异常时按空处理，不让旧数据拖垮整个页面。
  factory AboutMeProfile.fromStoredJson(Map<String, Object?> json) {
    List<ImportantDay> days = const <ImportantDay>[];
    final rawDays = json['importantDays'];
    if (rawDays is List) {
      final parsed = <ImportantDay>[];
      for (final raw in rawDays) {
        if (raw is Map) {
          final day = ImportantDay.tryParse(raw.cast<String, Object?>());
          if (day != null) parsed.add(day);
        }
      }
      days = List<ImportantDay>.unmodifiable(parsed);
    }
    final offset = json['timezoneOffsetMinutes'];
    return AboutMeProfile(
      addressTerm: _stringOrNull(json['addressTerm']),
      birthday: _stringOrNull(json['birthday']),
      likes: _stringOrNull(json['likes']),
      taboos: _stringOrNull(json['taboos']),
      routine: _stringOrNull(json['routine']),
      importantDays: days,
      timezoneOffsetMinutes:
          offset is int &&
              offset >= minUtcOffsetMinutes &&
              offset <= maxUtcOffsetMinutes
          ? offset
          : 480,
    );
  }

  static String? _stringOrNull(Object? value) =>
      value is String && value.trim().isNotEmpty ? value.trim() : null;
}

/// 一条「重要日子」。
final class ImportantDay {
  const ImportantDay({
    required this.label,
    required this.date,
    this.calendar = 'gregorian',
    this.leapMonth = false,
  });

  final String label;

  /// `MM-DD`（只关心月日，避免年份带来的年龄推断）。
  final String date;

  /// `gregorian` 或 `lunar`。
  final String calendar;

  /// 农历闰月是否显式选择；公历恒为 false。
  final bool leapMonth;

  Map<String, Object?> toJson() => <String, Object?>{
    'label': label,
    'date': date,
    'calendar': calendar,
    'leapMonth': leapMonth,
  };

  static ImportantDay? tryParse(Map<String, Object?> json) {
    final label = json['label'];
    final date = json['date'];
    final calendar = json['calendar'];
    final leapMonth = json['leapMonth'];
    if (label is! String ||
        label.trim().isEmpty ||
        label.trim().length > 40 ||
        date is! String ||
        !isMonthDay(date) ||
        calendar is! String ||
        !const {'gregorian', 'lunar'}.contains(calendar) ||
        (leapMonth != null && leapMonth is! bool)) {
      return null;
    }
    return ImportantDay(
      label: label.trim(),
      date: date,
      calendar: calendar,
      leapMonth: calendar == 'lunar' && leapMonth == true,
    );
  }
}

/// `MM-DD` 是否合法（月 1–12、日 1–31）。
bool isMonthDay(String value) {
  final match = RegExp(r'^(\d{2})-(\d{2})$').firstMatch(value);
  if (match == null) return false;
  final month = int.parse(match.group(1)!);
  final day = int.parse(match.group(2)!);
  return month >= 1 && month <= 12 && day >= 1 && day <= 31;
}

/// 校验并合并一次档案修改。
///
/// [changes] 只能包含 [AboutMeProfile.allowedFields] 的子集：值为 null 表示清空
/// 该字段（[importantDays] 用空数组清空）。校验以合并后的完整档案为准。
Result<AboutMeProfile> mergeAboutMe(
  AboutMeProfile current,
  Map<String, Object?> changes, {
  bool allowEmptyChanges = false,
}) {
  if (!allowEmptyChanges && changes.isEmpty) {
    return err(FailureCode.invalidArgument, 'Empty about-me change');
  }
  if (changes.keys.any((key) => !AboutMeProfile.allowedFields.contains(key))) {
    return err(FailureCode.invalidArgument, 'Unknown about-me field');
  }

  String? checkText(String key, int maxLength) {
    final value = changes[key];
    if (!changes.containsKey(key)) return current._field(key);
    if (value == null) return null;
    if (value is! String) return 'invalid';
    final trimmed = value.trim();
    if (trimmed.isEmpty) return null;
    if (trimmed.length > maxLength || hasControlCharacters(trimmed)) {
      return 'invalid';
    }
    return trimmed;
  }

  final addressTerm = checkText('addressTerm', 30);
  final likes = checkText('likes', 500);
  final taboos = checkText('taboos', 500);
  final routine = checkText('routine', 200);
  for (final value in [addressTerm, likes, taboos, routine]) {
    if (value == 'invalid') {
      return err(FailureCode.invalidArgument, 'Invalid about-me text');
    }
  }

  String? birthday = current.birthday;
  if (changes.containsKey('birthday')) {
    final value = changes['birthday'];
    if (value == null) {
      birthday = null;
    } else if (value is String) {
      final trimmed = value.trim();
      if (trimmed.isEmpty) {
        birthday = null;
      } else if (RegExp(r'^\d{4}-\d{2}-\d{2}$').hasMatch(trimmed)) {
        final parsed = DateTime.tryParse('${trimmed}T00:00:00Z');
        if (parsed == null ||
            parsed.year != int.parse(trimmed.substring(0, 4)) ||
            parsed.month != int.parse(trimmed.substring(5, 7)) ||
            parsed.day != int.parse(trimmed.substring(8, 10))) {
          return err(FailureCode.invalidArgument, 'Invalid birthday');
        }
        birthday = trimmed;
      } else if (isMonthDay(trimmed)) {
        birthday = trimmed;
      } else {
        return err(FailureCode.invalidArgument, 'Invalid birthday');
      }
    } else {
      return err(FailureCode.invalidArgument, 'Invalid birthday');
    }
  }

  var importantDays = current.importantDays;
  if (changes.containsKey('importantDays')) {
    final value = changes['importantDays'];
    if (value == null) {
      importantDays = const <ImportantDay>[];
    } else if (value is List) {
      if (value.length > 20) {
        return err(FailureCode.invalidArgument, 'Too many important days');
      }
      final parsed = <ImportantDay>[];
      for (final raw in value) {
        if (raw is! Map) {
          return err(FailureCode.invalidArgument, 'Invalid important day');
        }
        final day = ImportantDay.tryParse(raw.cast<String, Object?>());
        if (day == null) {
          return err(FailureCode.invalidArgument, 'Invalid important day');
        }
        parsed.add(day);
      }
      importantDays = List<ImportantDay>.unmodifiable(parsed);
    } else {
      return err(FailureCode.invalidArgument, 'Invalid important days');
    }
  }

  var timezoneOffsetMinutes = current.timezoneOffsetMinutes;
  if (changes.containsKey('timezoneOffsetMinutes')) {
    final value = changes['timezoneOffsetMinutes'];
    if (value is! int ||
        value < minUtcOffsetMinutes ||
        value > maxUtcOffsetMinutes) {
      return err(FailureCode.invalidArgument, 'Invalid timezone offset');
    }
    timezoneOffsetMinutes = value;
  }

  final merged = AboutMeProfile(
    addressTerm: addressTerm,
    birthday: birthday,
    likes: likes,
    taboos: taboos,
    routine: routine,
    importantDays: importantDays,
    timezoneOffsetMinutes: timezoneOffsetMinutes,
  );
  return Ok(merged);
}

extension on AboutMeProfile {
  String? _field(String key) => switch (key) {
    'addressTerm' => addressTerm,
    'birthday' => birthday,
    'likes' => likes,
    'taboos' => taboos,
    'routine' => routine,
    _ => null,
  };
}

/// 两个档案之间发生变化的字段名（用于历史摘要，不记录取值）。
List<String> changedAboutMeFields(AboutMeProfile before, AboutMeProfile after) {
  final changed = <String>[];
  if (before.addressTerm != after.addressTerm) changed.add('addressTerm');
  if (before.birthday != after.birthday) changed.add('birthday');
  if (before.likes != after.likes) changed.add('likes');
  if (before.taboos != after.taboos) changed.add('taboos');
  if (before.routine != after.routine) changed.add('routine');
  if (before.timezoneOffsetMinutes != after.timezoneOffsetMinutes) {
    changed.add('timezoneOffsetMinutes');
  }
  final beforeDays = jsonEncode([
    for (final d in before.importantDays) d.toJson(),
  ]);
  final afterDays = jsonEncode([
    for (final d in after.importantDays) d.toJson(),
  ]);
  if (beforeDays != afterDays) changed.add('importantDays');
  return changed;
}

/// FR-51 档案服务：显式编辑、历史、回滚与 AI 提议（提议由收件箱裁决）。
final class AboutMeService {
  AboutMeService({
    required Database database,
    required ColumnCipher cipher,
    this.clock = const SystemClock(),
    CompanionAuditWriter? writeAudit,
    String Function()? newId,
  }) : _database = database,
       _cipher = cipher,
       _writeAudit = writeAudit,
       _newId = newId ?? (() => newCompanionId('about-me'));

  final Database _database;
  final ColumnCipher _cipher;
  final Clock clock;
  final CompanionAuditWriter? _writeAudit;
  final String Function() _newId;

  /// AI 提议的有效期；过期后由收件箱惰性失效并留审计。
  static const Duration proposalTtl = Duration(days: 30);

  Future<Result<Map<String, Object?>>> read({
    required String ownerAccountId,
    required String aiAccountId,
  }) async {
    if (!isValidId(ownerAccountId) || !isValidId(aiAccountId, kind: 'ai')) {
      return err(FailureCode.invalidArgument, 'Invalid about-me ids');
    }
    return _database.transaction(
      (tx) => readInTransaction(
        tx,
        ownerAccountId: ownerAccountId,
        aiAccountId: aiAccountId,
      ),
    );
  }

  /// 事务内读取（供收件箱/摘要等组合使用）。
  Future<Result<Map<String, Object?>>> readInTransaction(
    Tx tx, {
    required String ownerAccountId,
    required String aiAccountId,
  }) async {
    if (!await isOwnedAiInTx(
      tx,
      ownerAccountId: ownerAccountId,
      aiAccountId: aiAccountId,
    )) {
      return err(FailureCode.notFound, 'AI not found');
    }
    final row = (await tx.query(
      'SELECT revision, profile, updated_at FROM companion_about_me '
      'WHERE ai_account_id = ? AND owner_account_id = ?',
      [aiAccountId, ownerAccountId],
    )).firstOrNull;
    if (row == null) {
      return Ok(<String, Object?>{
        'revision': 0,
        'updatedAt': null,
        'profile': AboutMeProfile.empty.toJson(),
      });
    }
    final decoded = _decryptProfile(
      row['profile'] as String,
      ownerAccountId: ownerAccountId,
      aiAccountId: aiAccountId,
    );
    if (decoded.isErr) return Err(decoded.failureOrNull!);
    return Ok(<String, Object?>{
      'revision': row['revision'] as int,
      'updatedAt': row['updated_at'] as String,
      'profile': decoded.value.toJson(),
    });
  }

  /// owner 显式保存档案。可带 [expectedRevision] 做乐观并发；不带则覆盖。
  Future<Result<Map<String, Object?>>> save({
    required String ownerAccountId,
    required String aiAccountId,
    required Map<String, Object?> changes,
    int? expectedRevision,
    String? reason,
  }) async {
    if (!isValidId(ownerAccountId) || !isValidId(aiAccountId, kind: 'ai')) {
      return err(FailureCode.invalidArgument, 'Invalid about-me ids');
    }
    return _database.transaction((tx) async {
      if (!await isOwnedAiInTx(
        tx,
        ownerAccountId: ownerAccountId,
        aiAccountId: aiAccountId,
      )) {
        return err(FailureCode.notFound, 'AI not found');
      }
      final current = await _currentProfileInTx(
        tx,
        ownerAccountId: ownerAccountId,
        aiAccountId: aiAccountId,
      );
      if (current.isErr) return Err(current.failureOrNull!);
      final state = current.value;
      if (expectedRevision != null && expectedRevision != state.revision) {
        return err(FailureCode.conflict, 'Stale about-me revision');
      }
      final merged = mergeAboutMe(state.profile, changes);
      if (merged.isErr) return Err(merged.failureOrNull!);
      final next = merged.value;
      final fields = changedAboutMeFields(state.profile, next);
      if (fields.isEmpty) {
        return _readResult(tx, ownerAccountId, aiAccountId);
      }
      await _writeRevision(
        tx,
        ownerAccountId: ownerAccountId,
        aiAccountId: aiAccountId,
        profile: next,
        fields: fields,
        actor: 'owner',
        reason: cleanText(reason),
      );
      return _readResult(tx, ownerAccountId, aiAccountId);
    });
  }

  /// 档案修改历史（修订号倒序）；不返回全量快照，避免敏感内容重复外发。
  Future<Result<Map<String, Object?>>> history({
    required String ownerAccountId,
    required String aiAccountId,
    int limit = 30,
  }) async {
    if (!isValidId(ownerAccountId) || !isValidId(aiAccountId, kind: 'ai')) {
      return err(FailureCode.invalidArgument, 'Invalid about-me ids');
    }
    final bounded = limit < 1 ? 1 : (limit > 100 ? 100 : limit);
    return _database.transaction((tx) async {
      if (!await isOwnedAiInTx(
        tx,
        ownerAccountId: ownerAccountId,
        aiAccountId: aiAccountId,
      )) {
        return err(FailureCode.notFound, 'AI not found');
      }
      final rows = await tx.query(
        'SELECT id, revision, actor, changes, reason, created_at '
        'FROM companion_about_me_history '
        'WHERE ai_account_id = ? AND owner_account_id = ? '
        'ORDER BY revision DESC LIMIT ?',
        [aiAccountId, ownerAccountId, bounded],
      );
      final items = <Map<String, Object?>>[];
      for (final row in rows) {
        final id = row['id'] as String;
        final changes = _decryptJson(
          row['changes'] as String,
          aad: companionAad('companion_about_me_history', 'changes', [
            ownerAccountId,
            aiAccountId,
            id,
          ]),
        );
        if (changes.isErr) return Err(changes.failureOrNull!);
        final rawFields = changes.value;
        final fields = rawFields is List
            ? [
                for (final field in rawFields)
                  if (field is String && field.isNotEmpty) field,
              ]
            : const <String>[];
        String? reason;
        if (row['reason'] != null) {
          final decoded = _decryptText(
            row['reason'] as String,
            aad: companionAad('companion_about_me_history', 'reason', [
              ownerAccountId,
              aiAccountId,
              id,
            ]),
          );
          if (decoded.isErr) return Err(decoded.failureOrNull!);
          reason = decoded.value;
        }
        items.add(<String, Object?>{
          'id': id,
          'revision': row['revision'] as int,
          'actor': row['actor'] as String,
          'fields': List<String>.unmodifiable(fields),
          'reason': reason,
          'createdAt': row['created_at'] as String,
        });
      }
      return Ok(<String, Object?>{'items': items});
    });
  }

  /// 回滚到 [revision] 对应的快照（生成一个新修订，不删除原历史）。
  Future<Result<Map<String, Object?>>> rollback({
    required String ownerAccountId,
    required String aiAccountId,
    required int revision,
    String? reason,
  }) async {
    if (!isValidId(ownerAccountId) || !isValidId(aiAccountId, kind: 'ai')) {
      return err(FailureCode.invalidArgument, 'Invalid about-me ids');
    }
    return _database.transaction((tx) async {
      if (!await isOwnedAiInTx(
        tx,
        ownerAccountId: ownerAccountId,
        aiAccountId: aiAccountId,
      )) {
        return err(FailureCode.notFound, 'AI not found');
      }
      final row = (await tx.query(
        'SELECT profile FROM companion_about_me_history '
        'WHERE ai_account_id = ? AND owner_account_id = ? AND revision = ?',
        [aiAccountId, ownerAccountId, revision],
      )).firstOrNull;
      if (row == null) {
        return err(FailureCode.notFound, 'Revision not found');
      }
      final decoded = _decryptProfile(
        row['profile'] as String,
        ownerAccountId: ownerAccountId,
        aiAccountId: aiAccountId,
        table: 'companion_about_me_history',
        suffix: ':$revision',
      );
      if (decoded.isErr) return Err(decoded.failureOrNull!);
      final current = await _currentProfileInTx(
        tx,
        ownerAccountId: ownerAccountId,
        aiAccountId: aiAccountId,
      );
      if (current.isErr) return Err(current.failureOrNull!);
      final fields = changedAboutMeFields(current.value.profile, decoded.value);
      if (fields.isEmpty && current.value.revision == revision) {
        return err(FailureCode.conflict, 'Already at this revision');
      }
      await _writeRevision(
        tx,
        ownerAccountId: ownerAccountId,
        aiAccountId: aiAccountId,
        profile: decoded.value,
        fields: fields,
        actor: 'rollback',
        reason: cleanText(reason) ?? 'rollback:$revision',
      );
      return _readResult(tx, ownerAccountId, aiAccountId);
    });
  }

  /// AI 发起一条档案修改提议（pending）。只有 owner 能通过收件箱裁决。
  Future<Result<Map<String, Object?>>> propose({
    required String ownerAccountId,
    required String aiAccountId,
    required Map<String, Object?> changes,
    required String reason,
  }) async {
    if (!isValidId(ownerAccountId) || !isValidId(aiAccountId, kind: 'ai')) {
      return err(FailureCode.invalidArgument, 'Invalid about-me ids');
    }
    final cleanedReason = cleanText(reason);
    if (cleanedReason == null ||
        cleanedReason.length > 200 ||
        hasControlCharacters(cleanedReason)) {
      return err(FailureCode.invalidArgument, 'Invalid proposal reason');
    }
    return _database.transaction((tx) async {
      if (!await isOwnedAiInTx(
        tx,
        ownerAccountId: ownerAccountId,
        aiAccountId: aiAccountId,
      )) {
        return err(FailureCode.notFound, 'AI not found');
      }
      final current = await _currentProfileInTx(
        tx,
        ownerAccountId: ownerAccountId,
        aiAccountId: aiAccountId,
      );
      if (current.isErr) return Err(current.failureOrNull!);
      // 提议必须是可合并的合法修改，避免把坏数据留给收件箱。
      final merged = mergeAboutMe(
        current.value.profile,
        changes,
        allowEmptyChanges: true,
      );
      if (merged.isErr) return Err(merged.failureOrNull!);
      final fields = changedAboutMeFields(current.value.profile, merged.value);
      if (fields.isEmpty) {
        return err(FailureCode.invalidArgument, 'Proposal changes nothing');
      }
      final id = _newId();
      final now = clock.now().toUtc();
      await tx.execute(
        'INSERT INTO companion_profile_proposals '
        '(id, ai_account_id, owner_account_id, base_revision, changes, reason, '
        'status, created_at, decided_at, expires_at) '
        "VALUES (?, ?, ?, ?, ?, ?, 'pending', ?, NULL, ?)",
        [
          id,
          aiAccountId,
          ownerAccountId,
          current.value.revision,
          _cipher.encrypt(
            encodeJson(changes),
            aad: companionAad('companion_profile_proposals', 'changes', [
              ownerAccountId,
              aiAccountId,
              id,
            ]),
          ),
          _cipher.encrypt(
            cleanedReason,
            aad: companionAad('companion_profile_proposals', 'reason', [
              ownerAccountId,
              aiAccountId,
              id,
            ]),
          ),
          now.toIso8601String(),
          now.add(proposalTtl).toIso8601String(),
        ],
      );
      await writeCompanionAudit(
        _writeAudit,
        tx,
        at: now,
        actorId: aiAccountId,
        action: 'aboutMe.propose',
        targetKind: 'about_me_proposal',
        targetId: id,
        meta: {'owner': ownerAccountId, 'fields': fields.length},
      );
      return Ok(<String, Object?>{
        'id': id,
        'type': 'about_me',
        'status': 'pending',
        'baseRevision': current.value.revision,
        'fields': List<String>.unmodifiable(fields),
        'reason': cleanedReason,
        'createdAt': now.toIso8601String(),
        'expiresAt': now.add(proposalTtl).toIso8601String(),
      });
    });
  }

  /// 收件箱裁决一条 pending 提议；过期/冲突由调用方映射为 409。
  Future<Result<Map<String, Object?>>> decideProposalInTransaction(
    Tx tx, {
    required String ownerAccountId,
    required String aiAccountId,
    required String proposalId,
    required String decision,
    required DateTime now,
  }) async {
    if (!isValidId(ownerAccountId) || !isValidId(aiAccountId, kind: 'ai')) {
      return err(FailureCode.invalidArgument, 'Invalid about-me ids');
    }
    if (decision != 'approve' && decision != 'reject') {
      return err(FailureCode.invalidArgument, 'Invalid decision');
    }
    if (!await isOwnedAiInTx(
      tx,
      ownerAccountId: ownerAccountId,
      aiAccountId: aiAccountId,
    )) {
      return err(FailureCode.notFound, 'AI not found');
    }
    final row = (await tx.query(
      'SELECT * FROM companion_profile_proposals '
      'WHERE id = ? AND ai_account_id = ? AND owner_account_id = ?',
      [proposalId, aiAccountId, ownerAccountId],
    )).firstOrNull;
    if (row == null) return err(FailureCode.notFound, 'Proposal not found');
    if (row['status'] != 'pending') {
      return err(FailureCode.conflict, 'Proposal already decided');
    }
    final expiresAt = DateTime.parse(row['expires_at'] as String);
    if (!now.isBefore(expiresAt)) {
      await tx.execute(
        "UPDATE companion_profile_proposals SET status = 'expired', "
        'decided_at = ? WHERE id = ?',
        [now.toIso8601String(), proposalId],
      );
      await writeCompanionAudit(
        _writeAudit,
        tx,
        at: now,
        actorId: ownerAccountId,
        action: 'aboutMe.proposalExpire',
        targetKind: 'about_me_proposal',
        targetId: proposalId,
      );
      return err(FailureCode.conflict, 'Proposal expired');
    }
    if (decision == 'reject') {
      await tx.execute(
        "UPDATE companion_profile_proposals SET status = 'rejected', "
        'decided_at = ? WHERE id = ?',
        [now.toIso8601String(), proposalId],
      );
      await writeCompanionAudit(
        _writeAudit,
        tx,
        at: now,
        actorId: ownerAccountId,
        action: 'aboutMe.proposalReject',
        targetKind: 'about_me_proposal',
        targetId: proposalId,
      );
      return Ok(<String, Object?>{
        'id': proposalId,
        'status': 'rejected',
        'applied': false,
      });
    }
    final rawChanges = _decryptJson(
      row['changes'] as String,
      aad: companionAad('companion_profile_proposals', 'changes', [
        ownerAccountId,
        aiAccountId,
        proposalId,
      ]),
    );
    if (rawChanges.isErr) return Err(rawChanges.failureOrNull!);
    final changes = rawChanges.value;
    if (changes is! Map) {
      return err(FailureCode.internal, 'Stored proposal cannot be decoded');
    }
    final current = await _currentProfileInTx(
      tx,
      ownerAccountId: ownerAccountId,
      aiAccountId: aiAccountId,
    );
    if (current.isErr) return Err(current.failureOrNull!);
    if (current.value.revision != row['base_revision']) {
      await tx.execute(
        "UPDATE companion_profile_proposals SET status = 'expired', "
        'decided_at = ? WHERE id = ?',
        [now.toIso8601String(), proposalId],
      );
      await writeCompanionAudit(
        _writeAudit,
        tx,
        at: now,
        actorId: ownerAccountId,
        action: 'aboutMe.proposalStale',
        targetKind: 'about_me_proposal',
        targetId: proposalId,
      );
      return err(FailureCode.conflict, 'Proposal no longer applies');
    }
    final merged = mergeAboutMe(
      current.value.profile,
      changes.cast<String, Object?>(),
      allowEmptyChanges: true,
    );
    if (merged.isErr) return Err(merged.failureOrNull!);
    final fields = changedAboutMeFields(current.value.profile, merged.value);
    await _writeRevision(
      tx,
      ownerAccountId: ownerAccountId,
      aiAccountId: aiAccountId,
      profile: merged.value,
      fields: fields,
      actor: 'ai_proposal',
      reason: 'proposal:$proposalId',
    );
    await tx.execute(
      "UPDATE companion_profile_proposals SET status = 'approved', "
      'decided_at = ? WHERE id = ?',
      [now.toIso8601String(), proposalId],
    );
    await writeCompanionAudit(
      _writeAudit,
      tx,
      at: now,
      actorId: ownerAccountId,
      action: 'aboutMe.proposalApprove',
      targetKind: 'about_me_proposal',
      targetId: proposalId,
    );
    return Ok(<String, Object?>{
      'id': proposalId,
      'status': 'approved',
      'applied': true,
    });
  }

  /// 收件箱读取提议时解密原因文本（提议只属于该 owner+AI）。
  Result<String> decryptProposalReason({
    required String sealed,
    required String ownerAccountId,
    required String aiAccountId,
    required String proposalId,
  }) => _cipher.decrypt(
    sealed,
    aad: companionAad('companion_profile_proposals', 'reason', [
      ownerAccountId,
      aiAccountId,
      proposalId,
    ]),
  );

  /// 收件箱读取提议时解密字段修改 JSON。
  Result<Object?> decryptProposalChanges({
    required String sealed,
    required String ownerAccountId,
    required String aiAccountId,
    required String proposalId,
  }) => _decryptJson(
    sealed,
    aad: companionAad('companion_profile_proposals', 'changes', [
      ownerAccountId,
      aiAccountId,
      proposalId,
    ]),
  );

  /// FR-51：每轮注入的 ≤120 字摘要；空档案返回 null。
  Future<Result<String?>> summaryForPrompt({
    required String ownerAccountId,
    required String aiAccountId,
  }) async {
    if (!isValidId(ownerAccountId) || !isValidId(aiAccountId, kind: 'ai')) {
      return err(FailureCode.invalidArgument, 'Invalid about-me ids');
    }
    return _database.transaction(
      (tx) => summaryForPromptInTransaction(
        tx,
        ownerAccountId: ownerAccountId,
        aiAccountId: aiAccountId,
      ),
    );
  }

  /// 事务内摘要（供未来回复链在准备阶段调用）。
  Future<Result<String?>> summaryForPromptInTransaction(
    Tx tx, {
    required String ownerAccountId,
    required String aiAccountId,
  }) async {
    final current = await _currentProfileInTx(
      tx,
      ownerAccountId: ownerAccountId,
      aiAccountId: aiAccountId,
      requireOwned: true,
    );
    if (current.isErr) return Err(current.failureOrNull!);
    final profile = current.value.profile;
    final parts = <String>[];
    void add(String label, String? value) {
      if (value != null && value.trim().isNotEmpty) {
        parts.add('$label：${value.trim()}');
      }
    }

    add('称呼', profile.addressTerm);
    add('生日', profile.birthday);
    add('喜好', profile.likes);
    add('禁忌', profile.taboos);
    add('作息', profile.routine);
    if (profile.importantDays.isNotEmpty) {
      add(
        '重要日子',
        profile.importantDays
            .take(4)
            .map((day) => '${day.date} ${day.label}')
            .join('、'),
      );
    }
    if (parts.isEmpty) return const Ok<String?>(null);
    final joined = parts.join('；');
    if (joined.length <= 120) return Ok(joined);
    return Ok('${joined.substring(0, 119)}…');
  }

  Future<Result<({int revision, AboutMeProfile profile})>> _currentProfileInTx(
    Tx tx, {
    required String ownerAccountId,
    required String aiAccountId,
    bool requireOwned = false,
  }) async {
    if (requireOwned) {
      if (!await isOwnedAiInTx(
        tx,
        ownerAccountId: ownerAccountId,
        aiAccountId: aiAccountId,
      )) {
        return err(FailureCode.notFound, 'AI not found');
      }
    }
    final row = (await tx.query(
      'SELECT revision, profile FROM companion_about_me '
      'WHERE ai_account_id = ? AND owner_account_id = ?',
      [aiAccountId, ownerAccountId],
    )).firstOrNull;
    if (row == null) return Ok((revision: 0, profile: AboutMeProfile.empty));
    final decoded = _decryptProfile(
      row['profile'] as String,
      ownerAccountId: ownerAccountId,
      aiAccountId: aiAccountId,
    );
    if (decoded.isErr) return Err(decoded.failureOrNull!);
    return Ok((revision: row['revision'] as int, profile: decoded.value));
  }

  Future<Result<Map<String, Object?>>> _readResult(
    Tx tx,
    String ownerAccountId,
    String aiAccountId,
  ) async {
    final result = await readInTransaction(
      tx,
      ownerAccountId: ownerAccountId,
      aiAccountId: aiAccountId,
    );
    return result;
  }

  Future<void> _writeRevision(
    Tx tx, {
    required String ownerAccountId,
    required String aiAccountId,
    required AboutMeProfile profile,
    required List<String> fields,
    required String actor,
    String? reason,
  }) async {
    final now = clock.now().toUtc();
    final revisionRow = (await tx.query(
      'SELECT revision FROM companion_about_me '
      'WHERE ai_account_id = ? AND owner_account_id = ?',
      [aiAccountId, ownerAccountId],
    )).firstOrNull;
    final nextRevision = revisionRow == null
        ? 1
        : (revisionRow['revision'] as int) + 1;
    final profileJson = encodeJson(profile.toJson());
    if (revisionRow == null) {
      await tx.execute(
        'INSERT INTO companion_about_me '
        '(ai_account_id, owner_account_id, revision, profile, updated_at) '
        'VALUES (?, ?, ?, ?, ?)',
        [
          aiAccountId,
          ownerAccountId,
          nextRevision,
          _cipher.encrypt(
            profileJson,
            aad: companionAad('companion_about_me', 'profile', [
              ownerAccountId,
              aiAccountId,
            ]),
          ),
          now.toIso8601String(),
        ],
      );
    } else {
      await tx.execute(
        'UPDATE companion_about_me SET revision = ?, profile = ?, updated_at = ? '
        'WHERE ai_account_id = ? AND owner_account_id = ?',
        [
          nextRevision,
          _cipher.encrypt(
            profileJson,
            aad: companionAad('companion_about_me', 'profile', [
              ownerAccountId,
              aiAccountId,
            ]),
          ),
          now.toIso8601String(),
          aiAccountId,
          ownerAccountId,
        ],
      );
    }
    final historyId = _newId();
    final cleanedReason = reason == null ? null : cleanText(reason);
    await tx.execute(
      'INSERT INTO companion_about_me_history '
      '(id, ai_account_id, owner_account_id, revision, actor, changes, profile, '
      'reason, created_at) VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?)',
      [
        historyId,
        aiAccountId,
        ownerAccountId,
        nextRevision,
        actor,
        _cipher.encrypt(
          encodeJson(fields),
          aad: companionAad('companion_about_me_history', 'changes', [
            ownerAccountId,
            aiAccountId,
            historyId,
          ]),
        ),
        _cipher.encrypt(
          profileJson,
          aad: companionAad('companion_about_me_history', 'profile', [
            ownerAccountId,
            aiAccountId,
            ':$nextRevision',
          ]),
        ),
        cleanedReason == null
            ? null
            : _cipher.encrypt(
                cleanedReason,
                aad: companionAad('companion_about_me_history', 'reason', [
                  ownerAccountId,
                  aiAccountId,
                  historyId,
                ]),
              ),
        now.toIso8601String(),
      ],
    );
    await writeCompanionAudit(
      _writeAudit,
      tx,
      at: now,
      actorId: actor == 'owner' ? ownerAccountId : aiAccountId,
      action: 'aboutMe.$actor',
      targetKind: 'about_me',
      targetId: historyId,
      meta: {
        'owner': ownerAccountId,
        'ai': aiAccountId,
        'revision': nextRevision,
        'fields': fields.length,
      },
    );
  }

  Result<AboutMeProfile> _decryptProfile(
    String sealed, {
    required String ownerAccountId,
    required String aiAccountId,
    String table = 'companion_about_me',
    String suffix = '',
  }) {
    final decoded = _cipher.decrypt(
      sealed,
      aad: companionAad(table, 'profile', [
        ownerAccountId,
        aiAccountId,
        if (suffix.isNotEmpty) suffix,
      ]),
    );
    if (decoded.isErr) return Err(decoded.failureOrNull!);
    final json = decodeJsonObject(decoded.value);
    if (json == null) {
      return err(FailureCode.internal, 'Stored about-me cannot be decoded');
    }
    return Ok(AboutMeProfile.fromStoredJson(json));
  }

  Result<Object?> _decryptJson(String sealed, {required String aad}) {
    final decoded = _cipher.decrypt(sealed, aad: aad);
    if (decoded.isErr) return Err(decoded.failureOrNull!);
    final value = decodeJsonList(decoded.value);
    if (value != null) return Ok(value);
    final object = decodeJsonObject(decoded.value);
    if (object != null) return Ok(object);
    return err(FailureCode.internal, 'Stored JSON column cannot be decoded');
  }

  Result<String> _decryptText(String sealed, {required String aad}) =>
      _cipher.decrypt(sealed, aad: aad);
}
