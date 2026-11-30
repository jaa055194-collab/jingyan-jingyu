import 'dart:convert';
import 'dart:math';

import 'package:jingyu_core/jingyu_core.dart';

import '../../storage/cipher.dart';
import '../../storage/database.dart';

/// A group chain (接龙). Title/note are AES-GCM sealed at rest.
class GroupChain {
  const GroupChain({
    required this.id,
    required this.conversationId,
    required this.creatorId,
    required this.title,
    required this.note,
    required this.closesAt,
    required this.closedAt,
    required this.createdAt,
  });

  final String id;
  final String conversationId;
  final String creatorId;
  final String title;
  final String? note;
  final DateTime? closesAt;
  final DateTime? closedAt;
  final DateTime createdAt;

  /// Closed by an explicit close or by the deadline.
  bool isClosedAt(DateTime now) =>
      closedAt != null || (closesAt != null && !now.isBefore(closesAt!));
}

/// One member's entry. The host assigns a stable `position` (≥ 1); replacing
/// the text never changes it.
class GroupChainEntry {
  const GroupChainEntry({
    required this.id,
    required this.chainId,
    required this.accountId,
    required this.text,
    required this.position,
    required this.createdAt,
    required this.updatedAt,
  });

  final String id;
  final String chainId;
  final String accountId;
  final String text;
  final int position;
  final DateTime createdAt;
  final DateTime updatedAt;
}

/// Chain list row: summary fields plus the aggregate entry count.
class GroupChainSummary {
  const GroupChainSummary({
    required this.chain,
    required this.entryCount,
    required this.myEntry,
  });

  final GroupChain chain;
  final int entryCount;
  final GroupChainEntry? myEntry;
}

/// Chain detail: entries ordered by host-assigned position.
class GroupChainView {
  const GroupChainView({
    required this.chain,
    required this.entries,
    required this.myEntry,
  });

  final GroupChain chain;
  final List<GroupChainEntry> entries;
  final GroupChainEntry? myEntry;

  int get entryCount => entries.length;
}

/// A successful chain mutation with an idempotency flag (repeat close / revoke
/// with nothing to revoke returns `changed == false` and skips audit).
class GroupChainChange {
  const GroupChainChange(this.view, {required this.changed});

  final GroupChainView view;
  final bool changed;
}

/// Group chains (FR-24) scoped to one `social_conversations` row.
///
/// One entry per member (UNIQUE(chain_id, account_id)); positions are assigned
/// by the host as max+1 inside the same transaction that reads membership, so
/// clients can never pick or reorder a position. Every read/write re-checks the
/// live membership + history boundary in that transaction.
///
/// Encryption AADs: `groupChain:title:<chainId>`, `groupChain:note:<chainId>`,
/// `groupChain:entry:<chainId>:<accountId>`. Audit carries ids/enums only.
class GroupChainService {
  GroupChainService({
    required Database database,
    required ColumnCipher cipher,
    required Clock clock,
    String Function()? newId,
  }) : _database = database,
       _cipher = cipher,
       _clock = clock,
       _newId = newId ?? _randomId;

  /// Title length (after trim).
  static const int maxTitleLength = 100;

  /// Optional note length (after trim).
  static const int maxNoteLength = 500;

  /// Entry text length (after trim).
  static const int maxEntryLength = 200;

  /// Deadline must be in the future and at most this far away.
  static const Duration maxDeadline = Duration(days: 365);

  final Database _database;
  final ColumnCipher _cipher;
  final Clock _clock;
  final String Function() _newId;

  static String _randomId() {
    final random = Random.secure();
    return base64Url.encode(List.generate(18, (_) => random.nextInt(256)));
  }

  bool _validIds(List<String> ids) {
    try {
      for (final id in ids) {
        validateId(id);
      }
      return true;
    } on FormatException {
      return false;
    }
  }

