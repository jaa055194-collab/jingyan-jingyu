/// 1v1 通话的实时媒体管线（阶段七，FR-32/33、AC-13）。
///
/// 由 [VoiceStreamServer] 在 `/voice/calls/{callId}/stream` 升级后调用：
/// 客户端按 VAD 分句上传 WAV → 宿主 ASR → 人格化 LLM → 固定音色 TTS →
/// 客户端本地播放；可随时打断；画面理解仅作临时上下文；结束生成摘要卡。
///
/// 原始音视频不落盘；任何厂商失败都按“只降文字/诚实不可用”处理，不换音色。
/// 本文件不做任何播放动作，只把有界字节交给客户端。
library;

import 'dart:async';
import 'dart:convert';
import 'dart:typed_data';

import 'package:crypto/crypto.dart';
import 'package:jingyu_core/jingyu_core.dart';
import 'package:jingyu_host_kit/jingyu_host_kit.dart';
import 'package:jingyu_protocol/jingyu_protocol.dart';

import '../ai/context/request_time_snapshot.dart';
import '../messages/message_store.dart';
import '../models/stateless_owner_chat.dart';
import '../storage/cipher.dart';
import '../storage/database.dart';
import 'call_brain.dart';
import 'calls.dart';
import 'vision_guard.dart';
import 'vision_understanding.dart';
import 'voice_audio.dart';
import 'voice_gateway.dart';
import 'voice_profiles.dart';
import 'voice_stream.dart';

export 'call_brain.dart'
    show
        CallAuthorizationVersionResolver,
        CallBrain,
        StatelessCallBrain,
        defaultCallEngineRules;

/// 打断截断标记；与 `calls.dart` 的既有语义一致。
const String callInterruptionMarker = '中途被打断';

/// ASR 失败的可见提示（只提示不可用，不伪造转写内容）。
const String callAsrUnavailableNotice = '（语音转写暂不可用）';

/// 下行 AI 回复文本上限（字符）；与语音工作台单句朗读上限一致。
const int maxCallReplyChars = 500;

/// 送入大脑的单轮用户文本上限（字符）。
const int maxCallUserChars = 800;

/// 视觉摘要进入本轮上下文的字符上限。
const int maxCallVisionSummaryChars = 500;

/// 摘要卡话题字符上限。
const int maxCallTopicChars = 80;

/// 由文本长度确定性推导的 2–4 个语义口型幅度（0..1）。
///
/// 只为客户端形象参数服务，不参与任何音频处理；同一文本恒定得到同一序列。
List<double> callMouthAmplitudes(String text) {
  final runes = text.runes.length;
  final count = 2 + (runes % 3);
  return <double>[
    for (var i = 0; i < count; i++) (((runes * (i + 3)) % 7) + 1) / 8,
  ];
}

/// 1v1 通话实时会话服务。
///
/// 具体管线、打断、字幕与摘要卡语义见 CONTRACT-v1 §3.1。
class CallMediaService implements VoiceSessionHandler {
  CallMediaService({
    required Database database,
    required Clock clock,
    required VoiceGateway voice,
    required VoiceProfiles profiles,
    required CallService calls,
    required MessageStore messages,
    required ColumnCipher cipher,
    CallBrain? brain,
    VisionUnderstanding? vision,
  }) : _database = database,
       _clock = clock,
       _voice = voice,
       _profiles = profiles,
       _calls = calls,
       _messages = messages,
       _cipher = cipher,
       _brain = brain,
       _vision = vision;

  final Database _database;
  final Clock _clock;
  final VoiceGateway _voice;
  final VoiceProfiles _profiles;
  final CallService _calls;
  final MessageStore _messages;

  // 装配签名保留（摘要卡正文由 MessageStore 负责列加密）；本层不直接加解密。
  // ignore: unused_field
  final ColumnCipher _cipher;

  final CallBrain? _brain;
  final VisionUnderstanding? _vision;

  /// 每通通话最近一次会话运行时（诊断/测试用，非持久化、不含音视频）。
  final Map<String, _CallSessionRuntime> _lastSessions =
      <String, _CallSessionRuntime>{};

  @override
  String get routePattern => Routes.voiceCallStream;

  @override
  Future<bool> authorize({
    required Principal principal,
    required Map<String, String> pathParams,
  }) async {
    final callId = pathParams['callId'];
    if (callId == null) return false;
    try {
      validateId(callId, kind: 'call');
    } on FormatException {
      return false;
    }
    try {
      final got = await _calls.get(callId: callId);
      if (got.isErr) return false;
      final session = got.value;
      // 归属：通话的发起人必须是当前 principal；AI 必须仍属于该 owner。
      if (session.peerAccountId != principal.accountId) return false;
      final owner = AccountId.parse(principal.accountId);
      return await _ownsAi(owner, session.aiId);
    } catch (_) {
      // 不存在与无权统一 false（传输层按 404 处理，避免探测）。
      return false;
    }
  }

