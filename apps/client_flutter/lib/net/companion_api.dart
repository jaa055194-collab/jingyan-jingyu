/// FR-51/52/53/56 的客户端访问层：关于我档案、AI 日记、约定日程与提议收件箱。
///
/// 严格解析宿主回执：正文/状态/提醒全部来自宿主，客户端不推断、不本地造数据。
/// 写操作只在用户显式点击后发起一次，失败不自动重试；离线时页面只展示本地
/// 缓存（[CompanionCache]）并明确标注"离线缓存"，不进行任何写操作。
library;

export 'generated_image_attachment.dart' show GeneratedImageAttachment;

import 'dart:async';
import 'dart:io';

import 'package:jingyu_core/jingyu_core.dart';
import 'package:jingyu_protocol/jingyu_protocol.dart';

import 'host_connection.dart';
import 'generated_image_attachment.dart';
import '../data/companion_cache.dart';

/// 一条「重要日子」。
final class AboutMeDay {
  const AboutMeDay({
    required this.label,
    required this.date,
    required this.calendar,
    required this.leapMonth,
  });

  final String label;

  /// `MM-DD`。
  final String date;

  /// `gregorian` / `lunar`。
  final String calendar;

  final bool leapMonth;

  Map<String, Object?> toJson() => <String, Object?>{
    'label': label,
    'date': date,
    'calendar': calendar,
    'leapMonth': leapMonth,
  };

  static AboutMeDay fromJson(Object? value) {
    if (value is! Map ||
        value['label'] is! String ||
        value['date'] is! String ||
        value['calendar'] is! String ||
        value['leapMonth'] is! bool) {
      throw const FormatException('重要日子响应无效');
    }
    final label = (value['label'] as String).trim();
    final date = value['date'] as String;
    if (label.isEmpty || label.length > 40 || !_monthDay.hasMatch(date)) {
      throw const FormatException('重要日子响应无效');
    }
    final calendar = value['calendar'] as String;
    if (calendar != 'gregorian' && calendar != 'lunar') {
      throw const FormatException('重要日子历法无效');
    }
    return AboutMeDay(
      label: label,
      date: date,
      calendar: calendar,
      leapMonth: calendar == 'lunar' && value['leapMonth'] as bool,
    );
  }

  static final RegExp _monthDay = RegExp(r'^\d{2}-\d{2}$');
}

/// 关于我档案（宿主投影）。
final class AboutMeProfile {
  const AboutMeProfile({
    this.addressTerm,
    this.birthday,
    this.likes,
    this.taboos,
    this.routine,
    this.importantDays = const <AboutMeDay>[],
    this.timezoneOffsetMinutes = 480,
  });

  static const AboutMeProfile empty = AboutMeProfile();

  final String? addressTerm;
  final String? birthday;
  final String? likes;
  final String? taboos;
  final String? routine;
  final List<AboutMeDay> importantDays;
  final int timezoneOffsetMinutes;

  bool get isEmpty =>
      addressTerm == null &&
      birthday == null &&
      likes == null &&
      taboos == null &&
      routine == null &&
      importantDays.isEmpty;

  Map<String, Object?> toJson() => <String, Object?>{
    'addressTerm': addressTerm,
    'birthday': birthday,
    'likes': likes,
    'taboos': taboos,
    'routine': routine,
    'importantDays': [for (final day in importantDays) day.toJson()],
    'timezoneOffsetMinutes': timezoneOffsetMinutes,
  };

  static AboutMeProfile fromJson(Object? value) {
    if (value is! Map) throw const FormatException('关于我响应无效');
    for (final key in const [
      'addressTerm',
      'birthday',
      'likes',
      'taboos',
      'routine',
    ]) {
      final field = value[key];
      if (field != null && field is! String) {
        throw const FormatException('关于我响应无效');
      }
    }
    final rawDays = value['importantDays'];
    if (rawDays != null && rawDays is! List) {
      throw const FormatException('关于我响应无效');
    }
    final offset = value['timezoneOffsetMinutes'];
    if (offset is! int || offset < -720 || offset > 840) {
      throw const FormatException('关于我时区无效');
    }
    final days = <AboutMeDay>[
      for (final raw in (rawDays as List? ?? const []))
        AboutMeDay.fromJson(raw),
    ];
    if (days.length > 20) throw const FormatException('重要日子过多');
    return AboutMeProfile(
      addressTerm: _clean(value['addressTerm']),
      birthday: _clean(value['birthday']),
      likes: _clean(value['likes']),
      taboos: _clean(value['taboos']),
      routine: _clean(value['routine']),
      importantDays: List<AboutMeDay>.unmodifiable(days),
      timezoneOffsetMinutes: offset,
    );
  }

