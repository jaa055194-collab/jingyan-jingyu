// ignore_for_file: prefer_initializing_formals

/// R3/G3b authorized owner-AI history source for the phone-local DSH Host.
///
/// The host stays read-only: `GET /api/v1/ai-profiles/{aiId}/owner-direct-history`
/// supplies complete turns with pairing evidence, revisions and artifact refs.
/// This client reads every page of one stable snapshot, converts it to core
/// source rows and calls `selectOfficialHistoryTurns`; it never creates a
/// session, never executes a tool and never guesses an unauthorized floor.
library;

import 'package:jingyu_core/official_session.dart';
import 'package:jingyu_protocol/jingyu_protocol.dart';

import '../../app/runtime.dart';
import '../../net/host_connection.dart';
import 'official_runtime_mode.dart';

Never _bad(String key) => throw FormatException('invalid_field: $key');

String _text(Object? value, String key, {bool allowEmpty = false}) {
  if (value is! String) _bad(key);
  if (!allowEmpty && value.trim().isEmpty) _bad(key);
  return value;
}

int _int(Object? value, String key, {int min = 0}) {
  if (value is! int || value < min) _bad(key);
  return value;
}

bool _bool(Object? value, String key) {
  if (value is! bool) _bad(key);
  return value;
}

int? _optInt(Object? value, String key, {int min = 0}) {
  if (value == null) return null;
  return _int(value, key, min: min);
}

Map<String, Object?> _map(Object? value, String key) {
  if (value is! Map) _bad(key);
  final out = <String, Object?>{};
  for (final entry in value.entries) {
    if (entry.key is! String) _bad(key);
    out[entry.key as String] = entry.value;
  }
  return out;
}

List<Object?> _list(Object? value, String key) {
  if (value is! List) _bad(key);
  return value;
}

/// The selected authorized history plus identity needed by the seed header.
final class OfficialHistorySourceSnapshot {
  const OfficialHistorySourceSnapshot({
    required this.selection,
    required this.aiDisplayName,
    required this.grantRevision,
  });

  final OfficialHistorySelection selection;
  final String aiDisplayName;
  final int grantRevision;

  String get ownerAccountId => selection.ownerAccountId;
  String get aiProfileId => selection.aiProfileId;
  String get aiAccountId => selection.aiAccountId;
  String get conversationId => selection.conversationId;
}

/// Supplies authorized history for [OfficialSessionPreparer].
abstract interface class OfficialHistorySource {
  Future<OfficialHistorySourceSnapshot?> loadOfficialHistory({
    required String ownerAccountId,
    required String aiProfileId,
    required String aiAccountId,
    String? knownConversationId,
  });
}

/// Used when no runtime/host read is available; preparation must fail closed.
final class UnavailableOfficialHistorySource implements OfficialHistorySource {
  const UnavailableOfficialHistorySource();

  @override
  Future<OfficialHistorySourceSnapshot?> loadOfficialHistory({
    required String ownerAccountId,
    required String aiProfileId,
    required String aiAccountId,
    String? knownConversationId,
  }) async => null;
}

/// Stable local conversation id for one AI profile in local-only mode. It is
/// only a logical key component: no host conversation is created or read.
String officialLocalConversationId(String aiProfileId) =>
    'local-conversation-$aiProfileId';

/// Empty history snapshot for local-only mode: zero turns, zero watermarks
/// and no display name. It never reads the host and carries no host history;
/// the preparer builds an empty seed (empty protected header) from it.
OfficialHistorySourceSnapshot officialEmptyLocalHistorySnapshot({
  required String ownerAccountId,
  required String aiProfileId,
  required String aiAccountId,
  String? conversationId,
}) {
  if (ownerAccountId.trim().isEmpty ||
      aiProfileId.trim().isEmpty ||
      aiAccountId.trim().isEmpty) {
    throw const FormatException('invalid_field: localHistoryIdentity');
  }
  final conversation =
      conversationId == null || conversationId.trim().isEmpty
      ? officialLocalConversationId(aiProfileId)
      : conversationId;
  final selection = OfficialHistorySelection(
    ownerAccountId: ownerAccountId,
    aiProfileId: aiProfileId,
    aiAccountId: aiAccountId,
    conversationId: conversation,
    sourceCutoffSeq: 0,
    sourceRevision: 0,
    turns: const <OfficialHistoryTurn>[],
    skippedIncomplete: 0,
    skippedUnpaired: 0,
    skippedInvisible: 0,
    skippedForeignSpeaker: 0,
    skippedEmpty: 0,
    skippedDuplicates: 0,
  );
  return OfficialHistorySourceSnapshot(
    selection: selection,
    aiDisplayName: '',
    grantRevision: 0,
  );
}

