import 'dart:async';
import 'dart:io';

import 'package:jingyu_core/jingyu_core.dart';
import 'package:jingyu_protocol/jingyu_protocol.dart';

import 'host_connection.dart';
import 'wire_shape.dart';

/// FR-47 client projection of the three-layer meme library.
///
/// The client never derives ownership: `canEdit` comes from the host, general
/// entries are always read-only, and an AI proposal only becomes a meme after
/// the owner explicitly approves it through [MemeLibraryApi.decideProposal].
enum MemeLayer { general, circle, personal }

enum MemeSource { builtin, user, aiApproved }

enum MemeProposalStatus { pending, approved, rejected }

enum MemeProposalDecision { approve, reject }

/// One host-authorized meme entry.
final class MemeItem {
  const MemeItem({
    required this.id,
    required this.layer,
    required this.reply,
    required this.regexTriggers,
    required this.keywords,
    required this.occasion,
    required this.relationship,
    required this.expiresAt,
    required this.source,
    required this.canEdit,
    required this.ownerId,
    required this.createdAt,
  });

  final String id;
  final MemeLayer layer;
  final String reply;
  final List<String> regexTriggers;
  final List<String> keywords;
  final String? occasion;
  final String? relationship;
  final DateTime? expiresAt;
  final MemeSource source;
  final bool canEdit;
  final String? ownerId;
  final DateTime? createdAt;

  static const Set<String> _fields = {
    'id',
    'layer',
    'reply',
    'regexTriggers',
    'keywords',
    'occasion',
    'relationship',
    'expiresAt',
    'source',
    'canEdit',
    'ownerId',
    'createdAt',
  };

  factory MemeItem.fromJson(Object? value) {
    if (value is! Map) {
      throw const FormatException('梗库响应无效');
    }
    WireShape.requireFields(value, _fields);
    final rawId = value['id'];
    final rawLayer = value['layer'];
    final rawReply = value['reply'];
    final rawTriggers = value['regexTriggers'];
    final rawKeywords = value['keywords'];
    final rawOccasion = value['occasion'];
    final rawRelationship = value['relationship'];
    final rawExpiresAt = value['expiresAt'];
    final rawSource = value['source'];
    final rawCanEdit = value['canEdit'];
    final rawOwnerId = value['ownerId'];
    final rawCreatedAt = value['createdAt'];
    if (rawId is! String ||
        rawLayer is! String ||
        rawReply is! String ||
        rawSource is! String ||
        rawCanEdit is! bool) {
      throw const FormatException('梗库响应无效');
    }
    try {
      validateId(rawId, kind: 'meme');
      if (rawOwnerId != null) {
        if (rawOwnerId is! String) throw const FormatException();
        validateId(rawOwnerId, kind: 'owner');
      }
    } on FormatException {
      throw const FormatException('梗库标识无效');
    }
    final layer = switch (rawLayer) {
      'general' => MemeLayer.general,
      'circle' => MemeLayer.circle,
      'personal' => MemeLayer.personal,
      _ => throw const FormatException('梗库层无效'),
    };
    final source = switch (rawSource) {
      'builtin' => MemeSource.builtin,
      'user' => MemeSource.user,
      'ai_approved' => MemeSource.aiApproved,
      _ => throw const FormatException('梗库来源无效'),
    };
    final reply = rawReply.trim();
    if (reply.isEmpty || reply.runes.length > 120) {
      throw const FormatException('梗库回复无效');
    }
    final triggers = _stringList(rawTriggers, '触发模式');
    final keywords = _stringList(rawKeywords, '触发词');
    if (triggers.length > 20 || keywords.length > 20) {
      throw const FormatException('梗库触发过多');
    }
    if (rawOccasion != null &&
        rawOccasion != 'group' &&
        rawOccasion != 'private') {
      throw const FormatException('梗库场合无效');
    }
    if (rawRelationship != null) {
      if (rawRelationship is! String) {
        throw const FormatException('梗库关系无效');
      }
      try {
        validateId(rawRelationship, kind: 'relationship');
      } on FormatException {
        throw const FormatException('梗库关系无效');
      }
    }
    final expiresAt = _utcOrNull(rawExpiresAt);
    final createdAt = _utcOrNull(rawCreatedAt);
    return MemeItem(
      id: rawId,
      layer: layer,
      reply: reply,
      regexTriggers: triggers,
      keywords: keywords,
      occasion: rawOccasion as String?,
      relationship: rawRelationship as String?,
      expiresAt: expiresAt,
      source: source,
      canEdit: rawCanEdit,
      ownerId: rawOwnerId as String?,
      createdAt: createdAt,
    );
  }
}

