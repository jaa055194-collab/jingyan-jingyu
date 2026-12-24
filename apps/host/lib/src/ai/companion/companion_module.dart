/// M06「记忆与陪伴」HTTP 模块：关于我档案、AI 日记、约定日程、统一提议收件箱。
///
/// 认证约定与 goals/persona 模块一致：身份只取认证主体，请求体不接受
/// actor/owner；pipeline 已认证一次后这里再用 [Authenticator] 复核账号与设备，
/// 不一致一律 401。AI 归属校验在 service 事务内完成，越权一律 404。
///
/// 本模块不含模型调用：日记生成通过注入的 writer（生产接线时提供），未配置时
/// 如实返回 modelUnavailable；收件箱的模型审批同样只处理已存在的提议。
library;

import 'dart:async';

import 'package:jingyu_core/jingyu_core.dart';
import 'package:jingyu_host_kit/jingyu_host_kit.dart';
import 'package:jingyu_protocol/jingyu_protocol.dart';

import 'about_me.dart';
import 'commitments.dart';
import 'diary.dart';
import 'image_approval.dart';
import 'proposal_inbox.dart';

/// 记忆与陪伴模块。
final class CompanionModule extends HostModule {
  CompanionModule({
    required this.aboutMe,
    required this.diary,
    required this.commitments,
    required this.inbox,
    required this.authenticate,
    this.imageApprovals,
    this.enableDiaryTimer = true,
  });

  final AboutMeService aboutMe;
  final DiaryService diary;
  final CommitmentService commitments;
  final ProposalInboxService inbox;
  final Authenticator authenticate;

  /// AC-12 生图审批服务；组合层可选注入并传给收件箱。
  final ImageApprovalService? imageApprovals;

  /// 定时生成日记（每天 23:30 后 + 开机最多补 1 天）。测试可关闭。
  final bool enableDiaryTimer;

  Timer? _timer;
  bool _ticking = false;

  @override
  String get name => 'companion';

  @override
  List<String> get dependsOn => const <String>['storage', 'accounts'];

  @override
  Future<void> configure(HostServices services) async {
    services.provide<AboutMeService>(aboutMe, owner: name);
    services.provide<DiaryService>(diary, owner: name);
    services.provide<CommitmentService>(commitments, owner: name);
    services.provide<ProposalInboxService>(inbox, owner: name);
    final approvals = imageApprovals;
    if (approvals != null) {
      services.provide<ImageApprovalService>(approvals, owner: name);
    }
  }

  @override
  void mount(Router router) {
    // FR-51 关于我
    router.get(Routes.aiAboutMe, (request) => _aboutMeRead(request));
    router.put(Routes.aiAboutMe, (request) => _aboutMeSave(request));
    router.get(Routes.aiAboutMeHistory, (request) => _aboutMeHistory(request));
    router.post(
      Routes.aiAboutMeRollback,
      (request) => _aboutMeRollback(request),
    );
    router.post(
      Routes.aiAboutMeProposals,
      (request) => _aboutMePropose(request),
    );

    // FR-52 日记
    router.get(Routes.aiDiary, (request) => _diaryList(request));
    router.post(Routes.aiDiaryGenerate, (request) => _diaryGenerate(request));
    router.get(Routes.aiDiaryEntry, (request) => _diaryRead(request));

    // FR-53 约定与提醒
    router.get(Routes.aiCommitments, (request) => _commitmentList(request));
    router.post(Routes.aiCommitments, (request) => _commitmentCreate(request));
    router.post(
      Routes.aiCommitmentCandidates,
      (request) => _commitmentCandidate(request),
    );
    router.get(Routes.aiCommitmentReminders, (request) => _reminders(request));
    router.post(
      Routes.aiCommitmentReminderAck,
      (request) => _ackReminder(request),
    );
    router.add(
      'PATCH',
      Routes.aiCommitment,
      (request) => _commitmentTransition(request),
    );

    // FR-56 统一提议收件箱
    router.get(Routes.aiProposalInbox, (request) => _inboxList(request));
    router.post(Routes.aiProposalInboxItem, (request) => _inboxDecide(request));
  }