/// Transport seam for `HostOfficialHistorySource`: receives a resolved route
/// and query map and returns one decoded page. Tests inject a fake loader;
/// production uses [HostOfficialHistorySource.fromConnection].
typedef OfficialHistoryPageLoader =
    Future<Map<String, Object?>> Function(String route, Map<String, String> query);

/// Reads the complete authorized direct history through the host's read-only
/// paging endpoint. Pages are newest-first for transport efficiency; the seed
/// is rebuilt in source order and always covers one stable `snapshotSeq`.
final class HostOfficialHistorySource implements OfficialHistorySource {
  /// Host read-only route for complete owner-AI direct history (B1 contract
  /// `GET /api/v1/ai-profiles/{aiId}/owner-direct-history`).
  static const String route = Routes.ownerDirectHistory;

  HostOfficialHistorySource({
    required this.aiProfileId,
    required this.loader,
    this.pageLimit = 100,
  }) {
    if (aiProfileId.trim().isEmpty) {
      throw const FormatException('invalid_field: aiProfileId');
    }
    if (pageLimit < 1 || pageLimit > 100) {
      throw const FormatException('invalid_field: pageLimit');
    }
  }

  factory HostOfficialHistorySource.fromConnection({
    required String aiProfileId,
    required HostConnection connection,
    int pageLimit = 100,
  }) => HostOfficialHistorySource(
    aiProfileId: aiProfileId,
    pageLimit: pageLimit,
    loader: (route, query) => connection.request('GET', route, query: query),
  );

  final String aiProfileId;
  final OfficialHistoryPageLoader loader;
  final int pageLimit;

  String get _route => route.replaceAll(
    '{aiId}',
    Uri.encodeComponent(aiProfileId),
  );

