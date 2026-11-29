import 'dart:async';
import 'dart:convert';

import 'package:crypto/crypto.dart';
import 'package:jingyu_core/jingyu_core.dart';
import 'package:jingyu_host_kit/jingyu_host_kit.dart';
import 'package:jingyu_protocol/jingyu_protocol.dart';

import '../../storage/database.dart';
import 'life_engine.dart';
import 'life_rules.dart';
import 'life_persona_sync.dart';
import 'life_service.dart';

/// Default-host module for the rule-only 60s life heartbeat (FR-42/FR-45).
///
/// It owns the timer and the read-only life route; it never starts a model,
/// never sends a message and never writes narrative. The existing [LifeEngine]
/// remains the single durable source of truth, and the persisted state makes
/// "host offline → life paused, one greeting-free gap record on return" honest.
final class LifeModule extends HostModule {
  LifeModule({
    required this.database,
    required this.clock,
    required this.service,
    required this.personaSync,
    this.enableTimer = true,
    this.interval = const Duration(seconds: 60),
  });

  final Database database;
  final Clock clock;
  final LifeService service;
  final LifePersonaSync personaSync;
  final bool enableTimer;
  final Duration interval;
  Timer? _timer;
  Future<void>? _tick;

  @override
  String get name => 'life';

  @override
  List<String> get dependsOn => const ['storage', 'accounts', 'persona'];

  @override
  Future<void> configure(HostServices services) async {
    services
      ..provide<LifeService>(service, owner: name)
      ..provide<LifePersonaSync>(personaSync, owner: name);
  }

  @override
  Future<void> start() async {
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
  }

  Future<HostResponse> _handle(HostRequest request) async {
    final principal = request.principal;
    final authorization = request.headers['authorization'];
    if (principal == null ||
        authorization == null ||
        !authorization.startsWith('Bearer ')) {
      return HostResponse.failure(
        const Failure(FailureCode.unauthenticated, 'Invalid credentials'),
      );
    }
    if (request.query.isNotEmpty) {
      return HostResponse.failure(
        const Failure(FailureCode.invalidArgument, 'Invalid life request'),
      );
    }
    final length = request.headers['content-length'];
    if (request.body != null ||
        (length != null && int.tryParse(length) != 0) ||
        request.headers.containsKey('transfer-encoding')) {
      return HostResponse.failure(
        const Failure(FailureCode.invalidArgument, 'Invalid life request'),
      );
    }
    final AiId ai;
    try {
      ai = AiId.parse(request.pathParams['aiId'] ?? '');
    } on FormatException {
      return HostResponse.failure(
        const Failure(FailureCode.invalidArgument, 'Invalid life request'),
      );
    }
    // Re-check the live human device token; a stale/revoked bearer must not read
    // another AI's life state even when the pipeline principal was cached.
    final bearer = authorization.substring(7).trim();
    if (bearer.length != 22 || !await _liveHuman(principal.accountId, principal.deviceId, bearer)) {
      return HostResponse.failure(
        const Failure(FailureCode.unauthenticated, 'Invalid credentials'),
      );
    }
    final snapshot = await service.snapshot(principal.accountId, ai);
    if (snapshot case Err<LifeSnapshot>(:final failure)) {
      return HostResponse.failure(failure);
    }
    return HostResponse(
      200,
      json: _json(ai, snapshot.value),
      headers: const {'Cache-Control': 'no-store'},
    );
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

  Map<String, Object?> _json(AiId ai, LifeSnapshot snapshot) {
    final state = snapshot.state;
    return <String, Object?>{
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