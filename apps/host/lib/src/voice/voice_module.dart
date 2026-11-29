/// 语音模块（M08）。
///
/// 装配并登记三个宿主服务：[VoiceProfiles]、[VoiceGateway]、[CallService]，
/// 并声明语音 HTTP 路由（音色档案读取、短期试听票据、1v1 通话生命周期）。
///
/// 真实 TTS/ASR 厂商适配器、客户端 UI 与音频处理不在本模块；装配处通过
/// [VoiceModule.persistent] 注入 SQLite 存储与真实适配器。
library;

import 'dart:async';
import 'dart:convert';

import 'package:crypto/crypto.dart';
import 'package:jingyu_core/jingyu_core.dart';
import 'package:jingyu_host_kit/jingyu_host_kit.dart';
import 'package:jingyu_protocol/jingyu_protocol.dart';

import '../storage/database.dart';
import 'calls.dart';
import 'sqlite_calls.dart';
import 'sqlite_voice_profiles.dart';
import 'voice_audio.dart';
import 'voice_gateway.dart';
import 'voice_ownership.dart';
import 'voice_profiles.dart';

/// 本机语音厂商配置状态（只暴露布尔/固定标签，绝不含密钥或端点令牌）。
class VoiceVendorStatus {
  const VoiceVendorStatus({
    this.provider = 'doubao',
    this.ttsConfigured = false,
    this.asrConfigured = false,
    this.defaultSpeakerConfigured = false,
  });

  static const VoiceVendorStatus unconfigured = VoiceVendorStatus();

  final String provider;
  final bool ttsConfigured;
  final bool asrConfigured;
  final bool defaultSpeakerConfigured;

  bool get fullyConfigured =>
      ttsConfigured && asrConfigured && defaultSpeakerConfigured;

  Map<String, Object?> toJson() => {
        'provider': provider,
        'ttsConfigured': ttsConfigured,
        'asrConfigured': asrConfigured,
        'defaultSpeakerConfigured': defaultSpeakerConfigured,
      };
}

/// 语音宿主模块。
class VoiceModule extends HostModule {
  VoiceModule._({
    required this.profiles,
    required this.gateway,
    required this.calls,
    required Duration sweepInterval,
    this.authenticate,
    this.ownership,
    this.vendorStatus = VoiceVendorStatus.unconfigured,
  }) : _sweepInterval = sweepInterval;

  factory VoiceModule({
    VoiceProfiles? profiles,
    VoiceGateway? gateway,
    CallService? calls,
    Clock clock = const SystemClock(),
    TtsAdapter? tts,
    AsrAdapter? asr,
    Duration sweepInterval = const Duration(seconds: 1),
    Authenticator? authenticate,
    VoiceOwnership? ownership,
    VoiceProfileDefaults? defaultVoice,
    VoiceVendorStatus vendorStatus = VoiceVendorStatus.unconfigured,
  }) {
    final resolvedProfiles = profiles ?? InMemoryVoiceProfiles(clock: clock);
    return VoiceModule._(
      profiles: resolvedProfiles,
      gateway:
          gateway ??
          VoiceGateway(
            profiles: resolvedProfiles,
            tts: tts ?? const UnavailableTtsAdapter(),
            asr: asr ?? const UnavailableAsrAdapter(),
            clock: clock,
            defaultBinding: defaultVoice,
          ),
      calls: calls ?? InMemoryCallService(clock: clock),
      sweepInterval: sweepInterval,
      authenticate: authenticate,
      ownership: ownership,
      vendorStatus: vendorStatus,
    );
  }

