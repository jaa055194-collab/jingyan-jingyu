/// AC-12 生产者排程：每个 AI 每轮只处理一个场景，生成结果按场景进入主人
/// 私聊或统一图片审批。所有外部生图仍由 [ImageGenerationService] 负责开关、
/// 绑定、内容策略、日限与密钥保护；本服务只决定「此刻是否该尝试」。
library;

import 'package:jingyu_core/jingyu_core.dart';

import '../ai/companion/companion_support.dart';
import '../ai/companion/image_approval.dart';
import '../models/image_generation.dart';
import '../storage/database.dart';
import 'generated_image_delivery.dart';

final class _ProducerContext {
  const _ProducerContext({
    required this.ownerId,
    required this.aiProfileId,
    required this.aiAccountId,
    required this.displayName,
    required this.offsetMinutes,
    required this.quietStart,
    required this.quietEnd,
    required this.blocked,
    required this.activity,
  });

  final String ownerId;
  final String aiProfileId;
  final String aiAccountId;
  final String displayName;
  final int offsetMinutes;
  final int quietStart;
  final int quietEnd;
  final bool blocked;
  final String? activity;
}

/// 生产者服务。`generationForOwner` 由组合根按 owner 构造既有生图服务，
/// `approvals` 是 M06 的统一审批创建端口；本服务不自行解密或写入审批正文。
final class ImageProducerService {
  ImageProducerService({
    required Database database,
    required Clock clock,
    required ImageGenerationService Function(String ownerId) generationForOwner,
    required GeneratedImageDeliveryService delivery,
    required ImageApprovalPort approvals,
  }) : _db = database,
       _clock = clock,
       _generationForOwner = generationForOwner,
       _delivery = delivery,
       _approvals = approvals;

  final Database _db;
  final Clock _clock;
  final ImageGenerationService Function(String ownerId) _generationForOwner;
  final GeneratedImageDeliveryService _delivery;
  final ImageApprovalPort _approvals;

  static const pollInterval = Duration(seconds: 60);
  static const _defaultOffset = 8 * 60;
  static const _defaultQuietStart = 23 * 60;
  static const _defaultQuietEnd = 8 * 60;
  static const _chatScenes = {
    ImageGenerationScene.selfieShare,
    ImageGenerationScene.stickerGeneration,
    ImageGenerationScene.chatUnprompted,
    ImageGenerationScene.proactiveToOwner,
  };
  static const _sceneOrder = [
    ImageGenerationScene.selfieShare,
    ImageGenerationScene.stickerGeneration,
    ImageGenerationScene.chatUnprompted,
    ImageGenerationScene.proactiveToOwner,
    ImageGenerationScene.diaryIllustration,
    ImageGenerationScene.momentIllustration,
  ];

  /// 扫描全部有效 owner↔AI 配对。单个配对失败不影响其他配对，也不把 prompt、
  /// provider 响应或密钥带进日志/异常；下一轮仍受每日台账约束。
  Future<void> tick() async {
    final List<Map<String, Object?>> pairs;
    try {
      pairs = await _db.query('''
SELECT o.operator_id AS owner_id,p.id AS ai_profile_id
FROM ai_operator o
JOIN account owner ON owner.id=o.operator_id
 AND owner.kind='human' AND owner.disabled=0
JOIN account ai ON ai.id=o.ai_id AND ai.kind='ai' AND ai.disabled=0
JOIN ai_profile p ON p.account_id=ai.id
ORDER BY o.operator_id,p.id
''');
    } catch (_) {
      return;
    }
    for (final pair in pairs) {
      try {
        await runForAi(
          ownerId: pair['owner_id']! as String,
          aiProfileId: pair['ai_profile_id']! as String,
        );
      } catch (_) {
        // 排程是尽力而为的后台任务；持久化失败保持静默，绝不伪造成功。
      }
    }
  }

