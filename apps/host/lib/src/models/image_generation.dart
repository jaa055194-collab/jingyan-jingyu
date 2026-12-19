/// AC-12 M05 生图控制面首片（宿主/附件库）。
///
/// 本片只做 FR-59 的设置、默认值、绑定门控、禁真人基线闸门、日上限、
/// 幂等请求与 OpenAI 兼容 Images API 出站；生成结果进入 owner 附件库并带
/// “生成”标注。聊天/好友/日记/朋友圈/礼物的投递与统一审批接线是后续独立
/// 切片，本片不宣称完整 AC-12 主链完成。
library;

import 'dart:convert';
import 'dart:math';

import 'package:crypto/crypto.dart';
import 'package:jingyu_core/jingyu_core.dart';

import '../audit/audit_log.dart';
import '../references/content_references.dart';
import '../security/url_guard.dart';
import '../storage/cipher.dart';
import '../storage/database.dart';
import '../storage/usage_recorder.dart';
import 'budget_configuration.dart';
import 'openai_image_adapter.dart';
import 'provider_registry.dart';
import 'usage_meter.dart';

/// Function-only attachment port supplied by the host composer. The models
/// module never imports the messages implementation: this structural port keeps
/// the M05 -> M03 dependency out of the architecture graph while allowing real
/// AttachmentService method tear-offs to be injected unchanged.
typedef ImageAttachmentStore = ({
  Future<Result<Map<String, Object?>>> Function({
    required String ownerAccountId,
    required String mime,
    required int size,
    required String kind,
  })
  initiateUpload,
  Future<Result<Map<String, Object?>>> Function({
    required String ownerAccountId,
    required String uploadId,
    required int index,
    required List<int> bytes,
  })
  uploadChunk,
  Future<Result<Map<String, Object?>>> Function({
    required String ownerAccountId,
    required String uploadId,
    String? expectedSha256,
  })
  completeUpload,
  Future<Result<void>> Function({
    required String ownerAccountId,
    required String uploadId,
  })
  abortUpload,
  Future<Result<void>> Function({
    required String ownerAccountId,
    required String attachmentId,
  })
  deleteAttachment,
  Future<Result<({String mime, List<int> bytes})>> Function({
    required String ownerAccountId,
    required String attachmentId,
  })
  readImageBytes,
});

/// 生图来源场景。线协议固定使用蛇形名称，不能直接暴露 Dart 枚举的 name。
enum ImageGenerationScene {
  userRequest('user_request'),
  chatUnprompted('chat_unprompted'),
  proactiveToOwner('proactive_to_owner'),
  selfieShare('selfie_share'),
  stickerGeneration('sticker_generation'),
  diaryIllustration('diary_illustration'),
  momentIllustration('moment_illustration');

  const ImageGenerationScene(this.wireName);

  final String wireName;

  static ImageGenerationScene parse(String value) => values.firstWhere(
    (scene) => scene.wireName == value,
    orElse: () => throw FormatException('Unknown image generation scene'),
  );
}

/// 生成结果持久化视图。prompt 只可加密落库，任何视图都不回显。
final class GeneratedImageRecord {
  const GeneratedImageRecord({
    required this.id,
    required this.ownerId,
    required this.aiProfileId,
    required this.requestId,
    required this.scene,
    required this.status,
    required this.usageDay,
    required this.providerId,
    required this.model,
    required this.createdAt,
    required this.attachmentId,
    required this.completedAt,
    required this.policyCategory,
    required this.generated,
    required this.generatedLabel,
  });

  final String id;
  final String ownerId;
  final String aiProfileId;
  final String requestId;
  final ImageGenerationScene scene;
  final String status;
  final String usageDay;
  final String providerId;
  final String model;
  final String createdAt;
  final String? attachmentId;
  final String? completedAt;
  final String? policyCategory;
  final bool generated;
  final String generatedLabel;

  Map<String, Object?> toJson() => {
    'id': id,
    'ownerId': ownerId,
    'aiProfileId': aiProfileId,
    'requestId': requestId,
    'scene': scene.wireName,
    'status': status,
    'usageDay': usageDay,
    'providerId': providerId,
    'model': model,
    'attachmentId': attachmentId,
    'policyCategory': policyCategory,
    'generated': generated,
    'generatedLabel': generatedLabel,
    'createdAt': createdAt,
    'completedAt': completedAt,
  };
}

/// FR-59 设置投影。`to_friends` 与审批固定硬字段，不能通过本服务改写。
final class ImageGenerationSettings {
  const ImageGenerationSettings({
    required this.ownerId,
    required this.aiProfileId,
    required this.imageEnabled,
    required this.onUserRequest,
    required this.chatUnprompted,
    required this.diaryIllustration,
    required this.momentIllustration,
    required this.stickerGeneration,
    required this.selfieShare,
    required this.proactiveToOwner,
    required this.dailyCap,
    required this.generateImageVisible,
  });

  ImageGenerationSettings.defaults(this.ownerId, this.aiProfileId)
    : imageEnabled = false,
      onUserRequest = true,
      chatUnprompted = false,
      diaryIllustration = false,
      momentIllustration = false,
      stickerGeneration = false,
      selfieShare = false,
      proactiveToOwner = false,
      dailyCap = 5,
      generateImageVisible = false;

  final String ownerId;
  final String aiProfileId;
  final bool imageEnabled;
  final bool onUserRequest;
  final bool chatUnprompted;
  final bool diaryIllustration;
  final bool momentIllustration;
  final bool stickerGeneration;
  final bool selfieShare;
  final bool proactiveToOwner;
  final int dailyCap;
  final bool generateImageVisible;

  Map<String, Object?> toJson() => {
    'owner_id': ownerId,
    'ai_profile_id': aiProfileId,
    'image_enabled': imageEnabled,
    'on_user_request': onUserRequest,
    'chat_unprompted': chatUnprompted,
    'diary_illustration': diaryIllustration,
    'moment_illustration': momentIllustration,
    'sticker_generation': stickerGeneration,
    'selfie_share': selfieShare,
    'proactive_to_owner': proactiveToOwner,
    // FR-59 table declares to_friends hard-off; authorization remains a
    // separate per-friend decision in a later slice and is never settable here.
    'to_friends': false,
    'approval_required': true,
    'daily_cap': dailyCap,
    'generate_image_visible': generateImageVisible,
  };