  /// 装配准备：用 SQLite 存储版本构建模块（宿主装配时一行接入）。
  ///
  /// `database` 由 StorageModule 提供，且已应用 `voiceMigrations`（700–799）。
  factory VoiceModule.persistent({
    required Database database,
    Clock clock = const SystemClock(),
    TtsAdapter? tts,
    AsrAdapter? asr,
    Duration sweepInterval = const Duration(seconds: 1),
    Authenticator? authenticate,
    VoiceOwnership? ownership,
    VoiceProfileDefaults? defaultVoice,
    VoiceVendorStatus vendorStatus = VoiceVendorStatus.unconfigured,
  }) {
    final resolvedProfiles = SqliteVoiceProfiles(
      database: database,
      clock: clock,
    );
    return VoiceModule._(
      profiles: resolvedProfiles,
      gateway: VoiceGateway(
        profiles: resolvedProfiles,
        tts: tts ?? const UnavailableTtsAdapter(),
        asr: asr ?? const UnavailableAsrAdapter(),
        clock: clock,
        defaultBinding: defaultVoice,
      ),
      calls: SqliteCallService(database: database, clock: clock),
      sweepInterval: sweepInterval,
      authenticate: authenticate,
      ownership: ownership ?? DatabaseVoiceOwnership(database),
      vendorStatus: vendorStatus,
    );
  }

  final VoiceProfiles profiles;
  final VoiceGateway gateway;
  final CallService calls;

  /// 可选的二次认证：核对 live bearer 与管线注入的 principal 一致。
  final Authenticator? authenticate;

  /// AI 归属判定；缺失时按 fail-closed 拒绝（404）。
  final VoiceOwnership? ownership;

  /// 本机语音厂商配置状态（只暴露布尔与固定标签）。
  final VoiceVendorStatus vendorStatus;

  static const int maxSpeechTextChars = 500;
  static const int maxSpeechBytes = 2 * 1024 * 1024;
  static const int maxTranscriptionBytes = 2 * 1024 * 1024;
  static const Set<String> transcriptionMimeTypes = {
    'audio/wav',
    'audio/x-wav',
    'audio/wave',
    'audio/pcm',
    'audio/L16',
    'audio/raw',
  };

  final Duration _sweepInterval;
  Timer? _sweepTimer;

  @override
  String get name => 'voice';

  @override
  List<String> get dependsOn => const <String>['models'];

  @override
  Future<void> configure(HostServices services) async {
    services.provide<VoiceProfiles>(profiles, owner: name);
    services.provide<VoiceGateway>(gateway, owner: name);
    services.provide<CallService>(calls, owner: name);
  }

  @override
  void mount(Router router) {
    router.get(Routes.aiVoiceProfile, _readProfile);
    router.post(Routes.aiVoiceTicket, _issueTicket);
    router.get(Routes.voiceCallList, _listCalls);
    router.post(Routes.voiceCalls, _createCall);
    router.get(Routes.voiceCall, _readCall);
    router.post(Routes.voiceCallAnswer, _answerCall);
    router.post(Routes.voiceCallEnd, _endCall);
    router.post(Routes.voiceCallInterrupt, _interruptCall);
    router.post(Routes.conversationAiVoice, _speakConversationAiVoice);
    router.post(Routes.voiceTranscription, _transcribeVoiceAudio);
    router.get(Routes.voiceVendorStatus, _readVendorStatus);
  }

  @override
  Future<void> start() async {
    if (_sweepInterval <= Duration.zero) return;
    _sweepTimer = Timer.periodic(_sweepInterval, (_) async {
      try {
        await calls.sweepMissed();
      } catch (_) {
        // 下一 tick 重试；扫描失败不能拖垮宿主。
      }
    });
  }

  @override
  Future<void> stop() async {
    _sweepTimer?.cancel();
    _sweepTimer = null;
  }

  // ---- 路由辅助 ----

  HostResponse _unauthenticated() => HostResponse.failure(
    const Failure(FailureCode.unauthenticated, 'Authentication required'),
  );

  HostResponse _invalid() => HostResponse.failure(
    const Failure(FailureCode.invalidArgument, 'Invalid input'),
  );

  HostResponse _hidden() =>
      HostResponse.failure(const Failure(FailureCode.notFound, 'Not found'));

  bool _isEmptyBody(HostRequest request) {
    final body = request.body;
    if (body == null) return true;
    return body is Map && body.isEmpty;
  }

  Future<Principal?> _principal(HostRequest request) async {
    final principal = request.principal;
    if (principal == null) return null;
    final live = authenticate;
    if (live != null) {
      final current = await live(request);
      if (current == null ||
          current.accountId != principal.accountId ||
          current.deviceId != principal.deviceId) {
        return null;
      }
    }
    return principal;
  }

