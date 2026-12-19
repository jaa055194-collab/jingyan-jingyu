/// 群语音房（阶段七，FR-34、AC-21）。
///
/// 每群一个常驻房间：成员随时进出、按 VAD 分句实时转发语音（宿主内存 relay，
/// 不落盘）、文字伴聊复用既有消息；AI 可旁听并写群记忆候选（默认 pending），
/// 可被点名参与；无人时自动挂起。
///
/// 本文件只做“房间里发生了什么”的编排：
/// * 成员校验直接读 canonical `social_conversations` / `social_members` /
///   `account` 表；非成员、被停用账号与不存在的会话统一按 404 处理，避免探测；
/// * 上行 WAV 只做有界校验后经内存转发，绝不写磁盘、消息表或附件表；
/// * 旁听候选正文用 [ColumnCipher] 加密后写入 `voice_room_candidates`
///   （AAD 绑定候选 id），转写失败静默降级，不影响实时转发；
/// * 点名 AI 复用注入的 `CallBrain` 与 `VoiceGateway`：模型/语音任一不可用都
///   诚实报 `model_unavailable`，绝不伪造回复或音频；群主名下没有可用 AI 时
///   报 `not_found`；点名按房间 10 秒节流；
/// * 房间没有任何参与者超过 [suspendAfter] 后惰性挂起并清空内存（含最近
///   转写缓存）；重新 join 会唤醒一个新房间。
///
/// 清楚的能力边界（本切片不承诺）：
/// * 不写消息历史（文字伴聊走既有消息接口；房内音频从不落盘）；
/// * confirm/discard 只改候选状态，不注入群记忆或消息；
/// * 不做服务端混音、不转码、不做 AEC；音频由客户端 VAD 分句后整句上传。
library;

import 'dart:convert';
import 'dart:math';
import 'dart:typed_data';

import 'package:crypto/crypto.dart';
import 'package:jingyu_core/jingyu_core.dart';
import 'package:jingyu_host_kit/jingyu_host_kit.dart';
import 'package:jingyu_protocol/jingyu_protocol.dart';

import '../messages/message_store.dart';
import '../storage/cipher.dart';
import '../storage/database.dart';
import 'call_media.dart';
import 'voice_audio.dart';
import 'voice_gateway.dart';
import 'voice_stream.dart';

/// 账号显示名查询（成员列表展示用；缺失/停用返回 null）。
typedef AccountDisplayNameLookup = Future<String?> Function(String accountId);

/// 群语音房实时会话 + REST 状态服务。
///
/// 具体房间生命周期、旁听候选、点名限流语义见 CONTRACT-v1 §3.3。
class VoiceRoomService implements VoiceSessionHandler {
  VoiceRoomService({
    required Database database,
    required Clock clock,
    required ColumnCipher cipher,
    required VoiceGateway voice,
    required MessageStore messages,
    required AccountDisplayNameLookup displayName,
    CallBrain? brain,
    Duration suspendAfter = const Duration(minutes: 5),
  }) : _database = database,
       _clock = clock,
       _cipher = cipher,
       _voice = voice,
       _messages = messages,
       _displayName = displayName,
       _brain = brain,
       _suspendAfter = suspendAfter;

  final Database _database;
  final Clock _clock;
  final ColumnCipher _cipher;
  final VoiceGateway _voice;

  /// 文字伴聊复用既有消息接口；语音房本身从不写消息，保留该依赖仅为装配
  /// 一致性（与其它语音服务共用同一存储）。
  // ignore: unused_field
  final MessageStore _messages;

  final AccountDisplayNameLookup _displayName;
  final CallBrain? _brain;
  final Duration _suspendAfter;

  /// 停用/缺失账号在成员列表里的诚实占位。
  static const String disabledAccountName = '已停用账号';

  /// 单房间参与者上限（有界内存；超出返回 `room_full`）。
  static const int maxRoomParticipants = 32;

  /// 每房间保留的最近转写条数（点名上下文只取其中本人发言）。
  static const int maxRecentTranscripts = 32;

  /// 点名时最多携带的本人旁听转写条数。
  static const int maxPromptContextTranscripts = 8;

  /// 房间级点名节流：同一会话 10 秒内最多 1 次。
  static const Duration aiPromptInterval = Duration(seconds: 10);

  /// 点名提示词长度上限（字符）。
  static const int maxPromptChars = 200;

  /// 候选列表单页上限。
  static const int maxCandidatePageSize = 50;

  /// 候选列表默认页大小。
  static const int defaultCandidatePageSize = 20;

  static final RegExp _control = RegExp(r'[\x00-\x1f\x7f]');
  static final RegExp _candidateStatus = RegExp(
    r'^(pending|confirmed|discarded)$',
  );

  final Random _random = Random.secure();

  /// 内存房间表：conversationId → 房间。进程重启即清空（语音房不需要持久）。
  final Map<String, _Room> _rooms = <String, _Room>{};

  /// 点名节流：conversationId → 最近一次点名尝试时间。
  final Map<String, DateTime> _lastAiPromptAt = <String, DateTime>{};

  @override
  String get routePattern => Routes.voiceRoomStream;

