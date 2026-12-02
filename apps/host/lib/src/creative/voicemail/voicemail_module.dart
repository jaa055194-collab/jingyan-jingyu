/// CR-11 语音信箱认证 HTTP 模块。
///
/// 仅开放 owner 的列表、登记与详情读取；AI 主动留言只能走可信内部
/// [VoicemailService.leaveFromAi]，没有 HTTP 入口。真实转写厂商、系统通知与
/// 未接来电一键入口由后续装配/客户端切片完成，本片不伪造这些能力。
library;

import 'package:jingyu_core/jingyu_core.dart';
import 'package:jingyu_host_kit/jingyu_host_kit.dart';
import 'package:jingyu_protocol/jingyu_protocol.dart';

import 'voicemail_service.dart';

/// Mounts the owner-only voicemail routes on top of [VoicemailService].
final class VoicemailModule extends HostModule {
  VoicemailModule({required this.service, required this.authenticate});

  final VoicemailService service;
  final Authenticator authenticate;

  @override
  String get name => 'voicemail';

  @override
  List<String> get dependsOn => const ['storage', 'accounts', 'attachments'];

  @override
  Future<void> configure(HostServices services) async {
    services.provide<VoicemailService>(service, owner: name);
  }

  @override
  void mount(Router router) {
    router.get(Routes.voicemails, (request) => _handle(request, _Action.list));
    router.post(
      Routes.voicemails,
      (request) => _handle(request, _Action.create),
    );
    router.get(Routes.voicemail, (request) => _handle(request, _Action.detail));
  }

  HostResponse _invalid() => HostResponse.failure(
    const Failure(FailureCode.invalidArgument, 'Invalid voicemail input'),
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
        return _listResponse(
          await service.list(
            ownerAccountId: owner,
            aiAccountId: request.pathParams['aiId'] ?? '',
          ),
        );
      case _Action.create:
        final body = request.jsonObject().valueOrNull;
        if (body == null ||
            body.length != 3 ||
            body.keys.any(
              (key) => !const {
                'audioRef',
                'durationMs',
                'utcOffsetMinutes',
              }.contains(key),
            ) ||
            body['audioRef'] is! String ||
            body['durationMs'] is! int ||
            body['utcOffsetMinutes'] is! int) {
          return _invalid();
        }
        return _response(
          await service.leaveFromOwner(
            ownerAccountId: owner,
            aiAccountId: request.pathParams['aiId'] ?? '',
            audioRef: body['audioRef']! as String,
            durationMs: body['durationMs']! as int,
            utcOffsetMinutes: body['utcOffsetMinutes']! as int,
          ),
        );
      case _Action.detail:
        if (!_bodyless(request)) return _invalid();
        return _response(
          await service.get(
            ownerAccountId: owner,
            messageId: request.pathParams['messageId'] ?? '',
          ),
        );
    }
  }

  HostResponse _response(Result<Map<String, Object?>> result) {
    if (result.isErr) return HostResponse.failure(result.failureOrNull!);
    return HostResponse(
      200,
      json: {'voicemail': result.value},
      headers: const {'Cache-Control': 'no-store'},
    );
  }

  HostResponse _listResponse(Result<List<Map<String, Object?>>> result) {
    if (result.isErr) return HostResponse.failure(result.failureOrNull!);
    return HostResponse(
      200,
      json: result.value,
      headers: const {'Cache-Control': 'no-store'},
    );
  }
}

enum _Action { list, create, detail }
