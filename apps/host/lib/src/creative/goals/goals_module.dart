/// CR-06 共同目标认证 HTTP 模块。
///
/// 身份只取认证主体：pipeline 已认证一次，这里再用 [Authenticator] 复核
/// 账号与设备，与 principal 不一致一律 401；请求体不接受 actor/owner/日期。
/// 本片无模型调用、无通知、无 AI 教练提醒。
library;

import 'package:jingyu_core/jingyu_core.dart';
import 'package:jingyu_host_kit/jingyu_host_kit.dart';
import 'package:jingyu_protocol/jingyu_protocol.dart';

import 'goal_service.dart';

/// Mounts `/api/v1/goals` routes on top of [GoalService].
final class GoalsModule extends HostModule {
  GoalsModule({required this.service, required this.authenticate});

  final GoalService service;
  final Authenticator authenticate;

  @override
  String get name => 'goals';

  @override
  List<String> get dependsOn => const ['storage', 'accounts'];

  @override
  Future<void> configure(HostServices services) async {
    services.provide<GoalService>(service, owner: name);
  }

  @override
  void mount(Router router) {
    router.get(Routes.goals, (request) => _handle(request, _Action.list));
    router.post(Routes.goals, (request) => _handle(request, _Action.create));
    router.add(
      'PATCH',
      Routes.goal,
      (request) => _handle(request, _Action.patch),
    );
    router.post(
      Routes.goalChecks,
      (request) => _handle(request, _Action.checkIn),
    );
    router.delete(
      Routes.goalChecks,
      (request) => _handle(request, _Action.undoCheck),
    );
  }

  HostResponse _invalid() => HostResponse.failure(
    const Failure(FailureCode.invalidArgument, 'Invalid goal input'),
  );

  bool _bodyless(HostRequest request) {
    final length = request.headers['content-length'];
    return request.body == null &&
        (length == null || int.tryParse(length) == 0) &&
        !request.headers.containsKey('transfer-encoding');
  }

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

  Future<HostResponse> _handle(HostRequest request, _Action action) async {
    final owner = await _currentOwner(request);
    if (owner == null) {
      return HostResponse.failure(
        const Failure(FailureCode.unauthenticated, 'Invalid credentials'),
      );
    }
    if (request.query.isNotEmpty) return _invalid();
    switch (action) {
      case _Action.list:
        if (!_bodyless(request)) return _invalid();
        return HostResponse.fromResult(
          await service.list(ownerAccountId: owner),
        );
      case _Action.create:
        final body = request.jsonObject().valueOrNull;
        if (body == null ||
            body.length != 4 ||
            body.keys.any(
              (key) => !const {
                'subjectAccountId',
                'title',
                'note',
                'utcOffsetMinutes',
              }.contains(key),
            ) ||
            body['subjectAccountId'] is! String ||
            body['title'] is! String ||
            (body['note'] != null && body['note'] is! String) ||
            body['utcOffsetMinutes'] is! int) {
          return _invalid();
        }
        return _response(
          await service.create(
            ownerAccountId: owner,
            subjectAccountId: body['subjectAccountId']! as String,
            title: body['title']! as String,
            note: body['note'] as String?,
            utcOffsetMinutes: body['utcOffsetMinutes']! as int,
          ),
          wrap: 'goal',
        );
      case _Action.patch:
        final goalId = request.pathParams['goalId'] ?? '';
        final body = request.jsonObject().valueOrNull;
        if (body == null || body.isEmpty) return _invalid();
        const allowed = {'title', 'note', 'archived'};
        if (body.keys.any((key) => !allowed.contains(key))) return _invalid();
        final replaceTitle = body.containsKey('title');
        final replaceNote = body.containsKey('note');
        if (replaceTitle && body['title'] is! String) return _invalid();
        if (replaceNote && body['note'] != null && body['note'] is! String) {
          return _invalid();
        }
        final archived = body['archived'];
        if (body.containsKey('archived') && archived is! bool) {
          return _invalid();
        }
        return _response(
          await service.patch(
            ownerAccountId: owner,
            goalId: goalId,
            replaceTitle: replaceTitle,
            title: body['title'] as String?,
            replaceNote: replaceNote,
            note: body['note'] as String?,
            archived: archived as bool?,
          ),
          wrap: 'goal',
        );
      case _Action.checkIn:
        if (!_bodyless(request)) return _invalid();
        return _response(
          await service.checkIn(
            ownerAccountId: owner,
            goalId: request.pathParams['goalId'] ?? '',
          ),
          wrap: null,
        );
      case _Action.undoCheck:
        if (!_bodyless(request)) return _invalid();
        return _response(
          await service.undoCheck(
            ownerAccountId: owner,
            goalId: request.pathParams['goalId'] ?? '',
          ),
          wrap: null,
        );
    }
  }

  HostResponse _response(Result<Map<String, Object?>> result, {String? wrap}) {
    if (result.isErr) return HostResponse.failure(result.failureOrNull!);
    return HostResponse(
      200,
      json: wrap == null ? result.value : {wrap: result.value},
      headers: const {'Cache-Control': 'no-store'},
    );
  }
}

enum _Action { list, create, patch, checkIn, undoCheck }