  Future<bool> _owns(AccountId owner, AiId ai) async {
    final gate = ownership;
    if (gate == null) return false;
    return gate.ownsAi(owner: owner, ai: ai);
  }

  Future<Result<CallSession>> _authorizeCall(
    HostRequest request,
    Principal principal,
  ) async {
    final String callId;
    try {
      callId = validateId(request.pathParams['callId'] ?? '', kind: 'call');
    } on FormatException {
      return err<CallSession>(FailureCode.invalidArgument, 'call_id 非法');
    }
    final got = await calls.get(callId: callId);
    if (got.isErr) {
      // 不存在与无权看统一 404，避免探测。
      return err<CallSession>(FailureCode.notFound, '通话不存在');
    }
    final owner = AccountId.parse(principal.accountId);
    if (!await _owns(owner, got.value.aiId)) {
      return err<CallSession>(FailureCode.notFound, '通话不存在');
    }
    return got;
  }

  Future<HostResponse> _readProfile(HostRequest request) async {
    final principal = await _principal(request);
    if (principal == null) return _unauthenticated();
    final AiId ai;
    final AccountId owner;
    try {
      ai = AiId.parse(request.pathParams['aiId'] ?? '');
      owner = AccountId.parse(principal.accountId);
    } on FormatException {
      return _invalid();
    }
    if (request.query.isNotEmpty || !_isEmptyBody(request)) return _invalid();
    if (!await _owns(owner, ai)) return _hidden();
    final result = await profiles.get(ai: ai);
    if (result.isErr) return _hidden();
    return HostResponse.ok(result.value.toJson());
  }

  Future<HostResponse> _issueTicket(HostRequest request) async {
    final principal = await _principal(request);
    if (principal == null) return _unauthenticated();
    final AiId ai;
    final AccountId owner;
    try {
      ai = AiId.parse(request.pathParams['aiId'] ?? '');
      owner = AccountId.parse(principal.accountId);
    } on FormatException {
      return _invalid();
    }
    if (request.query.isNotEmpty || !_isEmptyBody(request)) return _invalid();
    if (!await _owns(owner, ai)) return _hidden();
    final result = await gateway.issueTicket(
      ai: ai,
      ownerAccountId: owner.value,
    );
    if (result.isErr) return _hidden();
    return HostResponse.ok(result.value.toJson());
  }

  Future<HostResponse> _createCall(HostRequest request) async {
    final principal = await _principal(request);
    if (principal == null) return _unauthenticated();
    if (request.query.isNotEmpty) return _invalid();
    final body = request.jsonObject();
    if (body is Err<Map<String, Object?>>) return _invalid();
    final json = body.value;
    const fields = {'callId', 'aiId'};
    if (json.length != fields.length ||
        json.keys.any((key) => !fields.contains(key))) {
      return _invalid();
    }
    final rawCallId = json['callId'];
    final rawAi = json['aiId'];
    if (rawCallId is! String || rawAi is! String) return _invalid();
    final String callId;
    final AiId ai;
    final AccountId owner;
    try {
      callId = validateId(rawCallId, kind: 'call');
      ai = AiId.parse(rawAi);
      owner = AccountId.parse(principal.accountId);
    } on FormatException {
      return _invalid();
    }
    if (!await _owns(owner, ai)) return _hidden();
    final result = await calls.start(
      callId: callId,
      ai: ai,
      peerAccountId: owner.value,
    );
    return HostResponse.fromResult(result, (session) => session.toJson());
  }

