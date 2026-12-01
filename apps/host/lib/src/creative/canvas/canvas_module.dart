/// CR-01 灵魂画布认证 HTTP 模块。
///
/// 身份只取认证主体，并复核 bearer、账号与设备；body 不接受 owner/actor。
/// 仅增量拉取允许 afterSeq/limit query，其余路由禁止 query；跨 owner 由服务
/// 统一 404。模块不启动推送、不调用 AI 端口、不渲染图片。
library;

import 'package:jingyu_core/jingyu_core.dart';
import 'package:jingyu_host_kit/jingyu_host_kit.dart';
import 'package:jingyu_protocol/jingyu_protocol.dart';

import 'canvas_models.dart';
import 'canvas_service.dart';

/// 灵魂画布会话、笔画差集、参与设置和导出清单路由。
final class CanvasModule extends HostModule {
  CanvasModule({required this.service, required this.authenticate});

  final CanvasService service;
  final Authenticator authenticate;

  @override
  String get name => 'canvas';

  @override
  List<String> get dependsOn => const <String>['storage', 'accounts'];

  @override
  Future<void> configure(HostServices services) async {
    services.provide<CanvasService>(service, owner: name);
  }

  @override
  void mount(Router router) {
    router.get(
      Routes.canvasSessions,
      (request) => _handle(request, _Action.list),
    );
    router.post(
      Routes.canvasSessions,
      (request) => _handle(request, _Action.create),
    );
    router.get(
      Routes.canvasSession,
      (request) => _handle(request, _Action.get),
    );
    router.get(
      Routes.canvasStrokes,
      (request) => _handle(request, _Action.pullStrokes),
    );
    router.post(
      Routes.canvasStrokes,
      (request) => _handle(request, _Action.appendStrokes),
    );
    router.put(
      Routes.canvasParticipation,
      (request) => _handle(request, _Action.participation),
    );
    router.post(
      Routes.canvasExport,
      (request) => _handle(request, _Action.export),
    );
  }