  Result<T> _invalid<T>() =>
      err(FailureCode.invalidArgument, 'Invalid group chain input');
  Result<T> _missing<T>() => err(FailureCode.notFound, 'Not found');
  Result<T> _conflict<T>() => err(FailureCode.conflict, 'Chain is closed');
  Result<T> _forbidden<T>() =>
      err(FailureCode.forbidden, 'Only the creator or group owner can act');

  DateTime _now() => _clock.now().toUtc();

  /// Stored instants are truncated to milliseconds so the ISO-8601 strings the
  /// host compares lexicographically (`history_visibility='joined'` boundary)
  /// have one uniform format.
  String _stamp(DateTime moment) => DateTime.fromMillisecondsSinceEpoch(
    moment.millisecondsSinceEpoch,
    isUtc: true,
  ).toIso8601String();

  String _unseal(String sealed, String aad) {
    final plain = _cipher.decrypt(sealed, aad: aad).valueOrNull;
    if (plain == null) {
      throw StateError('Unreadable sealed group chain column');
    }
    return plain;
  }

  DateTime? _instant(Object? value) =>
      value == null ? null : DateTime.parse(value as String).toUtc();

  GroupChain _decodeChain(Map<String, Object?> row) {
    final id = row['id'] as String;
    final note = row['note'] as String?;
    return GroupChain(
      id: id,
      conversationId: row['conversation_id'] as String,
      creatorId: row['creator_id'] as String,
      title: _unseal(row['title'] as String, 'groupChain:title:$id'),
      note: note == null
          ? null
          : _unseal(note, 'groupChain:note:$id'),
      closesAt: _instant(row['closes_at']),
      closedAt: _instant(row['closed_at']),
      createdAt: _instant(row['created_at'])!,
    );
  }

  GroupChainEntry _decodeEntry(Map<String, Object?> row) {
    final chainId = row['chain_id'] as String;
    final accountId = row['account_id'] as String;
    return GroupChainEntry(
      id: row['id'] as String,
      chainId: chainId,
      accountId: accountId,
      text: _unseal(
        row['text'] as String,
        'groupChain:entry:$chainId:$accountId',
      ),
      position: row['position'] as int,
      createdAt: _instant(row['created_at'])!,
      updatedAt: _instant(row['updated_at'])!,
    );
  }

  Future<GroupChain?> _chain(Tx tx, String chainId) async {
    final rows = await tx.query('SELECT * FROM group_chains WHERE id = ?', [
      chainId,
    ]);
    return rows.isEmpty ? null : _decodeChain(rows.single);
  }

  Future<List<GroupChainEntry>> _entries(Tx tx, String chainId) async {
    final rows = await tx.query(
      '''SELECT * FROM group_chain_entries WHERE chain_id = ?
      ORDER BY position''',
      [chainId],
    );
    return [for (final row in rows) _decodeEntry(row)];
  }

  GroupChainEntry? _mine(List<GroupChainEntry> entries, String actorId) {
    for (final entry in entries) {
      if (entry.accountId == actorId) return entry;
    }
    return null;
  }

  /// Current membership + history boundary. Non-members/unknown groups yield
  /// null so every endpoint answers a uniform 404.
  Future<_GroupAccess?> _access(
    Tx tx,
    String actorId,
    String conversationId,
  ) async {
    final rows = await tx.query(
      '''SELECT c.owner_account_id, c.history_visibility, m.joined_at
      FROM social_conversations c
      JOIN social_members m ON m.conversation_id = c.id
      JOIN account a ON a.id = m.account_id
      WHERE c.id = ? AND m.account_id = ? AND a.disabled = 0
        AND NOT EXISTS (SELECT 1 FROM direct_conversations d WHERE d.id = c.id)''',
      [conversationId, actorId],
    );
    if (rows.isEmpty) return null;
    final row = rows.single;
    return _GroupAccess(
      ownerId: row['owner_account_id'] as String,
      historyJoined: row['history_visibility'] == 'joined',
      joinedAt: DateTime.fromMillisecondsSinceEpoch(
        row['joined_at'] as int,
        isUtc: true,
      ),
    );
  }