  @override
  Future<bool> authorize({
    required Principal principal,
    required Map<String, String> pathParams,
  }) async {
    final conversationId = pathParams['conversationId'];
    if (conversationId == null) return false;
    return await _access(principal.accountId, conversationId) != null;
  }

  @override
  Future<void> handleSession({
    required VoiceSocket socket,
    required Principal principal,
    required Map<String, String> pathParams,
  }) async {
    final conversationId = pathParams['conversationId'] ?? '';
    final access = _checked(conversationId) == null
        ? null
        : await _access(principal.accountId, conversationId);
    if (access == null) {
      // 升级前 authorize 已经挡过一次；这里再挡一次，避免成员在升级窗口被移除。
      await _closeWithError(socket, 'not_found');
      return;
    }
    final room = _liveRoom(conversationId);
    final session = _Session(
      socket: socket,
      conversationId: conversationId,
      accountId: principal.accountId,
      displayName: await _displayName(principal.accountId) ?? disabledAccountName,
    );
    await _send(socket, VoiceHostFrameType.ready, {
      'conversationId': conversationId,
      'state': room != null && room.participants.isNotEmpty ? 'active' : 'idle',
    });
    VoiceControlFrame? pendingSpeak;
    try {
      await for (final raw in socket.frames) {
        if (raw is String) {
          if (pendingSpeak != null) {
            await _closeWithError(socket, 'invalid_argument');
            return;
          }
          final decoded = decodeVoiceControlFrame(
            raw,
            allowedTypes: VoiceClientFrameType.all,
          );
          if (decoded.isErr) {
            await _closeWithError(socket, 'invalid_argument');
            return;
          }
          final frame = decoded.value;
          if (frame.type == VoiceClientFrameType.ping) {
            if (frame.payload.isNotEmpty) {
              await _closeWithError(socket, 'invalid_argument');
              return;
            }
            // 保活也复验（A-03）：被移除/停用的连接不得靠 ping 续命。
            if (await _access(session.accountId, conversationId) == null) {
              session.joined = false;
              await _closeRevoked(socket);
              return;
            }
            await _send(socket, VoiceHostFrameType.pong, const {});
          } else if (frame.type == VoiceClientFrameType.roomJoin) {
            if (frame.payload.isNotEmpty) {
              await _closeWithError(socket, 'invalid_argument');
              return;
            }
            await _join(session);
          } else if (frame.type == VoiceClientFrameType.roomLeave) {
            if (frame.payload.isNotEmpty) {
              await _closeWithError(socket, 'invalid_argument');
              return;
            }
            await _leave(session, notify: true);
          } else if (frame.type == VoiceClientFrameType.roomSpeak) {
            final mime = frame.payload['mime'];
            final size = frame.payload['size'];
            if (frame.payload.length != 2 ||
                mime is! String ||
                !voiceUtteranceMimeTypes.contains(mime) ||
                size is! int ||
                size < 1 ||
                size > maxVoiceUtteranceBytes) {
              await _closeWithError(socket, 'invalid_argument');
              return;
            }
            pendingSpeak = frame;
          } else if (frame.type == VoiceClientFrameType.roomAiPrompt) {
            if (frame.payload.length != 1) {
              await _closeWithError(socket, 'invalid_argument');
              return;
            }
            await _handleAiPrompt(session, frame.payload['text']);
          } else {
            // 群语音房连接只接受房间帧与 ping；call.* 帧按协议错误处理。
            await _closeWithError(socket, 'invalid_argument');
            return;
          }
        } else if (raw is List<int>) {
          final pending = pendingSpeak;
          if (pending == null) {
            await _closeWithError(socket, 'invalid_argument');
            return;
          }
          pendingSpeak = null;
          await _handleSpeak(session, pending, raw);
        } else {
          await _closeWithError(socket, 'invalid_argument');
          return;
        }
      }
    } finally {
      // 连接断开（正常关闭 / 对端掉线）自动 leave。
      await _leave(session, notify: true);
    }
  }

  /// 挂载房间状态/候选/点名 REST 路由（由 `VoiceSessionsModule.mount` 调用）。
  ///
  /// 全部路由要求登录（Pipeline 已校验）；房间相关操作还要求是群成员，
  /// 非成员与不存在统一按 404 回答，避免探测。
  void mountRoutes(Router router) {
    router.get(Routes.voiceRoom, _statusRoute);
    router.post(Routes.voiceRoom, _listenRoute);
    router.get(Routes.voiceRoomCandidates, _candidatesRoute);
    router.post(Routes.voiceRoomCandidate, _decideRoute);
    router.post(Routes.voiceRoomAiPrompt, _promptRoute);
  }

  // ---------------------------------------------------------------------------
  // WebSocket 会话内部实现
  // ---------------------------------------------------------------------------