  @override
  Future<void> handleSession({
    required VoiceSocket socket,
    required Principal principal,
    required Map<String, String> pathParams,
  }) async {
    final callId = pathParams['callId'] ?? '';
    _CallSessionRuntime? runtime;
    try {
      runtime = await _open(
        callId: callId,
        principal: principal,
        socket: socket,
      );
      if (runtime == null) return;
      _lastSessions[callId] = runtime;
      await _runSession(runtime);
    } catch (_) {
      // 任何未预期异常都不得拖垮宿主；尽量给客户端一个严格错误帧。
      if (runtime != null) {
        await _sendError(runtime, FailureCode.internal.name);
        await _close(runtime, 1011, 'call session failed');
      } else {
        await _reject(socket, FailureCode.notFound);
      }
    } finally {
      final active = runtime;
      if (active != null) {
        active.closed = true;
        // 客户端异常断开时也结束通话，避免留下悬挂的 ringing/active 状态；
        // 已 missed/ended 的终态保持原样，不把“未接来电”改写成“已结束”。
        // 以 CallService.get 的最新状态为准（本地快照可能在接听超时后过期）。
        var current = active.callSession.state;
        try {
          final latest = await _calls.get(callId: active.callId);
          final state = latest.valueOrNull?.state;
          if (state != null) current = state;
        } catch (_) {
          // 读取失败时按本地快照处理。
        }
        if (!active.ended &&
            (current == CallState.ringing || current == CallState.active)) {
          try {
            await _calls.end(callId: active.callId);
          } catch (_) {
            // 结束失败不影响宿主。
          }
          active.ended = true;
        }
      }
    }
  }

  /// 仅供测试：等待该通话已排队的轮次处理完（不等待对端断开）。
  Future<void> whenIdle(String callId) async {
    final runtime = _lastSessions[callId];
    if (runtime == null) return;
    await runtime.chain;
    for (var i = 0; i < 3; i++) {
      await Future<void>.delayed(Duration.zero);
    }
  }

  /// 仅供测试：内存中标记为“中途被打断”的句子。
  List<CallUtterance> truncatedUtterancesOf(String callId) =>
      List<CallUtterance>.unmodifiable(
        _lastSessions[callId]?.truncated ?? const <CallUtterance>[],
      );

  /// 仅供测试：最近一次 `CallService.interrupt` 的权威结果。
  InterruptionOutcome? lastInterruptionOutcomeOf(String callId) =>
      _lastSessions[callId]?.lastInterruption;

  // ---------------------------------------------------------------------------
  // 会话建立
  // ---------------------------------------------------------------------------

  Future<_CallSessionRuntime?> _open({
    required String callId,
    required Principal principal,
    required VoiceSocket socket,
  }) async {
    final String validated;
    try {
      validated = validateId(callId, kind: 'call');
    } on FormatException {
      await _reject(socket, FailureCode.invalidArgument);
      return null;
    }
    final got = await _calls.get(callId: validated);
    if (got.isErr) {
      await _reject(socket, FailureCode.notFound);
      return null;
    }
    final session = got.value;
    final AccountId owner;
    try {
      owner = AccountId.parse(principal.accountId);
    } on FormatException {
      await _reject(socket, FailureCode.notFound);
      return null;
    }
    if (session.peerAccountId != owner.value ||
        !await _ownsAi(owner, session.aiId)) {
      await _reject(socket, FailureCode.notFound);
      return null;
    }
    final runtime = _CallSessionRuntime(
      callId: validated,
      principal: principal,
      socket: socket,
      callSession: session,
      ai: session.aiId,
    );
    // ready 先到，客户端据此渲染状态与音色 revision。
    final profile = await _safeProfile(runtime.ai);
    final ready = encodeVoiceControlFrame(
      type: VoiceHostFrameType.ready,
      payload: <String, Object?>{
        'callId': runtime.callId,
        'aiId': runtime.ai.value,
        'state': session.state.name,
        'voice': <String, Object?>{
          'provider': profile?.provider ?? 'unavailable',
          'revision': profile?.revision ?? 0,
        },
      },
    );
    if (!await _sendText(runtime, ready)) return runtime;
    if (session.state == CallState.ended || session.state == CallState.missed) {
      await _sendError(runtime, FailureCode.conflict.name);
      await _close(runtime, 1008, 'call already ended');
    }
    return runtime;
  }

  Future<void> _reject(VoiceSocket socket, FailureCode code) async {
    try {
      await socket.sendText(
        encodeVoiceControlFrame(
          type: VoiceHostFrameType.error,
          payload: <String, Object?>{'code': code.name},
        ),
      );
      await socket.close(1008, 'call not available');
    } catch (_) {
      // 对端可能已断开。
    }
  }

  Future<void> _runSession(_CallSessionRuntime runtime) async {
    try {
      await for (final frame in runtime.socket.frames) {
        if (runtime.closed) break;
        try {
          await _onFrame(runtime, frame);
        } catch (_) {
          await _sendError(runtime, FailureCode.internal.name);
          await _close(runtime, 1011, 'call frame failed');
          break;
        }
      }
    } finally {
      runtime.closed = true;
    }
  }