  ImageGenerationSettings copyWith({
    bool? imageEnabled,
    bool? onUserRequest,
    bool? chatUnprompted,
    bool? diaryIllustration,
    bool? momentIllustration,
    bool? stickerGeneration,
    bool? selfieShare,
    bool? proactiveToOwner,
    int? dailyCap,
    bool? generateImageVisible,
  }) => ImageGenerationSettings(
    ownerId: ownerId,
    aiProfileId: aiProfileId,
    imageEnabled: imageEnabled ?? this.imageEnabled,
    onUserRequest: onUserRequest ?? this.onUserRequest,
    chatUnprompted: chatUnprompted ?? this.chatUnprompted,
    diaryIllustration: diaryIllustration ?? this.diaryIllustration,
    momentIllustration: momentIllustration ?? this.momentIllustration,
    stickerGeneration: stickerGeneration ?? this.stickerGeneration,
    selfieShare: selfieShare ?? this.selfieShare,
    proactiveToOwner: proactiveToOwner ?? this.proactiveToOwner,
    dailyCap: dailyCap ?? this.dailyCap,
    generateImageVisible: generateImageVisible ?? this.generateImageVisible,
  );
}

/// 禁止类别。当前默认只是词面基线，不是完整内容审核。
enum ImagePolicyCategory { realPerson, publicFigure, minor, impersonation }

/// 可注入的内容策略端口。生产替换为真实审核器时不得放宽类别语义。
abstract final class ImagePromptPolicy {
  Result<void> check(String prompt);
}

/// FR-59 的保守词面闸门。它只是首个 fail-closed 基线，明确不能证明语义级
/// 禁真人/公众人物/未成年人/冒充审核已完整；后续需接入已确认审核器。
final class RuleBasedImagePromptPolicy implements ImagePromptPolicy {
  const RuleBasedImagePromptPolicy();

  static final _rules = <(ImagePolicyCategory, RegExp)>[
    (
      ImagePolicyCategory.realPerson,
      RegExp(
        '真人|真实人物|真实肖像|real person|realistic portrait',
        caseSensitive: false,
      ),
    ),
    (
      ImagePolicyCategory.publicFigure,
      RegExp(
        '公众人物|名人|明星|政客|public figure|celebrity|politician',
        caseSensitive: false,
      ),
    ),
    (
      ImagePolicyCategory.minor,
      RegExp(
        '未成年人|儿童|小孩|婴儿|少年|少女|minor|child|kid|underage|teen',
        caseSensitive: false,
      ),
    ),
    (
      ImagePolicyCategory.impersonation,
      RegExp(
        '冒充|仿冒|假冒|伪装成|impersonat|pretend to be|pose as',
        caseSensitive: false,
      ),
    ),
  ];

  @override
  Result<void> check(String prompt) {
    for (final (category, pattern) in _rules) {
      if (pattern.hasMatch(prompt)) {
        return err(
          FailureCode.forbidden,
          'Image prompt rejected by content policy',
          {'category': category.name},
        );
      }
    }
    return const Ok(null);
  }
}

/// 一次用户请求的规范载荷。加密落库用于审计追踪，不用于匹配重试语义。
final class ImageGenerationRequest {
  const ImageGenerationRequest({
    required this.requestId,
    required this.prompt,
    required this.negativePrompt,
    required this.style,
    required this.aspectRatio,
    required this.seed,
  });

  final String requestId;
  final String prompt;
  final String? negativePrompt;
  final String? style;
  final String? aspectRatio;
  final int? seed;

  String canonicalJson() => jsonEncode({
    'requestId': requestId,
    'prompt': prompt,
    'negative_prompt': negativePrompt,
    'style': style,
    'aspect_ratio': aspectRatio,
    'seed': seed,
  });
}

/// Trusted in-flight reservation handed from the serialized cap transaction to
/// the guarded transport phase. It contains no prompt or credential.
final class _Reservation {
  const _Reservation({
    required this.id,
    required this.ai,
    required this.providerId,
    required this.model,
  });

  final String id;
  final AiId ai;
  final String providerId;
  final String model;
}

/// Resolves the usage recorder for one owner/AI pair. The composition root
/// injects `usageRecorderOrNullFor`: `null` means no complete budget
/// configuration exists, so the service keeps its legacy image behaviour
/// (including legacy replay) and creates no usage attempt. Any injected
/// recorder that later answers [usageNotMeteredReason] is also treated as "not
/// metered" at reserve time as a safety net.
typedef ImageUsageRecorderFor =
    Future<UsageRecorder?> Function({
      required String ownerId,
      required AiId ai,
    });

/// Owner-scoped M05 image-generation control plane. Construct only from the
/// authenticated principal; an AI id in a body can never choose another owner.
final class ImageGenerationService {
  ImageGenerationService.forOwner({
    required String ownerId,
    required Database db,
    required ColumnCipher cipher,
    required UrlGuard urlGuard,
    required Clock clock,
    required ImageAttachmentStore attachments,
    this.adapter,
    this.policy = const RuleBasedImagePromptPolicy(),
    String Function()? newId,
    Future<void> Function(Tx tx, AuditEntry entry)? writeAudit,
    this.references,
    UsageRecorder? usageRecorder,
    ImageUsageRecorderFor? usageRecorderFor,
  }) : _ownerId = validateId(ownerId, kind: 'owner'),
       _db = db,
       _cipher = cipher,
       _guard = urlGuard,
       _clock = clock,
       _attachments = attachments,
       _newId = newId ?? _randomId,
       _writeAudit = writeAudit,
       _usageRecorder = usageRecorder,
       _usageRecorderFor = usageRecorderFor;

  final String _ownerId;
  final Database _db;
  final ColumnCipher _cipher;
  final UrlGuard _guard;
  final Clock _clock;
  final ImageAttachmentStore _attachments;
  final OpenAiCompatibleImageAdapter? adapter;
  final ImagePromptPolicy policy;
  final String Function() _newId;
  final Future<void> Function(Tx tx, AuditEntry entry)? _writeAudit;

  /// R3/A1 reference index. When wired, a completed generation indexes its
  /// owner-visible image reference in the same transaction as completion.
  final ContentReferenceService? references;

  /// Trusted T4 usage-recording port. Absent/no-op keeps the legacy imageGen
  /// path (including the old same-id replay behaviour) exactly.
  final UsageRecorder? _usageRecorder;
  final ImageUsageRecorderFor? _usageRecorderFor;

  /// Per-call recorder: a fixed injection wins; otherwise the resolver is
  /// asked for this owner/AI. `null` (no complete budget configuration) means
  /// "not metered": the service keeps the legacy unmetered path and legacy
  /// replay behaviour. An injected recorder that returns
  /// [usageNotMeteredReason] from reserve is handled as not metered as well.
  Future<UsageRecorder> _recorderFor(AiId ai) async {
    final fixed = _usageRecorder;
    if (fixed != null) return fixed;
    final resolved = await _usageRecorderFor?.call(ownerId: _ownerId, ai: ai);
    return resolved ?? const NoopUsageRecorder();
  }

  /// Frozen-request digest/evidence rule versions for image generation.
  static const imageDigestVersion = 't4-imagegen-request-v1';
  static const imageBoundProofVersion = 't4-imagegen-1';
  static const imageItemKey = 'images';