/// One pending or resolved AI meme proposal.
final class MemeProposal {
  const MemeProposal({
    required this.id,
    required this.status,
    required this.reply,
    required this.regexTriggers,
    required this.keywords,
    required this.occasion,
    required this.relationship,
    required this.expiresAt,
    required this.reason,
    required this.createdAt,
    required this.decidedAt,
  });

  final String id;
  final MemeProposalStatus status;
  final String reply;
  final List<String> regexTriggers;
  final List<String> keywords;
  final String? occasion;
  final String? relationship;
  final DateTime? expiresAt;
  final String? reason;
  final DateTime createdAt;
  final DateTime? decidedAt;

  factory MemeProposal.fromJson(Object? value) {
    if (value is! Map) throw const FormatException('梗提议响应无效');
    WireShape.requireFields(value, const {
      'id',
      'status',
      'reply',
      'regexTriggers',
      'keywords',
      'occasion',
      'relationship',
      'expiresAt',
      'reason',
      'createdAt',
      'decidedAt',
    });
    final id = value['id'];
    final rawStatus = value['status'];
    final rawReply = value['reply'];
    final rawReason = value['reason'];
    final rawCreatedAt = value['createdAt'];
    final rawDecidedAt = value['decidedAt'];
    if (id is! String ||
        rawStatus is! String ||
        rawReply is! String ||
        rawCreatedAt is! String ||
        (rawReason != null && rawReason is! String)) {
      throw const FormatException('梗提议响应无效');
    }
    try {
      validateId(id, kind: 'proposal');
    } on FormatException {
      throw const FormatException('梗提议标识无效');
    }
    final status = switch (rawStatus) {
      'pending' => MemeProposalStatus.pending,
      'approved' => MemeProposalStatus.approved,
      'rejected' => MemeProposalStatus.rejected,
      _ => throw const FormatException('梗提议状态无效'),
    };
    final reply = rawReply.trim();
    if (reply.isEmpty || reply.runes.length > 120) {
      throw const FormatException('梗提议回复无效');
    }
    final occasion = value['occasion'];
    if (occasion != null && occasion != 'group' && occasion != 'private') {
      throw const FormatException('梗提议场合无效');
    }
    final relationship = value['relationship'];
    if (relationship != null) {
      if (relationship is! String) {
        throw const FormatException('梗提议关系无效');
      }
      try {
        validateId(relationship, kind: 'relationship');
      } on FormatException {
        throw const FormatException('梗提议关系无效');
      }
    }
    final createdAt = _requiredUtc(rawCreatedAt);
    final decidedAt = _utcOrNull(rawDecidedAt);
    if (status == MemeProposalStatus.pending && decidedAt != null ||
        status != MemeProposalStatus.pending && decidedAt == null) {
      throw const FormatException('梗提议决定时间无效');
    }
    return MemeProposal(
      id: id,
      status: status,
      reply: reply,
      regexTriggers: _stringList(value['regexTriggers'], '触发模式'),
      keywords: _stringList(value['keywords'], '触发词'),
      occasion: occasion as String?,
      relationship: relationship as String?,
      expiresAt: _utcOrNull(value['expiresAt']),
      reason: rawReason as String?,
      createdAt: createdAt,
      decidedAt: decidedAt,
    );
  }
}