  static String? _clean(Object? value) =>
      value is String && value.trim().isNotEmpty ? value.trim() : null;
}

/// 关于我档案的一页（含修订号与更新时间）。
final class AboutMeSnapshot {
  const AboutMeSnapshot({
    required this.revision,
    required this.profile,
    this.updatedAt,
  });

  final int revision;
  final AboutMeProfile profile;
  final DateTime? updatedAt;

  static AboutMeSnapshot fromJson(Object? value) {
    if (value is! Map || value['revision'] is! int) {
      throw const FormatException('关于我响应无效');
    }
    final updatedAt = value['updatedAt'];
    return AboutMeSnapshot(
      revision: value['revision'] as int,
      profile: AboutMeProfile.fromJson(value['profile']),
      updatedAt: updatedAt is String ? DateTime.parse(updatedAt) : null,
    );
  }
}

/// 每 AI「在对话中使用关于我」开关（默认开；无行时 defaults 为 true）。
final class AboutMeContextSettings {
  const AboutMeContextSettings({
    required this.revision,
    required this.enabled,
    required this.defaults,
    this.updatedAt,
  });

  final int revision;
  final bool enabled;

  /// True when the host has no stored row yet and is serving the product
  /// default (enabled). The first explicit confirmation writes a row.
  final bool defaults;
  final DateTime? updatedAt;

  static AboutMeContextSettings fromJson(Object? value) {
    if (value is! Map ||
        value['revision'] is! int ||
        value['enabled'] is! bool ||
        value['defaults'] is! bool) {
      throw const FormatException('关于我对话开关响应无效');
    }
    final updatedAt = value['updatedAt'];
    if (updatedAt != null && updatedAt is! String) {
      throw const FormatException('关于我对话开关响应无效');
    }
    return AboutMeContextSettings(
      revision: value['revision'] as int,
      enabled: value['enabled'] as bool,
      defaults: value['defaults'] as bool,
      updatedAt: updatedAt == null ? null : DateTime.parse(updatedAt as String),
    );
  }
}

/// 一条档案修改历史。
final class AboutMeHistoryItem {
  const AboutMeHistoryItem({
    required this.id,
    required this.revision,
    required this.actor,
    required this.fields,
    required this.createdAt,
    this.reason,
  });

  final String id;
  final int revision;
  final String actor;
  final List<String> fields;
  final String? reason;
  final DateTime createdAt;

  static AboutMeHistoryItem fromJson(Object? value) {
    if (value is! Map ||
        value['id'] is! String ||
        value['revision'] is! int ||
        value['actor'] is! String ||
        value['fields'] is! List ||
        value['createdAt'] is! String) {
      throw const FormatException('关于我历史响应无效');
    }
    final fields = <String>[
      for (final field in value['fields'] as List)
        if (field is String && field.isNotEmpty) field,
    ];
    final reason = value['reason'];
    if (reason != null && reason is! String) {
      throw const FormatException('关于我历史响应无效');
    }
    return AboutMeHistoryItem(
      id: value['id'] as String,
      revision: value['revision'] as int,
      actor: value['actor'] as String,
      fields: List<String>.unmodifiable(fields),
      reason: reason as String?,
      createdAt: DateTime.parse(value['createdAt'] as String),
    );
  }
}

/// 一条日记（正文只在 owner 已获同意时存在）。
final class DiaryEntry {
  const DiaryEntry({
    required this.id,
    required this.day,
    required this.status,
    required this.written,
    required this.visible,
    required this.createdAt,
    this.content,
    this.skippedReason,
    this.shareOfferId,
    this.sharePending = false,
    this.attachmentId,
    this.generationId,
    this.generated = false,
    this.generatedLabel,
  });

  final String id;
  final String day;
  final String status;
  final bool written;
  final bool visible;
  final String? content;
  final String? skippedReason;
  final String? shareOfferId;
  final bool sharePending;
  final String? attachmentId;
  final String? generationId;
  final bool generated;
  final String? generatedLabel;
  final DateTime createdAt;

  bool get skipped => status == 'skipped';