  Future<void> _join(_Session session) async {
    // join 前复验（A-03）：建连/join 窗口内被移除或停用的账号不得进入房间。
    final active = await _activeMembers(session.conversationId);
    if (!active.contains(session.accountId)) {
      session.joined = false;
      await _closeRevoked(session.socket);
      return;
    }
    final room = _roomForJoin(session.conversationId);
    // 顺带清理已被撤权的旧参与者，再计算容量。
    if (await _evictRevoked(room, active)) {
      await _broadcastParticipants(room);
    }
    final existing = room.participants[session.accountId];
    if (existing == null && room.participants.length >= maxRoomParticipants) {
      await _sendError(session.socket, 'room_full');
      return;
    }
    final now = _clock.now().toUtc();
    // 同一账号重复 join 幂等：保持 joinedAt 与 displayName，只更新连接。
    room.participants[session.accountId] = existing == null
        ? _Participant(
            accountId: session.accountId,
            displayName: session.displayName,
            joinedAt: now,
            socket: session.socket,
          )
        : existing.withSocket(session.socket);
    room.lastActivity = now;
    session.joined = true;
    await _broadcastParticipants(room);
    await _send(session.socket, VoiceHostFrameType.state, const {'state': 'active'});
  }

  Future<void> _leave(_Session session, {required bool notify}) async {
    session.joined = false;
    final room = _liveRoom(session.conversationId);
    if (room == null) return;
    final participant = room.participants[session.accountId];
    if (participant == null || participant.socket != session.socket) return;
    room.participants.remove(session.accountId);
    room.lastActivity = _clock.now().toUtc();
    if (notify) {
      await _broadcastParticipants(room);
      await _send(
        session.socket,
        VoiceHostFrameType.state,
        const {'state': 'idle'},
      );
    }
  }

  Future<void> _handleSpeak(
    _Session session,
    VoiceControlFrame frame,
    List<int> raw,
  ) async {
    if (!session.joined) {
      await _sendError(session.socket, 'not_joined');
      return;
    }
    final bytes = Uint8List.fromList(raw);
    final declared = frame.payload['size'];
    final mime = frame.payload['mime'];
    if (mime is! String ||
        declared is! int ||
        declared != bytes.length ||
        !_validUtterance(bytes)) {
      await _sendError(session.socket, 'invalid_argument');
      return;
    }
    final room = _liveRoom(session.conversationId);
    if (room == null) {
      session.joined = false;
      await _sendError(session.socket, 'not_joined');
      return;
    }
    final sender = room.participants[session.accountId];
    if (sender == null || sender.socket != session.socket) {
      session.joined = false;
      await _sendError(session.socket, 'not_joined');
      return;
    }
    // 发言前复验（A-03）：发送者必须仍是有效成员；任何已被移除/停用的
    // 参与者先撤权关闭，保证“移除后下一帧不得送达”即使错过钩子也成立。
    final active = await _activeMembers(session.conversationId);
    if (!active.contains(session.accountId)) {
      session.joined = false;
      room.participants.remove(session.accountId);
      await _closeRevoked(session.socket);
      return;
    }
    if (await _evictRevoked(room, active)) {
      await _broadcastParticipants(room);
    }
    room.lastActivity = _clock.now().toUtc();
    final seq = room.nextSeq();
    for (final participant in room.participants.values.toList()) {
      if (participant.accountId == session.accountId) continue;
      await _send(participant.socket, VoiceHostFrameType.roomSpeech, {
        'fromAccountId': session.accountId,
        'seq': seq,
        'mime': mime,
      });
      await _sendBytes(participant.socket, bytes);
    }
    await _transcribeForListen(room, session.accountId, bytes, seq);
  }

  Future<void> _handleAiPrompt(_Session session, Object? rawText) async {
    if (!session.joined) {
      await _sendError(session.socket, 'not_joined');
      return;
    }
    // 点名前复验（A-03）：被撤权成员不得再触发模型/TTS 支出。
    if (await _access(session.accountId, session.conversationId) == null) {
      session.joined = false;
      await _closeRevoked(session.socket);
      return;
    }
    final text = _promptText(rawText);
    if (text == null) {
      await _sendError(session.socket, 'invalid_argument');
      return;
    }
    final reply = await _generateAiReply(
      conversationId: session.conversationId,
      actorAccountId: session.accountId,
      text: text,
      room: _liveRoom(session.conversationId),
    );
    if (reply.isErr) {
      await _sendError(session.socket, _wireCode(reply.failureOrNull!.code));
      return;
    }
    final generated = reply.value;
    final room = _liveRoom(session.conversationId);
    if (room == null) {
      await _sendError(session.socket, 'not_joined');
      return;
    }
    // 生成可能耗时；广播前再复验一次，期间被撤权的参与者不得收到回复。
    final active = await _activeMembers(session.conversationId);
    if (!active.contains(session.accountId)) {
      session.joined = false;
      await _closeRevoked(session.socket);
      return;
    }
    if (await _evictRevoked(room, active)) {
      await _broadcastParticipants(room);
    }
    final seq = room.nextSeq();
    for (final participant in room.participants.values.toList()) {
      await _send(participant.socket, VoiceHostFrameType.transcript, {
        'role': 'ai',
        'text': generated.text,
        'seq': seq,
        'final': true,
      });
      await _send(participant.socket, VoiceHostFrameType.speech, {
        'seq': seq,
        'mime': generated.mime,
        'durationMs': generated.durationMs,
        'text': generated.text,
        'mouth': const <double>[],
      });
      await _sendBytes(participant.socket, generated.audio);
    }
  }