  @override
  Future<OfficialHistorySourceSnapshot?> loadOfficialHistory({
    required String ownerAccountId,
    required String aiProfileId,
    required String aiAccountId,
    String? knownConversationId,
  }) async {
    if (aiProfileId != this.aiProfileId) {
      throw const FormatException('invalid_field: aiProfileId');
    }
    final hostTurns = <_HostTurn>[];
    int? snapshotSeq;
    int? conversationRevision;
    int? firstVisibleSeq;
    String? conversationId;
    String? aiDisplayName;
    String? owner;
    String? aiAccount;
    int? grantRevision;
    int? beforeSeq;
    var pages = 0;
    while (true) {
      final page = await loader(_route, <String, String>{
        if (beforeSeq != null) 'beforeSeq': '$beforeSeq',
        if (snapshotSeq != null) 'cutoffSeq': '$snapshotSeq',
        'limit': '$pageLimit',
      });
      final read = _parsePage(page);
      if (owner != null &&
          (read.ownerAccountId != owner ||
              read.aiProfileId != this.aiProfileId ||
              read.aiAccountId != aiAccount ||
              read.conversationId != conversationId ||
              read.snapshotSeq != snapshotSeq ||
              read.conversationRevision != conversationRevision ||
              read.grantRevision != grantRevision ||
              read.firstVisibleSeq != firstVisibleSeq)) {
        throw const FormatException('history snapshot changed while paging');
      }
      owner = read.ownerAccountId;
      aiAccount = read.aiAccountId;
      conversationId = read.conversationId;
      aiDisplayName = read.aiDisplayName;
      snapshotSeq = read.snapshotSeq;
      conversationRevision = read.conversationRevision;
      grantRevision = read.grantRevision;
      firstVisibleSeq = read.firstVisibleSeq;
      hostTurns.addAll(read.turns);
      pages++;
      if (!read.hasMore) break;
      final next = read.nextBeforeSeq;
      if (next == null || next == beforeSeq || next < 0 || pages > 100) {
        throw const FormatException('history paging did not advance');
      }
      beforeSeq = next;
    }
    if (owner != ownerAccountId || aiAccount != aiAccountId) return null;
    if (knownConversationId != null && knownConversationId != conversationId) {
      return null;
    }
    final rows = <OfficialHistorySourceMessage>[];
    for (final turn in hostTurns) {
      rows.add(
        OfficialHistorySourceMessage(
          messageId: turn.userMessageId,
          seq: turn.userSeq,
          revision: turn.userRevision,
          role: OfficialHistoryRole.user,
          senderId: turn.userSenderId ?? ownerAccountId,
          text: turn.userText,
          atUtcMs: turn.userAtUtcMs,
          artifacts: turn.artifacts
              .where((a) => a.sourceMessageId == turn.userMessageId)
              .map((a) => a.artifact)
              .toList(),
        ),
      );
      rows.add(
        OfficialHistorySourceMessage(
          messageId: turn.assistantMessageId,
          seq: turn.assistantSeq,
          revision: turn.assistantRevision,
          role: OfficialHistoryRole.assistant,
          senderId: turn.assistantSenderId ?? aiAccountId,
          text: turn.assistantText,
          atUtcMs: turn.assistantAtUtcMs,
          replyToMessageId: turn.userMessageId,
          artifacts: turn.artifacts
              .where((a) => a.sourceMessageId == turn.assistantMessageId)
              .map((a) => a.artifact)
              .toList(),
        ),
      );
    }
    final selection = selectOfficialHistoryTurns(
      messages: rows,
      ownerAccountId: ownerAccountId,
      aiProfileId: this.aiProfileId,
      aiAccountId: aiAccountId,
      conversationId: conversationId,
      cutoffSeq: snapshotSeq == 0 ? 0 : snapshotSeq + 1,
      sourceRevision: conversationRevision,
      firstVisibleSeq: firstVisibleSeq,
    );
    return OfficialHistorySourceSnapshot(
      selection: selection,
      aiDisplayName: aiDisplayName,
      grantRevision: grantRevision,
    );
  }
}

final class _HostArtifact {
  const _HostArtifact({required this.sourceMessageId, required this.artifact});
  final String sourceMessageId;
  final OfficialHistoryArtifact artifact;
}

final class _HostTurn {
  const _HostTurn({
    required this.userMessageId,
    required this.assistantMessageId,
    required this.userSeq,
    required this.assistantSeq,
    required this.userRevision,
    required this.assistantRevision,
    required this.userText,
    required this.assistantText,
    this.userAtUtcMs,
    this.assistantAtUtcMs,
    this.userSenderId,
    this.assistantSenderId,
    required this.artifacts,
  });

  final String userMessageId;
  final String assistantMessageId;
  final int userSeq;
  final int assistantSeq;
  final int userRevision;
  final int assistantRevision;
  final String userText;
  final String assistantText;
  final int? userAtUtcMs;
  final int? assistantAtUtcMs;
  final String? userSenderId;
  final String? assistantSenderId;
  final List<_HostArtifact> artifacts;
}

final class _HostPage {
  const _HostPage({
    required this.ownerAccountId,
    required this.aiProfileId,
    required this.aiAccountId,
    required this.aiDisplayName,
    required this.conversationId,
    required this.grantRevision,
    required this.snapshotSeq,
    required this.conversationRevision,
    required this.firstVisibleSeq,
    required this.hasMore,
    required this.nextBeforeSeq,
    required this.turns,
  });

  final String ownerAccountId;
  final String aiProfileId;
  final String aiAccountId;
  final String aiDisplayName;
  final String conversationId;
  final int grantRevision;
  final int snapshotSeq;
  final int conversationRevision;
  final int? firstVisibleSeq;
  final bool hasMore;
  final int? nextBeforeSeq;
  final List<_HostTurn> turns;
}