  // ---------------------------------------------------------------------------
  // 帧分发
  // ---------------------------------------------------------------------------

  Future<void> _onFrame(_CallSessionRuntime runtime, Object? frame) async {
    if (frame is String) {
      if (runtime.pendingBinary != null) {
        // 控制帧必须紧跟在数据体之前；数据体未收齐不得插入控制帧。
        await _sendError(runtime, FailureCode.invalidArgument.name);
        await _close(runtime, 1008, 'binary body incomplete');
        return;
      }
      final parsed = decodeVoiceControlFrame(
        frame,
        allowedTypes: VoiceClientFrameType.all,
      );
      if (parsed.isErr) {
        await _sendError(runtime, FailureCode.invalidArgument.name);
        await _close(runtime, 1008, 'invalid control frame');
        return;
      }
      await _onControl(runtime, parsed.value);
      return;
    }
    if (frame is List<int>) {
      await _onBinary(runtime, frame);
      return;
    }
    await _sendError(runtime, FailureCode.invalidArgument.name);
    await _close(runtime, 1008, 'unsupported frame');
  }

  Future<void> _onControl(
    _CallSessionRuntime runtime,
    VoiceControlFrame frame,
  ) async {
    switch (frame.type) {
      case VoiceClientFrameType.ping:
        await _sendText(
          runtime,
          encodeVoiceControlFrame(
            type: VoiceHostFrameType.pong,
            payload: const <String, Object?>{},
          ),
        );
      case VoiceClientFrameType.callAnswer:
        await _answer(runtime);
      case VoiceClientFrameType.callEnd:
        await _end(runtime);
      case VoiceClientFrameType.callInterrupt:
        await _interrupt(runtime);
      case VoiceClientFrameType.callUtterance:
        await _expectUtterance(runtime, frame);
      case VoiceClientFrameType.callVision:
        await _expectVision(runtime, frame);
      default:
        // room.* 等类型在 1v1 通话会话中不合法。
        await _sendError(runtime, FailureCode.invalidArgument.name);
        await _close(runtime, 1008, 'unsupported control frame');
    }
  }

  Future<void> _onBinary(_CallSessionRuntime runtime, List<int> chunk) async {
    final pending = runtime.pendingBinary;
    if (pending == null) {
      await _sendError(runtime, FailureCode.invalidArgument.name);
      await _close(runtime, 1008, 'unexpected binary frame');
      return;
    }
    if (chunk.length > pending.maxBytes - pending.received) {
      runtime.pendingBinary = null;
      await _sendError(runtime, FailureCode.invalidArgument.name);
      await _close(runtime, 1008, 'binary body too large');
      return;
    }
    pending.builder.add(chunk);
    pending.received += chunk.length;
    if (pending.received < pending.declaredSize) return;
    if (pending.received > pending.declaredSize) {
      runtime.pendingBinary = null;
      await _sendError(runtime, FailureCode.invalidArgument.name);
      await _close(runtime, 1008, 'binary body size mismatch');
      return;
    }
    runtime.pendingBinary = null;
    final bytes = pending.builder.takeBytes();
    final errorCode = pending.errorCode;
    if (errorCode != null) {
      await _sendError(runtime, errorCode);
      return;
    }
    if (pending.type == VoiceClientFrameType.callUtterance) {
      _enqueue(runtime, () => _runUtterance(runtime, bytes, pending.mime!));
    } else {
      _enqueue(
        runtime,
        () => _runVision(runtime, bytes, pending.mime!, pending.longEdge),
      );
    }
  }

  void _enqueue(_CallSessionRuntime runtime, Future<void> Function() task) {
    runtime.chain = runtime.chain.then((_) async {
      if (runtime.closed) return;
      try {
        await task();
      } catch (_) {
        await _sendError(runtime, FailureCode.internal.name);
      }
    });
  }

  // ---------------------------------------------------------------------------
  // 接听 / 结束 / 打断
  // ---------------------------------------------------------------------------

  Future<void> _answer(_CallSessionRuntime runtime) async {
    if (runtime.ended) {
      await _sendError(runtime, FailureCode.conflict.name);
      return;
    }
    if (runtime.callSession.state != CallState.ringing &&
        runtime.callSession.state != CallState.active) {
      await _sendError(runtime, FailureCode.conflict.name);
      await _close(runtime, 1008, 'call already ended');
      return;
    }
    final answered = await _calls.answer(callId: runtime.callId);
    if (answered.isErr) {
      // 30s 未接/已结束由既有 CallService.answer 的 conflict 语义裁决。
      await _sendError(runtime, answered.failureOrNull!.code.name);
      await _close(runtime, 1008, 'call not answerable');
      return;
    }
    runtime.callSession = answered.value;
    await _sendState(runtime, answered.value.state.name);
  }