  @override
  Future<void> start() async {
    if (!enableDiaryTimer || diary.writer == null) return;
    _timer = Timer.periodic(const Duration(seconds: 60), (_) {
      unawaited(_tickSafely());
    });
    // 开机补写最多 1 天：start 后立即跑一次，不阻塞启动。
    unawaited(_tickSafely());
  }

  @override
  Future<void> stop() async {
    _timer?.cancel();
    _timer = null;
  }

  Future<void> _tickSafely() async {
    if (_ticking) return;
    _ticking = true;
    try {
      await diary.tick();
    } catch (_) {
      // 定时任务不把异常抛给宿主事件循环；下一次 tick 会重新尝试。
    } finally {
      _ticking = false;
    }
  }

  // ---- 认证与请求解析 ----

  Future<String?> _currentOwner(HostRequest request) async {
    final current = await authenticate(request);
    final header = request.headers['authorization'];
    final bearer = header != null && header.startsWith('Bearer ')
        ? header.substring(7).trim()
        : '';
    if (current == null ||
        bearer.isEmpty ||
        current.accountId != request.principal?.accountId ||
        current.deviceId != request.principal?.deviceId) {
      return null;
    }
    return current.accountId;
  }

  HostResponse _unauthenticated() => HostResponse.failure(
    const Failure(FailureCode.unauthenticated, 'Invalid credentials'),
  );

  HostResponse _invalid() => HostResponse.failure(
    const Failure(FailureCode.invalidArgument, 'Invalid companion input'),
  );

  HostResponse _response(Result<Map<String, Object?>> result) {
    if (result.isErr) return HostResponse.failure(result.failureOrNull!);
    return HostResponse(
      200,
      json: result.value,
      headers: const {'Cache-Control': 'no-store'},
    );
  }

  bool _bodyless(HostRequest request) {
    final length = request.headers['content-length'];
    return request.body == null &&
        (length == null || int.tryParse(length) == 0) &&
        !request.headers.containsKey('transfer-encoding');
  }

  String _aiId(HostRequest request) => request.pathParams['aiId'] ?? '';

  int? _limit(HostRequest request, {int fallback = 30}) {
    if (request.query.isEmpty) return fallback;
    if (request.query.length != 1 || request.query['limit'] == null) {
      return null;
    }
    final parsed = int.tryParse(request.query['limit']!);
    if (parsed == null || parsed < 1 || parsed > 60) return null;
    return parsed;
  }

  Map<String, Object?>? _expectBody(
    HostRequest request,
    Set<String> allowed, {
    Set<String> required = const <String>{},
  }) {
    final body = request.jsonObject().valueOrNull;
    if (body == null) return null;
    if (body.keys.any((key) => !allowed.contains(key))) return null;
    if (required.any((key) => !body.containsKey(key))) return null;
    return body;
  }

  // ---- FR-51 关于我 ----

  Future<HostResponse> _aboutMeRead(HostRequest request) async {
    final owner = await _currentOwner(request);
    if (owner == null) return _unauthenticated();
    if (!_bodyless(request) || request.query.isNotEmpty) return _invalid();
    return _response(
      await aboutMe.read(ownerAccountId: owner, aiAccountId: _aiId(request)),
    );
  }

  Future<HostResponse> _aboutMeSave(HostRequest request) async {
    final owner = await _currentOwner(request);
    if (owner == null) return _unauthenticated();
    if (request.query.isNotEmpty) return _invalid();
    final body = _expectBody(
      request,
      const {'profile', 'expectedRevision', 'reason'},
      required: const {'profile'},
    );
    if (body == null) return _invalid();
    final profile = body['profile'];
    final expectedRevision = body['expectedRevision'];
    final reason = body['reason'];
    if (profile is! Map ||
        profile.keys.any(
          (key) => !AboutMeProfile.allowedFields.contains(key),
        ) ||
        profile.isEmpty ||
        (expectedRevision != null && expectedRevision is! int) ||
        (reason != null && reason is! String)) {
      return _invalid();
    }
    return _response(
      await aboutMe.save(
        ownerAccountId: owner,
        aiAccountId: _aiId(request),
        changes: profile.cast<String, Object?>(),
        expectedRevision: expectedRevision as int?,
        reason: reason as String?,
      ),
    );
  }