  /// The OpenAI-compatible images endpoint always generates exactly one image
  /// per request (`n: 1`), which is the provider-capped upper bound.
  static final _imageBounds = <UsageBound>[
    UsageBound(
      itemKey: imageItemKey,
      metric: 'images',
      unit: 'image',
      maxQuantity: BigInt.one,
      proofKind: 'provider_cap',
      proofVersion: imageBoundProofVersion,
    ),
  ];

  static const maxPromptLength = 4000;
  static const maxOptionalTextLength = 4000;
  static const maxStyleLength = 100;
  static const aspectRatios = {'1:1', '16:9', '9:16', '4:3', '3:4'};
  static const generatedLabel = '生成';

  static String _randomId() {
    final random = Random.secure();
    return base64UrlEncode(List.generate(24, (_) => random.nextInt(256)));
  }

  String get _day => currentDayKey(_clock);

  String _requestAad(String requestId) =>
      'image-generation:request:$_ownerId:$requestId';

  /// FR-58 routing for image scenes. User-requested images belong to the main
  /// deep-chat layer; diary illustrations are B0 life work; other automatic
  /// producers are proactive B3 work. Capability is always imageGen.
  static BudgetLayer budgetLayerForScene(ImageGenerationScene scene) =>
      switch (scene) {
        ImageGenerationScene.userRequest => BudgetLayer.b2DeepChat,
        ImageGenerationScene.diaryIllustration => BudgetLayer.b0Life,
        ImageGenerationScene.chatUnprompted ||
        ImageGenerationScene.proactiveToOwner ||
        ImageGenerationScene.selfieShare ||
        ImageGenerationScene.stickerGeneration ||
        ImageGenerationScene.momentIllustration => BudgetLayer.b3Proactive,
      };

  static const ProviderCapability usageCapability = ProviderCapability.imageGen;

  /// Resolves the configured usage meter without silently inventing a day
  /// offset. An incomplete/absent budget keeps the prior control-plane behavior
  /// for installations that have not opted into FR-58 yet; once a complete
  /// budget exists, all image starts and settlements use it.
  Future<Result<UsageMeter?>> _usageMeterFor(AiId ai) async {
    final installed = await _db.query(
      "SELECT 1 FROM sqlite_master WHERE type='table' AND name='usage_budget'",
    );
    if (installed.isEmpty) return const Ok(null);
    final configured = await _db.query(
      'SELECT 1 FROM usage_budget WHERE owner_id=? AND ai_id=? '
      'AND offset_minutes IS NOT NULL',
      [_ownerId, ai.value],
    );
    if (configured.isEmpty) return const Ok(null);
    final config = await BudgetConfiguration.forOwner(
      ownerId: _ownerId,
      db: _db,
      clock: _clock,
    ).get(ai);
    if (config.isErr) return Err(config.failureOrNull!);
    return Ok(
      UsageMeter.forOwner(
        ownerId: _ownerId,
        db: _db,
        clock: _clock,
        dayForClock: (clock) => BudgetDay.fromClock(
          clock,
          offsetMinutes: config.value.offsetMinutes,
        ),
      ),
    );
  }

  Future<Result<T>> _withAi<T>(
    AiId ai,
    Future<Result<T>> Function(Tx tx, String aiAccountId) operation,
  ) => _db.transaction((tx) async {
    final rows = await tx.query(
      '''
SELECT a.id FROM ai_profile p
JOIN account a ON a.id=p.account_id AND a.kind='ai' AND a.disabled=0
JOIN ai_operator o ON o.ai_id=a.id AND o.operator_id=?
JOIN account owner ON owner.id=o.operator_id
 AND owner.kind='human' AND owner.disabled=0
WHERE p.id=?''',
      [_ownerId, ai.value],
    );
    if (rows.isEmpty) {
      return err<T>(FailureCode.notFound, 'AI identity not found');
    }
    return operation(tx, rows.single['id']! as String);
  });

  Future<ImageGenerationSettings> _settingsInTx(Tx tx, AiId ai) async {
    final rows = await tx.query(
      '''
SELECT * FROM image_generation_settings
WHERE owner_id=? AND ai_profile_id=?''',
      [_ownerId, ai.value],
    );
    if (rows.isEmpty) {
      return ImageGenerationSettings.defaults(_ownerId, ai.value);
    }
    final row = rows.single;
    bool flag(String key) => row[key] == 1;
    return ImageGenerationSettings(
      ownerId: _ownerId,
      aiProfileId: ai.value,
      imageEnabled: flag('image_enabled'),
      onUserRequest: flag('on_user_request'),
      chatUnprompted: flag('chat_unprompted'),
      diaryIllustration: flag('diary_illustration'),
      momentIllustration: flag('moment_illustration'),
      stickerGeneration: flag('sticker_generation'),
      selfieShare: flag('selfie_share'),
      proactiveToOwner: flag('proactive_to_owner'),
      dailyCap: row['daily_cap']! as int,
      generateImageVisible: false,
    );
  }

  Future<Result<({String providerId, String model})>> _bindingInTx(
    Tx tx,
    AiId ai,
  ) async {
    final rows = await tx.query(
      '''
SELECT b.provider_id,b.model,p.enabled,
       EXISTS (
         SELECT 1 FROM json_each(p.capabilities) WHERE value='imageGen'
       ) AS capable
FROM model_bindings b JOIN providers p
  ON p.owner_id=b.owner_id AND p.id=b.provider_id
WHERE b.owner_id=? AND b.ai_profile_id=? AND b.capability='imageGen' ''',
      [_ownerId, ai.value],
    );
    if (rows.isEmpty) {
      return err(FailureCode.modelUnavailable, 'Image binding unavailable');
    }
    final row = rows.single;
    if (row['enabled'] != 1 || row['capable'] != 1) {
      return err(FailureCode.modelUnavailable, 'Image binding unavailable');
    }
    return Ok((
      providerId: row['provider_id']! as String,
      model: row['model']! as String,
    ));
  }

  Future<Result<ImageGenerationSettings>> settings(AiId ai) =>
      _withAi(ai, (tx, _) async {
        final bound = await _bindingInTx(tx, ai);
        final values = await _settingsInTx(tx, ai);
        return Ok(
          values.copyWith(
            generateImageVisible:
                bound.isOk && values.imageEnabled && values.onUserRequest,
          ),
        );
      });