  static DiaryEntry fromJson(Object? value) {
    if (value is! Map ||
        value['id'] is! String ||
        value['day'] is! String ||
        value['status'] is! String ||
        value['written'] is! bool ||
        value['visible'] is! bool ||
        value['createdAt'] is! String ||
        value['sharePending'] is! bool) {
      throw const FormatException('日记响应无效');
    }
    final content = value['content'];
    final skippedReason = value['skippedReason'];
    final shareOfferId = value['shareOfferId'];
    if (content != null && content is! String) {
      throw const FormatException('日记响应无效');
    }
    if (skippedReason != null && skippedReason is! String) {
      throw const FormatException('日记响应无效');
    }
    if (shareOfferId != null && shareOfferId is! String) {
      throw const FormatException('日记响应无效');
    }
    const illustrationKeys = [
      'attachmentId',
      'generationId',
      'generated',
      'generatedLabel',
    ];
    if (illustrationKeys.any((key) => !value.containsKey(key))) {
      throw const FormatException('日记插画响应无效');
    }
    final attachmentId = value['attachmentId'];
    final generationId = value['generationId'];
    final generated = value['generated'];
    final generatedLabel = value['generatedLabel'];
    if ((attachmentId != null && attachmentId is! String) ||
        (generationId != null && generationId is! String) ||
        generated is! bool ||
        (generatedLabel != null && generatedLabel is! String) ||
        (generated
            ? attachmentId == null ||
                  generationId == null ||
                  generatedLabel == null
            : generatedLabel != null)) {
      throw const FormatException('日记插画响应无效');
    }
    final visible = value['visible'] as bool;
    if (visible && content is! String) {
      throw const FormatException('已同意的日记缺少正文');
    }
    if (!visible && content != null) {
      throw const FormatException('私密日记不应带正文');
    }
    return DiaryEntry(
      id: value['id'] as String,
      day: value['day'] as String,
      status: value['status'] as String,
      written: value['written'] as bool,
      visible: visible,
      content: content as String?,
      skippedReason: skippedReason as String?,
      shareOfferId: shareOfferId as String?,
      sharePending: value['sharePending'] as bool,
      attachmentId: attachmentId as String?,
      generationId: generationId as String?,
      generated: generated,
      generatedLabel: generatedLabel as String?,
      createdAt: DateTime.parse(value['createdAt'] as String),
    );
  }
}

/// 生成结果。
final class DiaryGenerationResult {
  const DiaryGenerationResult({
    required this.entry,
    required this.duplicate,
    this.shareOfferId,
  });

  final DiaryEntry entry;
  final bool duplicate;
  final String? shareOfferId;
}

/// 一条提醒位点。
final class CommitmentReminder {
  const CommitmentReminder({
    required this.kind,
    required this.dueAt,
    this.deliveredAt,
    this.scheduleGeneration,
  });

  final String kind;
  final DateTime dueAt;
  final DateTime? deliveredAt;

  /// 该提醒位点所属的排期代次；旧宿主不返回时保持 null（字段缺失），与
  /// [DueReminder.scheduleGeneration] 同一口径。
  final int? scheduleGeneration;

  static CommitmentReminder fromJson(Object? value) {
    if (value is! Map ||
        value['kind'] is! String ||
        value['dueAt'] is! String) {
      throw const FormatException('提醒位点响应无效');
    }
    final deliveredAt = value['deliveredAt'];
    if (deliveredAt != null && deliveredAt is! String) {
      throw const FormatException('提醒位点响应无效');
    }
    final generation = value['scheduleGeneration'];
    if (generation != null && (generation is! int || generation < 1)) {
      throw const FormatException('提醒位点响应无效');
    }
    return CommitmentReminder(
      kind: value['kind'] as String,
      dueAt: DateTime.parse(value['dueAt'] as String),
      deliveredAt: deliveredAt is String ? DateTime.parse(deliveredAt) : null,
      scheduleGeneration: generation as int?,
    );
  }
}

/// 一条约定（宿主投影）。
final class Commitment {
  const Commitment({
    required this.id,
    required this.status,
    required this.title,
    required this.startsAt,
    required this.utcOffsetMinutes,
    required this.evidenceLevel,
    required this.source,
    required this.confidence,
    required this.createdAt,
    required this.reminders,
    this.detail,
    this.quote,
    this.endsAt,
    this.decidedAt,
    this.completedAt,
    this.candidateExpiresAt,
  });

  final String id;
  final String status;
  final String title;
  final String? detail;
  final String? quote;
  final DateTime startsAt;
  final DateTime? endsAt;
  final int utcOffsetMinutes;
  final String evidenceLevel;
  final String source;
  final int confidence;
  final DateTime? decidedAt;
  final DateTime? completedAt;
  final DateTime? candidateExpiresAt;
  final DateTime createdAt;
  final List<CommitmentReminder> reminders;

  bool get candidate => status == 'candidate';
  bool get confirmed => status == 'confirmed';
  bool get closed => status == 'cancelled' || status == 'completed';