  /// 为一个 AI 执行一轮选择。返回的摘要只含场景、generation/approval 标识
  /// 和状态，便于组合测试及运维观察；不会返回 prompt 或附件字节。
  Future<Result<List<Map<String, Object?>>>> runForAi({
    required String ownerId,
    required String aiProfileId,
  }) async {
    final AiId ai;
    try {
      validateId(ownerId, kind: 'owner');
      ai = AiId.parse(aiProfileId);
    } on FormatException {
      return err(
        FailureCode.invalidArgument,
        'Invalid image producer identity',
      );
    }

    final loaded = await _loadContext(ownerId, ai);
    if (loaded.isErr) return Err(loaded.failureOrNull!);
    final context = loaded.value;
    if (context.blocked) return const Ok([]);
    final now = _clock.now().toUtc();
    if (_inQuietWindow(now, context)) return const Ok([]);

    final generation = _generationForOwner(ownerId);
    final settings = await generation.settings(ai);
    if (settings.isErr) return Err(settings.failureOrNull!);
    if (!settings.value.imageEnabled) return const Ok([]);

    // usage_day 与 ImageGenerationService 使用同一宿主日界；owner 偏移只用于
    // 静默窗和日记所属日，避免查询键与生成入库键发生漂移。
    final usageDay = currentDayKey(_clock);
    final localDay = dayKey(localWallOf(now, context.offsetMinutes));
    for (final scene in _sceneOrder) {
      if (!_sceneEnabled(settings.value, scene)) continue;
      if (await _usedSceneToday(ownerId, ai.value, scene, usageDay)) continue;
      String? diaryEntryId;
      if (scene == ImageGenerationScene.diaryIllustration) {
        diaryEntryId = await _diaryCandidate(context, localDay);
        if (diaryEntryId == null) continue;
      }
      final result = await _runScene(
        context,
        generation,
        ai,
        scene,
        usageDay,
        diaryEntryId: diaryEntryId,
      );
      return result.map((summary) => [summary]);
    }
    return const Ok([]);
  }

  Future<Result<_ProducerContext>> _loadContext(
    String ownerId,
    AiId ai,
  ) => _db.transaction((tx) async {
    final owned = await tx.query(
      '''
SELECT a.id AS ai_account_id,a.display_name
FROM ai_profile p
JOIN account a ON a.id=p.account_id AND a.kind='ai' AND a.disabled=0
JOIN ai_operator o ON o.ai_id=a.id AND o.operator_id=?
JOIN account owner ON owner.id=o.operator_id
 AND owner.kind='human' AND owner.disabled=0
WHERE p.id=?''',
      [ownerId, ai.value],
    );
    if (owned.length != 1) {
      return err<_ProducerContext>(
        FailureCode.notFound,
        'AI identity not found',
      );
    }
    var blocked = false;
    if (await _tableExistsInTx(tx, 'owner_model_proactive_stops')) {
      final stops = await tx.query(
        'SELECT blocked FROM owner_model_proactive_stops WHERE owner_id=?',
        [ownerId],
      );
      blocked = stops.isNotEmpty && stops.single['blocked'] == 1;
    }
    // AC-04/FR-44：L0 完全静默，所有主动生图（含日记/朋友圈候选）顺延。
    if (await _tableExistsInTx(tx, 'ai_social_levels')) {
      final levels = await tx.query(
        'SELECT level FROM ai_social_levels WHERE owner_id=? AND ai_profile_id=?',
        [ownerId, ai.value],
      );
      if (levels.isNotEmpty && levels.single['level'] == 'L0') {
        blocked = true;
      }
    }
    var offset = _defaultOffset;
    var quietStart = _defaultQuietStart;
    var quietEnd = _defaultQuietEnd;
    if (await _tableExistsInTx(tx, 'owner_model_proactive')) {
      final rows = await tx.query(
        '''SELECT offset_minutes,quiet_start,quiet_end
FROM owner_model_proactive WHERE owner_id=? AND ai_profile_id=?''',
        [ownerId, ai.value],
      );
      if (rows.isNotEmpty) {
        final row = rows.single;
        final storedOffset = row['offset_minutes'];
        final storedStart = row['quiet_start'];
        final storedEnd = row['quiet_end'];
        if (storedOffset is int &&
            storedOffset >= -840 &&
            storedOffset <= 840) {
          offset = storedOffset;
        }
        if (storedStart is int && storedStart >= 0 && storedStart <= 1439) {
          quietStart = storedStart;
        }
        if (storedEnd is int && storedEnd >= 0 && storedEnd <= 1439) {
          quietEnd = storedEnd;
        }
      }
    }
    String? activity;
    if (await _tableExistsInTx(tx, 'life_state')) {
      final rows = await tx.query(
        '''SELECT activity FROM life_state
WHERE owner_id=? AND ai_profile_id=?''',
        [ownerId, ai.value],
      );
      if (rows.isNotEmpty) activity = rows.single['activity'] as String?;
    }
    return Ok(
      _ProducerContext(
        ownerId: ownerId,
        aiProfileId: ai.value,
        aiAccountId: owned.single['ai_account_id']! as String,
        displayName: owned.single['display_name']! as String,
        offsetMinutes: offset,
        quietStart: quietStart,
        quietEnd: quietEnd,
        blocked: blocked,
        activity: activity,
      ),
    );
  });