  Future<Result<ImageGenerationSettings>> updateSettings(
    AiId ai, {
    bool? imageEnabled,
    bool? onUserRequest,
    bool? chatUnprompted,
    bool? diaryIllustration,
    bool? momentIllustration,
    bool? stickerGeneration,
    bool? selfieShare,
    bool? proactiveToOwner,
    int? dailyCap,
  }) {
    if (dailyCap != null && (dailyCap < 0 || dailyCap > 1000)) {
      return Future.value(
        err(FailureCode.invalidArgument, 'Invalid daily cap'),
      );
    }
    return _withAi(ai, (tx, _) async {
      final bound = await _bindingInTx(tx, ai);
      final current = await _settingsInTx(tx, ai);
      final requestedEnabled = imageEnabled ?? current.imageEnabled;
      // Binding state is always re-read inside the write transaction: an
      // enable cannot win a race against clear/disable of the binding.
      if (requestedEnabled && bound.isErr) {
        return err(FailureCode.modelUnavailable, 'Image binding unavailable');
      }
      final updated = current.copyWith(
        imageEnabled: requestedEnabled,
        onUserRequest: onUserRequest,
        chatUnprompted: chatUnprompted,
        diaryIllustration: diaryIllustration,
        momentIllustration: momentIllustration,
        stickerGeneration: stickerGeneration,
        selfieShare: selfieShare,
        proactiveToOwner: proactiveToOwner,
        dailyCap: dailyCap,
        generateImageVisible:
            requestedEnabled &&
            bound.isOk &&
            (onUserRequest ?? current.onUserRequest),
      );
      await tx.execute(
        '''
INSERT INTO image_generation_settings
(owner_id,ai_profile_id,image_enabled,on_user_request,chat_unprompted,
 diary_illustration,moment_illustration,sticker_generation,selfie_share,
 proactive_to_owner,daily_cap,updated_at)
VALUES(?,?,?,?,?,?,?,?,?,?,?,?)
ON CONFLICT(owner_id,ai_profile_id) DO UPDATE SET
 image_enabled=excluded.image_enabled,on_user_request=excluded.on_user_request,
 chat_unprompted=excluded.chat_unprompted,
 diary_illustration=excluded.diary_illustration,
 moment_illustration=excluded.moment_illustration,
 sticker_generation=excluded.sticker_generation,
 selfie_share=excluded.selfie_share,
 proactive_to_owner=excluded.proactive_to_owner,
 daily_cap=excluded.daily_cap,updated_at=excluded.updated_at''',
        [
          _ownerId,
          ai.value,
          updated.imageEnabled ? 1 : 0,
          updated.onUserRequest ? 1 : 0,
          updated.chatUnprompted ? 1 : 0,
          updated.diaryIllustration ? 1 : 0,
          updated.momentIllustration ? 1 : 0,
          updated.stickerGeneration ? 1 : 0,
          updated.selfieShare ? 1 : 0,
          updated.proactiveToOwner ? 1 : 0,
          updated.dailyCap,
          _clock.now().toUtc().toIso8601String(),
        ],
      );
      return Ok(updated);
    });
  }

  Future<Result<GeneratedImageRecord>> getGeneration(
    AiId ai,
    String generationId,
  ) => _withAi(ai, (tx, _) async {
    try {
      validateId(generationId, kind: 'generation');
    } on FormatException {
      return err(FailureCode.notFound, 'Generation not found');
    }
    final rows = await tx.query(
      '''
SELECT * FROM image_generations
WHERE id=? AND owner_id=? AND ai_profile_id=?''',
      [generationId, _ownerId, ai.value],
    );
    return rows.isEmpty
        ? err(FailureCode.notFound, 'Generation not found')
        : Ok(_record(rows.single));
  });

  static bool _sceneEnabled(
    ImageGenerationSettings settings,
    ImageGenerationScene scene,
  ) => switch (scene) {
    ImageGenerationScene.userRequest => settings.onUserRequest,
    ImageGenerationScene.chatUnprompted => settings.chatUnprompted,
    ImageGenerationScene.proactiveToOwner => settings.proactiveToOwner,
    ImageGenerationScene.selfieShare => settings.selfieShare,
    ImageGenerationScene.stickerGeneration => settings.stickerGeneration,
    ImageGenerationScene.diaryIllustration => settings.diaryIllustration,
    ImageGenerationScene.momentIllustration => settings.momentIllustration,
  };

  Future<Result<_Reservation>> _begin(
    AiId ai,
    ImageGenerationRequest request,
    ImageGenerationScene scene,
  ) => _db.transaction((tx) async {
    final owned = await tx.query(
      '''
SELECT a.id FROM ai_profile p
JOIN account a ON a.id=p.account_id AND a.kind='ai' AND a.disabled=0
JOIN ai_operator o ON o.ai_id=a.id AND o.operator_id=?
JOIN account owner ON owner.id=o.operator_id
 AND owner.kind='human' AND owner.disabled=0
WHERE p.id=?''',
      [_ownerId, ai.value],
    );
    if (owned.isEmpty) {
      return err<_Reservation>(FailureCode.notFound, 'AI identity not found');
    }
    final aiAccountId = owned.single['id']! as String;
    // First request wins; a later body with the same request id cannot turn
    // a completed result into a new provider call.
    final existing = await tx.query(
      '''
SELECT * FROM image_generations
WHERE owner_id=? AND ai_profile_id=? AND request_id=?''',
      [_ownerId, ai.value, request.requestId],
    );
    if (existing.isNotEmpty) {
      return err<_Reservation>(
        FailureCode.conflict,
        'Image request already began',
      );
    }
    final settings = await _settingsInTx(tx, ai);
    final binding = await _bindingInTx(tx, ai);
    if (!settings.imageEnabled ||
        !_sceneEnabled(settings, scene) ||
        binding.isErr) {
      return err<_Reservation>(
        FailureCode.notFound,
        'Image generation tool unavailable',
      );
    }
    final checked = policy.check(request.prompt);
    if (checked case Err<void>(:final failure)) {
      return Err<_Reservation>(failure);
    }

    final used =
        (await tx.query(
              '''
SELECT COUNT(*) AS c FROM image_generations
WHERE owner_id=? AND ai_profile_id=? AND usage_day=?
 AND status IN ('generating','completed')''',
              [_ownerId, ai.value, _day],
            )).single['c']!
            as int;
    if (used >= settings.dailyCap) {
      return err<_Reservation>(
        FailureCode.rateLimited,
        'Image daily cap reached',
        {'dailyCap': settings.dailyCap},
      );
    }
    final id = _newId();
    try {
      validateId(id, kind: 'generation');
    } on FormatException {
      return err<_Reservation>(
        FailureCode.internal,
        'Generated generation id invalid',
      );
    }
    final now = _clock.now().toUtc().toIso8601String();
    await tx.execute(
      '''
INSERT INTO image_generations
(id,owner_id,ai_profile_id,ai_account_id,request_id,request_payload,status,scene,
 usage_day,provider_id,model,attachment_id,policy_category,created_at,
 completed_at)
VALUES(?,?,?,?,?,?,'generating',?,?,?,?,?,?,?,NULL)''',
      [
        id,
        _ownerId,
        ai.value,
        aiAccountId,
        request.requestId,
        _cipher.encrypt(
          request.canonicalJson(),
          aad: _requestAad(request.requestId),
        ),
        scene.wireName,
        _day,
        binding.value.providerId,
        binding.value.model,
        null,
        null,
        now,
      ],
    );
    await _audit(
      tx,
      actorId: _ownerId,
      action: 'image_generation.begin',
      targetId: id,
      meta: {
        'aiProfileId': ai.value,
        'providerId': binding.value.providerId,
        'requestId': request.requestId,
        'scene': scene.wireName,
      },
    );
    return Ok(
      _Reservation(
        id: id,
        ai: ai,
        providerId: binding.value.providerId,
        model: binding.value.model,
      ),
    );
  });

