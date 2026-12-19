import 'dart:async';

import 'package:jingyu_core/jingyu_core.dart';
import 'package:jingyu_host_kit/jingyu_host_kit.dart';
import 'package:jingyu_protocol/jingyu_protocol.dart';

import 'owner_model_proactive.dart';

final class OwnerModelProactiveModule extends HostModule {
  OwnerModelProactiveModule(this.proactive, {this.enableTimer = true});
  final OwnerModelProactive proactive;
  final bool enableTimer;
  Timer? _timer;
  Future<void>? _tick;

  @override
  String get name => 'owner_model_proactive';

  @override
  List<String> get dependsOn => const [
    'storage',
    'accounts',
    'messages',
    'social',
    'social_level',
  ];

  @override
  Future<void> configure(HostServices services) async =>
      services.provide<OwnerModelProactive>(proactive, owner: name);

  @override
  Future<void> start() async {
    proactive.beginObservation();
    if (!enableTimer) return;
    _timer = Timer.periodic(OwnerModelProactive.pollInterval, (_) {
      if (_tick != null) return;
      _tick = proactive
          .poll()
          .then<void>((_) {}, onError: (Object _, StackTrace _) {})
          .whenComplete(() => _tick = null);
    });
  }

  @override
  Future<void> stop() async {
    _timer?.cancel();
    _timer = null;
    await _tick;
  }

  @override
  void mount(Router router) {
    router.get(
      Routes.aiOwnerModelProactive,
      (r) => _handle(r, write: false, global: false),
    );
    router.put(
      Routes.aiOwnerModelProactive,
      (r) => _handle(r, write: true, global: false),
    );
    router.get(
      Routes.ownerModelProactiveStop,
      (r) => _handle(r, write: false, global: true),
    );
    router.put(
      Routes.ownerModelProactiveStop,
      (r) => _handle(r, write: true, global: true),
    );
    router.get(Routes.aiOwnerModelProactiveHistory, _handleHistory);
    router.post(Routes.aiOwnerModelProactiveRevert, _handleRevert);
  }

  HostResponse _invalid() => HostResponse.failure(
    const Failure(
      FailureCode.invalidArgument,
      'Invalid model proactive settings',
    ),
  );

  Future<HostResponse> _handle(
    HostRequest request, {
    required bool write,
    required bool global,
  }) async {
    final principal = request.principal;
    final authorization = request.headers['authorization'];
    if (principal == null ||
        authorization == null ||
        !authorization.startsWith('Bearer ')) {
      return HostResponse.failure(
        const Failure(FailureCode.unauthenticated, 'Invalid credentials'),
      );
    }
    if (request.query.isNotEmpty) return _invalid();
    final caller = (
      owner: principal.accountId,
      device: principal.deviceId,
      bearer: authorization.substring(7).trim(),
    );
    final AiId? ai;
    try {
      ai = global ? null : AiId.parse(request.pathParams['aiId'] ?? '');
    } on FormatException {
      return _invalid();
    }
    if (!write) {
      final length = request.headers['content-length'];
      if (request.body != null ||
          (length != null && int.tryParse(length) != 0) ||
          request.headers.containsKey('transfer-encoding')) {
        return _invalid();
      }
      return _response(
        await (global
            ? proactive.stopSettings(caller)
            : proactive.settings(caller, ai!)),
      );
    }
    final body = request.jsonObject().valueOrNull;
    if (body == null) return _invalid();
    final expectedRevision = body['expectedRevision'];
    if (expectedRevision is! int || expectedRevision < 0) return _invalid();
    if (global) {
      final blocked = body['blocked'];
      if (body.length != 2 || blocked is! bool) return _invalid();
      return _response(
        await proactive.stopSettings(
          caller,
          update: (expectedRevision: expectedRevision, blocked: blocked),
        ),
      );
    }
    // R3/T3: `timeZoneId` is the single new OPTIONAL key. Old clients send the
    // exact 9-key body and keep their zone untouched.
    const requiredKeys = {
      'expectedRevision',
      'enabled',
      'localMinute',
      'offsetMinutes',
      'quietStartMinute',
      'quietEndMinute',
      'intervalMinutes',
      'expectedChatRevision',
      'expectedGlobalRevision',
    };
    if (!requiredKeys.every(body.containsKey) ||
        body.keys.any((key) => key != 'timeZoneId' && !requiredKeys.contains(key))) {
      return _invalid();
    }
    final timeZoneId = body['timeZoneId'];
    if (timeZoneId != null && timeZoneId is! String) return _invalid();
    final enabled = body['enabled'];
    final minute = body['localMinute'];
    final offset = body['offsetMinutes'];
    final quietStart = body['quietStartMinute'];
    final quietEnd = body['quietEndMinute'];
    final interval = body['intervalMinutes'];
    final chat = body['expectedChatRevision'];
    final globalRevision = body['expectedGlobalRevision'];
    if (enabled is! bool ||
        minute is! int ||
        quietStart is! int ||
        quietEnd is! int ||
        interval is! int ||
        (offset != null && offset is! int) ||
        (chat != null && chat is! int) ||
        (globalRevision != null && globalRevision is! int)) {
      return _invalid();
    }
    return _response(
      await proactive.settings(
        caller,
        ai!,
        update: (
          expectedRevision: expectedRevision,
          enabled: enabled,
          localMinute: minute,
          offsetMinutes: offset as int?,
          quietStartMinute: quietStart,
          quietEndMinute: quietEnd,
          intervalMinutes: interval,
          expectedChatRevision: chat as int?,
          expectedGlobalRevision: globalRevision as int?,
          timeZoneId: timeZoneId as String?,
          timeZoneIdSpecified: body.containsKey('timeZoneId'),
        ),
      ),
    );
  }