  static Commitment fromJson(Object? value) {
    if (value is! Map ||
        value['id'] is! String ||
        value['status'] is! String ||
        value['title'] is! String ||
        value['startsAt'] is! String ||
        value['utcOffsetMinutes'] is! int ||
        value['evidenceLevel'] is! String ||
        value['source'] is! String ||
        value['confidence'] is! int ||
        value['createdAt'] is! String ||
        value['reminders'] is! List) {
      throw const FormatException('约定响应无效');
    }
    String? optional(Object? raw, String name) {
      if (raw == null) return null;
      if (raw is! String) throw FormatException('约定响应无效：$name');
      return raw;
    }

    final title = (value['title'] as String).trim();
    if (title.isEmpty) throw const FormatException('约定标题无效');
    final reminders = <CommitmentReminder>[
      for (final raw in value['reminders'] as List)
        CommitmentReminder.fromJson(raw),
    ];
    return Commitment(
      id: value['id'] as String,
      status: value['status'] as String,
      title: title,
      detail: optional(value['detail'], 'detail'),
      quote: optional(value['quote'], 'quote'),
      startsAt: DateTime.parse(value['startsAt'] as String),
      endsAt: value['endsAt'] == null
          ? null
          : DateTime.parse(optional(value['endsAt'], 'endsAt')!),
      utcOffsetMinutes: value['utcOffsetMinutes'] as int,
      evidenceLevel: value['evidenceLevel'] as String,
      source: value['source'] as String,
      confidence: value['confidence'] as int,
      decidedAt: value['decidedAt'] == null
          ? null
          : DateTime.parse(optional(value['decidedAt'], 'decidedAt')!),
      completedAt: value['completedAt'] == null
          ? null
          : DateTime.parse(optional(value['completedAt'], 'completedAt')!),
      candidateExpiresAt: value['candidateExpiresAt'] == null
          ? null
          : DateTime.parse(
              optional(value['candidateExpiresAt'], 'candidateExpiresAt')!,
            ),
      createdAt: DateTime.parse(value['createdAt'] as String),
      reminders: List<CommitmentReminder>.unmodifiable(reminders),
    );
  }
}

/// 一条到期待展示提醒。
final class DueReminder {
  const DueReminder({
    required this.commitmentId,
    required this.kind,
    required this.title,
    required this.startsAt,
    required this.dueAt,
    required this.overdueSeconds,
    this.scheduleGeneration,
  });

  final String commitmentId;
  final String kind;
  final String title;
  final DateTime startsAt;
  final DateTime dueAt;
  final int overdueSeconds;

  /// 这条提醒实际所属的排期代次（自 PR-1 起宿主按当前有效排期下发）。
  ///
  /// 旧宿主不返回该字段时保持 null，回执随之省略代次，不向不识别该字段的
  /// 旧宿主多发键。代次必须原样回传用户实际看到的这条提醒；重试时不得改填
  /// 最新代次（人格共同稿 v3 §2.1）。
  final int? scheduleGeneration;

  static DueReminder fromJson(Object? value) {
    if (value is! Map ||
        value['commitmentId'] is! String ||
        value['kind'] is! String ||
        value['title'] is! String ||
        value['startsAt'] is! String ||
        value['dueAt'] is! String ||
        value['overdueSeconds'] is! int) {
      throw const FormatException('提醒响应无效');
    }
    final generation = value['scheduleGeneration'];
    if (generation != null && (generation is! int || generation < 1)) {
      throw const FormatException('提醒响应无效');
    }
    return DueReminder(
      commitmentId: value['commitmentId'] as String,
      kind: value['kind'] as String,
      title: value['title'] as String,
      startsAt: DateTime.parse(value['startsAt'] as String),
      dueAt: DateTime.parse(value['dueAt'] as String),
      overdueSeconds: value['overdueSeconds'] as int,
      scheduleGeneration: generation as int?,
    );
  }
}

/// 提醒回执的宿主裁决结果（自 PR-1 起宿主按排期代次裁决）。
final class ReminderAckResult {
  const ReminderAckResult({
    required this.acknowledged,
    this.staleSchedule = false,
    this.scheduleGenerationRequired = false,
    this.currentScheduleGeneration,
  });

  /// 宿主是否把**当前有效排期**的这条提醒记为已展示。重复回执也可能为
  /// `false`（幂等），以重新读取的提醒列表为准。
  final bool acknowledged;

  /// 回执携带的是旧代次：宿主保持新提醒待展示。
  final bool staleSchedule;

  /// 约定已改期而回执缺代次：宿主零写入，需携带用户实际看到那条提醒的代次重试。
  final bool scheduleGenerationRequired;

  /// 宿主当前有效代次，仅供诊断；**不得**用它自动补发或改填回执代次。
  final int? currentScheduleGeneration;