  /// ASR 旁听：成功后写一条 pending 候选，并把转写放进本房间的短期上下文。
  ///
  /// 任何失败（ASR 未配置/厂商失败/写库失败）都静默降级，绝不阻塞语音转发。
  Future<void> _transcribeForListen(
    _Room room,
    String speakerAccountId,
    Uint8List wav,
    int seq,
  ) async {
    try {
      if (!await _listenEnabled(room.conversationId)) return;
      // T4: listen transcription is an independent ASR attempt attributed to
      // the room's resolved group AI (`_resolveGroupAi`: the group owner's
      // first active AI). If no AI can be resolved, keep the legacy unmetered
      // default-vendor path and never invent an AI.
      final target = await _resolveGroupAi(room.conversationId);
      final Result<AsrOutcome> result;
      if (target == null) {
        result = await _voice.transcribeAudio(audio: wav);
      } else {
        final nowMicros = _clock.now().toUtc().microsecondsSinceEpoch;
        final taskId =
            'voice-room-listen-${sha256.convert(utf8.encode(room.conversationId)).toString().substring(0, 12)}-$nowMicros-$seq';
        result = await _voice.transcribe(
          ai: target.aiId,
          audio: wav,
          usage: VoiceUsageRequest(
            ownerId: target.ownerAccountId,
            ai: target.aiId,
            requestId: '${taskId}_asr',
            taskId: taskId,
            origin: 'room',
            budgetLayer: BudgetLayer.b2DeepChat,
          ),
        );
      }
      final transcript = result.valueOrNull?.transcript;
      var text = transcript?.text.trim() ?? '';
      if (text.isEmpty) return;
      if (text.length > maxVoiceTranscriptChars) {
        text = text.substring(0, maxVoiceTranscriptChars);
      }
      final candidateId = _newCandidateId();
      final sealed = _cipher.encrypt(
        text,
        aad: 'voiceRoom:transcript:$candidateId',
      );
      await _database.execute(
        '''INSERT INTO voice_room_candidates
        (id, conversation_id, speaker_account_id, transcript, status, created_at)
        VALUES (?, ?, ?, ?, 'pending', ?)''',
        [
          candidateId,
          room.conversationId,
          speakerAccountId,
          sealed,
          _clock.now().toUtc().toIso8601String(),
        ],
      );
      room.remember(_RecentTranscript(speakerAccountId, text));
    } catch (_) {
      // 旁听失败不影响实时转发，也不写任何替代内容。
    }
  }

  /// 点名回复的共享管线（WS 与 REST 都用它，保证限流/诚实降级一致）。
  Future<Result<_PromptReply>> _generateAiReply({
    required String conversationId,
    required String actorAccountId,
    required String text,
    required _Room? room,
  }) async {
    final now = _clock.now().toUtc();
    final last = _lastAiPromptAt[conversationId];
    if (last != null && now.difference(last) < aiPromptInterval) {
      return err(FailureCode.rateLimited, '房间点名过于频繁');
    }
    _lastAiPromptAt[conversationId] = now;
    final target = await _resolveGroupAi(conversationId);
    if (target == null) {
      return err(FailureCode.notFound, '群内没有可点名的 AI');
    }
    final brain = _brain;
    if (brain == null) {
      return err(FailureCode.modelUnavailable, '模型不可用');
    }
    final context = <String>[
      if (room != null)
        for (final entry in room.recentTranscriptsFor(actorAccountId))
          entry.text,
    ];
    final bounded = context.length > maxPromptContextTranscripts
        ? context.sublist(context.length - maxPromptContextTranscripts)
        : context;
    final userText = bounded.isEmpty
        ? text
        : '群语音房旁听上下文（只含本人发言）：\n${bounded.join('\n')}\n\n点名提示：$text';
    // T4: one business task per room prompt; the LLM uses the task id itself,
    // TTS gets a distinct `_tts` attempt id under the same task.
    final taskId = 'voice-room-ai-${now.microsecondsSinceEpoch}';
    Result<String> reply;
    try {
      reply = await brain.reply(
        ownerAccountId: target.ownerAccountId,
        ai: target.aiId,
        conversationId: conversationId,
        userText: userText,
        requestId: taskId,
      );
    } catch (_) {
      return err(FailureCode.modelUnavailable, '模型不可用');
    }
    if (reply.isErr) {
      return err(FailureCode.modelUnavailable, '模型不可用');
    }
    var replyText = reply.value.trim();
    if (replyText.isEmpty) {
      return err(FailureCode.modelUnavailable, '模型不可用');
    }
    if (replyText.length > maxVoiceTranscriptChars) {
      replyText = replyText.substring(0, maxVoiceTranscriptChars);
    }
    Result<SpeechOutcome> spoken;
    try {
      spoken = await _voice.speak(
        ai: target.aiId,
        text: replyText,
        usage: VoiceUsageRequest(
          ownerId: target.ownerAccountId,
          ai: target.aiId,
          requestId: '${taskId}_tts',
          taskId: taskId,
          origin: 'room',
          budgetLayer: BudgetLayer.b2DeepChat,
        ),
      );
    } catch (_) {
      return err(FailureCode.modelUnavailable, '语音不可用');
    }
    if (spoken.isErr) {
      return err(FailureCode.modelUnavailable, '语音不可用');
    }
    final outcome = spoken.value;
    final audio = outcome.audio;
    if (!outcome.hasPlayableAudio ||
        audio == null ||
        audio.isEmpty ||
        audio.length > maxVoiceUtteranceBytes) {
      // 只有文字、没有可播字节时同样诚实报不可用，绝不伪造一段音频。
      return err(FailureCode.modelUnavailable, '语音不可用');
    }
    return Ok(
      _PromptReply(
        text: replyText,
        mime: outcome.mimeType,
        durationMs: outcome.duration.inMilliseconds,
        audio: Uint8List.fromList(audio),
      ),
    );
  }