  Future<void> _end(_CallSessionRuntime runtime) async {
    if (runtime.ended) {
      await _sendError(runtime, FailureCode.conflict.name);
      return;
    }
    runtime.ended = true;
    runtime.generation++;
    final ended = await _calls.end(callId: runtime.callId);
    final session = ended.valueOrNull ?? runtime.callSession;
    runtime.callSession = session;
    await _sendState(runtime, session.state.name);
    // 未接通的通话（ringing → end，用户取消/未接）不生成摘要卡，也不回
    // summary，避免污染私聊历史：摘要卡是“通话结束（已接听）”的产物；
    // 未接来电由既有 missed 状态与通话列表承载。
    if (session.answeredAt == null) {
      await _close(runtime, 1000, 'call ended');
      return;
    }
    final direct = await _directOf(runtime);
    if (direct == null) {
      // 没有本人 AI 私聊时如实报错，不自动创建会话。
      await _sendError(runtime, FailureCode.notFound.name);
      await _close(runtime, 1008, 'call summary unavailable');
      return;
    }
    final revision = await _voiceRevision(runtime.ai);
    final endedAt = session.endedAt ?? _clock.now().toUtc();
    final durationMs = endedAt.difference(session.startedAt).inMilliseconds;
    final topic = _truncateText(runtime.lastUserText ?? '', maxCallTopicChars);
    final appended = await _messages.append(
      conversationId: direct.conversationId,
      senderId: direct.aiAccountId,
      clientMsgId: _summaryClientMsgId(runtime.callId),
      kind: MessageKind.card,
      body: <String, Object?>{
        'type': 'call',
        'callId': runtime.callId,
        'durationMs': durationMs,
        'topic': topic,
        'visionEvidence': runtime.visionEvidence,
        'voiceRevision': revision,
      },
    );
    if (appended.isErr) {
      await _sendError(runtime, FailureCode.internal.name);
      await _close(runtime, 1011, 'summary append failed');
      return;
    }
    final messageId = appended.value.message.messageId;
    await _sendText(
      runtime,
      encodeVoiceControlFrame(
        type: VoiceHostFrameType.summary,
        payload: <String, Object?>{
          'messageId': messageId,
          'durationMs': durationMs,
          'topic': topic,
          'visionEvidence': runtime.visionEvidence,
          'voiceRevision': revision,
        },
      ),
    );
    await _close(runtime, 1000, 'call ended');
  }

  Future<void> _interrupt(_CallSessionRuntime runtime) async {
    if (runtime.ended) return;
    if (runtime.callSession.state != CallState.active) {
      await _sendError(runtime, FailureCode.conflict.name);
      return;
    }
    // 立即置取消位：在途 LLM/TTS 结果返回后据此丢弃，不 await 才删。
    runtime.generation++;
    final active = runtime.activeTurn;
    if (active != null) {
      _markTruncated(runtime, active.text);
      // 权威结果仍来自既有 CallService.interrupt（partialText 已由
      // CallRuntimeDriver.beginAssistantTurn 登记）。
    }
    final outcome = await _calls.interrupt(callId: runtime.callId);
    if (outcome.isOk) runtime.lastInterruption = outcome.value;
    if (runtime.closed) return;
    final seq =
        active?.seq ??
        (runtime.lastSpeechSeq > 0
            ? runtime.lastSpeechSeq
            : runtime.turnSeq + 1);
    await _sendText(
      runtime,
      encodeVoiceControlFrame(
        type: VoiceHostFrameType.interrupted,
        payload: <String, Object?>{
          'seq': seq,
          'marker': callInterruptionMarker,
        },
      ),
    );
  }

  void _markTruncated(_CallSessionRuntime runtime, String text) {
    final trimmed = text.trim();
    if (trimmed.isEmpty) return;
    final duplicate = runtime.truncated.any(
      (utterance) => utterance.text == trimmed && utterance.interrupted,
    );
    if (duplicate) return;
    runtime.truncated.add(
      CallUtterance(
        text: trimmed,
        interrupted: true,
        marker: callInterruptionMarker,
      ),
    );
  }

  // ---------------------------------------------------------------------------
  // 一句语音：ASR → LLM → TTS
  // ---------------------------------------------------------------------------

  Future<void> _expectUtterance(
    _CallSessionRuntime runtime,
    VoiceControlFrame frame,
  ) async {
    final payload = frame.payload;
    final mime = payload['mime'];
    final size = payload['size'];
    if (size is! int || size < 44 || size > maxVoiceUtteranceBytes) {
      // 没有可信的声明长度就无法继续配对数据体，按协议错误关闭。
      await _sendError(runtime, FailureCode.invalidArgument.name);
      await _close(runtime, 1008, 'utterance size invalid');
      return;
    }
    String? errorCode;
    if (mime is! String || !voiceUtteranceMimeTypes.contains(mime)) {
      errorCode = FailureCode.invalidArgument.name;
    }
    if (runtime.ended || runtime.callSession.state != CallState.active) {
      errorCode ??= FailureCode.conflict.name;
    }
    runtime.pendingBinary = _PendingBinary(
      type: VoiceClientFrameType.callUtterance,
      declaredSize: size,
      maxBytes: maxVoiceUtteranceBytes,
      mime: mime is String ? mime : null,
      errorCode: errorCode,
    );
  }