  /// 只读通话列表：仅返回当前账号发起的通话元数据（存储按 peer 过滤）。
  ///
  /// query 仅允许 `status`/`limit`/`before`；只读，不产生任何音频/转写，
  /// 也不做应答/结束等写操作。
  Future<HostResponse> _listCalls(HostRequest request) async {
    final principal = await _principal(request);
    if (principal == null) return _unauthenticated();
    if (!_isEmptyBody(request)) return _invalid();
    const allowed = {'status', 'limit', 'before'};
    if (request.query.keys.any((key) => !allowed.contains(key))) {
      return _invalid();
    }
    CallState? status;
    if (request.query.containsKey('status')) {
      final raw = request.query['status'];
      for (final value in CallState.values) {
        if (value.name == raw) status = value;
      }
      if (status == null) return _invalid();
    }
    var limit = 50;
    if (request.query.containsKey('limit')) {
      final parsed = int.tryParse(request.query['limit'] ?? '');
      if (parsed == null || parsed < 1 || parsed > 100) return _invalid();
      limit = parsed;
    }
    DateTime? before;
    if (request.query.containsKey('before')) {
      before = DateTime.tryParse(request.query['before'] ?? '');
      if (before == null) return _invalid();
    }
    final result = await calls.list(
      accountId: principal.accountId,
      status: status,
      before: before,
      limit: limit,
    );
    if (result.isErr) return HostResponse.failure(result.failureOrNull!);
    return HostResponse.ok({
      'calls': [for (final session in result.value) session.toJson()],
    });
  }

  Future<HostResponse> _readCall(HostRequest request) async {
    final principal = await _principal(request);
    if (principal == null) return _unauthenticated();
    if (request.query.isNotEmpty || !_isEmptyBody(request)) return _invalid();
    final authorized = await _authorizeCall(request, principal);
    if (authorized.isErr) {
      return HostResponse.failure(authorized.failureOrNull!);
    }
    return HostResponse.ok(authorized.value.toJson());
  }

  Future<HostResponse> _answerCall(HostRequest request) async {
    final principal = await _principal(request);
    if (principal == null) return _unauthenticated();
    if (request.query.isNotEmpty || !_isEmptyBody(request)) return _invalid();
    final authorized = await _authorizeCall(request, principal);
    if (authorized.isErr) {
      return HostResponse.failure(authorized.failureOrNull!);
    }
    final result = await calls.answer(callId: authorized.value.callId);
    return HostResponse.fromResult(result, (session) => session.toJson());
  }

  Future<HostResponse> _endCall(HostRequest request) async {
    final principal = await _principal(request);
    if (principal == null) return _unauthenticated();
    if (request.query.isNotEmpty || !_isEmptyBody(request)) return _invalid();
    final authorized = await _authorizeCall(request, principal);
    if (authorized.isErr) {
      return HostResponse.failure(authorized.failureOrNull!);
    }
    final result = await calls.end(callId: authorized.value.callId);
    return HostResponse.fromResult(result, (session) => session.toJson());
  }

  Future<HostResponse> _interruptCall(HostRequest request) async {
    final principal = await _principal(request);
    if (principal == null) return _unauthenticated();
    if (request.query.isNotEmpty || !_isEmptyBody(request)) return _invalid();
    final authorized = await _authorizeCall(request, principal);
    if (authorized.isErr) {
      return HostResponse.failure(authorized.failureOrNull!);
    }
    final result = await calls.interrupt(callId: authorized.value.callId);
    return HostResponse.fromResult(result, (outcome) => outcome.toJson());
  }

  static final RegExp _control = RegExp(r'[\x00-\x1f\x7f]');