  Future<(GroupChain, _GroupAccess)?> _visibleChain(
    Tx tx,
    String actorId,
    String conversationId,
    String chainId,
  ) async {
    final access = await _access(tx, actorId, conversationId);
    if (access == null) return null;
    final chain = await _chain(tx, chainId);
    if (chain == null ||
        chain.conversationId != conversationId ||
        !access.sees(chain.createdAt)) {
      return null;
    }
    return (chain, access);
  }

  /// Creates a chain. Any current member may create one.
  Future<Result<GroupChainView>> create({
    required String actorAccountId,
    required String conversationId,
    required String title,
    String? note,
    DateTime? closesAt,
  }) async {
    if (!_validIds([actorAccountId, conversationId])) return _invalid();
    final trimmedTitle = title.trim();
    if (trimmedTitle.isEmpty || trimmedTitle.length > maxTitleLength) {
      return _invalid();
    }
    final trimmedNote = note?.trim();
    if (trimmedNote != null && trimmedNote.length > maxNoteLength) {
      return _invalid();
    }
    final storedNote = (trimmedNote == null || trimmedNote.isEmpty)
        ? null
        : trimmedNote;
    final now = _now();
    DateTime? deadline;
    if (closesAt != null) {
      deadline = closesAt.toUtc();
      if (!deadline.isAfter(now) || deadline.isAfter(now.add(maxDeadline))) {
        return _invalid();
      }
    }
    return _database.transaction((tx) async {
      final access = await _access(tx, actorAccountId, conversationId);
      if (access == null) return _missing<GroupChainView>();
      final id = validateId(_newId(), kind: 'groupChain');
      final chain = GroupChain(
        id: id,
        conversationId: conversationId,
        creatorId: actorAccountId,
        title: trimmedTitle,
        note: storedNote,
        closesAt: deadline,
        closedAt: null,
        createdAt: now,
      );
      await tx.execute(
        '''INSERT INTO group_chains
        (id, conversation_id, creator_id, title, note, closes_at, closed_at,
         created_at)
        VALUES (?, ?, ?, ?, ?, ?, ?, ?)''',
        [
          id,
          conversationId,
          actorAccountId,
          _cipher.encrypt(trimmedTitle, aad: 'groupChain:title:$id'),
          storedNote == null
              ? null
              : _cipher.encrypt(storedNote, aad: 'groupChain:note:$id'),
          deadline == null ? null : _stamp(deadline),
          null,
          _stamp(now),
        ],
      );
      return Ok(
        GroupChainView(
          chain: chain,
          entries: const <GroupChainEntry>[],
          myEntry: null,
        ),
      );
    });
  }

  /// Newest first, bounded by [limit]; entries created before the caller joined
  /// are hidden by the `history_visibility='joined'` boundary.
  Future<Result<List<GroupChainSummary>>> list({
    required String actorAccountId,
    required String conversationId,
    required int limit,
  }) async {
    if (!_validIds([actorAccountId, conversationId])) return _invalid();
    return _database.transaction((tx) async {
      final access = await _access(tx, actorAccountId, conversationId);
      if (access == null) return _missing<List<GroupChainSummary>>();
      final boundary = access.historyJoined
          ? access.joinedAt.toIso8601String()
          : null;
      final rows = await tx.query(
        '''SELECT * FROM group_chains WHERE conversation_id = ?
        ${boundary == null ? '' : 'AND created_at >= ?'}
        ORDER BY created_at DESC, id LIMIT ?''',
        [conversationId, ?boundary, limit],
      );
      final chains = [for (final row in rows) _decodeChain(row)];
      final summaries = <GroupChainSummary>[];
      for (final chain in chains) {
        final entries = await _entries(tx, chain.id);
        summaries.add(
          GroupChainSummary(
            chain: chain,
            entryCount: entries.length,
            myEntry: _mine(entries, actorAccountId),
          ),
        );
      }
      return Ok(summaries);
    });
  }