  Future<void> _runUtterance(
    _CallSessionRuntime runtime,
    Uint8List bytes,
    String mime,
  ) async {
    if (runtime.ended) return;
    if (runtime.callSession.state != CallState.active) {
      await _sendError(runtime, FailureCode.conflict.name);
      return;
    }
    final gen = runtime.generation;
    final seq = ++runtime.turnSeq;
    final pcm = PcmAudio.fromWav(bytes);
    if (pcm == null ||
        pcm.duration > maxVoiceUtteranceDuration ||
        pcm.sampleRate < 8000 ||
        pcm.sampleRate > 48000 ||
        pcm.channels < 1 ||
        pcm.channels > 2) {
      await _sendError(runtime, FailureCode.invalidArgument.name);
      return;
    }
    // T4: the per-turn business id is also the LLM request id; ASR/TTS get
    // distinct attempt ids (`_asr`/`_tts`) under the same task.
    final turnTaskId = _requestId(runtime.callId, seq);
    // 1) ASR：失败只提示不可用并继续会话。优先使用该 AI 的 asr 绑定。
    Result<AsrOutcome> asr;
    try {
      asr = await _voice.transcribe(
        ai: runtime.ai,
        audio: bytes,
        usage: VoiceUsageRequest(
          ownerId: runtime.principal.accountId,
          ai: runtime.ai,
          requestId: '${turnTaskId}_asr',
          taskId: turnTaskId,
          origin: 'call',
          budgetLayer: BudgetLayer.b2DeepChat,
          allowDegradedLayer: true,
        ),
      );
    } catch (_) {
      asr = const Ok<AsrOutcome>(AsrOutcome.degraded());
    }
    if (runtime.closed || runtime.generation != gen) return;
    if (asr.isErr) {
      await _sendError(runtime, FailureCode.unavailable.name);
      return;
    }
    final transcript = asr.value.transcript;
    if (asr.value.degraded ||
        transcript == null ||
        transcript.text.trim().isEmpty) {
      await _sendTranscript(runtime, seq, 'user', callAsrUnavailableNotice);
      return;
    }
    final userText = _truncateText(
      transcript.text.trim(),
      maxVoiceTranscriptChars,
    );
    runtime.lastUserText = userText;
    if (!await _sendTranscript(runtime, seq, 'user', userText)) return;
    if (runtime.closed || runtime.generation != gen) return;
    // 2) 人格化文本回复。
    final brain = _brain;
    if (brain == null) {
      await _sendError(runtime, FailureCode.modelUnavailable.name);
      return;
    }
    final direct = await _directOf(runtime);
    if (direct == null) {
      await _sendError(runtime, FailureCode.modelUnavailable.name);
      return;
    }
    final visionContext = runtime.visionSummary;
    // 视觉描述只作本轮临时上下文，用后即清。
    runtime.visionSummary = null;
    Result<String> reply;
    try {
      reply = await brain.reply(
        ownerAccountId: runtime.principal.accountId,
        ai: runtime.ai,
        conversationId: direct.conversationId,
        userText: _truncateText(userText, maxCallUserChars),
        visionSummary: visionContext == null
            ? null
            : _truncateText(visionContext, maxCallVisionSummaryChars),
        requestId: turnTaskId,
      );
    } catch (_) {
      reply = err<String>(FailureCode.modelUnavailable, '通话回复失败');
    }
    if (runtime.closed || runtime.generation != gen) {
      final late = reply.valueOrNull;
      if (late != null) _markTruncated(runtime, late);
      return;
    }
    if (reply.isErr) {
      await _sendError(runtime, FailureCode.modelUnavailable.name);
      return;
    }
    final aiText = _truncateText(reply.value.trim(), maxCallReplyChars);
    if (aiText.isEmpty) {
      await _sendError(runtime, FailureCode.modelUnavailable.name);
      return;
    }
    // 3) TTS：失败只降文字，voice_id 不变。
    final driver = _runtimeDriver;
    driver?.beginAssistantTurn(runtime.callId, aiText);
    runtime.activeTurn = _ActiveTurn(seq: seq, text: aiText);
    Result<SpeechOutcome> spoken;
    try {
      spoken = await _voice.speak(
        ai: runtime.ai,
        text: aiText,
        usage: VoiceUsageRequest(
          ownerId: runtime.principal.accountId,
          ai: runtime.ai,
          requestId: '${turnTaskId}_tts',
          taskId: turnTaskId,
          origin: 'call',
          budgetLayer: BudgetLayer.b2DeepChat,
          allowDegradedLayer: true,
        ),
      );
    } catch (_) {
      spoken = Ok<SpeechOutcome>(
        SpeechOutcome.textOnly(
          text: aiText,
          provider: '',
          voiceId: '',
          downgradeReason: FailureCode.modelUnavailable.name,
        ),
      );
    }
    if (runtime.closed || runtime.generation != gen) {
      _markTruncated(runtime, aiText);
      runtime.activeTurn = null;
      driver?.beginAssistantTurn(runtime.callId, '');
      return;
    }
    final speech = spoken.valueOrNull;
    final audio = speech?.audio;
    final playable =
        speech != null &&
        speech.hasPlayableAudio &&
        audio != null &&
        audio.isNotEmpty &&
        VoiceAudioFormats.clientMimeTypes.contains(speech.mimeType) &&
        audio.length <= maxVoiceUtteranceBytes;
    if (!playable) {
      await _sendTranscript(runtime, seq, 'ai', aiText);
      runtime.activeTurn = null;
      driver?.beginAssistantTurn(runtime.callId, '');
      return;
    }
    if (runtime.closed || runtime.generation != gen) {
      _markTruncated(runtime, aiText);
      runtime.activeTurn = null;
      driver?.beginAssistantTurn(runtime.callId, '');
      return;
    }
    // 4) 先 speech 控制帧，紧接着二进制 mp3；两者成对发出。
    driver?.enqueueTts(runtime.callId, aiText);
    driver?.beginPlayback(runtime.callId);
    final control = encodeVoiceControlFrame(
      type: VoiceHostFrameType.speech,
      payload: <String, Object?>{
        'seq': seq,
        'mime': speech.mimeType,
        'durationMs': speech.duration.inMilliseconds,
        'text': aiText,
        'mouth': callMouthAmplitudes(aiText),
      },
    );
    var sent = false;
    try {
      await runtime.socket.sendText(control);
      await runtime.socket.sendBytes(audio);
      sent = true;
    } catch (_) {
      runtime.closed = true;
    }
    runtime.activeTurn = null;
    driver?.beginAssistantTurn(runtime.callId, '');
    if (!sent) return;
    runtime.lastSpeechSeq = seq;
  }