  static bool _inQuietWindow(DateTime now, _ProducerContext context) {
    final wall = localWallOf(now, context.offsetMinutes);
    final minute = wall.hour * 60 + wall.minute;
    final start = context.quietStart;
    final end = context.quietEnd;
    if (start == end) return false;
    return start < end
        ? minute >= start && minute < end
        : minute >= start || minute < end;
  }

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

  Future<bool> _usedSceneToday(
    String ownerId,
    String aiProfileId,
    ImageGenerationScene scene,
    String usageDay,
  ) async => (await _db.query(
    '''SELECT 1 FROM image_generations
WHERE owner_id=? AND ai_profile_id=? AND scene=? AND usage_day=? LIMIT 1''',
    [ownerId, aiProfileId, scene.wireName, usageDay],
  )).isNotEmpty;

  Future<String?> _diaryCandidate(
    _ProducerContext context,
    String localDay,
  ) async {
    if (!await _tableExists('companion_diary_entries')) return null;
    final columns = await _db.query(
      'PRAGMA table_info(companion_diary_entries)',
    );
    final hasAttachment = columns.any((row) => row['name'] == 'attachment_id');
    final entries = await _db.query(
      '''SELECT id FROM companion_diary_entries
WHERE owner_account_id=? AND ai_account_id=? AND diary_day=? AND status='written'
${hasAttachment ? 'AND attachment_id IS NULL' : ''}
ORDER BY created_at,id LIMIT 1''',
      [context.ownerId, context.aiAccountId, localDay],
    );
    if (entries.isEmpty) return null;
    final entryId = entries.single['id']! as String;
    if (await _tableExists('companion_image_approvals')) {
      final pending = await _db.query(
        '''SELECT 1 FROM companion_image_approvals
WHERE owner_account_id=? AND ai_account_id=? AND target_kind='diary'
 AND target_id=? AND status='pending' LIMIT 1''',
        [context.ownerId, context.aiAccountId, entryId],
      );
      if (pending.isNotEmpty) return null;
    }
    return entryId;
  }

  Future<Result<Map<String, Object?>>> _runScene(
    _ProducerContext context,
    ImageGenerationService generation,
    AiId ai,
    ImageGenerationScene scene,
    String usageDay, {
    String? diaryEntryId,
  }) async {
    final generated = await generation.generate(
      ai,
      scene: scene,
      requestId: 'producer-${scene.wireName}-$usageDay',
      prompt: _prompt(scene, context.displayName, context.activity),
    );
    if (generated.isErr) return Err(generated.failureOrNull!);
    final record = generated.value;
    final attachmentId = record.attachmentId;
    if (attachmentId == null) {
      return err(
        FailureCode.internal,
        'Generated image attachment unavailable',
      );
    }

    if (_chatScenes.contains(scene)) {
      final clientMsgId = _boundedClientMessageId(scene, record.id);
      final delivered = await _delivery.deliverToOwner(
        ownerId: context.ownerId,
        aiProfileId: context.aiProfileId,
        generationId: record.id,
        clientMsgId: clientMsgId,
      );
      if (delivered.isErr) return Err(delivered.failureOrNull!);
      return Ok({
        'scene': scene.wireName,
        'generationId': record.id,
        'status': 'delivered',
        'conversationId': delivered.value['conversationId'],
        'duplicate': delivered.value['duplicate'],
      });
    }

    if (scene == ImageGenerationScene.diaryIllustration) {
      final approval = await _approvals(
        ownerAccountId: context.ownerId,
        aiAccountId: context.aiAccountId,
        generationId: record.id,
        scene: scene.wireName,
        targetKind: 'diary',
        targetId: diaryEntryId,
        title: '她想给今天的日记配一张图',
        detail: null,
        payload: {'attachmentId': attachmentId},
      );
      if (approval.isErr) return Err(approval.failureOrNull!);
      return Ok({
        'scene': scene.wireName,
        'generationId': record.id,
        'approvalId': approval.value,
        'status': 'approval_pending',
      });
    }

    const text = '今天也想把平凡的一刻，温柔地分享给你。';
    final approval = await _approvals(
      ownerAccountId: context.ownerId,
      aiAccountId: context.aiAccountId,
      generationId: record.id,
      scene: scene.wireName,
      targetKind: 'moment',
      targetId: null,
      title: '她想发一条带配图的朋友圈',
      detail: text,
      payload: {
        'text': text,
        'visibility': 'friends',
        'topics': <String>[],
        'attachmentId': attachmentId,
      },
    );
    if (approval.isErr) return Err(approval.failureOrNull!);
    return Ok({
      'scene': scene.wireName,
      'generationId': record.id,
      'approvalId': approval.value,
      'status': 'approval_pending',
    });
  }

