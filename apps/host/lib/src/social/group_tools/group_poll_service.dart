import 'dart:convert';
import 'dart:math';

import 'package:jingyu_core/jingyu_core.dart';

import '../../storage/cipher.dart';
import '../../storage/database.dart';

/// One group poll. Content (`question`, `options`) is only held decrypted in
/// memory; both columns are AES-GCM sealed at rest with poll-scoped AADs.
class GroupPoll {
  const GroupPoll({
    required this.id,
    required this.conversationId,
    required this.creatorId,
    required this.question,
    required this.options,
    required this.multiSelect,
    required this.anonymous,
    required this.closesAt,
    required this.closedAt,
    required this.createdAt,
  });

  final String id;
  final String conversationId;
  final String creatorId;
  final String question;
  final List<String> options;
  final bool multiSelect;
  final bool anonymous;
  final DateTime? closesAt;
  final DateTime? closedAt;
  final DateTime createdAt;

  /// A poll is closed after an explicit close or once the deadline is reached.
  /// Late reads still return the authoritative counts.
  bool isClosedAt(DateTime now) =>
      closedAt != null || (closesAt != null && !now.isBefore(closesAt!));
}

/// One member's vote. `choice` is a strictly ascending list of option indexes.
class GroupPollVote {
  const GroupPollVote({
    required this.voterId,
    required this.choice,
    required this.at,
  });

  final String voterId;
  final List<int> choice;

  /// Last update time (the vote is replaced in place, so this is the moment of
  /// the current choice).
  final DateTime at;
}

/// A poll plus every currently recorded vote for it.
class GroupPollView {
  const GroupPollView({
    required this.poll,
    required this.votes,
    required this.myChoice,
  });

  final GroupPoll poll;
  final List<GroupPollVote> votes;
  final List<int> myChoice;

  int get totalVotes => votes.length;

  /// Host-computed counts per option; clients never compute authority locally.
  List<int> get counts {
    final result = List<int>.filled(poll.options.length, 0);
    for (final vote in votes) {
      for (final index in vote.choice) {
        if (index >= 0 && index < result.length) result[index]++;
      }
    }
    return result;
  }
}

/// A successful poll mutation with an idempotency flag: repeated no-op requests
/// (repeat close, revoke with no vote) return `changed == false` and are not
/// audited again.
class GroupPollChange {
  const GroupPollChange(this.view, {required this.changed});

  final GroupPollView view;
  final bool changed;
}

/// Group polls (FR-24) scoped to one `social_conversations` row.
///
/// Every membership/history check, poll lookup, vote insert/replace and count
/// read runs inside one SQLite transaction; the actor must always be the live
/// authenticated principal supplied by the route layer.
///
/// Encryption: question/options/votes are sealed with
/// `groupPoll:question:<pollId>`, `groupPoll:options:<pollId>` and
/// `groupPoll:vote:<pollId>:<voterId>`. Audit never contains poll content; the
/// route layer records ids/enums only.
class GroupPollService {
  GroupPollService({
    required Database database,
    required ColumnCipher cipher,
    required Clock clock,
    String Function()? newId,
  }) : _database = database,
       _cipher = cipher,
       _clock = clock,
       _newId = newId ?? _randomId;

  /// Longest question (after trim).
  static const int maxQuestionLength = 200;

  /// Allowed option count (after trim).
  static const int minOptions = 2;
  static const int maxOptions = 10;