  // ---------------------------------------------------------------------------
  // 画面理解（仅临时上下文，不写历史/记忆/磁盘/日志）
  // ---------------------------------------------------------------------------

  Future<void> _expectVision(
    _CallSessionRuntime runtime,
    VoiceControlFrame frame,
  ) async {
    final payload = frame.payload;
    if (payload['enabled'] == false) {
      // 客户端显式关闭视觉：忽略帧，仅回执，不要求数据体。
      await _sendVision(runtime, enabled: false);
      return;
    }
    final mime = payload['mime'];
    final size = payload['size'];
    if (size is! int || size < 8 || size > maxVoiceImageBytes) {
      await _sendError(runtime, FailureCode.invalidArgument.name);
      await _close(runtime, 1008, 'vision size invalid');
      return;
    }
    final rawLongEdge = payload['longEdge'] ?? payload['declaredLongEdge'];
    String? errorCode;
    if (mime is! String || !voiceVisionMimeTypes.contains(mime)) {
      errorCode = FailureCode.invalidArgument.name;
    }
    if (rawLongEdge != null &&
        (rawLongEdge is! int ||
            rawLongEdge < 64 ||
            rawLongEdge > maxVoiceImageEdge)) {
      errorCode = FailureCode.invalidArgument.name;
    }
    if (runtime.ended || runtime.callSession.state != CallState.active) {
      errorCode ??= FailureCode.conflict.name;
    }
    runtime.pendingBinary = _PendingBinary(
      type: VoiceClientFrameType.callVision,
      declaredSize: size,
      maxBytes: maxVoiceImageBytes,
      mime: mime is String ? mime : null,
      longEdge: rawLongEdge is int ? rawLongEdge : null,
      errorCode: errorCode,
    );
  }

  Future<void> _runVision(
    _CallSessionRuntime runtime,
    Uint8List bytes,
    String mime,
    int? declaredLongEdge,
  ) async {
    if (runtime.ended) return;
    if (runtime.callSession.state != CallState.active) {
      await _sendError(runtime, FailureCode.conflict.name);
      return;
    }
    final derived = VisionFrameGuard.detectLongEdge(mime: mime, bytes: bytes);
    final longEdge = declaredLongEdge ?? derived ?? 0;
    final invalid = VisionFrameGuard.validate(
      mime: mime,
      bytes: bytes,
      declaredLongEdge: longEdge,
    );
    if (invalid != null) {
      // 坏帧/未脱敏帧一律诚实不可用；绝不外发、绝不入库。
      await _sendVision(runtime, enabled: true, evidence: 'unavailable');
      return;
    }
    final vision = _vision;
    if (vision == null) {
      await _sendVision(runtime, enabled: true, evidence: 'unavailable');
      return;
    }
    Result<VisionDescription> described;
    try {
      // T4: call vision is a per-frame provider attempt under the current turn
      // task id; the attempt id gets a `_vision_<n>` suffix (unique even when
      // the frame arrives before any utterance, where turnSeq is 0).
      final turnTaskId = _requestId(runtime.callId, runtime.turnSeq);
      final visionSeq = ++runtime.visionSeq;
      final usage = VisionUsageRequest(
        ownerId: runtime.principal.accountId,
        ai: runtime.ai,
        requestId: '${turnTaskId}_vision_$visionSeq',
        taskId: turnTaskId,
        origin: 'call',
        budgetLayer: BudgetLayer.b2DeepChat.name,
        allowDegradedLayer: true,
      );
      // 有模型接入绑定的真实实现走上下文端口（owner/AI 来自本通话会话）；
      // 既有实现/假实现继续走无上下文 `describe`，零改动。
      described = vision is MeteredContextualVisionUnderstanding
          ? await vision.describeForMetered(
              ownerAccountId: AccountId.parse(runtime.principal.accountId),
              ai: runtime.ai,
              imageBytes: bytes,
              mime: mime,
              usage: usage,
            )
          : vision is ContextualVisionUnderstanding
          ? await vision.describeFor(
              ownerAccountId: AccountId.parse(runtime.principal.accountId),
              ai: runtime.ai,
              imageBytes: bytes,
              mime: mime,
            )
          : await vision.describe(imageBytes: bytes, mime: mime);
    } catch (_) {
      described = err<VisionDescription>(
        FailureCode.modelUnavailable,
        '视觉理解失败',
      );
    }
    if (runtime.closed) return;
    final description = described.valueOrNull;
    final summary = description?.summary.trim() ?? '';
    if (description == null || summary.isEmpty) {
      await _sendVision(runtime, enabled: true, evidence: 'unavailable');
      return;
    }
    runtime.visionSummary = _truncateText(summary, maxCallVisionSummaryChars);
    runtime.visionEvidence = 'visual_unverified';
    await _sendVision(
      runtime,
      enabled: true,
      summary: runtime.visionSummary,
      evidence: 'visual_unverified',
    );
  }