  /// 回执已过期：调用方重新加载提醒列表，等用户对当前提醒再次确认。
  bool get stale => staleSchedule || scheduleGenerationRequired;

  static ReminderAckResult fromJson(Object? value) {
    if (value is! Map || value['acknowledged'] is! bool) {
      throw const FormatException('提醒回执响应无效');
    }
    bool flag(String key) {
      final raw = value[key];
      if (raw == null) return false;
      if (raw is! bool) throw const FormatException('提醒回执响应无效');
      return raw;
    }

    final current = value['currentScheduleGeneration'];
    if (current != null && (current is! int || current < 1)) {
      throw const FormatException('提醒回执响应无效');
    }
    return ReminderAckResult(
      acknowledged: value['acknowledged'] as bool,
      staleSchedule: flag('staleSchedule'),
      scheduleGenerationRequired: flag('scheduleGenerationRequired'),
      currentScheduleGeneration: current as int?,
    );
  }
}

/// 收件箱条目类型。
enum InboxItemType {
  aboutMe('about_me'),
  diaryShare('diary_share'),
  commitmentCandidate('commitment_candidate'),
  stickyCandidate('sticky_candidate'),
  imageApproval('image_approval');

  const InboxItemType(this.wire);

  final String wire;

  static InboxItemType? fromWire(String wire) {
    for (final value in InboxItemType.values) {
      if (value.wire == wire) return value;
    }
    return null;
  }
}

/// 一条待决事项。
final class InboxItem {
  const InboxItem({
    required this.itemId,
    required this.type,
    required this.title,
    required this.createdAt,
    this.aiAccountId,
    this.detail,
    this.expiresAt,
    this.metadata = const <String, Object?>{},
    this.stickyNoteId,
    this.stickyKind,
    this.stickyRevision,
    this.stickyDueAt,
    this.imageGenerationId,
    this.imageScene,
    this.imageTargetKind,
    this.imageTargetId,
    this.imageAttachmentId,
  });

  final String itemId;
  final InboxItemType type;
  final String title;
  final String? aiAccountId;
  final String? detail;
  final DateTime? expiresAt;
  final DateTime createdAt;
  final Map<String, Object?> metadata;

  /// Strictly parsed `sticky_candidate` metadata; never inferred from the title.
  final String? stickyNoteId;
  final String? stickyKind;
  final int? stickyRevision;
  final DateTime? stickyDueAt;

  /// Strictly parsed `image_approval` metadata; null on every other type.
  final String? imageGenerationId;
  final String? imageScene;
  final String? imageTargetKind;
  final String? imageTargetId;
  final String? imageAttachmentId;

