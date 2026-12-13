import 'dart:convert';

import 'package:crypto/crypto.dart';
import 'package:jingyu_core/jingyu_core.dart';

import '../storage/cipher.dart';
import '../storage/database.dart';

typedef PrivateChatClaim = ({
  String owner,
  String device,
  String bearer,
  AiId profile,
});

typedef _Texts = ({String user, String assistant});

typedef _Grant = ({String conversationId, String aiAccountId, int revision});

typedef _Link = ({
  String userMessageId,
  String replyMessageId,
  String requestId,
  int grantRevision,
});

/// 组合根注入的 token HMAC 端口：输入一条 canonical 消息的正文 JSON，输出
/// 与搜索盲索引同构的 token HMAC。直连消息必须在**同一事务**内补写
/// `message_search_tokens`，否则 P1-3 的历史词法通道会漏掉它们。
typedef CanonicalTextHmacs = Future<Result<List<String>>> Function(String text);

/// Owner-private Android transcript sync, sharing one history with ordinary
/// private chat (P1b).
///
/// The client contract is unchanged: `list` returns exactly
/// `{seq, exchangeId, user, assistant}` with a strictly increasing profile-local
/// `seq`, and `push` is idempotent per `exchangeId` and returns that `seq`.
/// Internally every accepted exchange is also written to the canonical
/// `messages` pair + `owner_reply_attempts` + `owner_ai_direct_sources` in the
/// **same transaction**, so history assembly, retrieval, recall, edit and
/// departure all see one truth. Visibility follows the canonical rows: a
/// recalled or edited turn is no longer returned, and pushing the same
/// `exchangeId` again conflicts.
///
/// Authorization is the ordinary private-chat grant: a live device credential
/// plus an enabled `owner_ai_direct_grants` row for exactly this owner and AI
/// profile. Without it the call fails closed with an actionable error instead
/// of silently writing an isolated transcript.
final class AndroidPrivateChat {
  AndroidPrivateChat(
    this._database,
    this._cipher,
    this._clock, {
    CanonicalTextHmacs? textHmacs,
  }) : _textHmacs = textHmacs;

  final Database _database;
  final ColumnCipher _cipher;
  final Clock _clock;
  final CanonicalTextHmacs? _textHmacs;
  bool _warmed = false;

  /// 预热盲索引密钥缓存：端口实现会在事务内被调用，必须保证其中不再触发
  /// 数据库读写（否则与外层事务争用连接）。
  Future<void> _warm() async {
    final port = _textHmacs;
    if (port == null || _warmed) return;
    await port('warm');
    _warmed = true;
  }

  static const maxUserBytes = 4096;
  static const maxAssistantBytes = 8192;
  static const pageSize = 16;
  static const _invalid = Failure(
    FailureCode.invalidArgument,
    'Invalid private transcript input',
  );
  static const _unreadable = Failure(
    FailureCode.internal,
    'Private transcript unavailable',
  );

  /// Actionable, dedicated semantics: the owner has not authorized this AI in
  /// ordinary private chat yet. Deliberately not `invalidArgument`.
  static const _needsConsent = Failure(
    FailureCode.forbidden,
    '请先在私聊中授权该 AI',
  );
  static const _gone = Failure(
    FailureCode.conflict,
    'Private transcript exchange is no longer available',
  );