  /// Reads one chain with every entry ordered by host-assigned position.
  Future<Result<GroupChainView>> detail({
    required String actorAccountId,
    required String conversationId,
    required String chainId,
  }) async {
    if (!_validIds([actorAccountId, conversationId, chainId])) {
      return _invalid();
    }
    return _database.transaction((tx) async {
      final visible = await _visibleChain(
        tx,
        actorAccountId,
        conversationId,
        chainId,
      );
      if (visible == null) return _missing<GroupChainView>();
      final entries = await _entries(tx, chainId);
      return Ok(
        GroupChainView(
          chain: visible.$1,
          entries: List<GroupChainEntry>.unmodifiable(entries),
          myEntry: _mine(entries, actorAccountId),
        ),
      );
    });
  }

  /// Joins (or replaces the caller's text). Host assigns max(position)+1 on the
  /// first entry; a replacement keeps the existing position and only refreshes
  /// `updated_at`.
  Future<Result<GroupChainChange>> join({
    required String actorAccountId,
    required String conversationId,
    required String chainId,
    required String text,
  }) async {
    if (!_validIds([actorAccountId, conversationId, chainId])) {
      return _invalid();
    }
    final trimmed = text.trim();
    if (trimmed.isEmpty || trimmed.length > maxEntryLength) {
      return _invalid();
    }
    return _database.transaction((tx) async {
      final visible = await _visibleChain(
        tx,
        actorAccountId,
        conversationId,
        chainId,
      );
      if (visible == null) return _missing<GroupChainChange>();
      final chain = visible.$1;
      final now = _now();
      if (chain.isClosedAt(now)) return _conflict<GroupChainChange>();
      final existing = await tx.query(
        'SELECT id, position, created_at FROM group_chain_entries WHERE chain_id = ? AND account_id = ?',
        [chainId, actorAccountId],
      );
      if (existing.isEmpty) {
        final positionRow = await tx.query(
          'SELECT COALESCE(MAX(position), 0) AS current FROM group_chain_entries WHERE chain_id = ?',
          [chainId],
        );
        final position = (positionRow.single['current'] as int) + 1;
        await tx.execute(
          '''INSERT INTO group_chain_entries
          (id, chain_id, account_id, text, position, created_at, updated_at)
          VALUES (?, ?, ?, ?, ?, ?, ?)''',
          [
            validateId(_newId(), kind: 'groupChainEntry'),
            chainId,
            actorAccountId,
            _cipher.encrypt(
              trimmed,
              aad: 'groupChain:entry:$chainId:$actorAccountId',
            ),
            position,
            _stamp(now),
            _stamp(now),
          ],
        );
      } else {
        await tx.execute(
          '''UPDATE group_chain_entries SET text = ?, updated_at = ?
          WHERE chain_id = ? AND account_id = ?''',
          [
            _cipher.encrypt(
              trimmed,
              aad: 'groupChain:entry:$chainId:$actorAccountId',
            ),
            _stamp(now),
            chainId,
            actorAccountId,
          ],
        );
      }
      final entries = await _entries(tx, chainId);
      return Ok(
        GroupChainChange(
          GroupChainView(
            chain: chain,
            entries: List<GroupChainEntry>.unmodifiable(entries),
            myEntry: _mine(entries, actorAccountId),
          ),
          changed: true,
        ),
      );
    });
  }