  static InboxItem fromJson(Object? value) {
    if (value is! Map ||
        value['itemId'] is! String ||
        value['type'] is! String ||
        value['title'] is! String ||
        value['createdAt'] is! String) {
      throw const FormatException('收件箱响应无效');
    }
    final type = InboxItemType.fromWire(value['type'] as String);
    if (type == null) throw const FormatException('未知待决事项类型');
    final rawMeta = value['metadata'];
    final aiAccountId = value['aiAccountId'];
    final detail = value['detail'];
    final expiresAt = value['expiresAt'];
    if (aiAccountId != null && aiAccountId is! String) {
      throw const FormatException('收件箱响应无效');
    }
    if (detail != null && detail is! String) {
      throw const FormatException('收件箱响应无效');
    }
    if (expiresAt != null && expiresAt is! String) {
      throw const FormatException('收件箱响应无效');
    }
    final metadata = rawMeta is Map
        ? rawMeta.cast<String, Object?>()
        : const <String, Object?>{};
    String? stickyNoteId;
    String? stickyKind;
    int? stickyRevision;
    DateTime? stickyDueAt;
    if (type == InboxItemType.stickyCandidate) {
      final noteId = metadata['noteId'];
      final kind = metadata['kind'];
      final revision = metadata['revision'];
      final dueAt = metadata['dueAt'];
      if (noteId is! String || kind is! String || revision is! int) {
        throw const FormatException('便利贴候选信息无效');
      }
      try {
        validateId(noteId, kind: 'sticky');
      } on FormatException {
        throw const FormatException('便利贴候选信息无效');
      }
      if (!const {'todo', 'promise', 'link', 'idea'}.contains(kind) ||
          revision < 1 ||
          (dueAt != null && dueAt is! String)) {
        throw const FormatException('便利贴候选信息无效');
      }
      final parsedDue = dueAt is String ? DateTime.tryParse(dueAt) : null;
      if (dueAt != null && (parsedDue == null || !parsedDue.isUtc)) {
        throw const FormatException('便利贴候选到期时间无效');
      }
      stickyNoteId = noteId;
      stickyKind = kind;
      stickyRevision = revision;
      stickyDueAt = parsedDue;
    }
    String? imageGenerationId;
    String? imageScene;
    String? imageTargetKind;
    String? imageTargetId;
    String? imageAttachmentId;
    if (type == InboxItemType.imageApproval) {
      final generationId = metadata['generationId'];
      final scene = metadata['scene'];
      final targetKind = metadata['targetKind'];
      final targetId = metadata['targetId'];
      final attachmentId = metadata['attachmentId'];
      const scenes = {
        'user_request',
        'chat_unprompted',
        'proactive_to_owner',
        'selfie_share',
        'sticker_generation',
        'diary_illustration',
        'moment_illustration',
      };
      if (generationId is! String ||
          scene is! String ||
          !scenes.contains(scene) ||
          targetKind is! String ||
          !const {'diary', 'moment'}.contains(targetKind) ||
          (targetId != null && targetId is! String) ||
          (attachmentId != null && attachmentId is! String)) {
        throw const FormatException('生图审批信息无效');
      }
      try {
        imageGenerationId = validateId(generationId, kind: 'generation');
        if (targetId is String) imageTargetId = validateId(targetId);
        if (attachmentId is String) {
          imageAttachmentId = validateId(attachmentId, kind: 'attachment');
        }
      } on FormatException {
        throw const FormatException('生图审批信息无效');
      }
      imageScene = scene;
      imageTargetKind = targetKind;
    }
    return InboxItem(
      itemId: value['itemId'] as String,
      type: type,
      title: value['title'] as String,
      aiAccountId: aiAccountId as String?,
      detail: detail as String?,
      expiresAt: expiresAt is String ? DateTime.parse(expiresAt) : null,
      createdAt: DateTime.parse(value['createdAt'] as String),
      metadata: metadata,
      stickyNoteId: stickyNoteId,
      stickyKind: stickyKind,
      stickyRevision: stickyRevision,
      stickyDueAt: stickyDueAt,
      imageGenerationId: imageGenerationId,
      imageScene: imageScene,
      imageTargetKind: imageTargetKind,
      imageTargetId: imageTargetId,
      imageAttachmentId: imageAttachmentId,
    );
  }
}

/// 收件箱快照。
final class InboxSnapshot {
  const InboxSnapshot({required this.items, required this.counts});

  final List<InboxItem> items;
  final Map<InboxItemType, int> counts;

  int get total => items.length;
}

/// 严格访问宿主「记忆与陪伴」路由。
final class CompanionApi {
  CompanionApi(this.connection, {this.cache});
  final HostConnection connection;

  /// 可选的本机只读缓存：GET 成功即写入；宿主不可达时回退到上次原文。
  final CompanionCache? cache;

  /// 最近一次读取是否来自本机缓存（页面据此展示"离线缓存"提示）。
  bool fromCache = false;

  /// 最近一次读取的缓存时间。
  DateTime? cachedAt;

  // ---- FR-51 关于我 ----

  Future<AboutMeSnapshot> aboutMe(String aiId) async {
    final json = await _read(Routes.aiAboutMe, _aiPath(Routes.aiAboutMe, aiId));
    return AboutMeSnapshot.fromJson(json);
  }

  Future<AboutMeSnapshot> saveAboutMe(
    String aiId, {
    required AboutMeProfile profile,
    int? expectedRevision,
  }) async {
    final json = await _write(
      'PUT',
      _aiPath(Routes.aiAboutMe, aiId),
      body: {
        'profile': profile.toJson(),
        'expectedRevision': ?expectedRevision,
      },
    );
    return AboutMeSnapshot.fromJson(json);
  }

  Future<List<AboutMeHistoryItem>> aboutMeHistory(String aiId) async {    final json = await _read(
      Routes.aiAboutMeHistory,
      _aiPath(Routes.aiAboutMeHistory, aiId),
    );
    final items = json['items'];
    if (items is! List) throw const FormatException('关于我历史响应无效');
    return List<AboutMeHistoryItem>.unmodifiable(
      items.map(AboutMeHistoryItem.fromJson),
    );
  }

  Future<AboutMeSnapshot> rollbackAboutMe(
    String aiId, {
    required int revision,
  }) async {
    final json = await _write(
      'POST',
      _aiPath(Routes.aiAboutMeRollback, aiId),
      body: {'revision': revision},
    );
    return AboutMeSnapshot.fromJson(json);
  }