  // ---------------------------------------------------------------------------
  // REST 处理函数
  // ---------------------------------------------------------------------------

  Future<HostResponse> _statusRoute(HostRequest request) async {
    final actor = _actorOf(request);
    if (actor == null) return _unauthenticated();
    final conversationId = _conversationOf(request);
    if (conversationId == null) return _invalid();
    if (request.body != null || request.query.isNotEmpty) return _invalid();
    final access = await _access(actor, conversationId);
    if (access == null) return _notFound();
    final room = _liveRoom(conversationId);
    final listenEnabled = await _listenEnabled(conversationId);
    return HostResponse.ok({
      'active': room != null,
      'mode': 'push-to-talk',
      'listenEnabled': listenEnabled,
      'participants': _participantJson(room),
    });
  }

  Future<HostResponse> _listenRoute(HostRequest request) async {
    final actor = _actorOf(request);
    if (actor == null) return _unauthenticated();
    final conversationId = _conversationOf(request);
    if (conversationId == null) return _invalid();
    if (request.query.isNotEmpty) return _invalid();
    final body = request.body;
    if (body is! Map ||
        body.length != 1 ||
        body['listenEnabled'] is! bool) {
      return _invalid();
    }
    final access = await _access(actor, conversationId);
    if (access == null) return _notFound();
    if (access.ownerAccountId != actor) return _forbidden();
    final enabled = body['listenEnabled'] as bool;
    await _setListenEnabled(conversationId, enabled);
    return HostResponse.ok({'listenEnabled': enabled});
  }

  Future<HostResponse> _candidatesRoute(HostRequest request) async {
    final actor = _actorOf(request);
    if (actor == null) return _unauthenticated();
    final conversationId = _conversationOf(request);
    if (conversationId == null) return _invalid();
    if (request.body != null) return _invalid();
    var status = 'pending';
    var limit = defaultCandidatePageSize;
    for (final entry in request.query.entries) {
      if (entry.key == 'status') {
        if (!_candidateStatus.hasMatch(entry.value)) return _invalid();
        status = entry.value;
      } else if (entry.key == 'limit') {
        final parsed = int.tryParse(entry.value);
        if (parsed == null ||
            parsed < 1 ||
            parsed > maxCandidatePageSize) {
          return _invalid();
        }
        limit = parsed;
      } else {
        return _invalid();
      }
    }
    final access = await _access(actor, conversationId);
    if (access == null) return _notFound();
    // 旁听正文只给群主看：其他成员与陌生人一律 404，避免内容外泄与探测。
    if (access.ownerAccountId != actor) return _notFound();
    final rows = await _database.query(
      '''SELECT id, speaker_account_id, transcript, status, created_at,
        decided_by, decided_at FROM voice_room_candidates
      WHERE conversation_id = ? AND status = ?
      ORDER BY created_at DESC, id DESC LIMIT ?''',
      [conversationId, status, limit],
    );
    final items = <Map<String, Object?>>[];
    for (final row in rows) {
      final id = row['id'];
      final sealed = row['transcript'];
      if (id is! String || sealed is! String) continue;
      final opened = _cipher.decrypt(
        sealed,
        aad: 'voiceRoom:transcript:$id',
      );
      if (opened.isErr) continue;
      items.add({
        'id': id,
        'status': row['status'],
        'createdAt': row['created_at'],
        'speakerAccountId': row['speaker_account_id'],
        'transcript': opened.value,
        if (row['decided_by'] != null) 'decidedBy': row['decided_by'],
        if (row['decided_at'] != null) 'decidedAt': row['decided_at'],
      });
    }
    return HostResponse.ok({'items': items});
  }