  Future<Result<Map<String, Object?>>> list(
    PrivateChatClaim claim,
    int after,
  ) async {
    await _warm();
    return _database.transaction((tx) async {
    final failure = await _authorize(tx, claim);
    if (failure != null) return Err(failure);
    final grant = await _resolveGrant(tx, claim);
    if (grant == null) return const Err(_needsConsent);
    if (after < 0) return const Err(_invalid);
    final owner = claim.owner;
    final profile = claim.profile.value;
    final items = <Map<String, Object?>>[];
    var cursor = after;
    var hasMore = false;
    while (items.length < pageSize) {
      final rows = await tx.query(
        '''
SELECT seq,exchange_id,encrypted_payload FROM android_private_chat_exchanges
WHERE owner_id=? AND ai_profile_id=? AND seq>?
ORDER BY seq LIMIT ?''',
        [owner, profile, cursor, pageSize + 1],
      );
      if (rows.isEmpty) break;
      for (final row in rows.take(pageSize)) {
        final seq = row['seq'] as int;
        final id = row['exchange_id'] as String;
        cursor = seq;
        final texts = _open(claim, seq, id, row['encrypted_payload']);
        if (texts == null) return const Err(_unreadable);
        var link = await _linkFor(tx, owner, profile, id);
        if (link == null) {
          // Pre-P1b rows have no canonical counterpart yet. Adopt them once,
          // in this transaction, so history is not hidden from the owner.
          final adopted = await _writeCanonical(
            tx,
            claim,
            grant,
            seq,
            id,
            texts,
          );
          if (adopted != null) return Err(adopted);
          link = await _linkFor(tx, owner, profile, id);
          if (link == null) return const Err(_unreadable);
        }
        if (!await _visible(tx, link)) continue;
        items.add({
          'seq': seq,
          'exchangeId': id,
          'user': texts.user,
          'assistant': texts.assistant,
        });
        if (items.length == pageSize) break;
      }
      if (rows.length > pageSize || items.length == pageSize) {
        hasMore = true;
      } else {
        hasMore = false;
        break;
      }
    }
    return Ok({'items': items, 'hasMore': hasMore});
    });
  }

  Future<Result<int>> push(
    PrivateChatClaim claim, {
    required String exchangeId,
    required String user,
    required String assistant,
  }) async {
    await _warm();
    return _database.transaction((tx) async {
    final failure = await _authorize(tx, claim);
    if (failure != null) return Err(failure);
    final grant = await _resolveGrant(tx, claim);
    if (grant == null) return const Err(_needsConsent);
    try {
      validateId(exchangeId, kind: 'exchange');
    } on FormatException {
      return const Err(_invalid);
    }
    if (!_text(user, maxUserBytes) || !_text(assistant, maxAssistantBytes)) {
      return const Err(_invalid);
    }
    final owner = claim.owner;
    final profile = claim.profile.value;
    final existing = (await tx.query(
      '''
SELECT seq,encrypted_payload FROM android_private_chat_exchanges
WHERE owner_id=? AND ai_profile_id=? AND exchange_id=?''',
      [owner, profile, exchangeId],
    )).singleOrNull;
    if (existing != null) {
      final seq = existing['seq'] as int;
      final texts = _open(
        claim,
        seq,
        exchangeId,
        existing['encrypted_payload'],
      );
      if (texts == null) return const Err(_unreadable);
      if (texts.user != user || texts.assistant != assistant) {
        return err(FailureCode.conflict, 'Private transcript exchange changed');
      }
      var link = await _linkFor(tx, owner, profile, exchangeId);
      if (link == null) {
        final adopted = await _writeCanonical(
          tx,
          claim,
          grant,
          seq,
          exchangeId,
          texts,
        );
        if (adopted != null) return Err(adopted);
        link = await _linkFor(tx, owner, profile, exchangeId);
        if (link == null) return const Err(_unreadable);
      }
      // Visibility follows canonical state: a recalled or edited turn cannot
      // be re-pushed as if it were still live.
      if (!await _visible(tx, link)) return const Err(_gone);
      return Ok(seq);
    }

    // SQLite uses BEGIN IMMEDIATE; allocating and appending cannot race with
    // another writer. The leading columns of the primary key bound this read.
    final head =
        (await tx.query(
              '''
SELECT seq FROM android_private_chat_exchanges
WHERE owner_id=? AND ai_profile_id=? ORDER BY seq DESC LIMIT 1''',
              [owner, profile],
            )).singleOrNull?['seq']
            as int? ??
        0;
    if (head == 0x7fffffffffffffff) return const Err(_unreadable);
    final seq = head + 1;
    final sealed = _cipher.encrypt(
      jsonEncode({'user': user, 'assistant': assistant}),
      aad: _aad(claim, seq, exchangeId),
    );
    await tx.execute(
      '''
INSERT INTO android_private_chat_exchanges
  (owner_id,ai_profile_id,seq,exchange_id,encrypted_payload,created_at)
VALUES(?,?,?,?,?,?)''',
      [
        owner,
        profile,
        seq,
        exchangeId,
        sealed,
        _clock.now().millisecondsSinceEpoch,
      ],
    );
    final canonicalFailure = await _writeCanonical(
      tx,
      claim,
      grant,
      seq,
      exchangeId,
      (user: user, assistant: assistant),
    );
    if (canonicalFailure != null) return Err(canonicalFailure);
    return Ok(seq);
    });
  }