  /// 每 AI「在对话中使用关于我」开关：读取（默认开）与 CAS 写入。
  Future<AboutMeContextSettings> aboutMeContext(String aiId) async {
    final json = await _read(
      Routes.aiAboutMeContext,
      _aiPath(Routes.aiAboutMeContext, aiId),
    );
    return AboutMeContextSettings.fromJson(json);
  }

  Future<AboutMeContextSettings> setAboutMeContext(
    String aiId, {
    required int expectedRevision,
    required bool enabled,
  }) async {
    final json = await _write(
      'PUT',
      _aiPath(Routes.aiAboutMeContext, aiId),
      body: {'expectedRevision': expectedRevision, 'enabled': enabled},
    );
    return AboutMeContextSettings.fromJson(json);
  }

  // ---- FR-52 日记 ----

  Future<List<DiaryEntry>> diary(String aiId) async {
    final json = await _read(Routes.aiDiary, _aiPath(Routes.aiDiary, aiId));
    final items = json['items'];
    if (items is! List) throw const FormatException('日记列表响应无效');
    return List<DiaryEntry>.unmodifiable(items.map(DiaryEntry.fromJson));
  }

  Future<DiaryGenerationResult> generateDiary(
    String aiId, {
    required int utcOffsetMinutes,
  }) async {
    final json = await _write(
      'POST',
      _aiPath(Routes.aiDiaryGenerate, aiId),
      body: {'utcOffsetMinutes': utcOffsetMinutes},
    );
    final raw = json['entry'];
    if (raw is! Map || json['duplicate'] is! bool) {
      throw const FormatException('日记生成响应无效');
    }
    final shareOfferId = json['shareOfferId'];
    if (shareOfferId != null && shareOfferId is! String) {
      throw const FormatException('日记生成响应无效');
    }
    return DiaryGenerationResult(
      entry: DiaryEntry.fromJson(raw),
      duplicate: json['duplicate'] as bool,
      shareOfferId: shareOfferId as String?,
    );
  }

  Future<DiaryEntry> diaryEntry(String aiId, String entryId) async {
    final json = await _read(
      Routes.aiDiaryEntry,
      _aiPath(
        Routes.aiDiaryEntry,
        aiId,
        extra: {'entryId': validateId(entryId, kind: 'diary')},
      ),
    );
    return DiaryEntry.fromJson(json['entry']);
  }

