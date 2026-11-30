/// 客户端群语音房 REST API（阶段七，FR-34、AC-21）。
///
/// 只消费宿主已合并的群语音房路由：
/// * `GET Routes.voiceRoom` 读取房间状态（是否挂起、模式、AI 旁听开关、参与者）；
/// * `GET Routes.voiceRoomCandidates` 读旁听候选（仅群主可见，其他成员 404）；
/// * `POST Routes.voiceRoomCandidate` 群主裁决单条候选（confirm/discard）；
/// * `POST Routes.voiceRoom` 群主切换 AI 旁听开关；
/// * `POST Routes.voiceRoomAiPrompt` 点名 AI，返回有界语音信封。
///
/// 严格 DTO：字段集合受限、类型/范围校验、响应 id 必须与请求一致；未知字段
/// 一律拒绝。所有请求都是一次有界读写，不重放非幂等调用（点名会消耗模型/
/// 语音预算，失败后结果未知时不重试）。
library;

import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:jingyu_core/jingyu_core.dart';
import 'package:jingyu_protocol/jingyu_protocol.dart';

import 'host_connection.dart';
import 'voice_api.dart';

final RegExp _idPattern = RegExp(r'^[A-Za-z0-9_-]{1,64}$');
final RegExp _control = RegExp(r'[\x00-\x1f\x7f]');

bool _id(Object? value) => value is String && _idPattern.hasMatch(value);

Map<String, Object?> _map(Object? value) {
  if (value is! Map || value.keys.any((key) => key is! String)) {
    throw const FormatException();
  }
  return value.cast<String, Object?>();
}

DateTime _time(Object? value) {
  if (value is! String) throw const FormatException();
  final parsed = DateTime.tryParse(value);
  if (parsed == null) throw const FormatException();
  return parsed.toUtc();
}

/// 房间内的一名成员。
class VoiceRoomParticipant {
  const VoiceRoomParticipant._({
    required this.accountId,
    required this.displayName,
    required this.joinedAt,
    required this.muted,
  });

  final String accountId;
  final String displayName;
  final DateTime joinedAt;
  final bool muted;

  factory VoiceRoomParticipant.fromJson(Map<String, Object?> json) {
    const invalid = FormatException('语音房参与者无效');
    try {
      final accountId = json['accountId'];
      final displayName = json['displayName'];
      final muted = json['muted'];
      if (json.length != 4 ||
          !_id(accountId) ||
          displayName is! String ||
          displayName.isEmpty ||
          displayName.length > 100 ||
          muted is! bool) {
        throw invalid;
      }
      return VoiceRoomParticipant._(
        accountId: accountId as String,
        displayName: displayName,
        joinedAt: _time(json['joinedAt']),
        muted: muted,
      );
    } on FormatException {
      throw invalid;
    } on TypeError {
      throw invalid;
    }
  }
}

/// 房间状态卡：`active` 表示房间没有挂起（无人满 5 分钟后挂起）。
class VoiceRoomStatus {
  const VoiceRoomStatus._({
    required this.active,
    required this.listenEnabled,
    required this.participants,
  });

  /// 单房间参与者上限与宿主一致。
  static const int maxParticipants = 32;

  final bool active;
  final bool listenEnabled;
  final List<VoiceRoomParticipant> participants;

  factory VoiceRoomStatus.fromJson(Map<String, Object?> json) {
    const invalid = FormatException('语音房状态无效');
    try {
      const fields = {'active', 'mode', 'listenEnabled', 'participants'};
      final active = json['active'];
      final mode = json['mode'];
      final listenEnabled = json['listenEnabled'];
      final participants = json['participants'];
      if (json.length != fields.length ||
          !json.keys.every(fields.contains) ||
          active is! bool ||
          mode != 'push-to-talk' ||
          listenEnabled is! bool ||
          participants is! List ||
          participants.length > maxParticipants) {
        throw invalid;
      }
      final parsed = <VoiceRoomParticipant>[];
      final seen = <String>{};
      for (final item in participants) {
        final participant = VoiceRoomParticipant.fromJson(_map(item));
        if (!seen.add(participant.accountId)) throw invalid;
        parsed.add(participant);
      }
      return VoiceRoomStatus._(
        active: active,
        listenEnabled: listenEnabled,
        participants: List<VoiceRoomParticipant>.unmodifiable(parsed),
      );
    } on FormatException {
      throw invalid;
    } on TypeError {
      throw invalid;
    }
  }
}