int? _isoToUtcMs(Object? raw, String key) {
  if (raw == null) return null;
  final text = _text(raw, key).trim();
  // A timestamp without an explicit offset is ambiguous; the seed must keep
  // legacy/unknown time as null rather than guessing the device zone.
  if (!RegExp(r'(Z|[+-]\d{2}:\d{2})$').hasMatch(text)) _bad(key);
  final parsed = DateTime.tryParse(text);
  if (parsed == null) _bad(key);
  return parsed.toUtc().millisecondsSinceEpoch;
}

_HostPage _parsePage(Object? raw) {
  final json = _map(raw, 'page');
  final rawTurns = _list(json['turns'], 'turns');
  final turns = <_HostTurn>[];
  for (final rawTurn in rawTurns) {
    final turn = _map(rawTurn, 'turn');
    final rawArtifacts = turn['artifacts'];
    if (rawArtifacts != null && rawArtifacts is! List) _bad('artifacts');
    final artifacts = <_HostArtifact>[];
    for (final rawArtifact in (rawArtifacts as List?) ?? const <Object?>[]) {
      final artifact = _map(rawArtifact, 'artifact');
      final state = _text(artifact['state'], 'artifact.state');
      if (state != 'available' && state != 'unavailable') {
        _bad('artifact.state');
      }
      final rawMessageId = _text(artifact['messageId'], 'artifact.messageId');
      final role = artifact['role'] == null
          ? null
          : _text(artifact['role'], 'artifact.role');
      if (role != null && role != 'user' && role != 'assistant') {
        _bad('artifact.role');
      }
      final ownerMessageId = _text(turn['userMessageId'], 'turn.userMessageId');
      final replyMessageId = _text(
        turn['assistantMessageId'],
        'turn.assistantMessageId',
      );
      // Artifacts must belong to one of the two messages of this turn; a
      // foreign/unknown owner is rejected rather than silently re-attributed.
      // G4b write-back artifacts are the exception: the host returns them with
      // the canonical AI *file message* ID and `role: 'assistant'` (the file
      // message is a separate AI row of the same turn), so the declared
      // assistant role attributes them to the assistant reply. A contradictory
      // role (e.g. an assistant-owned artifact on the user row) is rejected.
      final String sourceMessageId;
      if (rawMessageId == ownerMessageId) {
        if (role == 'assistant') _bad('artifact.role');
        sourceMessageId = ownerMessageId;
      } else if (rawMessageId == replyMessageId) {
        if (role == 'user') _bad('artifact.role');
        sourceMessageId = replyMessageId;
      } else if (role == 'assistant') {
        sourceMessageId = replyMessageId;
      } else {
        _bad('artifact.messageId');
      }
      artifacts.add(
        _HostArtifact(
          sourceMessageId: sourceMessageId,
          artifact: OfficialHistoryArtifact(
            attachmentId: _text(artifact['attachmentId'], 'artifact.attachmentId'),
            artifactId: artifact['artifactId'] == null
                ? null
                : _text(artifact['artifactId'], 'artifact.artifactId'),
            version: artifact['version'] == null
                ? null
                : _int(artifact['version'], 'artifact.version'),
            name: artifact['fileName'] == null
                ? '附件'
                : _text(artifact['fileName'], 'artifact.fileName'),
            mime: _text(artifact['mime'], 'artifact.mime'),
            accessible: state == 'available',
            refId: artifact['refId'] == null
                ? null
                : _text(artifact['refId'], 'artifact.refId'),
          ),
        ),
      );
    }
    turns.add(
      _HostTurn(
        userMessageId: _text(turn['userMessageId'], 'turn.userMessageId'),
        assistantMessageId: _text(
          turn['assistantMessageId'],
          'turn.assistantMessageId',
        ),
        userSeq: _int(turn['userSeq'], 'turn.userSeq'),
        assistantSeq: _int(turn['assistantSeq'], 'turn.assistantSeq'),
        userRevision: turn['userRevision'] == null
            ? 0
            : _int(turn['userRevision'], 'turn.userRevision'),
        assistantRevision: turn['assistantRevision'] == null
            ? 0
            : _int(turn['assistantRevision'], 'turn.assistantRevision'),
        userText: _text(turn['userText'], 'turn.userText'),
        assistantText: _text(turn['assistantText'], 'turn.assistantText'),
        userAtUtcMs: _isoToUtcMs(turn['userSentAt'], 'turn.userSentAt'),
        assistantAtUtcMs: _isoToUtcMs(
          turn['assistantSentAt'],
          'turn.assistantSentAt',
        ),
        userSenderId: turn['userSenderId'] == null
            ? null
            : _text(turn['userSenderId'], 'turn.userSenderId'),
        assistantSenderId: turn['assistantSenderId'] == null
            ? null
            : _text(turn['assistantSenderId'], 'turn.assistantSenderId'),
        artifacts: List<_HostArtifact>.unmodifiable(artifacts),
      ),
    );
  }
  return _HostPage(
    ownerAccountId: _text(json['ownerAccountId'], 'ownerAccountId'),
    aiProfileId: _text(json['aiProfileId'], 'aiProfileId'),
    aiAccountId: _text(json['aiAccountId'], 'aiAccountId'),
    aiDisplayName: _text(json['aiDisplayName'], 'aiDisplayName'),
    conversationId: _text(json['conversationId'], 'conversationId'),
    grantRevision: _int(json['grantRevision'], 'grantRevision'),
    snapshotSeq: _int(json['snapshotSeq'], 'snapshotSeq'),
    conversationRevision: _int(json['conversationRevision'], 'conversationRevision'),
    firstVisibleSeq: _optInt(json['firstVisibleSeq'], 'firstVisibleSeq'),
    hasMore: _bool(json['hasMore'], 'hasMore'),
    nextBeforeSeq: _optInt(json['nextBeforeSeq'], 'nextBeforeSeq'),
    turns: List<_HostTurn>.unmodifiable(turns),
  );
}