  Future<HostResponse> _decideRoute(HostRequest request) async {
    final actor = _actorOf(request);
    if (actor == null) return _unauthenticated();
    final conversationId = _conversationOf(request);
    final candidateId = _checked(request.pathParams['candidateId']);
    if (conversationId == null || candidateId == null) return _invalid();
    if (request.query.isNotEmpty) return _invalid();
    final body = request.body;
    if (body is! Map || body.length != 1) return _invalid();
    final action = body['action'];
    if (action != 'confirm' && action != 'discard') return _invalid();
    final access = await _access(actor, conversationId);
    if (access == null) return _notFound();
    if (access.ownerAccountId != actor) return _forbidden();
    final status = action == 'confirm' ? 'confirmed' : 'discarded';
    final result = await _database.transaction((tx) async {
      final rows = await tx.query(
        'SELECT status FROM voice_room_candidates WHERE id = ? AND conversation_id = ?',
        [candidateId, conversationId],
      );
      if (rows.isEmpty) {
        return err(FailureCode.notFound, '候选不存在');
      }
      if (rows.single['status'] != 'pending') {
        return err(FailureCode.conflict, '候选已裁决');
      }
      final updated = await tx.execute(
        '''UPDATE voice_room_candidates
        SET status = ?, decided_by = ?, decided_at = ?
        WHERE id = ? AND conversation_id = ? AND status = 'pending' ''',
        [
          status,
          actor,
          _clock.now().toUtc().toIso8601String(),
          candidateId,
          conversationId,
        ],
      );
      if (updated != 1) {
        return err(FailureCode.conflict, '候选已裁决');
      }
      return Ok(<String, Object?>{'id': candidateId, 'status': status});
    });
    return HostResponse.fromResult(result);
  }

  Future<HostResponse> _promptRoute(HostRequest request) async {
    final actor = _actorOf(request);
    if (actor == null) return _unauthenticated();
    final conversationId = _conversationOf(request);
    if (conversationId == null) return _invalid();
    if (request.query.isNotEmpty) return _invalid();
    final body = request.body;
    if (body is! Map || body.length != 1) return _invalid();
    final text = _promptText(body['text']);
    if (text == null) return _invalid();
    final access = await _access(actor, conversationId);
    if (access == null) return _notFound();
    final result = await _generateAiReply(
      conversationId: conversationId,
      actorAccountId: actor,
      text: text,
      room: _liveRoom(conversationId),
    );
    if (result.isErr) {
      return HostResponse.failure(
        Failure(result.failureOrNull!.code, result.failureOrNull!.message),
      );
    }
    final generated = result.value;
    return HostResponse.ok({
      'transcript': generated.text,
      'speech': {
        'mime': generated.mime,
        'size': generated.audio.length,
        'sha256': sha256.convert(generated.audio).toString(),
        'dataBase64': base64Encode(generated.audio),
        'durationMs': generated.durationMs,
      },
    });
  }

  // ---------------------------------------------------------------------------
  // 读库 / 状态辅助
  // ---------------------------------------------------------------------------

  String? _actorOf(HostRequest request) {
    final principal = request.principal;
    if (principal == null) return null;
    return _checked(principal.accountId);
  }

  String? _conversationOf(HostRequest request) =>
      _checked(request.pathParams['conversationId']);

  static String? _checked(String? value) {
    if (value == null) return null;
    try {
      return validateId(value);
    } on FormatException {
      return null;
    }
  }

  /// 群成员 + 账号未停用才可进入房间；返回群主（用于裁决权限）。
  Future<_Access?> _access(String accountId, String conversationId) async {
    if (_checked(accountId) == null || _checked(conversationId) == null) {
      return null;
    }
    try {
      final rows = await _database.query(
        '''SELECT c.owner_account_id FROM social_conversations c
        JOIN social_members m ON m.conversation_id = c.id AND m.account_id = ?
        JOIN account a ON a.id = m.account_id AND a.disabled = 0
        WHERE c.id = ?''',
        [accountId, conversationId],
      );
      if (rows.isEmpty) return null;
      final owner = rows.single['owner_account_id'];
      return owner is String ? _Access(ownerAccountId: owner) : null;
    } catch (_) {
      // 缺表/坏库都按不可见处理，不把内部结构暴露出去。
      return null;
    }
  }

  /// 当前有效成员集合（成员行存在且账号未停用）。单次索引读：
  /// `social_members` 按 conversation_id 前缀定位、`account` 按主键 join，
  /// 不做全表扫描。缺表/坏库与 [_access] 一样 fail-closed（空集合）。
  Future<Set<String>> _activeMembers(String conversationId) async {
    try {
      final rows = await _database.query(
        '''SELECT m.account_id FROM social_members m
        JOIN account a ON a.id = m.account_id AND a.disabled = 0
        WHERE m.conversation_id = ?''',
        [conversationId],
      );
      return <String>{
        for (final row in rows)
          if (row['account_id'] is String) row['account_id'] as String,
      };
    } catch (_) {
      return const <String>{};
    }
  }

  /// 撤权连接的统一收尾：not_found 错误帧 + 1008，不泄露更多状态。
  Future<void> _closeRevoked(VoiceSocket socket) async {
    await _sendError(socket, 'not_found');
    try {
      await socket.close(1008, 'access revoked');
    } catch (_) {
      // 已关闭的对端无需再处理。
    }
  }

  /// 把已不在有效成员集合里的参与者移出房间并关闭其连接。
  /// 返回是否有参与者被撤权（调用方据此补发 participants）。
  Future<bool> _evictRevoked(_Room room, Set<String> active) async {
    final revoked = <_Participant>[
      for (final participant in room.participants.values.toList())
        if (!active.contains(participant.accountId)) participant,
    ];
    if (revoked.isEmpty) return false;
    for (final participant in revoked) {
      room.participants.remove(participant.accountId);
    }
    room.lastActivity = _clock.now().toUtc();
    for (final participant in revoked) {
      await _closeRevoked(participant.socket);
    }
    return true;
  }