  Future<HostResponse> _aboutMeHistory(HostRequest request) async {
    final owner = await _currentOwner(request);
    if (owner == null) return _unauthenticated();
    if (!_bodyless(request)) return _invalid();
    final limit = _limit(request);
    if (limit == null) return _invalid();
    return _response(
      await aboutMe.history(
        ownerAccountId: owner,
        aiAccountId: _aiId(request),
        limit: limit,
      ),
    );
  }

  Future<HostResponse> _aboutMeRollback(HostRequest request) async {
    final owner = await _currentOwner(request);
    if (owner == null) return _unauthenticated();
    if (request.query.isNotEmpty) return _invalid();
    final body = _expectBody(
      request,
      const {'revision', 'reason'},
      required: const {'revision'},
    );
    if (body == null || body['revision'] is! int) return _invalid();
    final reason = body['reason'];
    if (reason != null && reason is! String) return _invalid();
    return _response(
      await aboutMe.rollback(
        ownerAccountId: owner,
        aiAccountId: _aiId(request),
        revision: body['revision'] as int,
        reason: reason as String?,
      ),
    );
  }

  Future<HostResponse> _aboutMePropose(HostRequest request) async {
    final owner = await _currentOwner(request);
    if (owner == null) return _unauthenticated();
    if (request.query.isNotEmpty) return _invalid();
    final body = _expectBody(
      request,
      const {'changes', 'reason'},
      required: const {'changes', 'reason'},
    );
    if (body == null) return _invalid();
    final changes = body['changes'];
    final reason = body['reason'];
    if (changes is! Map ||
        changes.isEmpty ||
        changes.keys.any(
          (key) => !AboutMeProfile.allowedFields.contains(key),
        ) ||
        reason is! String) {
      return _invalid();
    }
    return _response(
      await aboutMe.propose(
        ownerAccountId: owner,
        aiAccountId: _aiId(request),
        changes: changes.cast<String, Object?>(),
        reason: reason,
      ),
    );
  }

  // ---- FR-52 日记 ----

  Future<HostResponse> _diaryList(HostRequest request) async {
    final owner = await _currentOwner(request);
    if (owner == null) return _unauthenticated();
    if (!_bodyless(request)) return _invalid();
    final limit = _limit(request);
    if (limit == null) return _invalid();
    return _response(
      await diary.list(
        ownerAccountId: owner,
        aiAccountId: _aiId(request),
        limit: limit,
      ),
    );
  }

  Future<HostResponse> _diaryGenerate(HostRequest request) async {
    final owner = await _currentOwner(request);
    if (owner == null) return _unauthenticated();
    if (request.query.isNotEmpty) return _invalid();
    final body = _expectBody(
      request,
      const {'utcOffsetMinutes'},
      required: const {'utcOffsetMinutes'},
    );
    if (body == null || body['utcOffsetMinutes'] is! int) return _invalid();
    return _response(
      await diary.generateToday(
        ownerAccountId: owner,
        aiAccountId: _aiId(request),
        utcOffsetMinutes: body['utcOffsetMinutes'] as int,
      ),
    );
  }

  Future<HostResponse> _diaryRead(HostRequest request) async {
    final owner = await _currentOwner(request);
    if (owner == null) return _unauthenticated();
    if (!_bodyless(request) || request.query.isNotEmpty) return _invalid();
    return _response(
      await diary.read(
        ownerAccountId: owner,
        aiAccountId: _aiId(request),
        entryId: request.pathParams['entryId'] ?? '',
      ),
    );
  }

  // ---- FR-53 约定与提醒 ----

  Future<HostResponse> _commitmentList(HostRequest request) async {
    final owner = await _currentOwner(request);
    if (owner == null) return _unauthenticated();
    if (!_bodyless(request) || request.query.isNotEmpty) return _invalid();
    return _response(
      await commitments.list(
        ownerAccountId: owner,
        aiAccountId: _aiId(request),
      ),
    );
  }