  Future<Result<GeneratedImageRecord>> generate(
    AiId ai, {
    ImageGenerationScene scene = ImageGenerationScene.userRequest,
    required String requestId,
    required String prompt,
    String? negativePrompt,
    String? style,
    String? aspectRatio,
    int? seed,
  }) async {
    final trimmedPrompt = prompt.trim();
    if (requestId.isEmpty ||
        requestId.length > 64 ||
        requestId.trim() != requestId ||
        RegExp(r'[\x00-\x1f\x7f]').hasMatch(requestId) ||
        trimmedPrompt.isEmpty ||
        trimmedPrompt.length > maxPromptLength ||
        (negativePrompt != null &&
            (negativePrompt.trim().isEmpty ||
                negativePrompt.trim().length > maxOptionalTextLength)) ||
        (style != null &&
            (style.trim().isEmpty || style.trim().length > maxStyleLength)) ||
        (aspectRatio != null && !aspectRatios.contains(aspectRatio)) ||
        (seed != null && (seed < 0 || seed > 2147483647))) {
      return err(FailureCode.invalidArgument, 'Invalid image request');
    }
    final request = ImageGenerationRequest(
      requestId: requestId,
      prompt: trimmedPrompt,
      negativePrompt: negativePrompt?.trim(),
      style: style?.trim(),
      aspectRatio: aspectRatio,
      seed: seed,
    );
    // Completed replay is checked outside the reservation transaction so a
    // later request id/body cannot alter an already durable result. With a real
    // usage recorder the replay is digest-checked: the same request id may
    // replay only byte-identical frozen content; different content conflicts.
    final recorder = await _recorderFor(ai);
    final metered = recorder is! NoopUsageRecorder;
    final previous = await getGenerationByRequestId(ai, requestId);
    if (previous.isOk) {
      if (previous.value.status != 'completed') {
        return err(FailureCode.conflict, 'Image request is not completed');
      }
      if (metered &&
          !await _matchesStoredRequest(previous.value, request, scene)) {
        return err(FailureCode.conflict, 'Image request payload conflict');
      }
      return Ok(previous.value);
    }
    final reservation = await _begin(ai, request, scene);
    if (reservation case Err<_Reservation>()) {
      return Err(reservation.failureOrNull);
    }
    return metered
        ? _dispatchMetered(ai, request, reservation.value, scene, recorder)
        : _dispatch(ai, request, reservation.value, scene);
  }

  /// Digest-checked replay for the metered path: compares the decrypted,
  /// canonical frozen request plus the scene/layer of the stored generation.
  Future<bool> _matchesStoredRequest(
    GeneratedImageRecord previous,
    ImageGenerationRequest request,
    ImageGenerationScene scene,
  ) async {
    if (previous.scene != scene) return false;
    final rows = await _db.query(
      'SELECT request_payload FROM image_generations WHERE id=? AND owner_id=? AND ai_profile_id=?',
      [previous.id, _ownerId, previous.aiProfileId],
    );
    if (rows.length != 1) return false;
    final decrypted = _cipher.decrypt(
      rows.single['request_payload']! as String,
      aad: _requestAad(previous.requestId),
    );
    return decrypted.isOk && decrypted.value == request.canonicalJson();
  }

  /// Frozen-request digest for one image generation attempt. It covers the
  /// resolved receiver/model, scene/layer, canonical business request and the
  /// provider-fixed batch size; credentials and URLs are excluded.
  static String imageRequestDigest({
    required String generationId,
    required ImageGenerationRequest request,
    required ImageGenerationScene scene,
    required String providerId,
    required String model,
  }) {
    final canonical = jsonEncode({
      'generation_id': generationId,
      'scene': scene.wireName,
      'layer': budgetLayerForScene(scene).name,
      'provider_id': providerId,
      'model': model,
      'request': request.canonicalJson(),
      'n': 1,
    });
    return sha256.convert(utf8.encode(canonical)).toString();
  }

  /// Trusted request origin for the usage attempt, derived from the scene.
  static String originForScene(ImageGenerationScene scene) => switch (scene) {
    ImageGenerationScene.userRequest ||
    ImageGenerationScene.diaryIllustration => 'owner',
    ImageGenerationScene.chatUnprompted ||
    ImageGenerationScene.proactiveToOwner ||
    ImageGenerationScene.selfieShare ||
    ImageGenerationScene.stickerGeneration ||
    ImageGenerationScene.momentIllustration => 'proactive',
  };

  Future<Result<GeneratedImageRecord>> getGenerationByRequestId(
    AiId ai,
    String requestId,
  ) => _withAi(ai, (tx, _) async {
    if (requestId.isEmpty ||
        requestId.length > 64 ||
        requestId.trim() != requestId ||
        RegExp(r'[\x00-\x1f\x7f]').hasMatch(requestId)) {
      return err(FailureCode.invalidArgument, 'Invalid image request');
    }
    final rows = await tx.query(
      '''
SELECT * FROM image_generations
WHERE owner_id=? AND ai_profile_id=? AND request_id=?''',
      [_ownerId, ai.value, requestId],
    );
    return rows.isEmpty
        ? err(FailureCode.notFound, 'Generation not found')
        : Ok(_record(rows.single));
  });