/// Owner-visible result of one inbox decision.
final class MemeDecisionResult {
  const MemeDecisionResult({required this.proposal, this.meme});

  final MemeProposal proposal;
  final MemeItem? meme;
}

/// A user-defined draft. Layer `general` is not constructible into a request.
final class MemeDraft {
  const MemeDraft({
    required this.layer,
    required this.reply,
    this.regexTriggers = const <String>[],
    this.keywords = const <String>[],
    this.occasion,
    this.relationship,
    this.expiresAt,
  });

  final MemeLayer layer;
  final String reply;
  final List<String> regexTriggers;
  final List<String> keywords;
  final String? occasion;
  final String? relationship;
  final DateTime? expiresAt;

  Map<String, Object?> toCreateBody() => <String, Object?>{
    'layer': layer.name,
    'reply': reply,
    ..._editableBody(),
  };

  Map<String, Object?> toUpdateBody() => _editableBody();

  Map<String, Object?> _editableBody() => <String, Object?>{
    'reply': reply,
    'regexTriggers': List<String>.unmodifiable(regexTriggers),
    'keywords': List<String>.unmodifiable(keywords),
    'occasion': occasion,
    'relationship': relationship,
    'expiresAt': expiresAt?.toUtc().toIso8601String(),
  };

  /// Strict local validation. No owner/source/id is ever part of the payload.
  void validate({required bool update}) {
    if (!update && layer == MemeLayer.general) {
      throw const FormatException('通用层只读');
    }
    if (reply.trim().isEmpty || reply.runes.length > 120) {
      throw const FormatException('梗回复须为1–120个字符');
    }
    if (regexTriggers.length > 20 || keywords.length > 20) {
      throw const FormatException('触发条件过多');
    }
    for (final trigger in regexTriggers) {
      if (trigger.isEmpty || trigger.runes.length > 120) {
        throw const FormatException('触发模式无效');
      }
      try {
        RegExp(trigger);
      } on FormatException {
        throw const FormatException('触发模式无效');
      }
    }
    for (final keyword in keywords) {
      if (keyword.trim().isEmpty || keyword.runes.length > 40) {
        throw const FormatException('触发词无效');
      }
    }
    if (occasion != null && occasion != 'group' && occasion != 'private') {
      throw const FormatException('适用场合无效');
    }
    if (relationship != null) {
      try {
        validateId(relationship!, kind: 'relationship');
      } on FormatException {
        throw const FormatException('适用关系无效');
      }
    }
    if (expiresAt != null && !expiresAt!.isUtc) {
      throw const FormatException('失效时间必须为 UTC');
    }
  }
}

/// Why [MemeLibraryApi.listMemes] could not return the library.
///
/// [outdatedHost] is a capability gap, not an outage: a deployed host that
/// predates FR-47 answers 404 for the meme routes, so updating the host is the
/// fix. [unavailable] is a transient transport/host failure, and [malformed] is
/// a response this client refuses to treat as library content.
enum MemeLibraryReadFailure { outdatedHost, unavailable, malformed }

/// Typed read failure for the meme library, so the surface can show truthful
/// copy (update the host vs. check the connection vs. invalid response) instead
/// of one generic "读取宿主失败". Write helpers keep the file's existing
/// `FormatException` convention.
final class MemeLibraryReadException implements Exception {
  const MemeLibraryReadException(this.reason);

  final MemeLibraryReadFailure reason;

  @override
  String toString() => switch (reason) {
    MemeLibraryReadFailure.outdatedHost => '宿主未提供梗库接口',
    MemeLibraryReadFailure.unavailable => '暂时无法读取梗库',
    MemeLibraryReadFailure.malformed => '梗库响应无效',
  };
}

class MemeLibraryApi {
  const MemeLibraryApi(this.connection);

  final HostConnection connection;

  String _base(String aiId) {
    final path = Routes.aiMemes.replaceFirst(
      '{aiId}',
      Uri.encodeComponent(AiId.parse(aiId).value),
    );
    return path;
  }