/// 一条 AI 旁听候选（默认 pending；正文只对群主可见）。
class VoiceRoomCandidate {
  const VoiceRoomCandidate._({
    required this.id,
    required this.status,
    required this.createdAt,
    required this.speakerAccountId,
    required this.transcript,
    this.decidedBy,
    this.decidedAt,
  });

  static const Set<String> statuses = {'pending', 'confirmed', 'discarded'};

  /// 单条旁听正文上限与协议一致（字符）。
  static const int maxTranscriptChars = 2000;

  final String id;
  final String status;
  final DateTime createdAt;
  final String speakerAccountId;
  final String transcript;
  final String? decidedBy;
  final DateTime? decidedAt;

  factory VoiceRoomCandidate.fromJson(Map<String, Object?> json) {
    const invalid = FormatException('旁听候选无效');
    try {
      const allowed = {
        'id',
        'status',
        'createdAt',
        'speakerAccountId',
        'transcript',
        'decidedBy',
        'decidedAt',
      };
      final id = json['id'];
      final status = json['status'];
      final speaker = json['speakerAccountId'];
      final transcript = json['transcript'];
      if (json.keys.any((key) => !allowed.contains(key)) ||
          !_id(id) ||
          !_id(speaker) ||
          status is! String ||
          !statuses.contains(status) ||
          transcript is! String ||
          transcript.trim().isEmpty ||
          transcript.length > maxTranscriptChars) {
        throw invalid;
      }
      final decidedBy = json['decidedBy'];
      final decidedAt = json['decidedAt'];
      if ((decidedBy == null) != (decidedAt == null)) throw invalid;
      if (decidedBy != null && !_id(decidedBy)) throw invalid;
      return VoiceRoomCandidate._(
        id: id as String,
        status: status,
        createdAt: _time(json['createdAt']),
        speakerAccountId: speaker as String,
        transcript: transcript,
        decidedBy: decidedBy as String?,
        decidedAt: decidedAt == null ? null : _time(decidedAt),
      );
    } on FormatException {
      throw invalid;
    } on TypeError {
      throw invalid;
    }
  }
}

/// 点名 AI 的结果：一段文字转写 + 一段有界合成音频。
class VoiceRoomPromptResult {
  const VoiceRoomPromptResult._({
    required this.transcript,
    required this.speech,
  });

  final String transcript;
  final VoiceSpeechView speech;

  factory VoiceRoomPromptResult.fromJson(Map<String, Object?> json) {
    const invalid = FormatException('点名回复无效');
    try {
      final transcript = json['transcript'];
      final speech = json['speech'];
      if (json.length != 2 ||
          transcript is! String ||
          transcript.isEmpty ||
          transcript.length > VoiceRoomCandidate.maxTranscriptChars ||
          speech is! Map) {
        throw invalid;
      }
      return VoiceRoomPromptResult._(
        transcript: transcript,
        speech: VoiceSpeechView.fromJson(_map(speech)),
      );
    } on FormatException {
      throw invalid;
    } on TypeError {
      throw invalid;
    }
  }
}

/// 群语音房宿主适配器：状态/候选/裁决/旁听开关/点名；不做 UI 与播放。
class VoiceRoomApi {
  VoiceRoomApi(this.connection);

  final HostConnection connection;

  /// 状态响应上限（参与者最多 32 人，留足冗余）。
  static const int maxStatusResponseBytes = 64 * 1024;

  /// 候选列表响应上限（50 条 × 2000 字符正文 + 元数据）。
  static const int maxCandidatesResponseBytes = 512 * 1024;

  /// 裁决/开关等小响应上限。
  static const int maxTinyResponseBytes = 4096;