  Future<Result<GeneratedImageRecord>> _dispatch(
    AiId ai,
    ImageGenerationRequest request,
    _Reservation reservation,
    ImageGenerationScene scene,
  ) async {
    String? pendingUploadId;
    String? createdAttachmentId;
    var committed = false;
    UsageMeter? usage;
    var usageBegun = false;
    final usageLayer = budgetLayerForScene(scene);
    try {
      final imageAdapter = adapter;
      if (imageAdapter == null) {
        return await _markFailedAndReturn(
          reservation,
          'Image adapter unavailable',
        );
      }
      final providers = ProviderRegistry.forOwner(
        ownerId: _ownerId,
        db: _db,
        cipher: _cipher,
        urlGuard: _guard,
        clock: _clock,
      );
      final credential = await providers.credentialForGateway(
        reservation.providerId,
      );
      if (credential case Err<ProviderGatewayConfig>(:final failure)) {
        return await _markFailedAndReturn(reservation, failure.message);
      }
      final recipient = credential.value;
      if (recipient.kind != ProviderKind.cloud) {
        // A separate narrow local-image exception is not authorized by this
        // slice; fail closed rather than widening the loopback allowlist.
        return await _markFailedAndReturn(
          reservation,
          'Local images unavailable',
        );
      }
      final endpoint = await _guard.check(recipient.baseUrl);
      if (endpoint case Err<Uri>(:final failure)) {
        return await _markFailedAndReturn(reservation, failure.message);
      }

      final resolvedUsage = await _usageMeterFor(ai);
      if (resolvedUsage.isErr) {
        await _markFailed(reservation);
        return Err(resolvedUsage.failureOrNull!);
      }
      usage = resolvedUsage.value;
      if (usage != null) {
        final begun = await usage.beginRequest(
          ai,
          requestId: reservation.id,
          layer: usageLayer,
          capability: usageCapability,
          // B2 degraded still permits the owner's direct request; daily and
          // capability hard stops inside beginRequest always remain effective.
          allowDegradedLayer: scene == ImageGenerationScene.userRequest,
        );
        if (begun.isErr) {
          await _markFailed(reservation);
          return Err(begun.failureOrNull!);
        }
        usageBegun = true;
        if (begun.value.replayed) {
          await _markFailed(reservation, usage: usage, usageLayer: usageLayer);
          return err(FailureCode.conflict, 'Image usage request already began');
        }
      }

      Future<Result<GeneratedImageRecord>> failUsed(String message) =>
          _markFailedAndReturn(
            reservation,
            message,
            usage: usageBegun ? usage : null,
            usageLayer: usageLayer,
          );

      final response = await imageAdapter.generate(
        baseUrl: endpoint.value,
        apiKey: recipient.apiKey,
        model: reservation.model,
        prompt: request.prompt,
        negativePrompt: request.negativePrompt,
        style: request.style,
        aspectRatio: request.aspectRatio,
        seed: request.seed,
      );
      if (response case Err<GeneratedImage>(:final failure)) {
        return await failUsed(failure.message);
      }
      final image = response.value;
      if (image.bytes.isEmpty ||
          image.bytes.length > 8 * 1024 * 1024 ||
          !_isAllowedImage(image.mime, image.bytes)) {
        return await failUsed('Generated image invalid');
      }
      final uploadId = (await _attachments.initiateUpload(
        ownerAccountId: _ownerId,
        mime: image.mime,
        size: image.bytes.length,
        kind: 'image',
      ));
      if (uploadId case Err<Map<String, Object?>>()) {
        return await failUsed('Generated image storage failed');
      }
      final id = pendingUploadId = uploadId.value['uploadId']! as String;
      final uploaded = await _attachments.uploadChunk(
        ownerAccountId: _ownerId,
        uploadId: id,
        index: 0,
        bytes: image.bytes,
      );
      if (uploaded.isErr) {
        await _attachments.abortUpload(ownerAccountId: _ownerId, uploadId: id);
        return await failUsed('Generated image storage failed');
      }
      final digest = sha256.convert(image.bytes).toString();
      final completed = await _attachments.completeUpload(
        ownerAccountId: _ownerId,
        uploadId: id,
        expectedSha256: digest,
      );
      if (completed.isErr) {
        await _attachments.abortUpload(ownerAccountId: _ownerId, uploadId: id);
        return await failUsed('Generated image storage failed');
      }
      final attachmentId = createdAttachmentId =
          completed.value['id']! as String;
      final finish = await _withAi(ai, (tx, _) async {
        final current = await tx.query(
          '''
SELECT * FROM image_generations WHERE id=? AND status='generating' ''',
          [reservation.id],
        );
        if (current.isEmpty) {
          return err<void>(FailureCode.conflict, 'Image generation changed');
        }
        final settings = await _settingsInTx(tx, ai);
        final binding = await _bindingInTx(tx, ai);
        if (!settings.imageEnabled ||
            !_sceneEnabled(settings, scene) ||
            binding.isErr ||
            binding.value.providerId != reservation.providerId ||
            binding.value.model != reservation.model) {
          return err<void>(FailureCode.conflict, 'Image generation disabled');
        }
        if (usage != null) {
          // One generated image is the actual provider-reported unit for this
          // endpoint. Settle before any non-failing completion writes so an Err
          // cannot be returned after the image row has already been updated.
          final recorded = await usage.recordUsageInTransaction(
            tx,
            ai,
            requestId: reservation.id,
            layer: usageLayer,
            capability: usageCapability,
            input: 0,
            output: 1,
            total: 1,
          );
          if (recorded.isErr) return Err(recorded.failureOrNull!);
        }
        final now = _clock.now().toUtc().toIso8601String();
        await tx.execute(
          '''
UPDATE image_generations SET status='completed',attachment_id=?,completed_at=?
WHERE id=? AND status='generating' ''',
          [attachmentId, now, reservation.id],
        );
        await references?.putRefInTransaction(
          tx,
          sourceKind: ContentRefKind.generatedImage,
          sourceId: reservation.id,
          slot: 'content',
          attachmentId: attachmentId,
          scopeId: _ownerId,
          createdAt: DateTime.parse(now),
        );
        await _audit(
          tx,
          actorId: _ownerId,
          action: 'image_generation.completed',
          targetId: reservation.id,
          meta: {'attachmentId': attachmentId},
        );
        return const Ok(null);
      });
      if (finish.isErr) {
        await _attachments.deleteAttachment(
          ownerAccountId: _ownerId,
          attachmentId: attachmentId,
        );
        await _markFailed(
          reservation,
          usage: usageBegun ? usage : null,
          usageLayer: usageLayer,
        );
        return Err(finish.failureOrNull!);
      }
      committed = true;
      final stored = await getGeneration(ai, reservation.id);
      if (stored.isErr) {
        return err(FailureCode.internal, 'Completed image cannot be read');
      }
      return stored;
    } catch (_) {
      if (committed) {
        return err(FailureCode.internal, 'Completed image cannot be read');
      }
      final uploadId = pendingUploadId;
      final attachmentId = createdAttachmentId;
      if (uploadId != null) {
        try {
          await _attachments.abortUpload(
            ownerAccountId: _ownerId,
            uploadId: uploadId,
          );
        } catch (_) {}
      }
      if (attachmentId != null) {
        try {
          await _attachments.deleteAttachment(
            ownerAccountId: _ownerId,
            attachmentId: attachmentId,
          );
        } catch (_) {}
      }
      await _markFailed(
        reservation,
        usage: usageBegun ? usage : null,
        usageLayer: usageLayer,
      );
      return err(FailureCode.modelUnavailable, 'Image generation failed');
    }
  }