  String _itemPath(String aiId, String memeId) {
    validateId(memeId, kind: 'meme');
    return Routes.aiMeme
        .replaceFirst('{aiId}', Uri.encodeComponent(AiId.parse(aiId).value))
        .replaceFirst('{memeId}', Uri.encodeComponent(memeId));
  }

  String _proposalsPath(String aiId) => Routes.aiMemeProposals.replaceFirst(
    '{aiId}',
    Uri.encodeComponent(AiId.parse(aiId).value),
  );

  String _decisionPath(String aiId, String proposalId) {
    validateId(proposalId, kind: 'proposal');
    return Routes.aiMemeProposalDecision
        .replaceFirst('{aiId}', Uri.encodeComponent(AiId.parse(aiId).value))
        .replaceFirst('{proposalId}', Uri.encodeComponent(proposalId));
  }

  Future<List<MemeItem>> listMemes(String aiId) async {
    final path = _base(aiId);
    try {
      final response = await connection.request(
        'GET',
        path,
        retryAuthentication: false,
      );
      return _parseItems(response);
    } on HostRequestException catch (error) {
      // Only a 404 proves the capability is missing; every other host failure
      // stays a transient read failure. Never auto-retry either way.
      throw MemeLibraryReadException(
        error.failure.code == FailureCode.notFound
            ? MemeLibraryReadFailure.outdatedHost
            : MemeLibraryReadFailure.unavailable,
      );
    } on FormatException {
      throw const MemeLibraryReadException(MemeLibraryReadFailure.malformed);
    } on IOException {
      throw const MemeLibraryReadException(MemeLibraryReadFailure.unavailable);
    } on TimeoutException {
      throw const MemeLibraryReadException(MemeLibraryReadFailure.unavailable);
    } on StateError {
      throw const MemeLibraryReadException(MemeLibraryReadFailure.unavailable);
    }
  }

  Future<MemeItem> createMeme(String aiId, MemeDraft draft) async {
    draft.validate(update: false);
    try {
      final response = await connection.request(
        'POST',
        _base(aiId),
        body: draft.toCreateBody(),
        retryAuthentication: false,
      );
      return _parseItemResponse(response);
    } on FormatException {
      throw const FormatException('梗保存响应未知，请重新读取后再试');
    } on IOException {
      throw const FormatException('梗保存结果未知，请重新读取后再试');
    } on TimeoutException {
      throw const FormatException('梗保存结果未知，请重新读取后再试');
    } on StateError {
      throw const FormatException('梗保存结果未知，请重新读取后再试');
    }
  }

  Future<MemeItem> updateMeme(
    String aiId,
    String memeId,
    MemeDraft draft,
  ) async {
    final path = _itemPath(aiId, memeId);
    draft.validate(update: true);
    try {
      final response = await connection.request(
        'PATCH',
        path,
        body: draft.toUpdateBody(),
        retryAuthentication: false,
      );
      return _parseItemResponse(response);
    } on FormatException {
      throw const FormatException('梗保存响应未知，请重新读取后再试');
    } on IOException {
      throw const FormatException('梗保存结果未知，请重新读取后再试');
    } on TimeoutException {
      throw const FormatException('梗保存结果未知，请重新读取后再试');
    } on StateError {
      throw const FormatException('梗保存结果未知，请重新读取后再试');
    }
  }

  Future<void> deleteMeme(String aiId, String memeId) async {
    final path = _itemPath(aiId, memeId);
    try {
      final response = await connection.request(
        'DELETE',
        path,
        retryAuthentication: false,
      );
      WireShape.requireFields(response, const {'deleted', 'id'});
      if (response['deleted'] != true || response['id'] != memeId) {
        throw const FormatException();
      }
    } on FormatException {
      throw const FormatException('梗删除结果未知，请重新读取后再试');
    } on IOException {
      throw const FormatException('梗删除结果未知，请重新读取后再试');
    } on TimeoutException {
      throw const FormatException('梗删除结果未知，请重新读取后再试');
    } on StateError {
      throw const FormatException('梗删除结果未知，请重新读取后再试');
    }
  }

