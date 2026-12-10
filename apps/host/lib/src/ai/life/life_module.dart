import 'dart:async';
import 'dart:convert';

import 'package:crypto/crypto.dart';
import 'package:jingyu_core/jingyu_core.dart';
import 'package:jingyu_host_kit/jingyu_host_kit.dart';
import 'package:jingyu_protocol/jingyu_protocol.dart';

import '../../../world_snapshot_port.dart';
import '../../storage/database.dart';
import 'life_engine.dart';
import 'life_plan.dart';
import 'life_presence.dart';
import 'life_rules.dart';
import 'life_scheduler.dart';
import 'life_service.dart';
import 'life_persona_sync.dart';

/// Default-host module for the rule-only 60s life heartbeat (FR-42/FR-45).
///
/// It owns the timer and the read-only life routes; it never starts a model for
/// the heartbeat, never sends a message and never writes narrative. The existing
/// [LifeEngine] remains the single durable source of truth, and the persisted
/// state makes "host offline → life paused, one greeting-free gap record on
/// return" honest.
///
/// When [scheduler] is injected, the same module also exposes her daily plan and
/// the on-demand detail route. That is the only model path; the heartbeat reads
/// the stored plan and stays model-free.
final class LifeModule extends HostModule {
  LifeModule({
    required this.database,
    required this.clock,
    required this.service,
    required this.personaSync,
    this.scheduler,
    this.presenceBridge,
    this.enableTimer = true,
    this.interval = const Duration(seconds: 60),
  });

  final Database database;
  final Clock clock;
  final LifeService service;
  final LifePersonaSync personaSync;
  final LifeScheduler? scheduler;
  final LifePresenceBridge? presenceBridge;
  final bool enableTimer;
  final Duration interval;
  Timer? _timer;
  Future<void>? _tick;
  HostServices? _services;

  @override
  String get name => 'life';

  @override
  List<String> get dependsOn => const ['storage', 'accounts', 'persona'];

  @override
  Future<void> configure(HostServices services) async {
    _services = services;
    services
      ..provide<LifeService>(service, owner: name)
      ..provide<LifePersonaSync>(personaSync, owner: name);
  }

  @override
  Future<void> start() async {
    // 世界快照端口在 start 解析（所有模块 configure 完成后），与模块装配顺序无关。
    // 宿主无 world 模块时端口为 null：规划/主动性/P2 位置均退化为不编造世界事实。
    final port = _services?.maybeGet<WorldSnapshotPort>();
    scheduler?.attachWorldSnapshotPort(port);
    personaSync.attachWorldSnapshotPort(port);
    if (!enableTimer) return;
    _timer = Timer.periodic(interval, (_) {
      if (_tick != null) return;
      _tick = _poll().whenComplete(() => _tick = null);
    });
  }

  @override
  Future<void> stop() async {
    _timer?.cancel();
    _timer = null;
    await _tick;
    try {
      await presenceBridge?.markHostOffline();
    } catch (_) {
      // Offline cleanup is best effort and must never block host shutdown.
    }
  }

  Future<void> _poll() async {
    try {
      final records = await service.tickAll();
      final written = records.valueOrNull;
      if (written != null && written.isNotEmpty) {
        await personaSync.apply(written);
      }
    } catch (_) {
      // A heartbeat failure must never take down the host; the next tick retries
      // and the gap policy keeps offline time honest.
    }
  }

  @override
  void mount(Router router) {
    router.get(Routes.aiLife, _handle);
    router.get(Routes.aiLifePlan, _handlePlan);
    router.post(Routes.aiLifeDetail, _handleDetail);
  }

  HostResponse _invalid(String message) =>
      HostResponse.failure(Failure(FailureCode.invalidArgument, message));

  /// Shared owner authentication for every life route. A live human device
  /// token must still match storage even when the pipeline principal is cached.
  Future<({String owner, AiId ai, HostResponse? error})> _authorize(
    HostRequest request,
  ) async {
    final principal = request.principal;
    final authorization = request.headers['authorization'];
    if (principal == null ||
        authorization == null ||
        !authorization.startsWith('Bearer ')) {
      return (
        owner: '',
        ai: AiId.parse('invalid'),
        error: HostResponse.failure(
          const Failure(FailureCode.unauthenticated, 'Invalid credentials'),
        ),
      );
    }
    final AiId ai;
    try {
      ai = AiId.parse(request.pathParams['aiId'] ?? '');
    } on FormatException {
      return (
        owner: '',
        ai: AiId.parse('invalid'),
        error: _invalid('Invalid life request'),
      );
    }
    final bearer = authorization.substring(7).trim();
    if (bearer.length != 22 ||
        !await _liveHuman(principal.accountId, principal.deviceId, bearer)) {
      return (
        owner: '',
        ai: ai,
        error: HostResponse.failure(
          const Failure(FailureCode.unauthenticated, 'Invalid credentials'),
        ),
      );
    }
    return (owner: principal.accountId, ai: ai, error: null);
  }

  bool _bodyForbidden(HostRequest request) {
    final length = request.headers['content-length'];
    return request.body != null ||
        (length != null && int.tryParse(length) != 0) ||
        request.headers.containsKey('transfer-encoding');
  }