  /// 点名响应上限 = 语音信封上限 + 转写/字段余量。
  static const int maxPromptResponseBytes = VoiceSpeechView.maxResponseBytes + 8192;

  /// 候选列表默认/最大页大小（宿主同口径）。
  static const int defaultCandidateLimit = 20;
  static const int maxCandidateLimit = 50;

  /// 点名提示词上限（宿主同口径）。
  static const int maxPromptChars = 200;

  static String _path(String template, Map<String, String> params) {
    var path = template;
    for (final entry in params.entries) {
      path = path.replaceFirst('{${entry.key}}', Uri.encodeComponent(entry.value));
    }
    return path;
  }

  static String _conversationId(String conversationId) {
    try {
      return ConversationId.parse(conversationId).value;
    } on FormatException {
      throw const FormatException('语音房参数无效');
    }
  }

  Future<VoiceRoomStatus> readStatus(
    String conversationId, {
    HostReadCancellation? cancellation,
  }) async {
    final path = _path(Routes.voiceRoom, {
      'conversationId': _conversationId(conversationId),
    });
    try {
      final payload = await connection.getBoundedJson(
        path,
        maxResponseBytes: maxStatusResponseBytes,
        cancellation: cancellation,
      );
      return VoiceRoomStatus.fromJson(payload);
    } on FormatException {
      throw const FormatException('语音房状态无效');
    } on SocketException {
      throw const HostRequestException(
        Failure(FailureCode.unavailable, '宿主暂不可用'),
      );
    } on HttpException {
      throw const HostRequestException(
        Failure(FailureCode.unavailable, '宿主暂不可用'),
      );
    } on TimeoutException {
      throw const HostRequestException(
        Failure(FailureCode.unavailable, '宿主暂不可用'),
      );
    }
  }

  Future<List<VoiceRoomCandidate>> listCandidates(
    String conversationId, {
    String status = 'pending',
    int limit = defaultCandidateLimit,
    HostReadCancellation? cancellation,
  }) async {
    if (!VoiceRoomCandidate.statuses.contains(status) ||
        limit < 1 ||
        limit > maxCandidateLimit) {
      throw const FormatException('旁听候选参数无效');
    }
    final path = _path(Routes.voiceRoomCandidates, {
      'conversationId': _conversationId(conversationId),
    });
    try {
      final payload = await connection.getBoundedJsonWithQuery(
        path,
        query: {'status': status, 'limit': '$limit'},
        maxResponseBytes: maxCandidatesResponseBytes,
        cancellation: cancellation,
      );
      final items = payload['items'];
      if (payload.length != 1 || items is! List || items.length > limit) {
        throw const FormatException('旁听候选响应无效');
      }
      return List<VoiceRoomCandidate>.unmodifiable([
        for (final item in items) VoiceRoomCandidate.fromJson(_map(item)),
      ]);
    } on FormatException {
      throw const FormatException('旁听候选响应无效');
    } on SocketException {
      throw const HostRequestException(
        Failure(FailureCode.unavailable, '宿主暂不可用'),
      );
    } on HttpException {
      throw const HostRequestException(
        Failure(FailureCode.unavailable, '宿主暂不可用'),
      );
    } on TimeoutException {
      throw const HostRequestException(
        Failure(FailureCode.unavailable, '宿主暂不可用'),
      );
    }
  }

  /// 群主裁决一条候选。只发一次有界 POST；失败不重试。
  Future<void> decideCandidate(
    String conversationId,
    String candidateId, {
    required bool confirm,
  }) async {
    final conversation = _conversationId(conversationId);
    if (!_id(candidateId)) {
      throw const FormatException('旁听候选参数无效');
    }
    final path = _path(Routes.voiceRoomCandidate, {
      'conversationId': conversation,
      'candidateId': candidateId,
    });
    try {
      final payload = await connection.requestBoundedObject(
        'POST',
        path,
        body: {'action': confirm ? 'confirm' : 'discard'},
        maxResponseBytes: maxTinyResponseBytes,
        expectedStatus: 200,
      );
      if (payload['id'] != candidateId ||
          payload['status'] != (confirm ? 'confirmed' : 'discarded')) {
        throw const FormatException('裁决响应无效');
      }
    } on FormatException {
      throw const FormatException('裁决响应无效');
    } on SocketException {
      throw const HostRequestException(
        Failure(FailureCode.unavailable, '宿主暂不可用'),
      );
    } on HttpException {
      throw const HostRequestException(
        Failure(FailureCode.unavailable, '宿主暂不可用'),
      );
    } on TimeoutException {
      throw const HostRequestException(
        Failure(FailureCode.unavailable, '宿主暂不可用'),
      );
    }
  }

