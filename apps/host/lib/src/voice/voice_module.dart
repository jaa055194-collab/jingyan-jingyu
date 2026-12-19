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

import '../runtime/single_flight_tick.dart';
import '../storage/database.dart';
import 'calls.dart';
import 'sqlite_calls.dart';
import 'sqlite_voice_profiles.dart';
import 'voice_audio.dart';
import 'voice_gateway.dart';
import 'voice_ownership.dart';
import 'voice_profiles.dart';
import 'voice_workbench.dart';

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

  /// 装配准备：由装配处显式提供同一组（profiles/gateway/calls）实例，便于通话
  /// 实时管线与群语音房等旁路服务复用同一音色档案与厂商适配器（阶段七）。
  factory VoiceModule.explicit({
    required VoiceProfiles profiles,
    required VoiceGateway gateway,
    required CallService calls,
    Duration sweepInterval = const Duration(seconds: 1),
    Authenticator? authenticate,
    VoiceOwnership? ownership,
    VoiceVendorStatus vendorStatus = VoiceVendorStatus.unconfigured,
  }) => VoiceModule._(
    profiles: profiles,
    gateway: gateway,
    calls: calls,
    sweepInterval: sweepInterval,
    authenticate: authenticate,
    ownership: ownership,
    vendorStatus: vendorStatus,
  );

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
  final SingleFlightTick _sweepTick = SingleFlightTick('voice.sweepMissed');
  int _usageRequestSeq = 0;

  /// Host-generated attempt id for TTS paths with no client/business task id
  /// (owner read-aloud and workbench preview). Unique per process; the ledger
  /// owns the budget day and the gateway clock owns `startedAtUtc`.
  String _nextUsageRequestId(String prefix) {
    final micros = DateTime.now().toUtc().microsecondsSinceEpoch;
    return '${prefix}_${micros}_${++_usageRequestSeq}';
  }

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
    // 阶段七音色工作台（FR-31，契约 §3.4）：只追加，不改既有路由语义。
    // `Routes.aiVoiceProfile` 与既有只读 GET 同路径，按方法区分。
    router.post(Routes.aiVoiceProfile, _createVoiceProfile);
    router.get(Routes.aiVoiceProfileHistory, _readVoiceProfileHistory);
    router.post(Routes.aiVoiceProfileParams, _stageVoiceProfileParams);
    router.post(Routes.aiVoiceProfileApply, _applyVoiceProfileParams);
    router.post(Routes.aiVoiceProfileRollback, _rollbackVoiceProfile);
    router.get(Routes.aiVoiceProfileConsents, _readVoiceProfileConsents);
    router.delete(Routes.aiVoiceProfile, _deleteVoiceProfile);
    router.post(Routes.aiVoiceProfileSamples, _importVoiceProfileSample);
    router.post(Routes.aiVoiceProfilePreview, _previewVoiceProfile);
    router.get(Routes.voiceAccountVoices, _readAccountVoices);
  }

  @override
  Future<void> start() async {
    if (_sweepInterval <= Duration.zero) return;
    _sweepTimer = Timer.periodic(_sweepInterval, (_) {
      unawaited(_sweepTick.run(calls.sweepMissed));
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
    // T4: read-aloud is an owner-private media call. No client task id exists
    // on this route, so the host mints a unique attempt id; the business task
    // is this read-aloud request.
    final usageId = _nextUsageRequestId('tts_conversation');
    final spoken = await gateway.speak(
      ai: ai,
      text: text.trim(),
      usage: VoiceUsageRequest(
        ownerId: owner.value,
        ai: ai,
        requestId: usageId,
        taskId: usageId,
        origin: 'owner',
        budgetLayer: BudgetLayer.b2DeepChat,
        allowDegradedLayer: true,
      ),
    );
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

  // ---- 音色工作台（FR-31，契约 §3.4）----

  /// 工作台路由已认证的 AI 归属结果。
  ///
  /// 只有当前账号拥有该 AI 才继续；未登录统一 401，非法标识 400，非本人 AI
  /// 与不存在一样回 404（防探测）。
  Future<Result<AiId>> _authorizeWorkbenchAi(HostRequest request) async {
    final principal = await _principal(request);
    if (principal == null) {
      return err<AiId>(FailureCode.unauthenticated, 'Authentication required');
    }
    if (request.query.isNotEmpty) {
      return err<AiId>(FailureCode.invalidArgument, '查询参数不受支持');
    }
    try {
      final ai = AiId.parse(request.pathParams['aiId'] ?? '');
      final owner = AccountId.parse(principal.accountId);
      if (!await _owns(owner, ai)) {
        return err<AiId>(FailureCode.notFound, 'Not found');
      }
      return Ok<AiId>(ai);
    } on FormatException {
      return err<AiId>(FailureCode.invalidArgument, '标识非法');
    }
  }

  /// 创建工作台音色档案并立即激活（重复创建 409）。
  Future<HostResponse> _createVoiceProfile(HostRequest request) async {
    final authorized = await _authorizeWorkbenchAi(request);
    if (authorized.isErr) {
      return HostResponse.failure(authorized.failureOrNull!);
    }
    final body = request.jsonObject();
    if (body is Err<Map<String, Object?>>) return _invalid();
    final draft = parseVoiceProfileDraft(body.value);
    if (draft.isErr) return HostResponse.failure(draft.failureOrNull!);
    final value = draft.value;
    final created = await profiles.create(
      ai: authorized.value,
      provider: value.provider,
      model: value.model,
      voiceId: value.voiceId,
      consentRef: value.consentRef,
      grantedBy: value.grantedBy,
      params: value.params,
    );
    return HostResponse.fromResult(created, (profile) => profile.toJson());
  }

  /// revision 历史（只读；不含音频/正文）。
  Future<HostResponse> _readVoiceProfileHistory(HostRequest request) async {
    final authorized = await _authorizeWorkbenchAi(request);
    if (authorized.isErr) {
      return HostResponse.failure(authorized.failureOrNull!);
    }
    if (!_isEmptyBody(request)) return _invalid();
    final history = await profiles.history(ai: authorized.value);
    if (history.isErr) return HostResponse.failure(history.failureOrNull!);
    return HostResponse.ok({
      'revisions': [
        for (final revision in history.value) revision.toJson(),
      ],
    });
  }

  /// 登记待生效参数（stage）；句边界前不改变当前 revision。
  Future<HostResponse> _stageVoiceProfileParams(HostRequest request) async {
    final authorized = await _authorizeWorkbenchAi(request);
    if (authorized.isErr) {
      return HostResponse.failure(authorized.failureOrNull!);
    }
    final body = request.jsonObject();
    if (body is Err<Map<String, Object?>>) return _invalid();
    final params = parseStageParamsBody(body.value);
    if (params.isErr) return HostResponse.failure(params.failureOrNull!);
    final staged = await profiles.stageParams(
      ai: authorized.value,
      params: params.value,
    );
    return HostResponse.fromResult(staged, (profile) => profile.toJson());
  }

  /// 句边界：把待生效参数提升为当前 revision。
  Future<HostResponse> _applyVoiceProfileParams(HostRequest request) async {
    final authorized = await _authorizeWorkbenchAi(request);
    if (authorized.isErr) {
      return HostResponse.failure(authorized.failureOrNull!);
    }
    if (!_isEmptyBody(request)) return _invalid();
    final applied = await profiles.applyAtSentenceBoundary(
      ai: authorized.value,
    );
    return HostResponse.fromResult(applied, (profile) => profile.toJson());
  }

  /// 回滚到历史 revision：仍只是 stage，需要随后 apply 才在句边界生效。
  Future<HostResponse> _rollbackVoiceProfile(HostRequest request) async {
    final authorized = await _authorizeWorkbenchAi(request);
    if (authorized.isErr) {
      return HostResponse.failure(authorized.failureOrNull!);
    }
    final body = request.jsonObject();
    if (body is Err<Map<String, Object?>>) return _invalid();
    final json = body.value;
    if (json.length != 1 || !json.containsKey('revision')) return _invalid();
    final revision = parseRollbackRevision(json['revision']);
    if (revision.isErr) return HostResponse.failure(revision.failureOrNull!);
    final rolled = await profiles.rollback(
      ai: authorized.value,
      revision: revision.value,
    );
    return HostResponse.fromResult(rolled, (profile) => profile.toJson());
  }

  /// 同意声明记录：删除档案后仍可读（FR-31）。
  Future<HostResponse> _readVoiceProfileConsents(HostRequest request) async {
    final authorized = await _authorizeWorkbenchAi(request);
    if (authorized.isErr) {
      return HostResponse.failure(authorized.failureOrNull!);
    }
    if (!_isEmptyBody(request)) return _invalid();
    final consents = await profiles.consents(ai: authorized.value);
    if (consents.isErr) return HostResponse.failure(consents.failureOrNull!);
    return HostResponse.ok({
      'consents': [for (final consent in consents.value) consent.toJson()],
    });
  }

  /// 删除档案与音频引用，保留同意记录。
  Future<HostResponse> _deleteVoiceProfile(HostRequest request) async {
    final authorized = await _authorizeWorkbenchAi(request);
    if (authorized.isErr) {
      return HostResponse.failure(authorized.failureOrNull!);
    }
    if (!_isEmptyBody(request)) return _invalid();
    final deleted = await profiles.delete(ai: authorized.value);
    if (deleted.isErr) return HostResponse.failure(deleted.failureOrNull!);
    final consents = await profiles.consents(ai: authorized.value);
    if (consents.isErr) return HostResponse.failure(consents.failureOrNull!);
    return HostResponse.ok({
      'deleted': true,
      'consents': [for (final consent in consents.value) consent.toJson()],
    });
  }

  /// 登记样本质检元数据；不保存音频明文。任何校验失败统一 400。
  Future<HostResponse> _importVoiceProfileSample(HostRequest request) async {
    final authorized = await _authorizeWorkbenchAi(request);
    if (authorized.isErr) {
      return HostResponse.failure(authorized.failureOrNull!);
    }
    final body = request.jsonObject();
    if (body is Err<Map<String, Object?>>) return _invalid();
    final draft = parseVoiceSampleDraft(body.value);
    if (draft.isErr) return _invalid();
    final imported = await profiles.importSample(
      ai: authorized.value,
      sample: draft.value.sample,
      consentRef: draft.value.consentRef,
    );
    if (imported.isErr) return _invalid();
    return HostResponse.ok({'sampleId': imported.value});
  }

  /// 工作台试听/A-B：用当前 revision 或待生效参数合成一段文本。
  ///
  /// 复用 [VoiceGateway]（pending 时用 `speakWithProfile` 临时合成，不改变
  /// 持久化档案）。响应与既有朗读路由同构，另加 `revision`；只回传有界字节，
  /// 绝不含厂商 key，音频不落盘。
  Future<HostResponse> _previewVoiceProfile(HostRequest request) async {
    final authorized = await _authorizeWorkbenchAi(request);
    if (authorized.isErr) {
      return HostResponse.failure(authorized.failureOrNull!);
    }
    final body = request.jsonObject();
    if (body is Err<Map<String, Object?>>) return _invalid();
    final json = body.value;
    const fields = <String>{'text', 'revision'};
    if (json.keys.any((key) => !fields.contains(key))) return _invalid();
    final text = parsePreviewText(json['text']);
    if (text.isErr) return HostResponse.failure(text.failureOrNull!);
    final pending = parsePreviewRevision(json['revision']);
    if (pending.isErr) return HostResponse.failure(pending.failureOrNull!);
    // T4: preview is an owner settings/maintenance media call (B4). Resolve
    // the owner again for trusted metering attribution.
    final principal = await _principal(request);
    if (principal == null) return _unauthenticated();
    final usageId = _nextUsageRequestId('tts_preview');
    final usage = VoiceUsageRequest(
      ownerId: principal.accountId,
      ai: authorized.value,
      requestId: usageId,
      taskId: usageId,
      origin: 'preview',
      budgetLayer: BudgetLayer.b4Maintenance,
    );

    final bool usePending = pending.value;
    final int revision;
    Result<SpeechOutcome> spoken;
    if (usePending) {
      final profileResult = await profiles.get(ai: authorized.value);
      if (profileResult.isErr) return _hidden();
      final profile = profileResult.value;
      final pendingParams = profile.pendingParams;
      final pendingRevision = profile.pendingRevision;
      if (pendingParams == null || pendingRevision == null) {
        return _invalid();
      }
      revision = pendingRevision;
      spoken = await gateway.speakWithProfile(
        profile: profile.copyWith(params: pendingParams),
        text: text.value,
        usage: usage,
      );
    } else {
      spoken = await gateway.speak(
        ai: authorized.value,
        text: text.value,
        usage: usage,
      );
      if (spoken.isErr) {
        return _voiceUnavailable(spoken.failureOrNull!);
      }
      final profileResult = await profiles.get(ai: authorized.value);
      if (profileResult.isErr) return _hidden();
      revision = profileResult.value.revision;
    }
    if (spoken.isErr) return _voiceUnavailable(spoken.failureOrNull!);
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
      'revision': revision,
    });
  }

  /// 合成失败统一映射：没有档案/未配置厂商按"语音未配置"诚实回复。
  HostResponse _voiceUnavailable(Failure failure) => HostResponse.failure(
    failure.code == FailureCode.notFound
        ? const Failure(FailureCode.modelUnavailable, '语音未配置')
        : failure,
  );

  /// 当前账号可绑定的厂商音色目录。
  ///
  /// 厂商目录不可用时如实返回 `available:false` + 固定原因，只列出本机显式
  /// 配置的默认音色，绝不伪造厂商目录（契约 §3.4 / AC-11）。
  Future<HostResponse> _readAccountVoices(HostRequest request) async {
    final principal = await _principal(request);
    if (principal == null) return _unauthenticated();
    if (request.query.isNotEmpty || !_isEmptyBody(request)) return _invalid();
    final defaults = gateway.defaultBinding;
    return HostResponse.ok({
      'provider': defaults?.provider ?? vendorStatus.provider,
      'available': false,
      'reason': 'vendor_list_unavailable',
      'voices': [
        if (defaults != null)
          {
            'provider': defaults.provider,
            'model': defaults.model,
            'voiceId': defaults.voiceId,
            'source': 'local-default',
          },
      ],
    });
  }
}