  // ---------------------------------------------------------------------------
  // 主机 → 客户端帧
  // ---------------------------------------------------------------------------

  Future<bool> _sendText(_CallSessionRuntime runtime, String text) async {
    if (runtime.closed) return false;
    try {
      await runtime.socket.sendText(text);
      return true;
    } catch (_) {
      runtime.closed = true;
      return false;
    }
  }

  Future<void> _sendError(_CallSessionRuntime runtime, String code) async {
    await _sendText(
      runtime,
      encodeVoiceControlFrame(
        type: VoiceHostFrameType.error,
        payload: <String, Object?>{'code': code},
      ),
    );
  }

  Future<bool> _sendState(_CallSessionRuntime runtime, String state) =>
      _sendText(
        runtime,
        encodeVoiceControlFrame(
          type: VoiceHostFrameType.state,
          payload: <String, Object?>{'state': state},
        ),
      );

  Future<bool> _sendTranscript(
    _CallSessionRuntime runtime,
    int seq,
    String role,
    String text,
  ) => _sendText(
    runtime,
    encodeVoiceControlFrame(
      type: VoiceHostFrameType.transcript,
      payload: <String, Object?>{
        'role': role,
        'text': text,
        'seq': seq,
        'final': true,
      },
    ),
  );

  Future<bool> _sendVision(
    _CallSessionRuntime runtime, {
    required bool enabled,
    String? summary,
    String? evidence,
  }) => _sendText(
    runtime,
    encodeVoiceControlFrame(
      type: VoiceHostFrameType.vision,
      payload: <String, Object?>{
        'enabled': enabled,
        'summary': ?summary,
        'evidence': ?evidence,
      },
    ),
  );

  Future<void> _close(
    _CallSessionRuntime runtime,
    int code,
    String reason,
  ) async {
    if (runtime.closed) return;
    runtime.closed = true;
    try {
      await runtime.socket.close(code, reason);
    } catch (_) {
      // 对端可能已断开。
    }
  }

  // ---------------------------------------------------------------------------
  // 数据查询
  // ---------------------------------------------------------------------------

  CallRuntimeDriver? get _runtimeDriver => switch (_calls) {
    final CallRuntimeDriver driver => driver,
    _ => null,
  };

  Future<bool> _ownsAi(AccountId owner, AiId ai) async {
    final rows = await _database.query(
      '''
SELECT 1 FROM ai_profile p
JOIN account a ON a.id=p.account_id AND a.kind='ai' AND a.disabled=0
JOIN ai_operator o ON o.ai_id=a.id
JOIN account owner ON owner.id=o.operator_id AND owner.kind='human' AND owner.disabled=0
WHERE p.id=? AND o.operator_id=?
''',
      <Object?>[ai.value, owner.value],
    );
    return rows.isNotEmpty;
  }

  Future<VoiceProfile?> _safeProfile(AiId ai) async {
    try {
      final profile = await _profiles.get(ai: ai);
      return profile.valueOrNull;
    } catch (_) {
      return null;
    }
  }

  Future<int> _voiceRevision(AiId ai) async {
    final profile = await _safeProfile(ai);
    return profile?.revision ?? 0;
  }

  Future<({String conversationId, String aiAccountId})?> _directOf(
    _CallSessionRuntime runtime,
  ) => runtime.directLookup ??= _loadDirect(runtime);