  // ---------------------------------------------------------------------------
  // A-03 主动撤权入口（由默认装配在成员移除/账号停用提交后调用）
  // ---------------------------------------------------------------------------

  /// 成员被移除/退群/AI 撤出后立即撤销其在此群的语音会话并关闭连接。
  ///
  /// 尚未 join 的连接不在参与者表里，由 join/发言/ping 的帧级复验兜底关闭。
  Future<void> revokeMember({
    required String conversationId,
    required String accountId,
  }) async {
    final room = _rooms[conversationId];
    if (room == null) return;
    final participant = room.participants.remove(accountId);
    if (participant == null) return;
    room.lastActivity = _clock.now().toUtc();
    await _closeRevoked(participant.socket);
    await _broadcastParticipants(room);
  }

  /// 账号停用/逻辑删除后撤销其在所有群的语音会话。
  Future<void> revokeAccount(String accountId) async {
    for (final conversationId in _rooms.keys.toList()) {
      await revokeMember(conversationId: conversationId, accountId: accountId);
    }
  }

  /// 解析群主名下、且为当前群成员的 AI（多个时按 accountId 排序取第一个）。
  Future<_GroupAi?> _resolveGroupAi(String conversationId) async {
    try {
      final rows = await _database.query(
        '''SELECT p.id AS profile_id, o.operator_id AS owner_id
        FROM social_conversations c
        JOIN social_members m ON m.conversation_id = c.id
        JOIN account a ON a.id = m.account_id AND a.kind = 'ai' AND a.disabled = 0
        JOIN ai_profile p ON p.account_id = a.id
        JOIN ai_operator o ON o.ai_id = a.id
        JOIN account owner ON owner.id = o.operator_id AND owner.disabled = 0
        WHERE c.id = ? AND o.operator_id = c.owner_account_id
        ORDER BY a.id ASC''',
        [conversationId],
      );
      if (rows.isEmpty) return null;
      final row = rows.first;
      final profileId = row['profile_id'];
      final ownerId = row['owner_id'];
      if (profileId is! String || ownerId is! String) return null;
      return _GroupAi(
        aiId: AiId.parse(profileId),
        ownerAccountId: ownerId,
      );
    } catch (_) {
      return null;
    }
  }

  Future<bool> _listenEnabled(String conversationId) async {
    try {
      final rows = await _database.query(
        'SELECT ai_listen FROM voice_rooms WHERE conversation_id = ?',
        [conversationId],
      );
      if (rows.isEmpty) return false;
      return rows.single['ai_listen'] == 1;
    } catch (_) {
      return false;
    }
  }

  Future<void> _setListenEnabled(String conversationId, bool enabled) async {
    final now = _clock.now().toUtc().toIso8601String();
    await _database.execute(
      '''INSERT INTO voice_rooms (conversation_id, ai_listen, created_at, updated_at)
      VALUES (?, ?, ?, ?)
      ON CONFLICT(conversation_id) DO UPDATE SET
        ai_listen = excluded.ai_listen,
        updated_at = excluded.updated_at''',
      [conversationId, enabled ? 1 : 0, now, now],
    );
  }

  // ---------------------------------------------------------------------------
  // 房间内存管理
  // ---------------------------------------------------------------------------

  /// 取房间；空房间超过 [suspendAfter] 后惰性挂起并清理内存。
  _Room? _liveRoom(String conversationId) {
    final room = _rooms[conversationId];
    if (room == null) return null;
    if (room.participants.isNotEmpty) return room;
    final idle = _clock.now().toUtc().difference(room.lastActivity);
    if (idle >= _suspendAfter) {
      _rooms.remove(conversationId);
      _lastAiPromptAt.remove(conversationId);
      return null;
    }
    return room;
  }

  _Room _roomForJoin(String conversationId) {
    final existing = _liveRoom(conversationId);
    if (existing != null) return existing;
    final now = _clock.now().toUtc();
    final room = _Room(conversationId, now);
    _rooms[conversationId] = room;
    return room;
  }

  List<Map<String, Object?>> _participantJson(_Room? room) {
    if (room == null) return const <Map<String, Object?>>[];
    final participants = room.participants.values.toList()
      ..sort((a, b) {
        final byJoined = a.joinedAt.compareTo(b.joinedAt);
        return byJoined != 0 ? byJoined : a.accountId.compareTo(b.accountId);
      });
    return [
      for (final participant in participants)
        {
          'accountId': participant.accountId,
          'displayName': participant.displayName,
          'joinedAt': participant.joinedAt.toIso8601String(),
          'muted': participant.muted,
        },
    ];
  }

  Future<void> _broadcastParticipants(_Room room) async {
    // 广播前复验（A-03）：被移除/停用的参与者不再收到任何 presence 事件。
    final active = await _activeMembers(room.conversationId);
    await _evictRevoked(room, active);
    final payload = {'participants': _participantJson(room)};
    for (final participant in room.participants.values.toList()) {
      await _send(
        participant.socket,
        VoiceHostFrameType.participants,
        payload,
      );
    }
  }

