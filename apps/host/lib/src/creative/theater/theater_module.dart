/// CR-05 双人小剧场认证 HTTP 模块。
///
/// owner 只取认证主体，并再次用 [Authenticator] 复核账号/设备与 principal。
/// 所有 query 均拒绝；写接口只接受列出的 body 白名单。未配置 Narrator 时，
/// turns 返回 503 model_unavailable + configurationRequired，不返回伪造正文。
library;

import 'package:jingyu_core/jingyu_core.dart';
import 'package:jingyu_host_kit/jingyu_host_kit.dart';
import 'package:jingyu_protocol/jingyu_protocol.dart';

import 'theater_models.dart';
import 'theater_service.dart';

final class TheaterModule extends HostModule {
  TheaterModule({required this.service, required this.authenticate});

  final TheaterService service;
  final Authenticator authenticate;

  @override
  String get name => 'theater';

  @override
  List<String> get dependsOn => const <String>['storage', 'accounts'];

  @override
  Future<void> configure(HostServices services) async {
    services.provide<TheaterService>(service, owner: name);
  }

  @override
  void mount(Router router) {
    router.get(
      Routes.theaterSessions,
      (request) => _handle(request, _Action.listSessions),
    );
    router.post(
      Routes.theaterSessions,
      (request) => _handle(request, _Action.createSession),
    );
    router.get(
      Routes.theaterSession,
      (request) => _handle(request, _Action.getSession),
    );
    router.post(
      Routes.theaterTurns,
      (request) => _handle(request, _Action.turn),
    );
    router.get(
      Routes.theaterSaves,
      (request) => _handle(request, _Action.listSaves),
    );
    router.post(
      Routes.theaterSaves,
      (request) => _handle(request, _Action.createSave),
    );
    router.post(
      Routes.theaterRestore,
      (request) => _handle(request, _Action.restore),
    );
    router.post(
      Routes.theaterHighlights,
      (request) => _handle(request, _Action.highlight),
    );
    router.get(
      Routes.theaterStylePresets,
      (request) => _handle(request, _Action.listPresets),
    );
    router.post(
      Routes.theaterStylePresets,
      (request) => _handle(request, _Action.importPreset),
    );
    router.post(
      Routes.theaterStylePresetReview,
      (request) => _handle(request, _Action.reviewPreset),
    );
  }

  HostResponse _invalid() => HostResponse.failure(
    const Failure(FailureCode.invalidArgument, 'Invalid theater input'),
  );

