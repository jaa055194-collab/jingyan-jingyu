/// 群待办 + 群日历 HTTP 路由（阶段六 FR-24；日历联动 FR-53 约定）。
///
/// 只从认证 principal 取 actor，并用 bearer 复核 live 会话；任何 body 里的
/// actor/owner 字段都不被接受。非会话成员统一 404（不暴露存在性）；正文只以
/// 解密后的 JSON 返回，审计只记 action、target 与实体 id，不记正文。
library;

import 'package:jingyu_core/jingyu_core.dart';
import 'package:jingyu_host_kit/jingyu_host_kit.dart';
import 'package:jingyu_protocol/jingyu_protocol.dart';

import '../../accounts/db_authenticator.dart';
import '../../audit/audit_log.dart';
import '../../storage/cipher.dart';
import '../../storage/database.dart';
import 'group_calendar_service.dart';
import 'group_todo_service.dart';

/// Mounts the authenticated group todo and group calendar routes.
void mountGroupCalendarRoutes(
  Router router, {
  required Database database,
  required ColumnCipher cipher,
  required Clock clock,
  required AccountsDomain accounts,
  required AuditLog audit,
}) {
  final todos = GroupTodoService(
    database: database,
    cipher: cipher,
    clock: clock,
  );
  final calendar = GroupCalendarService(
    database: database,
    cipher: cipher,
    clock: clock,
  );

  HostResponse invalid() => HostResponse.failure(
    const Failure(FailureCode.invalidArgument, 'Invalid group tool input'),
  );
  HostResponse unauthenticated() => HostResponse.failure(
    const Failure(FailureCode.unauthenticated, 'Invalid credentials'),
  );

  String? id(Object? value) {
    if (value is! String) return null;
    try {
      return validateId(value);
    } on FormatException {
      return null;
    }
  }

  Future<String?> actorId(HostRequest request) async {
    final principal = request.principal;
    if (principal == null) return null;
    final header = request.headers['authorization'] ?? '';
    final bearer = header.startsWith('Bearer ')
        ? header.substring(7).trim()
        : '';
    if ((await accounts.scope(bearer)).isErr) return null;
    final current = await accounts.authenticate(bearer);
    if (current == null ||
        current.accountId != principal.accountId ||
        current.deviceId != principal.deviceId) {
      return null;
    }
    return id(principal.accountId);
  }

  String utcIso(DateTime value) => value.toUtc().toIso8601String();

  Map<String, Object?> todoMetadata(GroupTodo todo) => {
    'id': todo.id,
    'conversationId': todo.conversationId,
    'creatorId': todo.creatorId,
    'title': todo.title,
    if (todo.note != null) 'note': todo.note,
    if (todo.assigneeAccountId != null)
      'assigneeAccountId': todo.assigneeAccountId,
    if (todo.dueAt != null) 'dueAt': utcIso(todo.dueAt!),
    'status': todo.status,
    if (todo.completedBy != null) 'completedBy': todo.completedBy,
    if (todo.completedAt != null) 'completedAt': utcIso(todo.completedAt!),
    'createdAt': utcIso(todo.createdAt),
    'updatedAt': utcIso(todo.updatedAt),
  };

  Map<String, Object?> eventMetadata(GroupCalendarEvent event) => {
    'id': event.id,
    'conversationId': event.conversationId,
    'creatorId': event.creatorId,
    'title': event.title,
    if (event.note != null) 'note': event.note,
    'startsAt': utcIso(event.startsAt),
    if (event.endsAt != null) 'endsAt': utcIso(event.endsAt!),
    'utcOffsetMinutes': event.utcOffsetMinutes,
    if (event.sourceCommitmentId != null)
      'sourceCommitmentId': event.sourceCommitmentId,
    'createdAt': utcIso(event.createdAt),
  };

  int? limitOf(HostRequest request) {
    final raw = request.query['limit'];
    if (raw == null) return 20;
    final value = int.tryParse(raw);
    if (value == null || value < 1 || value > 50) return null;
    return value;
  }

  bool onlyQueryKeys(HostRequest request, Set<String> allowed) =>
      request.query.keys.every(allowed.contains);

  /// JSON 可选字符串字段：缺省/null → `(null, true)`；非字符串 → `(null, false)`。
  (String?, bool) optionalString(Object? value) {
    if (value == null) return (null, true);
    if (value is String) return (value, true);
    return (null, false);
  }

  Future<void> record(
    String actor,
    String conversation,
    String action,
    Map<String, Object?> meta,
  ) => audit.record(
    AuditEntry(
      at: clock.now(),
      actorId: actor,
      action: action,
      targetKind: 'conversation',
      targetId: conversation,
      meta: meta,
    ),
  );

  // ---------------------------------------------------------------- 群待办

  router.get(Routes.groupTodos, (request) async {
    final actor = await actorId(request);
    if (actor == null) return unauthenticated();
    final conversation = id(request.pathParams['conversationId']);
    if (conversation == null ||
        request.body != null ||
        !onlyQueryKeys(request, const {'status', 'limit'})) {
      return invalid();
    }
    final filter = switch (request.query['status'] ?? 'open') {
      'open' => GroupTodoFilter.open,
      'done' => GroupTodoFilter.done,
      'all' => GroupTodoFilter.all,
      _ => null,
    };
    final limit = limitOf(request);
    if (filter == null || limit == null) return invalid();
    final result = await todos.list(
      actorAccountId: actor,
      conversationId: conversation,
      filter: filter,
      limit: limit,
    );
    return HostResponse.fromResult(
      result,
      (items) => {
        'items': [for (final todo in items) todoMetadata(todo)],
      },
    );
  });

  router.post(Routes.groupTodos, (request) async {
    final actor = await actorId(request);
    if (actor == null) return unauthenticated();
    final conversation = id(request.pathParams['conversationId']);
    final body = request.jsonObject().valueOrNull;
    if (conversation == null || request.query.isNotEmpty || body == null) {
      return invalid();
    }
    const allowed = {'title', 'note', 'assigneeAccountId', 'dueAt'};
    if (body.keys.any((key) => !allowed.contains(key))) return invalid();
    final title = body['title'];
    final (note, noteOk) = optionalString(body['note']);
    final (assignee, assigneeOk) = optionalString(body['assigneeAccountId']);
    final (dueAt, dueOk) = optionalString(body['dueAt']);
    if (title is! String || !noteOk || !assigneeOk || !dueOk) {
      return invalid();
    }
    final result = await todos.create(
      actorAccountId: actor,
      conversationId: conversation,
      title: title,
      note: note,
      assigneeAccountId: assignee,
      dueAt: dueAt,
    );
    if (result.isOk) {
      await record(actor, conversation, 'group.todo.create', {
        'todoId': result.value.id,
      });
    }
    return result.isOk
        ? HostResponse(201, json: todoMetadata(result.value))
        : HostResponse.fromResult(result);
  });

  router.add('PATCH', Routes.groupTodo, (request) async {
    final actor = await actorId(request);
    if (actor == null) return unauthenticated();
    final conversation = id(request.pathParams['conversationId']);
    final todo = id(request.pathParams['todoId']);
    final body = request.jsonObject().valueOrNull;
    if (conversation == null ||
        todo == null ||
        request.query.isNotEmpty ||
        body == null ||
        body.isEmpty) {
      return invalid();
    }
    final result = await todos.update(
      actorAccountId: actor,
      conversationId: conversation,
      todoId: todo,
      changes: body,
    );
    if (result.isOk) {
      await record(actor, conversation, 'group.todo.update', {'todoId': todo});
    }
    return HostResponse.fromResult(result, todoMetadata);
  });

  router.delete(Routes.groupTodo, (request) async {
    final actor = await actorId(request);
    if (actor == null) return unauthenticated();
    final conversation = id(request.pathParams['conversationId']);
    final todo = id(request.pathParams['todoId']);
    if (conversation == null ||
        todo == null ||
        request.query.isNotEmpty ||
        request.body != null) {
      return invalid();
    }
    final result = await todos.delete(
      actorAccountId: actor,
      conversationId: conversation,
      todoId: todo,
    );
    if (result.isOk) {
      await record(actor, conversation, 'group.todo.delete', {'todoId': todo});
    }
    return HostResponse.fromResult(
      result,
      (_) => const <String, Object?>{'deleted': true},
    );
  });

  // ---------------------------------------------------------------- 群日历

  router.get(Routes.groupCalendar, (request) async {
    final actor = await actorId(request);
    if (actor == null) return unauthenticated();
    final conversation = id(request.pathParams['conversationId']);
    if (conversation == null ||
        request.body != null ||
        !onlyQueryKeys(request, const {'from', 'to', 'limit'})) {
      return invalid();
    }
    final rawFrom = request.query['from'];
    final rawTo = request.query['to'];
    final from = rawFrom == null
        ? null
        : GroupCalendarService.tryParseInstant(rawFrom);
    final to = rawTo == null ? null : GroupCalendarService.tryParseInstant(rawTo);
    final limit = limitOf(request);
    if ((rawFrom != null && from == null) ||
        (rawTo != null && to == null) ||
        limit == null) {
      return invalid();
    }
    final result = await calendar.list(
      actorAccountId: actor,
      conversationId: conversation,
      from: from,
      to: to,
      limit: limit,
    );
    return HostResponse.fromResult(
      result,
      (items) => {
        'items': [for (final event in items) eventMetadata(event)],
      },
    );
  });

  router.post(Routes.groupCalendar, (request) async {
    final actor = await actorId(request);
    if (actor == null) return unauthenticated();
    final conversation = id(request.pathParams['conversationId']);
    final body = request.jsonObject().valueOrNull;
    if (conversation == null || request.query.isNotEmpty || body == null) {
      return invalid();
    }
    const allowed = {
      'title',
      'note',
      'startsAt',
      'endsAt',
      'utcOffsetMinutes',
      'sourceCommitmentId',
    };
    if (body.keys.any((key) => !allowed.contains(key))) return invalid();
    final title = body['title'];
    final startsAt = body['startsAt'];
    final utcOffsetMinutes = body['utcOffsetMinutes'];
    final (note, noteOk) = optionalString(body['note']);
    final (endsAt, endsOk) = optionalString(body['endsAt']);
    final (sourceCommitmentId, sourceOk) = optionalString(
      body['sourceCommitmentId'],
    );
    if (title is! String ||
        startsAt is! String ||
        utcOffsetMinutes is! int ||
        !noteOk ||
        !endsOk ||
        !sourceOk) {
      return invalid();
    }
    final result = await calendar.create(
      actorAccountId: actor,
      conversationId: conversation,
      title: title,
      note: note,
      startsAt: startsAt,
      endsAt: endsAt,
      utcOffsetMinutes: utcOffsetMinutes,
      sourceCommitmentId: sourceCommitmentId,
    );
    if (result.isOk) {
      final meta = <String, Object?>{'eventId': result.value.id};
      if (result.value.sourceCommitmentId != null) {
        meta['sourceCommitmentId'] = result.value.sourceCommitmentId;
      }
      await record(actor, conversation, 'group.calendar.create', meta);
    }
    return result.isOk
        ? HostResponse(201, json: eventMetadata(result.value))
        : HostResponse.fromResult(result);
  });

  router.delete(Routes.groupCalendarEvent, (request) async {
    final actor = await actorId(request);
    if (actor == null) return unauthenticated();
    final conversation = id(request.pathParams['conversationId']);
    final event = id(request.pathParams['eventId']);
    if (conversation == null ||
        event == null ||
        request.query.isNotEmpty ||
        request.body != null) {
      return invalid();
    }
    final result = await calendar.delete(
      actorAccountId: actor,
      conversationId: conversation,
      eventId: event,
    );
    if (result.isOk) {
      await record(actor, conversation, 'group.calendar.delete', {
        'eventId': event,
      });
    }
    return HostResponse.fromResult(
      result,
      (_) => const <String, Object?>{'deleted': true},
    );
  });
}