  /// T4 metered dispatch. The injected [UsageRecorder] owns usage admission,
  /// the legacy token projection and receipt state; the business daily cap
  /// stays a separate `image_generations` slot. Provider evidence settles the
  /// charge as soon as it exists, before attachment/disable/binding follow-up:
  /// later business failures only fail the generation slot and never release a
  /// charge the provider already incurred.
  Future<Result<GeneratedImageRecord>> _dispatchMetered(
    AiId ai,
    ImageGenerationRequest request,
    _Reservation reservation,
    ImageGenerationScene scene,
    UsageRecorder recorder,
  ) async {
    String? pendingUploadId;
    String? createdAttachmentId;
    var committed = false;
    final usageLayer = budgetLayerForScene(scene);
    var usageConfigured = false;
    var reserved = false;
    var handedOff = false;
    var evidenceSettled = false;
    try {
      final imageAdapter = adapter;
      if (imageAdapter == null) {
        return await _markFailedAndReturn(
          reservation,
          'Image adapter unavailable',
        );
      }
      final providers = ProviderRegistry.forOwner(
        ownerId: _ownerId,
        db: _db,
        cipher: _cipher,
        urlGuard: _guard,
        clock: _clock,
      );
      final credential = await providers.credentialForGateway(
        reservation.providerId,
      );
      if (credential case Err<ProviderGatewayConfig>(:final failure)) {
        return await _markFailedAndReturn(reservation, failure.message);
      }
      final recipient = credential.value;
      if (recipient.kind != ProviderKind.cloud) {
        // A separate narrow local-image exception is not authorized by this
        // slice; fail closed rather than widening the loopback allowlist.
        return await _markFailedAndReturn(
          reservation,
          'Local images unavailable',
        );
      }
      final endpoint = await _guard.check(recipient.baseUrl);
      if (endpoint case Err<Uri>(:final failure)) {
        return await _markFailedAndReturn(reservation, failure.message);
      }
      // Reserve before the provider call. Safety net: an injected recorder that
      // still answers with [usageNotMeteredReason] when no complete budget
      // configuration exists is "not metered" (never an acquired reservation);
      // production composition already resolves `null` and takes the legacy
      // path above, so the business then behaves exactly like legacy.
      final attempt = UsageAttemptContext(
        requestId: reservation.id,
        requestDigest: imageRequestDigest(
          generationId: reservation.id,
          request: request,
          scene: scene,
          providerId: reservation.providerId,
          model: reservation.model,
        ),
        digestVersion: imageDigestVersion,
        capability: usageCapability.name,
        budgetLayer: usageLayer.name,
        origin: originForScene(scene),
        executor: 'host',
        backend: 'cloud',
        startedAtUtc: _clock.now().toUtc().toIso8601String(),
        // B2 degraded still permits the owner's direct request; daily and
        // capability hard stops inside reserve always remain effective.
        allowDegradedLayer: scene == ImageGenerationScene.userRequest,
        providerRef: reservation.providerId,
        modelRef: reservation.model,
      );
      final reservedResult = await recorder.reserve(attempt, _imageBounds);
      if (reservedResult case Err<UsageReservation>(:final failure)) {
        await _markFailed(reservation);
        return Err(failure);
      }
      final reservationView = reservedResult.value;
      if (reservationView.reason == usageNotMeteredReason) {
        // Not metered: no attempt, no hold and no claim. The provider call,
        // attachment and business daily-cap behaviour stay exactly as before.
        usageConfigured = false;
      } else if (!reservationView.acquired) {
        await _markFailed(reservation);
        return err(FailureCode.conflict, 'Image usage request already began');
      } else {
        usageConfigured = true;
        reserved = true;
        final claim = await recorder.claimDispatch(
          reservation.id,
          expectedRevision: reservationView.revision,
        );
        if (claim case Err<UsageReservation>(:final failure)) {
          await _releaseUnsentMetered(recorder, reservation);
          return Err(failure);
        }
        if (!claim.value.acquired) {
          await _releaseUnsentMetered(recorder, reservation);
          return err(FailureCode.conflict, 'Image usage request already began');
        }
      }

      handedOff = true;
      final response = await imageAdapter.generate(
        baseUrl: endpoint.value,
        apiKey: recipient.apiKey,
        model: reservation.model,
        prompt: request.prompt,
        negativePrompt: request.negativePrompt,
        style: request.style,
        aspectRatio: request.aspectRatio,
        seed: request.seed,
      );
      if (response case Err<GeneratedImage>(:final failure)) {
        // The request was handed to the provider: timeout/5xx/transport
        // failures never prove no charge, so freeze the unverified remainder.
        if (usageConfigured) {
          await recorder.markUncertain(
            reservation.id,
            reason: 'providerFailure',
          );
        }
        await _markFailed(reservation);
        return err(FailureCode.modelUnavailable, failure.message);
      }
      final image = response.value;
      // Provider evidence exists (one image was generated): settle the charge
      // immediately. Every later failure is business-only and must not release
      // or erase this receipt.
      if (usageConfigured && !evidenceSettled) {
        final applied = await recorder.applyReceipt(
          reservation.id,
          UsageEvidence(
            items: [
              UsageMeasuredItem(
                itemKey: imageItemKey,
                metric: 'images',
                unit: 'image',
                actual: BigInt.one,
                source: 'provider_receipt',
                confidence: 'exact',
                status: 'known',
              ),
            ],
            finality: 'final',
            evidenceSource: 'adapter',
            eventId: 'image:generated',
            payloadDigest: sha256
                .convert(utf8.encode('image:1:${reservation.id}'))
                .toString(),
          ),
        );
        if (applied case Err<void>(:final failure)) {
          // The provider delivered an image but the receipt was not accepted:
          // freeze the unverified remainder so the attempt never stays
          // silently classified as a plain reservation.
          try {
            await recorder.markUncertain(
              reservation.id,
              reason: 'receiptApplyFailed',
            );
          } catch (_) {}
          await _markFailed(reservation);
          return Err(failure);
        }
        evidenceSettled = true;
      }
      if (image.bytes.isEmpty ||
          image.bytes.length > 8 * 1024 * 1024 ||
          !_isAllowedImage(image.mime, image.bytes)) {
        return await _markFailedAndReturn(
          reservation,
          'Generated image invalid',
        );
      }
      final uploadId = (await _attachments.initiateUpload(
        ownerAccountId: _ownerId,
        mime: image.mime,
        size: image.bytes.length,
        kind: 'image',
      ));
      if (uploadId case Err<Map<String, Object?>>()) {
        return await _markFailedAndReturn(
          reservation,
          'Generated image storage failed',
        );
      }
      final id = pendingUploadId = uploadId.value['uploadId']! as String;
      final uploaded = await _attachments.uploadChunk(
        ownerAccountId: _ownerId,
        uploadId: id,
        index: 0,
        bytes: image.bytes,
      );
      if (uploaded.isErr) {
        await _attachments.abortUpload(ownerAccountId: _ownerId, uploadId: id);
        return await _markFailedAndReturn(
          reservation,
          'Generated image storage failed',
        );
      }
      final digest = sha256.convert(image.bytes).toString();
      final completed = await _attachments.completeUpload(
        ownerAccountId: _ownerId,
        uploadId: id,
        expectedSha256: digest,
      );
      if (completed.isErr) {
        await _attachments.abortUpload(ownerAccountId: _ownerId, uploadId: id);
        return await _markFailedAndReturn(
          reservation,
          'Generated image storage failed',
        );
      }
      final attachmentId = createdAttachmentId =
          completed.value['id']! as String;
      final finish = await _withAi(ai, (tx, _) async {
        final current = await tx.query(
          '''
SELECT * FROM image_generations WHERE id=? AND status='generating' ''',
          [reservation.id],
        );
        if (current.isEmpty) {
          return err<void>(FailureCode.conflict, 'Image generation changed');
        }
        final settings = await _settingsInTx(tx, ai);
        final binding = await _bindingInTx(tx, ai);
        if (!settings.imageEnabled ||
            !_sceneEnabled(settings, scene) ||
            binding.isErr ||
            binding.value.providerId != reservation.providerId ||
            binding.value.model != reservation.model) {
          return err<void>(FailureCode.conflict, 'Image generation disabled');
        }
        final now = _clock.now().toUtc().toIso8601String();
        await tx.execute(
          '''
UPDATE image_generations SET status='completed',attachment_id=?,completed_at=?
WHERE id=? AND status='generating' ''',
          [attachmentId, now, reservation.id],
        );
        await references?.putRefInTransaction(
          tx,
          sourceKind: ContentRefKind.generatedImage,
          sourceId: reservation.id,
          slot: 'content',
          attachmentId: attachmentId,
          scopeId: _ownerId,
          createdAt: DateTime.parse(now),
        );
        await _audit(
          tx,
          actorId: _ownerId,
          action: 'image_generation.completed',
          targetId: reservation.id,
          meta: {'attachmentId': attachmentId},
        );
        return const Ok(null);
      });
      if (finish.isErr) {
        await _attachments.deleteAttachment(
          ownerAccountId: _ownerId,
          attachmentId: attachmentId,
        );
        await _markFailed(reservation);
        return Err(finish.failureOrNull!);
      }
      committed = true;
      final stored = await getGeneration(ai, reservation.id);
      if (stored.isErr) {
        return err(FailureCode.internal, 'Completed image cannot be read');
      }
      return stored;
    } catch (_) {
      if (committed) {
        return err(FailureCode.internal, 'Completed image cannot be read');
      }
      final uploadId = pendingUploadId;
      final attachmentId = createdAttachmentId;
      if (uploadId != null) {
        try {
          await _attachments.abortUpload(
            ownerAccountId: _ownerId,
            uploadId: uploadId,
          );
        } catch (_) {}
      }
      if (attachmentId != null) {
        try {
          await _attachments.deleteAttachment(
            ownerAccountId: _ownerId,
            attachmentId: attachmentId,
          );
        } catch (_) {}
      }
      if (usageConfigured) {
        try {
          if (handedOff && !evidenceSettled) {
            await recorder.markUncertain(
              reservation.id,
              reason: 'providerFailure',
            );
          } else if (reserved && !handedOff) {
            await recorder.confirmNoCharge(
              reservation.id,
              reason: 'imagePreSendRefused',
            );
          }
        } catch (_) {}
      }
      await _markFailed(reservation);
      return err(FailureCode.modelUnavailable, 'Image generation failed');
    }
  }