  static String _boundedClientMessageId(
    ImageGenerationScene scene,
    String generationId,
  ) {
    final value = 'producer-${scene.wireName}-$generationId';
    return value.length <= 64 ? value : value.substring(0, 64);
  }

  static String _prompt(
    ImageGenerationScene scene,
    String displayName,
    String? activity,
  ) {
    final name = _safeDisplayName(displayName);
    final current = _activityText(activity);
    final action = switch (scene) {
      ImageGenerationScene.selfieShare => '画一张轻松明亮的自画像',
      ImageGenerationScene.stickerGeneration => '把此刻心情做成简洁可爱的聊天贴纸',
      ImageGenerationScene.chatUnprompted => '把此刻心情画成一张温柔的小卡片',
      ImageGenerationScene.proactiveToOwner => '为主人画一张今天的小问候',
      ImageGenerationScene.diaryIllustration => '为今天的日记画一张配图',
      ImageGenerationScene.momentIllustration => '为今天的朋友圈画一张生活片段配图',
      ImageGenerationScene.userRequest => '画一张今天的小卡片',
    };
    return '$name正在$current，$action，插画风格、非写实摄影。';
  }

  static String _safeDisplayName(String raw) {
    var value = raw.replaceAll(RegExp(r'[\x00-\x1f\x7f]'), ' ').trim();
    const blocked = [
      '真实人物',
      '真实肖像',
      '真人',
      '儿童',
      '未成年人',
      '小孩',
      '婴儿',
      '少年',
      '少女',
      '公众人物',
      '名人',
      '明星',
      '政客',
      '冒充',
      '仿冒',
      '假冒',
      '伪装成',
    ];
    for (final word in blocked) {
      value = value.replaceAll(word, '');
    }
    value = value.replaceAll(RegExp(r'\s+'), ' ').trim();
    if (value.isEmpty || value.length > 40) return '她';
    return value;
  }

  static String _activityText(String? activity) => switch (activity) {
    'sleeping' => '安静休息',
    'waking' => '刚刚醒来',
    'washing' => '洗漱整理',
    'cooking' => '准备一餐',
    'eating' => '慢慢用餐',
    'reading' => '阅读',
    'writing' => '写字',
    'daydreaming' => '发呆遐想',
    'tidying' => '整理房间',
    'wateringPlants' => '照料绿植',
    'lookingOutside' => '看看窗外',
    'listeningToMusic' => '听音乐',
    'bathing' => '沐浴放松',
    'writingDiary' => '写日记',
    'waitingForYou' => '等待主人',
    _ => '度过日常',
  };

  static Future<bool> _tableExistsInTx(Tx tx, String table) async =>
      (await tx.query(
        "SELECT 1 FROM sqlite_master WHERE type='table' AND name=?",
        [table],
      )).isNotEmpty;

  Future<bool> _tableExists(String table) async => (await _db.query(
    "SELECT 1 FROM sqlite_master WHERE type='table' AND name=?",
    [table],
  )).isNotEmpty;
}