  Future<HostResponse> _commitmentCreate(HostRequest request) async {
    final owner = await _currentOwner(request);
    if (owner == null) return _unauthenticated();
    if (request.query.isNotEmpty) return _invalid();
    final body = _expectBody(
      request,
      const {'title', 'startsAt', 'utcOffsetMinutes', 'detail', 'endsAt'},
      required: const {'title', 'startsAt', 'utcOffsetMinutes'},
    );
    if (body == null ||
        body['title'] is! String ||
        body['startsAt'] is! String ||
        body['utcOffsetMinutes'] is! int ||
        (body['detail'] != null && body['detail'] is! String) ||
        (body['endsAt'] != null && body['endsAt'] is! String)) {
      return _invalid();
    }
    return _response(
      await commitments.createConfirmed(
        ownerAccountId: owner,
        aiAccountId: _aiId(request),
        title: body['title'] as String,
        startsAt: body['startsAt'] as String,
        utcOffsetMinutes: body['utcOffsetMinutes'] as int,
        detail: body['detail'] as String?,
        endsAt: body['endsAt'] as String?,
      ),
    );
  }

  Future<HostResponse> _commitmentCandidate(HostRequest request) async {
    final owner = await _currentOwner(request);
    if (owner == null) return _unauthenticated();
    if (request.query.isNotEmpty) return _invalid();
    final body = _expectBody(
      request,
      const {
        'title',
        'startsAt',
        'utcOffsetMinutes',
        'evidenceLevel',
        'source',
        'confidence',
        'quote',
        'sourceMessageIds',
        'detail',
        'endsAt',
      },
      required: const {
        'title',
        'startsAt',
        'utcOffsetMinutes',
        'evidenceLevel',
      },
    );
    if (body == null ||
        body['title'] is! String ||
        body['startsAt'] is! String ||
        body['utcOffsetMinutes'] is! int ||
        body['evidenceLevel'] is! String ||
        (body['source'] != null && body['source'] is! String) ||
        (body['confidence'] != null && body['confidence'] is! int) ||
        (body['quote'] != null && body['quote'] is! String) ||
        (body['sourceMessageIds'] != null &&
            body['sourceMessageIds'] is! List) ||
        (body['detail'] != null && body['detail'] is! String) ||
        (body['endsAt'] != null && body['endsAt'] is! String)) {
      return _invalid();
    }
    final rawIds = body['sourceMessageIds'];
    final ids = <String>[];
    if (rawIds is List) {
      for (final id in rawIds) {
        if (id is! String) return _invalid();
        ids.add(id);
      }
    }
    return _response(
      await commitments.createCandidate(
        ownerAccountId: owner,
        aiAccountId: _aiId(request),
        title: body['title'] as String,
        startsAt: body['startsAt'] as String,
        utcOffsetMinutes: body['utcOffsetMinutes'] as int,
        evidenceLevel: body['evidenceLevel'] as String,
        source: (body['source'] as String?) ?? 'chat_rule',
        confidence: (body['confidence'] as int?) ?? 60,
        quote: body['quote'] as String?,
        sourceMessageIds: List<String>.unmodifiable(ids),
        detail: body['detail'] as String?,
        endsAt: body['endsAt'] as String?,
      ),
    );
  }