  Future<({String conversationId, String aiAccountId})?> _loadDirect(
    _CallSessionRuntime runtime,
  ) async {
    try {
      final identity = await _database.query(
        '''
SELECT p.account_id AS ai_account
FROM ai_profile p
JOIN account a ON a.id=p.account_id AND a.kind='ai' AND a.disabled=0
JOIN ai_operator o ON o.ai_id=a.id
JOIN account owner ON owner.id=o.operator_id AND owner.kind='human' AND owner.disabled=0
WHERE p.id=? AND o.operator_id=?
''',
        <Object?>[runtime.ai.value, runtime.principal.accountId],
      );
      if (identity.length != 1) return null;
      final aiAccountId = identity.single['ai_account'];
      if (aiAccountId is! String) return null;
      final owner = runtime.principal.accountId;
      final low = owner.compareTo(aiAccountId) < 0 ? owner : aiAccountId;
      final high = owner.compareTo(aiAccountId) < 0 ? aiAccountId : owner;
      final direct = await _database.query(
        'SELECT id FROM direct_conversations WHERE account_low=? AND account_high=?',
        <Object?>[low, high],
      );
      if (direct.length != 1) return null;
      final conversationId = direct.single['id'];
      if (conversationId is! String) return null;
      final resolved = (
        conversationId: conversationId,
        aiAccountId: aiAccountId,
      );
      runtime.direct = resolved;
      return resolved;
    } catch (_) {
      return null;
    }
  }

  // ---------------------------------------------------------------------------
  // 文本/ID 辅助
  // ---------------------------------------------------------------------------

  /// 摘要卡幂等键：固定 `call-summary:<callId>`；超长 callId 用哈希兜底
  /// （MessageStore 的 clientMsgId 上限 64，且幂等性不受影响）。
  String _summaryClientMsgId(String callId) {
    final plain = 'call-summary:$callId';
    if (plain.length <= 64) return plain;
    final digest = sha256.convert(utf8.encode(callId)).toString();
    return 'call-summary:${digest.substring(0, 40)}';
  }

  /// 单轮请求序号（长度固定、符合 validateId；与 callId 强绑定）。
  String _requestId(String callId, int seq) {
    final digest = sha256.convert(utf8.encode(callId)).toString();
    return 'call_${digest.substring(0, 16)}_$seq';
  }

  /// 按 Unicode 码点截断，不产生半个代理对。
  String _truncateText(String text, int maxChars) {
    if (maxChars <= 0) return '';
    final runes = text.runes.toList(growable: false);
    if (runes.length <= maxChars) return text;
    return String.fromCharCodes(runes.take(maxChars));
  }
}

/// 一条通话会话的进程内运行时状态。不含任何音视频字节的持久化。
final class _CallSessionRuntime {
  _CallSessionRuntime({
    required this.callId,
    required this.principal,
    required this.socket,
    required this.callSession,
    required this.ai,
  });

  final String callId;
  final Principal principal;
  final VoiceSocket socket;
  final AiId ai;
  CallSession callSession;

  bool closed = false;
  bool ended = false;

  /// 取消位：每次打断/结束自增；在途 LLM/TTS 结果据此丢弃。
  int generation = 0;
  int turnSeq = 0;
  int lastSpeechSeq = 0;

  /// Per-call vision frame counter (T4 attempt id suffix).
  int visionSeq = 0;

  String? lastUserText;
  String? visionSummary;
  String visionEvidence = 'unavailable';
  ({String conversationId, String aiAccountId})? direct;
  Future<({String conversationId, String aiAccountId})?>? directLookup;
  _PendingBinary? pendingBinary;
  _ActiveTurn? activeTurn;
  InterruptionOutcome? lastInterruption;
  final List<CallUtterance> truncated = <CallUtterance>[];
  Future<void> chain = Future<void>.value();
}

/// 一次 AI 发言的在途状态（打断时据此标记截断）。
final class _ActiveTurn {
  const _ActiveTurn({required this.seq, required this.text});

  final int seq;
  final String text;
}

/// 等待配对二进制数据体的控制帧状态。
final class _PendingBinary {
  _PendingBinary({
    required this.type,
    required this.declaredSize,
    required this.maxBytes,
    this.mime,
    this.longEdge,
    this.errorCode,
  });

  final String type;
  final int declaredSize;
  final int maxBytes;
  final String? mime;
  final int? longEdge;

  /// 数据体收齐后要回的错误码（例如非 active 状态下的语音帧）。
  final String? errorCode;
  final BytesBuilder builder = BytesBuilder(copy: true);
  int received = 0;
}

/// 默认装配入口：宿主没有可用的模型运行时时返回 null（通话只降文字/不可用）。
///
/// 生产实现基于 `StatelessOwnerChat` + `BindingMatrix` 的本人 AI 人格与绑定；
/// 测试直接注入 Fake，不经过本函数。
CallBrain? buildCallBrain({
  required Database database,
  required ColumnCipher cipher,
  required Clock clock,
  required StatelessOwnerChat? chat,
  CallAuthorizationVersionResolver? authorizationVersionResolver,
}) {
  if (chat == null) return null;
  return StatelessCallBrain(
    database: database,
    chat: chat,
    requestTimeClock: RequestTimeClock(clock: clock),
    authorizationVersionResolver: authorizationVersionResolver,
  );
}
