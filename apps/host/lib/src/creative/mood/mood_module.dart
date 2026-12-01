/// CR-04 情绪天气认证 HTTP 模块。
///
/// owner 只来自当前有效 bearer 与 principal；今日日期绝不接受客户端输入。
/// PUT today 固定为本人 manual 天气，推断与 AI 天气没有公开 HTTP 写入路由。
library;

import 'package:jingyu_core/jingyu_core.dart';
import 'package:jingyu_host_kit/jingyu_host_kit.dart';
import 'package:jingyu_protocol/jingyu_protocol.dart';

import 'mood_service.dart';

/// 挂载双方今日天气与设置路由。
final class MoodModule extends HostModule {
  MoodModule({required this.service, required this.authenticate});

  final MoodService service;
  final Authenticator authenticate;

  @override
  String get name => 'mood';

  @override
  List<String> get dependsOn => const ['storage', 'accounts'];

  @override
  Future<void> configure(HostServices services) async {
    services.provide<MoodService>(service, owner: name);
  }

  @override
  void mount(Router router) {
    router.get(Routes.moodToday, (request) => _handle(request, _Action.today));
    router.put(
      Routes.moodToday,
      (request) => _handle(request, _Action.writeToday),
    );
    router.get(
      Routes.moodSettings,
      (request) => _handle(request, _Action.settings),
    );
    router.put(
      Routes.moodSettings,
      (request) => _handle(request, _Action.updateSettings),
    );
  }

  HostResponse _invalid() => HostResponse.failure(
    const Failure(FailureCode.invalidArgument, 'Invalid mood input'),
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
    if (request.query.isNotEmpty && action != _Action.today) return _invalid();
    final ai = request.pathParams['aiId'] ?? '';
    switch (action) {
      case _Action.today:
        if (!_bodyless(request) ||
            request.query.length != 1 ||
            !request.query.containsKey('utcOffsetMinutes')) {
          return _invalid();
        }
        final offset = int.tryParse(request.query['utcOffsetMinutes']!);
        if (offset == null) return _invalid();
        return _response(
          await service.getToday(
            ownerAccountId: owner,
            aiAccountId: ai,
            utcOffsetMinutes: offset,
          ),
        );
      case _Action.writeToday:
        if (request.query.isNotEmpty) return _invalid();
        final body = request.jsonObject().valueOrNull;
        if (body == null ||
            body.length != 2 ||
            body['weather'] is! String ||
            body['utcOffsetMinutes'] is! int ||
            body.keys.any(
              (key) => !const {'weather', 'utcOffsetMinutes'}.contains(key),
            )) {
          return _invalid();
        }
        return _response(
          await service.recordOwnerMood(
            ownerAccountId: owner,
            aiAccountId: ai,
            weather: body['weather']! as String,
            source: 'manual',
            utcOffsetMinutes: body['utcOffsetMinutes']! as int,
          ),
        );
      case _Action.settings:
        if (!_bodyless(request)) return _invalid();
        return _response(
          await service.getSettings(ownerAccountId: owner, aiAccountId: ai),
        );
      case _Action.updateSettings:
        final body = request.jsonObject().valueOrNull;
        const allowed = {'enabled', 'allowInferred', 'allowCare'};
        if (body == null ||
            body.isEmpty ||
            body.keys.any((key) => !allowed.contains(key)) ||
            body.values.any((value) => value is! bool)) {
          return _invalid();
        }
        return _response(
          await service.updateSettings(
            ownerAccountId: owner,
            aiAccountId: ai,
            enabled: body['enabled'] as bool?,
            allowInferred: body['allowInferred'] as bool?,
            allowCare: body['allowCare'] as bool?,
          ),
        );
    }
  }

  HostResponse _response(Result<Map<String, Object?>> result) {
    if (result.isErr) return HostResponse.failure(result.failureOrNull!);
    return HostResponse(
      200,
      json: result.value,
      headers: const {'Cache-Control': 'no-store'},
    );
  }
}

enum _Action { today, writeToday, settings, updateSettings }