  /// Writes the canonical turn, its search tokens and its link. Runs inside the
  /// caller's transaction: any failure rolls the exchange row back with it, so
  /// there is never a state where one store has the turn and the other does
  /// not. Returns the failure instead of throwing so callers can roll back.
  Future<Failure?> _writeCanonical(
    Tx tx,
    PrivateChatClaim claim,
    _Grant grant,
    int seq,
    String exchangeId,
    _Texts texts,
  ) async {
    final userMessageId = _hashId('user', claim, exchangeId);
    final replyMessageId = _hashId('reply', claim, exchangeId);
    final requestId = _hashId('request', claim, exchangeId);
    final sentAt = _clock.now().toUtc().toIso8601String();
    await tx.execute(
      'INSERT INTO message_heads(conversation_id,seq) VALUES(?,0) '
      'ON CONFLICT(conversation_id) DO NOTHING',
      [grant.conversationId],
    );
    final head =
        (await tx.query(
          'SELECT seq FROM message_heads WHERE conversation_id=?',
          [grant.conversationId],
        )).single['seq']! as int;
    final userSeq = head + 1;
    final replySeq = head + 2;
    await tx.execute(
      'INSERT INTO messages(message_id,conversation_id,seq,sender_id,'
      'client_msg_id,kind,body,sent_at) VALUES(?,?,?,?,?,?,?,?)',
      [
        userMessageId,
        grant.conversationId,
        userSeq,
        claim.owner,
        exchangeId,
        'text',
        _cipher.encrypt(
          jsonEncode({'text': texts.user}),
          aad: 'messages:body:$userMessageId',
        ),
        sentAt,
      ],
    );
    await tx.execute(
      'INSERT INTO messages(message_id,conversation_id,seq,sender_id,'
      'client_msg_id,kind,body,sent_at) VALUES(?,?,?,?,?,?,?,?)',
      [
        replyMessageId,
        grant.conversationId,
        replySeq,
        grant.aiAccountId,
        requestId,
        'text',
        _cipher.encrypt(
          jsonEncode({'text': texts.assistant}),
          aad: 'messages:body:$replyMessageId',
        ),
        sentAt,
      ],
    );
    await tx.execute(
      'UPDATE message_heads SET seq=? WHERE conversation_id=?',
      [replySeq, grant.conversationId],
    );
    await tx.execute(
      'INSERT INTO owner_ai_direct_sources(source_message_id,owner_account_id,'
      'ai_profile_id,ai_account_id,conversation_id,grant_revision) '
      'VALUES(?,?,?,?,?,?)',
      [
        userMessageId,
        claim.owner,
        claim.profile.value,
        grant.aiAccountId,
        grant.conversationId,
        grant.revision,
      ],
    );
    await tx.execute(
      'INSERT INTO owner_reply_attempts(source_message_id,ai_profile_id,'
      'owner_account_id,ai_account_id,conversation_id,grant_revision,'
      'request_id,status,reply_id) VALUES(?,?,?,?,?,?,?,?,?)',
      [
        userMessageId,
        claim.profile.value,
        claim.owner,
        grant.aiAccountId,
        grant.conversationId,
        grant.revision,
        requestId,
        'completed',
        replyMessageId,
      ],
    );
    // 同一事务内补写搜索 token：与 canonical 文本消息走同一张
    // `message_search_tokens`（同构分词 + HMAC、先删后插幂等），直连消息因此
    // 可被 P1-3 的历史词法通道命中；失败整体回滚，绝不留下半写状态。
    final hmacPort = _textHmacs;
    if (hmacPort != null) {
      final hmacs = await hmacPort(jsonEncode({'text': texts.user}));
      if (hmacs.isErr) return hmacs.failureOrNull;
      await tx.execute(
        'DELETE FROM message_search_tokens WHERE message_id=?',
        [userMessageId],
      );
      for (final hmac in hmacs.value) {
        await tx.execute(
          'INSERT OR IGNORE INTO message_search_tokens(message_id,'
          'conversation_id,token_hmac) VALUES(?,?,?)',
          [userMessageId, grant.conversationId, hmac],
        );
      }
    }
    await tx.execute(
      'INSERT INTO android_private_chat_canonical_links(owner_id,ai_profile_id,'
      'seq,exchange_id,user_message_id,reply_message_id,request_id,'
      'grant_revision,created_at) VALUES(?,?,?,?,?,?,?,?,?)',
      [
        claim.owner,
        claim.profile.value,
        seq,
        exchangeId,
        userMessageId,
        replyMessageId,
        requestId,
        grant.revision,
        _clock.now().millisecondsSinceEpoch,
      ],
    );
    return null;
  }