  /// Removes the caller's own entry. Idempotent: a missing entry still returns
  /// the current detail without a write or audit.
  Future<Result<GroupChainChange>> revokeEntry({
    required String actorAccountId,
    required String conversationId,
    required String chainId,
  }) async {
    if (!_validIds([actorAccountId, conversationId, chainId])) {
      return _invalid();
    }
    return _database.transaction((tx) async {
      final visible = await _visibleChain(
        tx,
        actorAccountId,
        conversationId,
        chainId,
      );
      if (visible == null) return _missing<GroupChainChange>();
      final chain = visible.$1;
      if (chain.isClosedAt(_now())) return _conflict<GroupChainChange>();
      final removed = await tx.execute(
        'DELETE FROM group_chain_entries WHERE chain_id = ? AND account_id = ?',
        [chainId, actorAccountId],
      );
      final entries = await _entries(tx, chainId);
      return Ok(
        GroupChainChange(
          GroupChainView(
            chain: chain,
            entries: List<GroupChainEntry>.unmodifiable(entries),
            myEntry: null,
          ),
          changed: removed > 0,
        ),
      );
    });
  }

  /// Closes a chain. Creator or current group owner only; repeated close is an
  /// idempotent success without a write.
  Future<Result<GroupChainChange>> close({
    required String actorAccountId,
    required String conversationId,
    required String chainId,
  }) async {
    if (!_validIds([actorAccountId, conversationId, chainId])) {
      return _invalid();
    }
    return _database.transaction((tx) async {
      final visible = await _visibleChain(
        tx,
        actorAccountId,
        conversationId,
        chainId,
      );
      if (visible == null) return _missing<GroupChainChange>();
      final (chain, access) = visible;
      final entries = await _entries(tx, chainId);
      if (chain.closedAt != null) {
        return Ok(
          GroupChainChange(
            GroupChainView(
              chain: chain,
              entries: List<GroupChainEntry>.unmodifiable(entries),
              myEntry: _mine(entries, actorAccountId),
            ),
            changed: false,
          ),
        );
      }
      if (chain.creatorId != actorAccountId && access.ownerId != actorAccountId) {
        return _forbidden<GroupChainChange>();
      }
      if (chain.isClosedAt(_now())) {
        return Ok(
          GroupChainChange(
            GroupChainView(
              chain: chain,
              entries: List<GroupChainEntry>.unmodifiable(entries),
              myEntry: _mine(entries, actorAccountId),
            ),
            changed: false,
          ),
        );
      }
      final now = _now();
      await tx.execute(
        'UPDATE group_chains SET closed_at = ? WHERE id = ?',
        [_stamp(now), chainId],
      );
      final closed = GroupChain(
        id: chain.id,
        conversationId: chain.conversationId,
        creatorId: chain.creatorId,
        title: chain.title,
        note: chain.note,
        closesAt: chain.closesAt,
        closedAt: now,
        createdAt: chain.createdAt,
      );
      return Ok(
        GroupChainChange(
          GroupChainView(
            chain: closed,
            entries: List<GroupChainEntry>.unmodifiable(entries),
            myEntry: _mine(entries, actorAccountId),
          ),
          changed: true,
        ),
      );
    });
  }

  /// Deletes a chain and (via `ON DELETE CASCADE`) all entries. Creator or
  /// current group owner only. Returns whether a row was removed.
  Future<Result<bool>> delete({
    required String actorAccountId,
    required String conversationId,
    required String chainId,
  }) async {
    if (!_validIds([actorAccountId, conversationId, chainId])) {
      return _invalid();
    }
    return _database.transaction((tx) async {
      final visible = await _visibleChain(
        tx,
        actorAccountId,
        conversationId,
        chainId,
      );
      if (visible == null) return _missing<bool>();
      final (chain, access) = visible;
      if (chain.creatorId != actorAccountId && access.ownerId != actorAccountId) {
        return _forbidden<bool>();
      }
      await tx.execute('DELETE FROM group_chains WHERE id = ?', [chainId]);
      return const Ok(true);
    });
  }
}

class _GroupAccess {
  const _GroupAccess({
    required this.ownerId,
    required this.historyJoined,
    required this.joinedAt,
  });

  final String ownerId;
  final bool historyJoined;
  final DateTime joinedAt;

  bool sees(DateTime createdAt) => !historyJoined || !createdAt.isBefore(joinedAt);
}