/// Runtime-backed source. Every page rechecks the same authenticated, unlocked
/// online session and owner; a stale/offline read fails closed instead of
/// importing the wrong owner's history.
///
/// R3/G7: when [isLocalOnly] is true the source performs **zero host reads**
/// and returns [officialEmptyLocalHistorySnapshot] (empty selection, cutoff 0,
/// revision 0) with [officialLocalConversationId] when no known conversation
/// id is supplied. The default (`null`/false) keeps the host-bound behaviour
/// unchanged.
final class RuntimeOfficialHistorySource implements OfficialHistorySource {
  RuntimeOfficialHistorySource(
    this._runtime, {
    this.pageLimit = 100,
    bool Function()? isLocalOnly,
  }) : _isLocalOnly = isLocalOnly;

  final ClientRuntime _runtime;
  final int pageLimit;
  final bool Function()? _isLocalOnly;

  @override
  Future<OfficialHistorySourceSnapshot?> loadOfficialHistory({
    required String ownerAccountId,
    required String aiProfileId,
    required String aiAccountId,
    String? knownConversationId,
  }) async {
    if (officialIsLocalOnly(_isLocalOnly)) {
      return officialEmptyLocalHistorySnapshot(
        ownerAccountId: ownerAccountId,
        aiProfileId: aiProfileId,
        aiAccountId: aiAccountId,
        conversationId: knownConversationId,
      );
    }
    final runtime = _runtime;
    final session = runtime.connection;
    if (session == null ||
        runtime.connectedAccountId != ownerAccountId ||
        !runtime.authenticated ||
        runtime.locked ||
        !runtime.online) {
      return null;
    }
    bool current() =>
        identical(runtime.connection, session) &&
        runtime.connectedAccountId == ownerAccountId &&
        runtime.authenticated &&
        !runtime.locked &&
        runtime.online;
    try {
      final source = HostOfficialHistorySource.fromConnection(
        aiProfileId: aiProfileId,
        connection: session,
        pageLimit: pageLimit,
      );
      final snapshot = await source.loadOfficialHistory(
        ownerAccountId: ownerAccountId,
        aiProfileId: aiProfileId,
        aiAccountId: aiAccountId,
        knownConversationId: knownConversationId,
      );
      if (!current()) return null;
      return snapshot;
    } catch (_) {
      return null;
    }
  }
}