  Future<_Link?> _linkFor(
    Tx tx,
    String owner,
    String profile,
    String exchangeId,
  ) async {
    final row = (await tx.query(
      'SELECT user_message_id,reply_message_id,request_id,grant_revision '
      'FROM android_private_chat_canonical_links '
      'WHERE owner_id=? AND ai_profile_id=? AND exchange_id=?',
      [owner, profile, exchangeId],
    )).singleOrNull;
    if (row == null) return null;
    return (
      userMessageId: row['user_message_id']! as String,
      replyMessageId: row['reply_message_id']! as String,
      requestId: row['request_id']! as String,
      grantRevision: row['grant_revision']! as int,
    );
  }

  /// Canonical visibility: both messages must still exist, un-recalled and
  /// un-edited. Anything else means the turn is no longer part of the history.
  Future<bool> _visible(Tx tx, _Link link) async {
    final rows = await tx.query(
      'SELECT m.message_id, m.recalled_at, '
      '(SELECT COUNT(*) FROM message_edits e WHERE e.message_id=m.message_id) '
      'AS edits FROM messages m WHERE m.message_id IN (?,?)',
      [link.userMessageId, link.replyMessageId],
    );
    if (rows.length != 2) return false;
    for (final row in rows) {
      if (row['recalled_at'] != null) return false;
      if ((row['edits']! as int) > 0) return false;
    }
    return true;
  }

  Future<Failure?> _authorize(Tx tx, PrivateChatClaim claim) async {
    // Pipeline authentication is a snapshot. Recheck the digest, owner, device
    // and expiry together. Match the SQLite accounts store's requirement of a
    // refresh row, not refresh expiry. Do not enter another service/transaction.
    final live =
        claim.bearer.length == 22 &&
        (await tx.query(
          '''
SELECT 1 FROM device d
JOIN refresh_token r ON r.device_id=d.id
JOIN account h ON h.id=d.account_id AND h.kind='human' AND h.disabled=0
WHERE d.id=? AND d.account_id=? AND d.access_hash=? AND d.access_expires>?''',
          [
            claim.device,
            claim.owner,
            sha256.convert(utf8.encode(claim.bearer)).toString(),
            _clock.now().millisecondsSinceEpoch,
          ],
        )).isNotEmpty;
    if (!live) {
      return const Failure(FailureCode.unauthenticated, 'Invalid credentials');
    }
    final canonical = await tx.query(
      '''
SELECT 1 FROM ai_profile p
JOIN account a ON a.id=p.account_id AND a.kind='ai' AND a.disabled=0
JOIN ai_operator o ON o.ai_id=a.id
WHERE p.id=? AND o.operator_id=?''',
      [claim.profile.value, claim.owner],
    );
    return canonical.isNotEmpty
        ? null
        : const Failure(FailureCode.notFound, 'Private transcript not found');
  }