  Future<List<MemeProposal>> listProposals(String aiId) async {
    final path = _proposalsPath(aiId);
    try {
      final response = await connection.request(
        'GET',
        path,
        retryAuthentication: false,
      );
      WireShape.requireFields(response, const {'items', 'count'});
      final items = response['items'];
      if (items is! List ||
          response['count'] is! int ||
          response['count'] != items.length) {
        throw const FormatException();
      }
      return List<MemeProposal>.unmodifiable(items.map(MemeProposal.fromJson));
    } on FormatException {
      throw const FormatException('梗提议响应无效');
    } on IOException {
      throw const FormatException('暂时无法读取梗提议');
    } on TimeoutException {
      throw const FormatException('暂时无法读取梗提议');
    } on StateError {
      throw const FormatException('暂时无法读取梗提议');
    }
  }

  Future<MemeDecisionResult> decideProposal(
    String aiId,
    String proposalId,
    MemeProposalDecision decision,
  ) async {
    final path = _decisionPath(aiId, proposalId);
    try {
      final response = await connection.request(
        'POST',
        path,
        body: {'decision': decision.name},
        retryAuthentication: false,
      );
      WireShape.requireFields(
        response,
        const {'proposal'},
        optional: const {'meme'},
      );
      final proposal = MemeProposal.fromJson(response['proposal']);
      final meme = response['meme'] == null
          ? null
          : MemeItem.fromJson(response['meme']);
      if (decision == MemeProposalDecision.approve && meme == null) {
        throw const FormatException();
      }
      if (proposal.status !=
              (decision == MemeProposalDecision.approve
                  ? MemeProposalStatus.approved
                  : MemeProposalStatus.rejected) ||
          proposal.id != proposalId) {
        throw const FormatException();
      }
      return MemeDecisionResult(proposal: proposal, meme: meme);
    } on FormatException {
      throw const FormatException('梗提议处理结果未知，请重新读取后再试');
    } on IOException {
      throw const FormatException('梗提议处理结果未知，请重新读取后再试');
    } on TimeoutException {
      throw const FormatException('梗提议处理结果未知，请重新读取后再试');
    } on StateError {
      throw const FormatException('梗提议处理结果未知，请重新读取后再试');
    }
  }

  List<MemeItem> _parseItems(Map<String, Object?> response) {
    WireShape.requireFields(response, const {'items', 'counts'});
    final rawCounts = response['counts'];
    final rawItems = response['items'];
    if (rawCounts is! Map || rawItems is! List) {
      throw const FormatException();
    }
    WireShape.requireDomainKeys(rawCounts, const {
      'general',
      'circle',
      'personal',
      'editable',
    });
    if (rawCounts.values.any((value) => value is! int)) {
      throw const FormatException();
    }
    return List<MemeItem>.unmodifiable(rawItems.map(MemeItem.fromJson));
  }

  MemeItem _parseItemResponse(Map<String, Object?> response) {
    WireShape.requireFields(response, const {'item'});
    return MemeItem.fromJson(response['item']);
  }
}

List<String> _stringList(Object? value, String label) {
  if (value is! List) throw FormatException('梗库$label无效');
  final result = <String>[];
  for (final item in value) {
    if (item is! String || item.isEmpty || item.runes.length > 120) {
      throw FormatException('梗库$label无效');
    }
    result.add(item);
  }
  return List<String>.unmodifiable(result);
}

DateTime? _utcOrNull(Object? value) {
  if (value == null) return null;
  return _requiredUtc(value);
}

DateTime _requiredUtc(Object? value) {
  if (value is! String) throw const FormatException('梗库时间无效');
  final parsed = DateTime.tryParse(value);
  if (parsed == null ||
      !parsed.isUtc ||
      parsed.toUtc().toIso8601String() != value) {
    throw const FormatException('梗库时间无效');
  }
  return parsed;
}