  bool _validUtterance(Uint8List bytes) {
    if (bytes.isEmpty || bytes.length > maxVoiceUtteranceBytes) return false;
    final pcm = PcmAudio.fromWav(bytes);
    if (pcm == null || pcm.pcm.isEmpty) return false;
    if (pcm.sampleRate != 16000 ||
        pcm.channels != 1 ||
        pcm.bitsPerSample != 16) {
      return false;
    }
    return pcm.duration <= maxVoiceUtteranceDuration;
  }

  String? _promptText(Object? value) {
    if (value is! String) return null;
    final text = value.trim();
    if (text.isEmpty || text.length > maxPromptChars) return null;
    if (_control.hasMatch(text)) return null;
    return text;
  }

  String _newCandidateId() {
    final bytes = List<int>.generate(24, (_) => _random.nextInt(256));
    return base64UrlEncode(bytes).replaceAll('=', '');
  }

  static String _wireCode(FailureCode code) => switch (code) {
    FailureCode.rateLimited => 'rate_limited',
    FailureCode.notFound => 'not_found',
    FailureCode.modelUnavailable => 'model_unavailable',
    FailureCode.invalidArgument => 'invalid_argument',
    FailureCode.conflict => 'conflict',
    FailureCode.forbidden => 'forbidden',
    FailureCode.unauthenticated => 'unauthenticated',
    _ => 'unavailable',
  };

  Future<void> _send(
    VoiceSocket socket,
    String type,
    Map<String, Object?> payload,
  ) async {
    try {
      await socket.sendText(
        encodeVoiceControlFrame(type: type, payload: payload),
      );
    } catch (_) {
      // 对端可能已关闭；连接清理由 frames done 负责。
    }
  }

  Future<void> _sendBytes(VoiceSocket socket, List<int> bytes) async {
    try {
      await socket.sendBytes(bytes);
    } catch (_) {
      // 同上：发送失败不影响房间其它成员。
    }
  }

  Future<void> _sendError(VoiceSocket socket, String code) =>
      _send(socket, VoiceHostFrameType.error, {'code': code});

  Future<void> _closeWithError(VoiceSocket socket, String code) async {
    await _sendError(socket, code);
    try {
      await socket.close(1008, 'protocol violation');
    } catch (_) {
      // 已关闭/升级失败的对端无需再处理。
    }
  }

  static HostResponse _unauthenticated() => HostResponse.failure(
    const Failure(FailureCode.unauthenticated, '需要登录'),
  );

  static HostResponse _invalid() => HostResponse.failure(
    const Failure(FailureCode.invalidArgument, '请求参数不合法'),
  );

  static HostResponse _notFound() =>
      HostResponse.failure(const Failure(FailureCode.notFound, '不存在'));

  static HostResponse _forbidden() =>
      HostResponse.failure(const Failure(FailureCode.forbidden, '无权限'));
}

class _Session {
  _Session({
    required this.socket,
    required this.conversationId,
    required this.accountId,
    required this.displayName,
  });

  final VoiceSocket socket;
  final String conversationId;
  final String accountId;
  final String displayName;
  bool joined = false;
}

class _Participant {
  _Participant({
    required this.accountId,
    required this.displayName,
    required this.joinedAt,
    required this.socket,
    this.muted = false,
  });

  final String accountId;
  final String displayName;
  final DateTime joinedAt;
  final VoiceSocket socket;
  final bool muted;

  _Participant withSocket(VoiceSocket socket) => _Participant(
    accountId: accountId,
    displayName: displayName,
    joinedAt: joinedAt,
    socket: socket,
    muted: muted,
  );
}

class _RecentTranscript {
  const _RecentTranscript(this.speakerAccountId, this.text);

  final String speakerAccountId;
  final String text;
}

class _Room {
  _Room(this.conversationId, DateTime now) : lastActivity = now;

  final String conversationId;
  final Map<String, _Participant> participants = <String, _Participant>{};
  final List<_RecentTranscript> _recent = <_RecentTranscript>[];
  DateTime lastActivity;
  int _seq = 0;

  int nextSeq() => ++_seq;

  void remember(_RecentTranscript transcript) {
    _recent.add(transcript);
    while (_recent.length > VoiceRoomService.maxRecentTranscripts) {
      _recent.removeAt(0);
    }
  }

  List<_RecentTranscript> recentTranscriptsFor(String speakerAccountId) => [
    for (final entry in _recent)
      if (entry.speakerAccountId == speakerAccountId) entry,
  ];
}

class _Access {
  const _Access({required this.ownerAccountId});

  final String ownerAccountId;
}

class _GroupAi {
  const _GroupAi({required this.aiId, required this.ownerAccountId});

  final AiId aiId;
  final String ownerAccountId;
}

class _PromptReply {
  const _PromptReply({
    required this.text,
    required this.mime,
    required this.durationMs,
    required this.audio,
  });

  final String text;
  final String mime;
  final int durationMs;
  final Uint8List audio;
}