  /// The ordinary private-chat grant, re-checked in this transaction: enabled
  /// tag, the canonical direct pair, a live AI account/operator and the owner's
  /// own human account, and no block in either direction. Fail-closed.
  Future<_Grant?> _resolveGrant(Tx tx, PrivateChatClaim claim) async {
    final installed = (await tx.query(
      "SELECT 1 FROM sqlite_master WHERE type='table' "
      "AND name='owner_ai_direct_grants'",
    )).isNotEmpty;
    if (!installed) return null;
    final rows = await tx.query(
      '''
SELECT g.conversation_id, g.ai_account_id, g.revision
FROM owner_ai_direct_grants g
JOIN direct_conversations d ON d.id=g.conversation_id
 AND ((d.account_low=g.owner_account_id AND d.account_high=g.ai_account_id)
   OR (d.account_high=g.owner_account_id AND d.account_low=g.ai_account_id))
JOIN ai_profile p ON p.id=g.ai_profile_id AND p.account_id=g.ai_account_id
JOIN account ai ON ai.id=p.account_id AND ai.kind='ai' AND ai.disabled=0
JOIN ai_operator o ON o.ai_id=ai.id AND o.operator_id=g.owner_account_id
JOIN account h ON h.id=o.operator_id AND h.kind='human' AND h.disabled=0
WHERE g.owner_account_id=? AND g.ai_profile_id=? AND g.enabled=1''',
      [claim.owner, claim.profile.value],
    );
    if (rows.length != 1) return null;
    final row = rows.single;
    final aiAccountId = row['ai_account_id']! as String;
    final blocked = (await tx.query(
      'SELECT 1 FROM account_blocks WHERE (blocker=? AND target=?) '
      'OR (blocker=? AND target=?)',
      [claim.owner, aiAccountId, aiAccountId, claim.owner],
    )).isNotEmpty;
    if (blocked) return null;
    return (
      conversationId: row['conversation_id']! as String,
      aiAccountId: aiAccountId,
      revision: row['revision']! as int,
    );
  }

  static String _hashId(
    String purpose,
    PrivateChatClaim claim,
    String exchangeId,
  ) => sha256
      .convert(
        utf8.encode(
          '$purpose:${claim.owner}:${claim.profile.value}:$exchangeId',
        ),
      )
      .toString();

  static String _aad(PrivateChatClaim claim, int seq, String id) =>
      'android_private_chat_exchanges:encrypted_payload:'
      '${claim.owner}:${claim.profile.value}:$seq:$id';

  _Texts? _open(PrivateChatClaim claim, int seq, String id, Object? sealed) {
    if (sealed is! String) return null;
    final plain = _cipher
        .decrypt(sealed, aad: _aad(claim, seq, id))
        .valueOrNull;
    if (plain == null) return null;
    try {
      final value = jsonDecode(plain);
      if (value is! Map<String, Object?> || value.length != 2) return null;
      final user = value['user'], assistant = value['assistant'];
      if (user is! String ||
          assistant is! String ||
          !_text(user, maxUserBytes) ||
          !_text(assistant, maxAssistantBytes)) {
        return null;
      }
      return (user: user, assistant: assistant);
    } on FormatException {
      // A parser exception may contain its input. Never forward it to a sink.
      return null;
    }
  }
}

bool _text(String text, int maxBytes) =>
    text.length <= maxBytes &&
    text.trim().isNotEmpty &&
    // UTF-8 encoding would otherwise replace unpaired UTF-16 surrogates.
    !text.runes.any((rune) => rune >= 0xd800 && rune <= 0xdfff) &&
    utf8.encode(text).length <= maxBytes;