  HostResponse _unauthorized() => HostResponse.failure(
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

  Map<String, Object?>? _stringKeyedMap(Object? value) {
    if (value is! Map || value.keys.any((key) => key is! String)) return null;
    return value.cast<String, Object?>();
  }

  Future<HostResponse> _handle(HostRequest request, _Action action) async {
    final owner = await _currentOwner(request);
    if (owner == null) return _unauthorized();
    if (request.query.isNotEmpty) return _invalid();
    final sessionId = request.pathParams['sessionId'] ?? '';
    switch (action) {
      case _Action.listSessions:
        if (!_bodyless(request)) return _invalid();
        return _response(
          await service.listSessions(ownerAccountId: owner),
          wrap: 'sessions',
        );
      case _Action.createSession:
        final body = _stringKeyedMap(request.body);
        if (body == null ||
            body.length != 2 ||
            body['aiAccountId'] is! String) {
          return _invalid();
        }
        final hasScript = body.containsKey('script');
        final hasReference = body.containsKey('scriptId');
        if (hasScript == hasReference) return _invalid();
        if (hasReference) {
          if (body['scriptId'] is! String) return _invalid();
          return _response(
            await service.createSession(
              ownerAccountId: owner,
              aiAccountId: body['aiAccountId']! as String,
              scriptId: body['scriptId']! as String,
            ),
            wrap: 'session',
          );
        }
        final script = _stringKeyedMap(body['script']);
        if (script == null ||
            script.length != 3 ||
            !const <String>{
              'title',
              'worldBook',
              'background',
            }.containsAll(script.keys) ||
            script['title'] is! String ||
            script['worldBook'] is! String ||
            script['background'] is! String) {
          return _invalid();
        }
        return _response(
          await service.createSession(
            ownerAccountId: owner,
            aiAccountId: body['aiAccountId']! as String,
            scriptTitle: script['title']! as String,
            worldBook: script['worldBook']! as String,
            background: script['background']! as String,
          ),
          wrap: 'session',
        );
      case _Action.getSession:
        if (!_bodyless(request)) return _invalid();
        return _response(
          await service.getSession(ownerAccountId: owner, sessionId: sessionId),
          wrap: 'session',
        );
      case _Action.turn:
        final body = _stringKeyedMap(request.body);
        if (body == null || body.length != 1 || body['input'] is! String) {
          return _invalid();
        }
        return _response(
          await service.advance(
            ownerAccountId: owner,
            sessionId: sessionId,
            input: body['input']! as String,
          ),
          wrap: 'session',
        );
      case _Action.listSaves:
        if (!_bodyless(request)) return _invalid();
        return _response(
          await service.listSaves(ownerAccountId: owner, sessionId: sessionId),
          wrap: 'saves',
        );
      case _Action.createSave:
        if (!_bodyless(request)) return _invalid();
        return _response(
          await service.createSave(ownerAccountId: owner, sessionId: sessionId),
          wrap: 'save',
        );
      case _Action.restore:
        final body = _stringKeyedMap(request.body);
        if (body == null || body.length != 1 || body['saveId'] is! String) {
          return _invalid();
        }
        return _response(
          await service.restore(
            ownerAccountId: owner,
            sessionId: sessionId,
            saveId: body['saveId']! as String,
          ),
          wrap: 'session',
        );
      case _Action.highlight:
        if (!_bodyless(request)) return _invalid();
        return _response(
          await service.createHighlight(
            ownerAccountId: owner,
            sessionId: sessionId,
          ),
          wrap: 'highlight',
        );
      case _Action.listPresets:
        if (!_bodyless(request)) return _invalid();
        return _response(
          await service.listPresets(ownerAccountId: owner),
          wrap: 'presets',
        );
      case _Action.importPreset:
        final body = _stringKeyedMap(request.body);
        if (body == null ||
            body.length != 2 ||
            !body.keys.every(
              (key) => const <String>{'name', 'rules'}.contains(key),
            ) ||
            body['name'] is! String ||
            body['rules'] is! List) {
          return _invalid();
        }
        final rules = <TheaterStyleRule>[];
        for (final raw in body['rules']! as List) {
          final rule = _stringKeyedMap(raw);
          if (rule == null ||
              rule.length != 2 ||
              !rule.keys.every(
                (key) => const <String>{'pattern', 'replacement'}.contains(key),
              ) ||
              rule['pattern'] is! String ||
              rule['replacement'] is! String) {
            return _invalid();
          }
          rules.add(
            TheaterStyleRule(
              pattern: rule['pattern']! as String,
              replacement: rule['replacement']! as String,
            ),
          );
        }
        return _response(
          await service.importPreset(
            ownerAccountId: owner,
            name: body['name']! as String,
            rules: rules,
          ),
          wrap: 'preset',
        );
      case _Action.reviewPreset:
        final body = _stringKeyedMap(request.body);
        if (body == null || body.length != 1 || body['decision'] is! String) {
          return _invalid();
        }
        return _response(
          await service.reviewPreset(
            ownerAccountId: owner,
            presetId: request.pathParams['presetId'] ?? '',
            decision: body['decision']! as String,
          ),
          wrap: 'preset',
        );
    }
  }

  HostResponse _response<T>(Result<T> result, {String? wrap}) {
    if (result.isErr) {
      final failure = result.failureOrNull!;
      final code = ErrorCode.fromFailure(failure.code);
      if (failure.details['configurationRequired'] == true) {
        return HostResponse(
          code.httpStatus,
          json: <String, Object?>{
            'error': code.wire,
            'configurationRequired': true,
          },
          headers: const <String, String>{'Cache-Control': 'no-store'},
        );
      }
      return HostResponse.failure(failure);
    }
    return HostResponse(
      200,
      json: wrap == null ? result.value : <String, Object?>{wrap: result.value},
      headers: const <String, String>{'Cache-Control': 'no-store'},
    );
  }
}

enum _Action {
  listSessions,
  createSession,
  getSession,
  turn,
  listSaves,
  createSave,
  restore,
  highlight,
  listPresets,
  importPreset,
  reviewPreset,
}