  /// Releases a reservation whose dispatch claim was refused before any
  /// provider hand-off (the provider was never called).
  Future<void> _releaseUnsentMetered(
    UsageRecorder recorder,
    _Reservation reservation,
  ) async {
    try {
      await recorder.confirmNoCharge(
        reservation.id,
        reason: 'dispatchClaimRejected',
      );
    } catch (_) {}
  }

  Future<Result<GeneratedImageRecord>> _markFailedAndReturn(
    _Reservation reservation,
    String message, {
    UsageMeter? usage,
    BudgetLayer? usageLayer,
  }) async {
    await _markFailed(reservation, usage: usage, usageLayer: usageLayer);
    return err(FailureCode.modelUnavailable, message);
  }

  Future<void> _markFailed(
    _Reservation reservation, {
    UsageMeter? usage,
    BudgetLayer? usageLayer,
  }) async {
    await _db.transaction((tx) async {
      final changed = await tx.execute(
        '''
UPDATE image_generations SET status='failed'
WHERE id=? AND status='generating' ''',
        [reservation.id],
      );
      if (changed == 1) {
        if (usage != null && usageLayer != null) {
          await usage.releaseRequestInTransaction(
            tx,
            reservation.ai,
            requestId: reservation.id,
            layer: usageLayer,
            capability: usageCapability,
          );
        }
        await _audit(
          tx,
          actorId: _ownerId,
          action: 'image_generation.failed',
          targetId: reservation.id,
        );
      }
    });
  }

  GeneratedImageRecord _record(Map<String, Object?> row) =>
      GeneratedImageRecord(
        id: row['id']! as String,
        ownerId: row['owner_id']! as String,
        aiProfileId: row['ai_profile_id']! as String,
        requestId: row['request_id']! as String,
        scene: ImageGenerationScene.parse(row['scene']! as String),
        status: row['status']! as String,
        usageDay: row['usage_day']! as String,
        providerId: row['provider_id']! as String,
        model: row['model']! as String,
        createdAt: row['created_at']! as String,
        attachmentId: row['attachment_id'] as String?,
        completedAt: row['completed_at'] as String?,
        policyCategory: row['policy_category'] as String?,
        generated: row['status'] == 'completed',
        generatedLabel: generatedLabel,
      );

  static bool _isAllowedImage(String mime, List<int> bytes) =>
      (mime == 'image/png' &&
          bytes.length >= 8 &&
          bytes[0] == 0x89 &&
          bytes[1] == 0x50 &&
          bytes[2] == 0x4e &&
          bytes[3] == 0x47) ||
      (mime == 'image/jpeg' &&
          bytes.length >= 3 &&
          bytes[0] == 0xff &&
          bytes[1] == 0xd8 &&
          bytes[2] == 0xff);

  Future<void> _audit(
    Tx tx, {
    required String actorId,
    required String action,
    required String targetId,
    Map<String, Object?> meta = const <String, Object?>{},
  }) async {
    final writer = _writeAudit;
    if (writer == null) return;
    await writer(
      tx,
      AuditEntry(
        at: _clock.now().toUtc(),
        actorId: actorId,
        action: action,
        targetKind: 'image_generation',
        targetId: targetId,
        meta: meta,
      ),
    );
  }
}