  HostResponse _invalid() => HostResponse.failure(
    const Failure(FailureCode.invalidArgument, 'Invalid canvas input'),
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

  Map<String, Object?>? _body(
    HostRequest request,
    Set<String> allowed,
    Set<String> required,
  ) {
    final body = request.jsonObject().valueOrNull;
    if (body == null ||
        body.keys.any((key) => !allowed.contains(key)) ||
        required.any((key) => !body.containsKey(key))) {
      return null;
    }
    return body;
  }

  CanvasStrokeInput? _stroke(Object? value) {
    if (value is! Map) return null;
    final json = <String, Object?>{};
    for (final entry in value.entries) {
      if (entry.key is! String) return null;
      json[entry.key! as String] = entry.value;
    }
    const fields = <String>{'clientStrokeId', 'color', 'tool', 'points'};
    if (json.length != fields.length ||
        json.keys.any((key) => !fields.contains(key)) ||
        json['clientStrokeId'] is! String ||
        json['color'] is! String ||
        json['tool'] is! String ||
        json['points'] is! List) {
      return null;
    }
    final points = <CanvasPoint>[];
    for (final raw in json['points']! as List) {
      if (raw is! Map ||
          raw.length != 2 ||
          !raw.containsKey('x') ||
          !raw.containsKey('y') ||
          raw['x'] is! num ||
          raw['y'] is! num) {
        return null;
      }
      if (raw.keys.any((key) => key != 'x' && key != 'y')) return null;
      points.add(CanvasPoint(x: raw['x']! as num, y: raw['y']! as num));
    }
    return CanvasStrokeInput(
      clientStrokeId: json['clientStrokeId']! as String,
      color: json['color']! as String,
      tool: json['tool']! as String,
      points: points,
    );
  }

  HostResponse _response<T>(Result<T> result, {String? wrap}) {
    if (result.isErr) return HostResponse.failure(result.failureOrNull!);
    return HostResponse(
      200,
      json: wrap == null ? result.value : <String, Object?>{wrap: result.value},
      headers: const <String, String>{'Cache-Control': 'no-store'},
    );
  }

  Future<HostResponse> _handle(HostRequest request, _Action action) async {
    final owner = await _currentOwner(request);
    if (owner == null) return _unauthenticated();
    if (action == _Action.pullStrokes) {
      if (request.query.keys.any(
        (key) => key != 'afterSeq' && key != 'limit',
      )) {
        return _invalid();
      }
    } else if (request.query.isNotEmpty) {
      return _invalid();
    }

    switch (action) {
      case _Action.list:
        if (!_bodyless(request)) return _invalid();
        return _response(
          await service.list(ownerAccountId: owner),
          wrap: 'sessions',
        );
      case _Action.create:
        final body = _body(
          request,
          const <String>{'aiAccountId', 'conversationId'},
          const <String>{'aiAccountId'},
        );
        if (body == null ||
            body['aiAccountId'] is! String ||
            (body['conversationId'] != null &&
                body['conversationId'] is! String)) {
          return _invalid();
        }
        return _response(
          await service.create(
            ownerAccountId: owner,
            aiAccountId: body['aiAccountId']! as String,
            conversationId: body['conversationId'] as String?,
          ),
          wrap: 'session',
        );
      case _Action.get:
        if (!_bodyless(request)) return _invalid();
        return _response(
          await service.get(
            ownerAccountId: owner,
            sessionId: request.pathParams['sessionId'] ?? '',
          ),
          wrap: 'session',
        );
      case _Action.pullStrokes:
        if (!_bodyless(request)) return _invalid();
        final afterSeq = int.tryParse(request.query['afterSeq'] ?? '0');
        final limit = int.tryParse(
          request.query['limit'] ?? '${CanvasService.defaultPullLimit}',
        );
        if (afterSeq == null ||
            afterSeq < 0 ||
            limit == null ||
            limit < 1 ||
            limit > CanvasService.maxPullLimit) {
          return _invalid();
        }
        return _response(
          await service.strokesSince(
            ownerAccountId: owner,
            sessionId: request.pathParams['sessionId'] ?? '',
            afterSeq: afterSeq,
            limit: limit,
          ),
        );
      case _Action.appendStrokes:
        final body = _body(
          request,
          const <String>{'strokes'},
          const <String>{'strokes'},
        );
        if (body == null || body['strokes'] is! List) return _invalid();
        final rawStrokes = body['strokes']! as List;
        if (rawStrokes.isEmpty ||
            rawStrokes.length > CanvasService.maxBatchSize) {
          return _invalid();
        }
        final strokes = <CanvasStrokeInput>[];
        for (final raw in rawStrokes) {
          final stroke = _stroke(raw);
          if (stroke == null) return _invalid();
          strokes.add(stroke);
        }
        return _response(
          await service.appendStrokes(
            ownerAccountId: owner,
            sessionId: request.pathParams['sessionId'] ?? '',
            strokes: strokes,
          ),
        );
      case _Action.participation:
        final body = _body(
          request,
          const <String>{'mode'},
          const <String>{'mode'},
        );
        if (body == null ||
            body.length != 1 ||
            body['mode'] is! String ||
            !CanvasService.participationModes.contains(body['mode'])) {
          return _invalid();
        }
        return _response(
          await service.setParticipation(
            ownerAccountId: owner,
            sessionId: request.pathParams['sessionId'] ?? '',
            participation: body['mode']! as String,
          ),
          wrap: 'session',
        );
      case _Action.export:
        if (!_bodyless(request)) return _invalid();
        return _response(
          await service.createExport(
            ownerAccountId: owner,
            sessionId: request.pathParams['sessionId'] ?? '',
          ),
          wrap: 'export',
        );
    }
  }
}

enum _Action {
  list,
  create,
  get,
  pullStrokes,
  appendStrokes,
  participation,
  export,
}