  /// 群主切换 AI 旁听开关。只发一次有界 POST；失败不重试。
  Future<bool> setListenEnabled(
    String conversationId, {
    required bool enabled,
  }) async {
    final path = _path(Routes.voiceRoom, {
      'conversationId': _conversationId(conversationId),
    });
    try {
      final payload = await connection.requestBoundedObject(
        'POST',
        path,
        body: {'listenEnabled': enabled},
        maxResponseBytes: maxTinyResponseBytes,
        expectedStatus: 200,
      );
      if (payload.length != 1 || payload['listenEnabled'] is! bool) {
        throw const FormatException('旁听开关响应无效');
      }
      return payload['listenEnabled'] as bool;
    } on FormatException {
      throw const FormatException('旁听开关响应无效');
    } on SocketException {
      throw const HostRequestException(
        Failure(FailureCode.unavailable, '宿主暂不可用'),
      );
    } on HttpException {
      throw const HostRequestException(
        Failure(FailureCode.unavailable, '宿主暂不可用'),
      );
    } on TimeoutException {
      throw const HostRequestException(
        Failure(FailureCode.unavailable, '宿主暂不可用'),
      );
    }
  }

  /// 点名 AI 参与。会消耗模型/语音预算：除显式 401 外任何失败都不重放。
  Future<VoiceRoomPromptResult> promptAi(
    String conversationId, {
    required String text,
    bool retryAuthentication = true,
    HostReadCancellation? cancellation,
  }) async {
    final bounded = text.trim();
    if (bounded.isEmpty ||
        bounded.length > maxPromptChars ||
        _control.hasMatch(bounded)) {
      throw const FormatException('点名提示词无效');
    }
    final path = _path(Routes.voiceRoomAiPrompt, {
      'conversationId': _conversationId(conversationId),
    });
    try {
      final payload = await connection.requestBoundedObject(
        'POST',
        path,
        body: {'text': bounded},
        maxResponseBytes: maxPromptResponseBytes,
        expectedStatus: 200,
        cancellation: cancellation,
      );
      return VoiceRoomPromptResult.fromJson(payload);
    } on HostRequestException catch (error) {
      if (!retryAuthentication ||
          cancellation != null ||
          error.failure.code != FailureCode.unauthenticated ||
          error.failure.details['authenticationRenewalFailed'] == true) {
        rethrow;
      }
      // 显式 401 说明宿主没有开始合成；重放一次不会重复计费。
      final payload = await connection.requestBoundedObject(
        'POST',
        path,
        body: {'text': bounded},
        maxResponseBytes: maxPromptResponseBytes,
        expectedStatus: 200,
      );
      return VoiceRoomPromptResult.fromJson(payload);
    } on FormatException {
      throw const FormatException('点名回复无效');
    } on SocketException {
      throw const HostRequestException(
        Failure(FailureCode.unavailable, '宿主暂不可用'),
      );
    } on HttpException {
      throw const HostRequestException(
        Failure(FailureCode.unavailable, '宿主暂不可用'),
      );
    } on TimeoutException {
      throw const HostRequestException(
        Failure(FailureCode.unavailable, '宿主暂不可用'),
      );
    }
  }
}

/// 给测试与调用方复用的严格 JSON 工具（保持与其它 API 相同的失败语义）。
Map<String, Object?> decodeVoiceRoomJson(String text) {
  final decoded = jsonDecode(text);
  return _map(decoded);
}