  Future<HostResponse> _handle(HostRequest request) async {
    if (request.query.isNotEmpty || _bodyForbidden(request)) {
      return _invalid('Invalid life request');
    }
    final auth = await _authorize(request);
    if (auth.error != null) return auth.error!;
    final snapshot = await service.snapshot(auth.owner, auth.ai);
    if (snapshot case Err<LifeSnapshot>(:final failure)) {
      return HostResponse.failure(failure);
    }
    return HostResponse(
      200,
      json: await _lifeJson(auth.owner, auth.ai, snapshot.value),
      headers: const {'Cache-Control': 'no-store'},
    );
  }

  Future<HostResponse> _handlePlan(HostRequest request) async {
    if (request.query.isNotEmpty || _bodyForbidden(request)) {
      return _invalid('Invalid life plan request');
    }
    final auth = await _authorize(request);
    if (auth.error != null) return auth.error!;
    final scheduler = this.scheduler;
    if (scheduler == null) {
      return HostResponse.failure(
        const Failure(FailureCode.notFound, 'Life plan unavailable'),
      );
    }
    final snapshot = await scheduler.snapshot(auth.owner, auth.ai);
    if (snapshot case Err<LifePlanSnapshot>(:final failure)) {
      return HostResponse.failure(failure);
    }
    return HostResponse(
      200,
      json: snapshot.value.toJson(),
      headers: const {'Cache-Control': 'no-store'},
    );
  }

  Future<HostResponse> _handleDetail(HostRequest request) async {
    if (request.query.isNotEmpty) {
      return _invalid('Invalid life detail request');
    }
    final auth = await _authorize(request);
    if (auth.error != null) return auth.error!;
    final body = request.jsonObject().valueOrNull;
    if (body == null ||
        body.length != 1 ||
        body['activityId'] is! String ||
        (body['activityId'] as String).isEmpty) {
      return _invalid('Invalid life detail request');
    }
    final scheduler = this.scheduler;
    if (scheduler == null) {
      return HostResponse.failure(
        const Failure(FailureCode.notFound, 'Life detail unavailable'),
      );
    }
    final result = await scheduler.detail(
      auth.owner,
      auth.ai,
      body['activityId'] as String,
    );
    if (result case Err<String>(:final failure)) {
      return HostResponse.failure(failure);
    }
    return HostResponse(
      200,
      json: {'activityId': body['activityId'], 'detail': result.value},
      headers: const {'Cache-Control': 'no-store'},
    );
  }

  Future<Map<String, Object?>> _lifeJson(
    String owner,
    AiId ai,
    LifeSnapshot snapshot,
  ) async {
    final state = snapshot.state;
    final result = <String, Object?>{
      'aiId': ai.value,
      'state': state == null ? null : _state(state),
      'recent': <Object?>[
        for (final record in snapshot.recent)
          <String, Object?>{
            'id': record.id,
            'kind': record.kind.name,
            'at': record.at.toUtc().toIso8601String(),
            if (record.gapStart != null)
              'gapStart': record.gapStart!.toUtc().toIso8601String(),
            if (record.state != null) 'state': _state(record.state!),
          },
      ],
      'policy': <String, Object?>{
        'heartbeatSeconds': interval.inSeconds,
        'offlinePausesLife': true,
        'offlineWritesOneGap': true,
      },
    };
    final scheduler = this.scheduler;
    if (scheduler != null) {
      final plan = await scheduler.snapshot(owner, ai);
      final planValue = plan.valueOrNull;
      final now = clock.now().toUtc();
      final wall = scheduler.timeZone.toLocalWall(now);
      final current = planValue?.plan?.itemAt(wall.hour * 60 + wall.minute);
      result['activityId'] = current?.id;
      result['activities'] = [
        for (final item in (planValue?.plan?.items ?? const <LifePlanItem>[]))
          item.toJson(),
      ];
      if (state != null) {
        final place = LifePresenceBridge.placeFor(state.location, owner);
        result['place'] = place.toJson();
      } else if (current != null) {
        // Before the first heartbeat, the plan alone can still tell the client
        // where she is; no state or position is invented.
        result['place'] = LifePresenceBridge.placeFor(
          current.place,
          owner,
        ).toJson();
      } else {
        final stored = await presenceBridge?.record(owner, ai);
        if (stored != null) result['place'] = stored.place.toJson();
      }
    }
    return result;
  }

  Future<bool> _liveHuman(String owner, String device, String bearer) async {
    final rows = await database.query(
      '''
SELECT a.kind FROM device d JOIN refresh_token r ON r.device_id=d.id
JOIN account a ON a.id=d.account_id AND a.disabled=0
WHERE d.id=? AND d.account_id=? AND d.access_hash=? AND d.access_expires>?''',
      [
        device,
        owner,
        sha256.convert(utf8.encode(bearer)).toString(),
        clock.now().toUtc().millisecondsSinceEpoch,
      ],
    );
    return rows.length == 1 && rows.single['kind'] == 'human';
  }

  Map<String, Object?> _state(LifeState state) => <String, Object?>{
    'activity': state.activity.name,
    'activityLabel': lifeActivityLabels[state.activity],
    'location': state.location.name,
    'locationLabel': lifeLocationLabels[state.location],
    'energy': state.energy,
    'mood': state.mood.name,
    'moodLabel': lifeMoodLabels[state.mood],
    'presence': state.presence.name,
    'presenceLabel': lifePresenceLabels[state.presence],
    'focus': state.focus,
  };
}