  /// Longest option (after trim).
  static const int maxOptionLength = 100;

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
      err(FailureCode.invalidArgument, 'Invalid group poll input');
  Result<T> _missing<T>() => err(FailureCode.notFound, 'Not found');
  Result<T> _conflict<T>() => err(FailureCode.conflict, 'Poll is closed');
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
      // Tampered/foreign ciphertext must never produce partial data.
      throw StateError('Unreadable sealed group poll column');
    }
    return plain;
  }

  DateTime? _instant(Object? value) =>
      value == null ? null : DateTime.parse(value as String).toUtc();

  GroupPoll _decodePoll(Map<String, Object?> row) {
    final id = row['id'] as String;
    final decoded = jsonDecode(
      _unseal(row['options'] as String, 'groupPoll:options:$id'),
    );
    if (decoded is! List) {
      throw StateError('Corrupt sealed group poll options');
    }
    final options = <String>[for (final option in decoded) option as String];
    return GroupPoll(
      id: id,
      conversationId: row['conversation_id'] as String,
      creatorId: row['creator_id'] as String,
      question: _unseal(row['question'] as String, 'groupPoll:question:$id'),
      options: List<String>.unmodifiable(options),
      multiSelect: row['multi_select'] == 1,
      anonymous: row['anonymous'] == 1,
      closesAt: _instant(row['closes_at']),
      closedAt: _instant(row['closed_at']),
      createdAt: _instant(row['created_at'])!,
    );
  }

  GroupPollVote _decodeVote(Map<String, Object?> row) {
    final pollId = row['poll_id'] as String;
    final voterId = row['voter_id'] as String;
    final decoded = jsonDecode(
      _unseal(row['choice'] as String, 'groupPoll:vote:$pollId:$voterId'),
    );
    if (decoded is! List) {
      throw StateError('Corrupt sealed group poll vote');
    }
    final choice = <int>[for (final index in decoded) index as int];
    return GroupPollVote(
      voterId: voterId,
      choice: List<int>.unmodifiable(choice),
      at: _instant(row['updated_at'])!,
    );
  }

  Future<GroupPoll?> _poll(Tx tx, String pollId) async {
    final rows = await tx.query('SELECT * FROM group_polls WHERE id = ?', [
      pollId,
    ]);
    return rows.isEmpty ? null : _decodePoll(rows.single);
  }

  Future<Map<String, List<GroupPollVote>>> _votesFor(
    Tx tx,
    List<String> pollIds,
  ) async {
    if (pollIds.isEmpty) return const {};
    final placeholders = List<String>.filled(pollIds.length, '?').join(', ');
    final rows = await tx.query(
      '''SELECT poll_id, voter_id, choice, updated_at FROM group_poll_votes
      WHERE poll_id IN ($placeholders)
      ORDER BY updated_at, voter_id''',
      pollIds,
    );
    final grouped = <String, List<GroupPollVote>>{};
    for (final row in rows) {
      final pollId = row['poll_id'] as String;
      (grouped[pollId] ??= <GroupPollVote>[]).add(_decodeVote(row));
    }
    return grouped;
  }

  GroupPollView _view(
    GroupPoll poll,
    List<GroupPollVote> votes,
    String actorId,
  ) {
    var mine = const <int>[];
    for (final vote in votes) {
      if (vote.voterId == actorId) {
        mine = vote.choice;
        break;
      }
    }
    return GroupPollView(
      poll: poll,
      votes: List<GroupPollVote>.unmodifiable(votes),
      myChoice: mine,
    );
  }

  bool _validChoice(GroupPoll poll, List<int> choice) {
    if (choice.isEmpty) return false;
    if (!poll.multiSelect && choice.length != 1) return false;
    if (choice.length > poll.options.length) return false;
    var previous = -1;
    for (final index in choice) {
      if (index < 0 || index >= poll.options.length || index <= previous) {
        return false;
      }
      previous = index;
    }
    return true;
  }

  /// Current membership + history boundary. A non-member, unknown group, or a
  /// direct-conversation id collision yields null (uniform 404).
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

  Future<(GroupPoll, _GroupAccess)?> _visiblePoll(
    Tx tx,
    String actorId,
    String conversationId,
    String pollId,
  ) async {
    final access = await _access(tx, actorId, conversationId);
    if (access == null) return null;
    final poll = await _poll(tx, pollId);
    if (poll == null ||
        poll.conversationId != conversationId ||
        !access.sees(poll.createdAt)) {
      return null;
    }
    return (poll, access);
  }

  /// Creates a poll. Every current member may create one.
  Future<Result<GroupPollView>> create({
    required String actorAccountId,
    required String conversationId,
    required String question,
    required List<String> options,
    required bool multiSelect,
    required bool anonymous,
    DateTime? closesAt,
  }) async {
    if (!_validIds([actorAccountId, conversationId])) return _invalid();
    final trimmedQuestion = question.trim();
    if (trimmedQuestion.isEmpty ||
        trimmedQuestion.length > maxQuestionLength) {
      return _invalid();
    }
    if (options.length < minOptions || options.length > maxOptions) {
      return _invalid();
    }
    final trimmedOptions = <String>[];
    for (final option in options) {
      final trimmed = option.trim();
      if (trimmed.isEmpty || trimmed.length > maxOptionLength) {
        return _invalid();
      }
      if (trimmedOptions.contains(trimmed)) return _invalid();
      trimmedOptions.add(trimmed);
    }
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
      if (access == null) return _missing<GroupPollView>();
      final id = validateId(_newId(), kind: 'groupPoll');
      final poll = GroupPoll(
        id: id,
        conversationId: conversationId,
        creatorId: actorAccountId,
        question: trimmedQuestion,
        options: List<String>.unmodifiable(trimmedOptions),
        multiSelect: multiSelect,
        anonymous: anonymous,
        closesAt: deadline,
        closedAt: null,
        createdAt: now,
      );
      await tx.execute(
        '''INSERT INTO group_polls
        (id, conversation_id, creator_id, question, options, multi_select,
         anonymous, closes_at, closed_at, created_at)
        VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?)''',
        [
          id,
          conversationId,
          actorAccountId,
          _cipher.encrypt(trimmedQuestion, aad: 'groupPoll:question:$id'),
          _cipher.encrypt(
            jsonEncode(trimmedOptions),
            aad: 'groupPoll:options:$id',
          ),
          multiSelect ? 1 : 0,
          anonymous ? 1 : 0,
          deadline == null ? null : _stamp(deadline),
          null,
          _stamp(now),
        ],
      );
      return Ok(_view(poll, const <GroupPollVote>[], actorAccountId));
    });
  }

  /// Newest first, bounded by [limit] (1–50). `history_visibility='joined'`
  /// hides polls created before the caller joined.
  Future<Result<List<GroupPollView>>> list({
    required String actorAccountId,
    required String conversationId,
    required int limit,
  }) async {
    if (!_validIds([actorAccountId, conversationId])) return _invalid();
    return _database.transaction((tx) async {
      final access = await _access(tx, actorAccountId, conversationId);
      if (access == null) return _missing<List<GroupPollView>>();
      final boundary = access.historyJoined
          ? access.joinedAt.toIso8601String()
          : null;
      final rows = await tx.query(
        '''SELECT * FROM group_polls WHERE conversation_id = ?
        ${boundary == null ? '' : 'AND created_at >= ?'}
        ORDER BY created_at DESC, id LIMIT ?''',
        [conversationId, ?boundary, limit],
      );
      final polls = [for (final row in rows) _decodePoll(row)];
      final votes = await _votesFor(tx, [for (final poll in polls) poll.id]);
      return Ok([
        for (final poll in polls)
          _view(poll, votes[poll.id] ?? const <GroupPollVote>[], actorAccountId),
      ]);
    });
  }

  /// Reads one poll with every vote (counts) and the caller's own choice.
  Future<Result<GroupPollView>> detail({
    required String actorAccountId,
    required String conversationId,
    required String pollId,
  }) async {
    if (!_validIds([actorAccountId, conversationId, pollId])) {
      return _invalid();
    }
    return _database.transaction((tx) async {
      final visible = await _visiblePoll(
        tx,
        actorAccountId,
        conversationId,
        pollId,
      );
      if (visible == null) return _missing<GroupPollView>();
      final votes = await _votesFor(tx, [pollId]);
      return Ok(
        _view(
          visible.$1,
          votes[pollId] ?? const <GroupPollVote>[],
          actorAccountId,
        ),
      );
    });
  }

  /// Records or replaces the caller's single vote (one vote per member).
  Future<Result<GroupPollChange>> vote({
    required String actorAccountId,
    required String conversationId,
    required String pollId,
    required List<int> choice,
  }) async {
    if (!_validIds([actorAccountId, conversationId, pollId])) {
      return _invalid();
    }
    return _database.transaction((tx) async {
      final visible = await _visiblePoll(
        tx,
        actorAccountId,
        conversationId,
        pollId,
      );
      if (visible == null) return _missing<GroupPollChange>();
      final poll = visible.$1;
      final now = _now();
      if (poll.isClosedAt(now)) return _conflict<GroupPollChange>();
      if (!_validChoice(poll, choice)) return _invalid<GroupPollChange>();
      final sealed = _cipher.encrypt(
        jsonEncode(choice),
        aad: 'groupPoll:vote:$pollId:$actorAccountId',
      );
      final existing = await tx.query(
        'SELECT created_at FROM group_poll_votes WHERE poll_id = ? AND voter_id = ?',
        [pollId, actorAccountId],
      );
      if (existing.isEmpty) {
        await tx.execute(
          '''INSERT INTO group_poll_votes
          (poll_id, voter_id, choice, created_at, updated_at)
          VALUES (?, ?, ?, ?, ?)''',
          [pollId, actorAccountId, sealed, _stamp(now), _stamp(now)],
        );
      } else {
        await tx.execute(
          '''UPDATE group_poll_votes SET choice = ?, updated_at = ?
          WHERE poll_id = ? AND voter_id = ?''',
          [sealed, _stamp(now), pollId, actorAccountId],
        );
      }
      final votes = await _votesFor(tx, [pollId]);
      return Ok(
        GroupPollChange(
          _view(
            poll,
            votes[pollId] ?? const <GroupPollVote>[],
            actorAccountId,
          ),
          changed: true,
        ),
      );
    });
  }

  /// Revokes the caller's vote. Idempotent: no vote returns current results.
  Future<Result<GroupPollChange>> unvote({
    required String actorAccountId,
    required String conversationId,
    required String pollId,
  }) async {
    if (!_validIds([actorAccountId, conversationId, pollId])) {
      return _invalid();
    }
    return _database.transaction((tx) async {
      final visible = await _visiblePoll(
        tx,
        actorAccountId,
        conversationId,
        pollId,
      );
      if (visible == null) return _missing<GroupPollChange>();
      final poll = visible.$1;
      if (poll.isClosedAt(_now())) return _conflict<GroupPollChange>();
      final removed = await tx.execute(
        'DELETE FROM group_poll_votes WHERE poll_id = ? AND voter_id = ?',
        [pollId, actorAccountId],
      );
      final votes = await _votesFor(tx, [pollId]);
      return Ok(
        GroupPollChange(
          _view(
            poll,
            votes[pollId] ?? const <GroupPollVote>[],
            actorAccountId,
          ),
          changed: removed > 0,
        ),
      );
    });
  }

  /// Closes a poll. Creator or current group owner only; repeated close is an
  /// idempotent success without a write.
  Future<Result<GroupPollChange>> close({
    required String actorAccountId,
    required String conversationId,
    required String pollId,
  }) async {
    if (!_validIds([actorAccountId, conversationId, pollId])) {
      return _invalid();
    }
    return _database.transaction((tx) async {
      final visible = await _visiblePoll(
        tx,
        actorAccountId,
        conversationId,
        pollId,
      );
      if (visible == null) return _missing<GroupPollChange>();
      final (poll, access) = visible;
      final votes = await _votesFor(tx, [pollId]);
      final recorded = votes[pollId] ?? const <GroupPollVote>[];
      if (poll.closedAt != null) {
        return Ok(
          GroupPollChange(
            _view(poll, recorded, actorAccountId),
            changed: false,
          ),
        );
      }
      if (poll.creatorId != actorAccountId &&
          access.ownerId != actorAccountId) {
        return _forbidden<GroupPollChange>();
      }
      if (poll.isClosedAt(_now())) {
        return Ok(
          GroupPollChange(
            _view(poll, recorded, actorAccountId),
            changed: false,
          ),
        );
      }
      final now = _now();
      await tx.execute(
        'UPDATE group_polls SET closed_at = ? WHERE id = ?',
        [_stamp(now), pollId],
      );
      final closed = GroupPoll(
        id: poll.id,
        conversationId: poll.conversationId,
        creatorId: poll.creatorId,
        question: poll.question,
        options: poll.options,
        multiSelect: poll.multiSelect,
        anonymous: poll.anonymous,
        closesAt: poll.closesAt,
        closedAt: now,
        createdAt: poll.createdAt,
      );
      return Ok(
        GroupPollChange(
          _view(closed, recorded, actorAccountId),
          changed: true,
        ),
      );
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

  /// `history_visibility='joined'` hides content created before joining.
  bool sees(DateTime createdAt) => !historyJoined || !createdAt.isBefore(joinedAt);
}