  /// PATCH 同一路径承载两类命令（不新增路由常量、不改既有 `{status}` 迁移）：
  /// * `{"status": "...", "expectedRevision"?: N}`：状态机迁移（旧客户端只传
  ///   `status`，行为不变；带 `expectedRevision` 时做 CAS）。
  /// * `{"action": "reschedule", "startsAt", "utcOffsetMinutes",
  ///   "expectedRevision", "commandId", "endsAt"?}`：改期命令（PR-1）。
  ///   保留稳定约定根 id，产生新排期代次；改期不改变 status、不计作取消。
  Future<HostResponse> _commitmentTransition(HostRequest request) async {
    final owner = await _currentOwner(request);
    if (owner == null) return _unauthenticated();
    if (request.query.isNotEmpty) return _invalid();
    final commitmentId = request.pathParams['commitmentId'] ?? '';
    final raw = request.jsonObject().valueOrNull;
    if (raw == null) return _invalid();
    if (raw['action'] == 'reschedule') {
      final body = _expectBody(
        request,
        const {
          'action',
          'startsAt',
          'endsAt',
          'utcOffsetMinutes',
          'expectedRevision',
          'commandId',
        },
        required: const {
          'action',
          'startsAt',
          'utcOffsetMinutes',
          'expectedRevision',
          'commandId',
        },
      );
      if (body == null ||
          body['startsAt'] is! String ||
          body['utcOffsetMinutes'] is! int ||
          body['expectedRevision'] is! int ||
          body['commandId'] is! String ||
          (body['endsAt'] != null && body['endsAt'] is! String)) {
        return _invalid();
      }
      return _response(
        await commitments.reschedule(
          ownerAccountId: owner,
          aiAccountId: _aiId(request),
          commitmentId: commitmentId,
          startsAt: body['startsAt'] as String,
          endsAt: body['endsAt'] as String?,
          utcOffsetMinutes: body['utcOffsetMinutes'] as int,
          expectedRevision: body['expectedRevision'] as int,
          commandId: body['commandId'] as String,
        ),
      );
    }
    final body = _expectBody(
      request,
      const {'status', 'expectedRevision'},
      required: const {'status'},
    );
    if (body == null ||
        body['status'] is! String ||
        (body['expectedRevision'] != null &&
            body['expectedRevision'] is! int)) {
      return _invalid();
    }
    return _response(
      await commitments.transition(
        ownerAccountId: owner,
        aiAccountId: _aiId(request),
        commitmentId: commitmentId,
        status: body['status'] as String,
        expectedRevision: body['expectedRevision'] as int?,
      ),
    );
  }

  Future<HostResponse> _reminders(HostRequest request) async {
    final owner = await _currentOwner(request);
    if (owner == null) return _unauthenticated();
    if (!_bodyless(request) || request.query.isNotEmpty) return _invalid();
    return _response(
      await commitments.dueReminders(
        ownerAccountId: owner,
        aiAccountId: _aiId(request),
      ),
    );
  }

  /// 提醒回执。旧客户端只发空 body 或 `{}`（只带路径里的 commitmentId/kind），
  /// 仍作用于**当前有效排期**；新客户端可带 `{"scheduleGeneration": N}` 精确
  /// 回执它看到的那一代，旧代次迟到回执视为无效（不确认新提醒、不报错）。
  Future<HostResponse> _ackReminder(HostRequest request) async {
    final owner = await _currentOwner(request);
    if (owner == null) return _unauthenticated();
    if (request.query.isNotEmpty) return _invalid();
    int? scheduleGeneration;
    if (request.body != null) {
      final body = _expectBody(request, const {'scheduleGeneration'});
      if (body == null) return _invalid();
      final raw = body['scheduleGeneration'];
      if (raw != null && raw is! int) return _invalid();
      scheduleGeneration = raw as int?;
    }
    return _response(
      await commitments.acknowledgeReminder(
        ownerAccountId: owner,
        aiAccountId: _aiId(request),
        commitmentId: request.pathParams['commitmentId'] ?? '',
        kind: request.pathParams['kind'] ?? '',
        scheduleGeneration: scheduleGeneration,
      ),
    );
  }

  // ---- FR-56 统一提议收件箱 ----

  Future<HostResponse> _inboxList(HostRequest request) async {
    final owner = await _currentOwner(request);
    if (owner == null) return _unauthenticated();
    if (!_bodyless(request) || request.query.isNotEmpty) return _invalid();
    return _response(
      await inbox.list(ownerAccountId: owner, aiAccountId: _aiId(request)),
    );
  }

  Future<HostResponse> _inboxDecide(HostRequest request) async {
    final owner = await _currentOwner(request);
    if (owner == null) return _unauthenticated();
    if (request.query.isNotEmpty) return _invalid();
    final body = _expectBody(
      request,
      const {'decision'},
      required: const {'decision'},
    );
    if (body == null || body['decision'] is! String) return _invalid();
    return _response(
      await inbox.decide(
        ownerAccountId: owner,
        aiAccountId: _aiId(request),
        itemId: request.pathParams['itemId'] ?? '',
        decision: body['decision'] as String,
      ),
    );
  }
}