  /// 某段本人 AI 私聊：用该 AI 的固定音色朗读一段文本。
  ///
  /// 只接受已授权的 owner-AI 私聊会话；AI 归属从 canonical 授权表解析，
  /// 不存在/未授权/已撤销统一 404（不泄露他人 AI）。响应只含音频字节与摘要，
  /// 绝不含厂商 key；音频不落盘。
  Future<HostResponse> _speakConversationAiVoice(HostRequest request) async {
    final principal = await _principal(request);
    if (principal == null) return _unauthenticated();
    if (request.query.isNotEmpty) return _invalid();
    final body = request.jsonObject();
    if (body is Err<Map<String, Object?>>) return _invalid();
    final json = body.value;
    final text = json['text'];
    if (json.length != 1 ||
        text is! String ||
        text.trim().isEmpty ||
        text.trim().length > maxSpeechTextChars ||
        _control.hasMatch(text)) {
      return _invalid();
    }
    final String conversationId;
    final AccountId owner;
    try {
      conversationId = ConversationId.parse(
        request.pathParams['conversationId'] ?? '',
      ).value;
      owner = AccountId.parse(principal.accountId);
    } on FormatException {
      return _invalid();
    }
    final gate = ownership;
    if (gate == null) return _hidden();
    final ai = await gate.aiForConversation(
      owner: owner,
      conversationId: conversationId,
    );
    if (ai == null) return _hidden();
    final spoken = await gateway.speak(ai: ai, text: text.trim());
    if (spoken.isErr) {
      final failure = spoken.failureOrNull!;
      // 没有音色档案/默认绑定时不算"服务器错误"，按语音未配置回复。
      return HostResponse.failure(
        failure.code == FailureCode.notFound
            ? const Failure(FailureCode.modelUnavailable, '语音未配置')
            : failure,
      );
    }
    final outcome = spoken.value;
    final audio = outcome.audio;
    if (!outcome.hasPlayableAudio ||
        audio == null ||
        !VoiceAudioFormats.clientMimeTypes.contains(outcome.mimeType)) {
      return HostResponse.failure(
        const Failure(FailureCode.modelUnavailable, '语音暂不可用，请使用文字'),
      );
    }
    if (audio.length > maxSpeechBytes) {
      return HostResponse.failure(
        const Failure(FailureCode.modelUnavailable, '语音过长，请缩短文字'),
      );
    }
    return HostResponse.ok({
      'mime': outcome.mimeType,
      'size': audio.length,
      'sha256': sha256.convert(audio).toString(),
      'dataBase64': base64Encode(audio),
      'durationMs': outcome.duration.inMilliseconds,
    });
  }

  /// 当前账号的语音转写：上传有界 WAV/PCM 字节，返回识别文本。
  ///
  /// 不落盘原始音频、不记录内容；厂商未配置/失败返回明确的 unavailable，
  /// 原始音频不会被回显。
  Future<HostResponse> _transcribeVoiceAudio(HostRequest request) async {
    final principal = await _principal(request);
    if (principal == null) return _unauthenticated();
    if (request.query.isNotEmpty) return _invalid();
    final body = request.jsonObject();
    if (body is Err<Map<String, Object?>>) return _invalid();
    final json = body.value;
    const fields = {'mime', 'size', 'sha256', 'dataBase64'};
    if (json.length != fields.length ||
        json.keys.any((key) => !fields.contains(key))) {
      return _invalid();
    }
    final mime = json['mime'];
    final size = json['size'];
    final digest = json['sha256'];
    final encoded = json['dataBase64'];
    if (mime is! String ||
        !transcriptionMimeTypes.contains(mime) ||
        size is! int ||
        size < 2 ||
        size > maxTranscriptionBytes ||
        digest is! String ||
        !RegExp(r'^[0-9a-f]{64}$').hasMatch(digest) ||
        encoded is! String) {
      return _invalid();
    }
    final List<int> audio;
    try {
      audio = base64Decode(encoded);
    } on FormatException {
      return _invalid();
    }
    if (audio.length != size ||
        base64Encode(audio) != encoded ||
        sha256.convert(audio).toString() != digest) {
      return _invalid();
    }
    final result = await gateway.transcribeAudio(audio: audio);
    if (result.isErr) return _invalid();
    final outcome = result.value;
    final transcript = outcome.transcript;
    if (outcome.degraded || transcript == null) {
      return HostResponse.failure(
        const Failure(FailureCode.unavailable, '转写暂不可用'),
      );
    }
    return HostResponse.ok(transcript.toJson());
  }

  /// 本机语音厂商配置状态：只返回布尔与固定标签，不含密钥/端点令牌。
  Future<HostResponse> _readVendorStatus(HostRequest request) async {
    final principal = await _principal(request);
    if (principal == null) return _unauthenticated();
    if (request.query.isNotEmpty || !_isEmptyBody(request)) return _invalid();
    return HostResponse.ok(vendorStatus.toJson());
  }
}
