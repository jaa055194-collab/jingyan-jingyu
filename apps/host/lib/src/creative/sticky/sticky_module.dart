/// CR-12 便利贴认证 HTTP 模块。
///
/// 身份只取认证主体：pipeline 已认证一次，这里再用 [Authenticator] 复核账号、
/// 设备与 bearer，与 principal 不一致一律 401；请求体不接受 actor/owner。
/// 跨 owner/AI 由 service 在事务内复核并统一 404。
///
/// `GET reminders` 是唯一与 `{noteId}` 同形状的 GET 路由；本模块不注册 GET
/// 单条便利贴，并按契约把 reminders 提前注册，避免未来误吞。
library;

import 'package:jingyu_core/jingyu_core.dart';
import 'package:jingyu_host_kit/jingyu_host_kit.dart';
import 'package:jingyu_protocol/jingyu_protocol.dart';

import 'sticky_service.dart';

/// Mounts `/api/v1/ai-profiles/{aiId}/sticky-notes` routes.
final class StickyNoteModule extends HostModule {
  StickyNoteModule({required this.service, required this.authenticate});

  final StickyNoteService service;
  final Authenticator authenticate;

  @override
  String get name => 'sticky_notes';

  @override
  List<String> get dependsOn => const <String>['storage', 'accounts'];

  @override
  Future<void> configure(HostServices services) async {
    services.provide<StickyNoteService>(service, owner: name);
  }

  @override
  void mount(Router router) {
    router.get(
      Routes.aiStickyNoteReminders,
      (request) => _handle(request, _Action.reminders),
    );
    router.post(
      Routes.aiStickyNoteReminderAck,
      (request) => _handle(request, _Action.ack),
    );
    router.get(
      Routes.aiStickyNotes,
      (request) => _handle(request, _Action.list),
    );
    router.delete(
      Routes.aiStickyNotes,
      (request) => _handle(request, _Action.clear),
    );
    router.add(
      'PATCH',
      Routes.aiStickyNote,
      (request) => _handle(request, _Action.patch),
    );
    router.post(
      Routes.aiStickyNoteDecision,
      (request) => _handle(request, _Action.decision),
    );
    router.post(
      Routes.aiStickyNoteUpgrade,
      (request) => _handle(request, _Action.upgrade),
    );
  }

  HostResponse _invalid() => HostResponse.failure(
    const Failure(FailureCode.invalidArgument, 'Invalid sticky input'),
  );

  HostResponse _unauthenticated() => HostResponse.failure(
    const Failure(FailureCode.unauthenticated, 'Invalid credentials'),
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

  String _aiId(HostRequest request) => request.pathParams['aiId'] ?? '';

  String _noteId(HostRequest request) => request.pathParams['noteId'] ?? '';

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

  HostResponse _response(Result<Map<String, Object?>> result) {
    if (result.isErr) return HostResponse.failure(result.failureOrNull!);
    return HostResponse(
      200,
      json: result.value,
      headers: const <String, String>{'Cache-Control': 'no-store'},
    );
  }

  Future<HostResponse> _handle(HostRequest request, _Action action) async {
    final owner = await _currentOwner(request);
    if (owner == null) return _unauthenticated();
    if (request.query.isNotEmpty &&
        !(action == _Action.list &&
            request.query.keys.every(
              (key) => key == 'status' || key == 'limit',
            ))) {
      return _invalid();
    }
    switch (action) {
      case _Action.list:
        if (!_bodyless(request)) return _invalid();
        final status = request.query['status'] ?? 'confirmed';
        if (!const <String>{'confirmed', 'pending', 'all'}.contains(status)) {
          return _invalid();
        }
        final rawLimit = request.query['limit'];
        final limit = rawLimit == null ? 50 : int.tryParse(rawLimit);
        if (limit == null || limit < 1 || limit > 100) return _invalid();
        return _response(
          await service.list(
            ownerAccountId: owner,
            aiAccountId: _aiId(request),
            status: status,
            limit: limit,
          ),
        );
      case _Action.reminders:
        if (!_bodyless(request)) return _invalid();
        return _response(
          await service.reminders(
            ownerAccountId: owner,
            aiAccountId: _aiId(request),
          ),
        );
      case _Action.ack:
        final body = _expectBody(
          request,
          const <String>{'expectedRevision'},
          required: const <String>{'expectedRevision'},
        );
        if (body == null || body['expectedRevision'] is! int) return _invalid();
        return _response(
          await service.acknowledgeReminder(
            ownerAccountId: owner,
            aiAccountId: _aiId(request),
            noteId: _noteId(request),
            expectedRevision: body['expectedRevision']! as int,
          ),
        );
      case _Action.decision:
        final body = _expectBody(
          request,
          const <String>{'decision'},
          required: const <String>{'decision'},
        );
        if (body == null ||
            body['decision'] is! String ||
            !const <String>{'approve', 'reject'}.contains(body['decision'])) {
          return _invalid();
        }
        return _response(
          await service.decide(
            ownerAccountId: owner,
            aiAccountId: _aiId(request),
            noteId: _noteId(request),
            decision: body['decision']! as String,
          ),
        );
      case _Action.patch:
        final body = _expectBody(
          request,
          const <String>{'expectedRevision', 'dueAt', 'utcOffsetMinutes'},
          required: const <String>{
            'expectedRevision',
            'dueAt',
            'utcOffsetMinutes',
          },
        );
        if (body == null ||
            body['expectedRevision'] is! int ||
            (body['dueAt'] != null && body['dueAt'] is! String) ||
            (body['utcOffsetMinutes'] != null &&
                body['utcOffsetMinutes'] is! int)) {
          return _invalid();
        }
        return _response(
          await service.patchDue(
            ownerAccountId: owner,
            aiAccountId: _aiId(request),
            noteId: _noteId(request),
            expectedRevision: body['expectedRevision']! as int,
            dueAt: body['dueAt'] as String?,
            utcOffsetMinutes: body['utcOffsetMinutes'] as int?,
          ),
        );
      case _Action.clear:
        final body = _expectBody(
          request,
          const <String>{'expectedBoardRevision', 'clientOperationId'},
          required: const <String>{
            'expectedBoardRevision',
            'clientOperationId',
          },
        );
        if (body == null ||
            body['expectedBoardRevision'] is! int ||
            body['clientOperationId'] is! String) {
          return _invalid();
        }
        return _response(
          await service.clearAll(
            ownerAccountId: owner,
            aiAccountId: _aiId(request),
            expectedBoardRevision: body['expectedBoardRevision']! as int,
            clientOperationId: body['clientOperationId']! as String,
          ),
        );
      case _Action.upgrade:
        final body = _expectBody(
          request,
          const <String>{'expectedRevision'},
          required: const <String>{'expectedRevision'},
        );
        if (body == null || body['expectedRevision'] is! int) return _invalid();
        return _response(
          await service.upgrade(
            ownerAccountId: owner,
            aiAccountId: _aiId(request),
            noteId: _noteId(request),
            expectedRevision: body['expectedRevision']! as int,
          ),
        );
    }
  }
}

enum _Action { list, reminders, ack, decision, patch, clear, upgrade }