  HostResponse _response(Result<Map<String, Object?>> result) => result.isOk
      ? HostResponse(
          200,
          json: result.value,
          headers: const {'Cache-Control': 'no-store'},
        )
      : HostResponse.failure(result.failureOrNull!);

  Future<HostResponse> _handleHistory(HostRequest request) async {
    final caller = _caller(request);
    if (caller == null) {
      return HostResponse.failure(
        const Failure(FailureCode.unauthenticated, 'Invalid credentials'),
      );
    }
    final AiId ai;
    try {
      ai = AiId.parse(request.pathParams['aiId'] ?? '');
    } on FormatException {
      return _invalid();
    }
    final length = request.headers['content-length'];
    if (request.body != null ||
        (length != null && int.tryParse(length) != 0) ||
        request.headers.containsKey('transfer-encoding') ||
        request.query.keys.any((key) => key != 'limit')) {
      return _invalid();
    }
    var limit = 50;
    if (request.query.containsKey('limit')) {
      final parsed = int.tryParse(request.query['limit']!);
      if (parsed == null || parsed < 1 || parsed > 100) return _invalid();
      limit = parsed;
    }
    return _response(await proactive.historySettings(caller, ai, limit: limit));
  }

  Future<HostResponse> _handleRevert(HostRequest request) async {
    final caller = _caller(request);
    if (caller == null) {
      return HostResponse.failure(
        const Failure(FailureCode.unauthenticated, 'Invalid credentials'),
      );
    }
    if (request.query.isNotEmpty) return _invalid();
    final AiId ai;
    try {
      ai = AiId.parse(request.pathParams['aiId'] ?? '');
    } on FormatException {
      return _invalid();
    }
    final body = request.jsonObject().valueOrNull;
    if (body == null || body.length != 2) return _invalid();
    final targetRevision = body['targetRevision'];
    final expectedRevision = body['expectedRevision'];
    if (targetRevision is! int || expectedRevision is! int) return _invalid();
    return _response(
      await proactive.revert(
        caller,
        ai,
        targetRevision: targetRevision,
        expectedRevision: expectedRevision,
      ),
    );
  }

  ProactiveCaller? _caller(HostRequest request) {
    final principal = request.principal;
    final authorization = request.headers['authorization'];
    if (principal == null ||
        authorization == null ||
        !authorization.startsWith('Bearer ')) {
      return null;
    }
    return (
      owner: principal.accountId,
      device: principal.deviceId,
      bearer: authorization.substring(7).trim(),
    );
  }
}