  Future<GeneratedImageAttachment> readDiaryIllustration(
    String aiId,
    String generationId,
  ) async {
    final path = _aiPath(
      Routes.aiImageGenerationAttachment,
      aiId,
      extra: {'generationId': validateId(generationId, kind: 'generation')},
    );
    try {
      final json = await connection.getBoundedJson(
        path,
        maxResponseBytes: GeneratedImageAttachment.maxResponseBytes,
      );
      return GeneratedImageAttachment.fromJson(json);
    } on FormatException {
      throw const FormatException('日记插画响应无效');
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

  // ---- FR-53 约定日程 ----

  Future<List<Commitment>> commitments(String aiId) async {
    final json = await _read(
      Routes.aiCommitments,
      _aiPath(Routes.aiCommitments, aiId),
    );
    final items = json['items'];
    if (items is! List) throw const FormatException('约定列表响应无效');
    return List<Commitment>.unmodifiable(items.map(Commitment.fromJson));
  }

  Future<Commitment> createCommitment(
    String aiId, {
    required String title,
    required DateTime startsAt,
    required int utcOffsetMinutes,
    String? detail,
  }) async {
    final json = await _write(
      'POST',
      _aiPath(Routes.aiCommitments, aiId),
      body: {
        'title': title.trim(),
        'startsAt': startsAt.toUtc().toIso8601String(),
        'utcOffsetMinutes': utcOffsetMinutes,
        if (detail != null && detail.trim().isNotEmpty) 'detail': detail.trim(),
      },
    );
    return _commitmentFrom(json);
  }

  Future<Commitment> transitionCommitment(
    String aiId,
    String commitmentId, {
    required String status,
  }) async {
    final json = await _write(
      'PATCH',
      _aiPath(
        Routes.aiCommitment,
        aiId,
        extra: {'commitmentId': validateId(commitmentId, kind: 'commitment')},
      ),
      body: {'status': status},
    );
    return _commitmentFrom(json);
  }

  Future<List<DueReminder>> dueReminders(String aiId) async {
    final json = await _read(
      Routes.aiCommitmentReminders,
      _aiPath(Routes.aiCommitmentReminders, aiId),
    );
    final items = json['items'];
    if (items is! List) throw const FormatException('提醒响应无效');
    return List<DueReminder>.unmodifiable(items.map(DueReminder.fromJson));
  }

  /// 回执用户实际看到的那条提醒。
  ///
  /// [scheduleGeneration] 必须来自展示该提醒时宿主下发的代次
  /// （[DueReminder.scheduleGeneration]），原样回传；重试同一条提醒时沿用同一
  /// 账号、AI、约定、提醒类型与代次，**不得**用响应里的
  /// `currentScheduleGeneration` 自动补发。旧宿主未下发代次时传 null，请求体保持
  /// 空对象 `{}`。
  ///
  /// 返回宿主的裁决：旧代次（`staleSchedule`）或改期后缺代次
  /// （`scheduleGenerationRequired`）时宿主保持新提醒待展示，调用方重新加载提醒
  /// 列表、不做本地确认，等用户对当前提醒再次确认。
  Future<ReminderAckResult> acknowledgeReminder(
    String aiId,
    String commitmentId,
    String kind, {
    int? scheduleGeneration,
  }) async {
    final json = await _write(
      'POST',
      _aiPath(
        Routes.aiCommitmentReminderAck,
        aiId,
        extra: {
          'commitmentId': validateId(commitmentId, kind: 'commitment'),
          'kind': kind,
        },
      ),
      body: scheduleGeneration == null
          ? const <String, Object?>{}
          : <String, Object?>{'scheduleGeneration': scheduleGeneration},
    );
    return ReminderAckResult.fromJson(json);
  }

  // ---- FR-56 提收件箱 ----

  Future<InboxSnapshot> inbox(String aiId) async {
    final json = await _read(
      Routes.aiProposalInbox,
      _aiPath(Routes.aiProposalInbox, aiId),
    );
    final items = json['items'];
    final rawCounts = json['counts'];
    if (items is! List || rawCounts is! Map) {
      throw const FormatException('收件箱响应无效');
    }
    final parsed = <InboxItem>[
      for (final raw in items) InboxItem.fromJson(raw),
    ];
    final counts = <InboxItemType, int>{};
    for (final entry in rawCounts.entries) {
      final type = entry.key is String
          ? InboxItemType.fromWire(entry.key as String)
          : null;
      if (type != null && entry.value is int) {
        counts[type] = entry.value as int;
      }
    }
    return InboxSnapshot(
      items: List<InboxItem>.unmodifiable(parsed),
      counts: counts,
    );
  }

  /// 对一条待决事项做出决定（`approve` / `reject`）。
  Future<void> decideInbox(
    String aiId,
    String itemId, {
    required String decision,
  }) async {
    final json = await _write(
      'POST',
      _aiPath(Routes.aiProposalInboxItem, aiId, extra: {'itemId': itemId}),
      body: {'decision': decision},
    );
    final status = json['status'];
    if (status != null && status is! String) {
      throw const FormatException('收件箱裁决响应无效');
    }
    if (json['commitment'] != null) {
      // Marker for a confirmed candidate: the commitment must be confirmed.
      final commitment = Commitment.fromJson(json['commitment']);
      if (commitment.status != 'confirmed') {
        throw const FormatException('约定未按预期确认');
      }
    }
  }

  static Commitment _commitmentFrom(Map<String, Object?> json) {
    final raw = json['commitment'];
    if (raw is! Map) throw const FormatException('约定响应无效');
    return Commitment.fromJson(raw);
  }

  String _aiPath(
    String pattern,
    String aiId, {
    Map<String, String> extra = const {},
  }) {
    var path = pattern.replaceFirst(
      '{aiId}',
      Uri.encodeComponent(validateId(aiId, kind: 'ai')),
    );
    for (final entry in extra.entries) {
      path = path.replaceFirst(
        '{${entry.key}}',
        Uri.encodeComponent(entry.value),
      );
    }
    return path;
  }

  Future<Map<String, Object?>> _read(String route, String path) async {
    final store = cache;
    try {
      final json = await connection.request(
        'GET',
        path,
        retryAuthentication: false,
      );
      fromCache = false;
      cachedAt = null;
      if (store != null && isCompanionCacheablePath(path)) {
        await store.write(path, json);
      }
      return json;
    } on HostRequestException catch (error) {
      final cached = store == null ? null : await store.read(path);
      if (cached != null && error.failure.code == FailureCode.unavailable) {
        fromCache = true;
        cachedAt = await store!.cachedAt(path);
        return cached;
      }
      rethrow;
    } on FormatException {
      rethrow;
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

  Future<Map<String, Object?>> _write(
    String method,
    String path, {
    required Map<String, Object?> body,
  }) async {
    try {
      return await connection.request(
        method,
        path,
        body: body,
        retryAuthentication: false,
      );
    } on FormatException {
      rethrow;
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
