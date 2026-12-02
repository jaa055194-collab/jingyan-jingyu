import 'dart:convert';

import 'package:jingyu_core/jingyu_core.dart';
import 'package:jingyu_host_kit/jingyu_host_kit.dart';
import 'package:jingyu_protocol/jingyu_protocol.dart';

import '../../storage/cipher.dart';
import '../../storage/database.dart';
import 'persona_service.dart';
import 'reply_policy.dart';
import 'skipped_messages.dart';

/// 人格相关服务在同一事务边界下的组合：当前 operator 的人格、回不回配置与
/// 略过记录。所有权/身份校验由 [PersonaModule] 的认证边界与各服务的同事务查询
/// 共同完成。
typedef _PersonaScope = ({
  SqlitePersonaService persona,
  PersonaReplyPolicyService replyPolicy,
  SkippedMessagesStore skips,
});

/// Explicit owner configuration only; no model/self-iteration or memory routes.
class PersonaModule extends HostModule {
  PersonaModule({
    required this.database,
    required this.cipher,
    required this.clock,
    required this.authenticate,
  });

  final Database database;
  final ColumnCipher cipher;
  final Clock clock;
  final Authenticator authenticate;

  @override
  String get name => 'persona';

  @override
  List<String> get dependsOn => const ['storage', 'accounts'];

  HostResponse _bad() => HostResponse.failure(
    const Failure(FailureCode.invalidArgument, 'Invalid persona input'),
  );

  Future<HostResponse> _handle(
    HostRequest request,
    Future<HostResponse> Function(_PersonaScope scope, AiId ai) action, {
    Set<String> allowedQuery = const {},
  }) async {
    final current = await authenticate(request);
    if (current == null ||
        current.accountId != request.principal?.accountId ||
        current.deviceId != request.principal?.deviceId) {
      return HostResponse.failure(
        const Failure(FailureCode.unauthenticated, 'Invalid credentials'),
      );
    }
    final AiId ai;
    try {
      ai = AiId.parse(request.pathParams['aiId'] ?? '');
    } on FormatException {
      return _bad();
    }
    if (request.query.keys.any((key) => !allowedQuery.contains(key))) {
      return _bad();
    }
    final persona = SqlitePersonaService.forOwner(
      ownerId: current.accountId,
      actorAccountId: current.accountId,
      database: database,
      cipher: cipher,
      clock: clock,
    );
    return action(
      (
        persona: persona,
        replyPolicy: PersonaReplyPolicyService(persona: persona),
        skips: SkippedMessagesStore.forOwner(
          ownerId: current.accountId,
          database: database,
          cipher: cipher,
          clock: clock,
        ),
      ),
      ai,
    );
  }

  Map<String, Object?>? _body(HostRequest request, Set<String> fields) {
    final json = request.jsonObject().valueOrNull;
    if (json == null || json.keys.any((key) => !fields.contains(key))) {
      return null;
    }
    // Bound direct in-process calls too, not just the reference HTTP adapter.
    try {
      if (utf8.encode(jsonEncode(json)).length > 1 << 20) return null;
    } on JsonUnsupportedObjectError {
      return null;
    }
    return json;
  }

  Map<String, String?>? _map(Object? raw, {required bool nullable}) {
    if (raw is! Map) return null;
    final result = <String, String?>{};
    for (final entry in raw.entries) {
      if (entry.key is! String ||
          !(entry.value is String || (nullable && entry.value == null))) {
        return null;
      }
      result[entry.key as String] = entry.value as String?;
    }
    return result;
  }

  Map<String, Object?> _card(PersonaCard card) => {
    'aiId': card.ai.value,
    'version': card.version,
    'locked': card.locked,
    'layers': card.layers.toJson(),
  };

  Map<String, Object?> _change(AiId ai, PersonaChange change) => _card(
    PersonaCard(
      ai: ai,
      version: change.version,
      locked: change.lockedAfter,
      layers: change.after,
    ),
  );

  Map<String, Object?> _historyChange(PersonaChange change) => {
    'id': change.id,
    'version': change.version,
    'kind': change.kind.name,
    'actorAccountId': change.actorAccountId.value,
    'before': change.before?.toJson(),
    'after': change.after.toJson(),
    'diff': change.diff.toJson(),
    'reason': change.reason,
    'evidenceIds': change.evidenceIds,
    'at': change.at.toUtc().toIso8601String(),
    'lockedBefore': change.lockedBefore,
    'lockedAfter': change.lockedAfter,
    'revertsChangeId': change.revertsChangeId,
  };

  int? _decimal(String? value, int fallback) => value == null
      ? fallback
      : RegExp(r'^[0-9]+$').hasMatch(value)
      ? int.tryParse(value)
      : null;

  Future<HostResponse> _replyPolicyView(_PersonaScope scope, AiId ai) async {
    final view = await scope.replyPolicy.read(ai);
    if (view case Err<ReplyPolicyView>(:final failure)) {
      return HostResponse.failure(failure);
    }
    final streak = await scope.skips.currentStreak(ai);
    if (streak case Err<int>(:final failure)) {
      return HostResponse.failure(failure);
    }
    return HostResponse.ok(view.value.withStreak(streak.value).toJson());
  }

  Map<String, Object?> _skippedPage(SkippedMessagesPage page) => {
    'items': [for (final item in page.items) item.toJson()],
    'total': page.total,
  };

  /// True when this GET handler received a body it must reject.
  bool _hasBody(HostRequest request) {
    final length = request.headers['content-length'];
    return request.body != null ||
        (length != null && int.tryParse(length) != 0) ||
        request.headers.containsKey('transfer-encoding');
  }

  @override
  void mount(Router router) {
    router.get(
      Routes.aiPersonaHistory,
      (request) => _handle(request, (scope, ai) async {
        final after = _decimal(request.query['afterVersion'], 0);
        final limit = _decimal(request.query['limit'], 50);
        if (after == null || limit == null) return _bad();
        return HostResponse.fromResult(
          await scope.persona.historyPage(ai, afterVersion: after, limit: limit),
          (page) => {
            'changes': page.changes.map(_historyChange).toList(),
            'nextAfterVersion': page.nextAfterVersion,
          },
        );
      }, allowedQuery: const {'afterVersion', 'limit'}),
    );

    router.post(
      Routes.aiPersonaRevert,
      (request) => _handle(request, (scope, ai) async {
        final json = _body(request, const {
          'changeId',
          'expectedVersion',
          'reason',
        });
        if (json == null || json.length != 3) return _bad();
        final id = json['changeId'];
        final version = json['expectedVersion'];
        final reason = json['reason'];
        if (id is! String ||
            version is! int ||
            version < 1 ||
            reason is! String) {
          return _bad();
        }
        return HostResponse.fromResult(
          await scope.persona.revert(
            ai,
            id,
            expectedVersion: version,
            reason: reason,
          ),
          (change) => _change(ai, change),
        );
      }),
    );

    router.get(
      Routes.aiPersona,
      (request) => _handle(request, (scope, ai) async {
        return HostResponse.fromResult(await scope.persona.current(ai), _card);
      }),
    );

    router.post(
      Routes.aiPersonaInitialize,
      (request) => _handle(request, (scope, ai) async {
        final json = _body(request, const {'p0', 'p1', 'p2', 'v2'});
        if (json == null || json.length < 3) return _bad();
        final p0 = _map(json['p0'], nullable: false);
        final p1 = _map(json['p1'], nullable: false);
        final p2 = _map(json['p2'], nullable: false);
        if (p0 == null || p1 == null || p2 == null) return _bad();
        final PersonaCardV2? v2;
        try {
          v2 = json.containsKey('v2')
              ? PersonaCardV2.fromJson(json['v2'])
              : null;
        } on FormatException {
          return _bad();
        }
        final result = await scope.persona.initialize(
          ai,
          initial: PersonaLayers(
            p0: p0.cast<String, String>(),
            p1: p1.cast<String, String>(),
            p2: p2.cast<String, String>(),
            v2: v2,
          ),
        );
        return HostResponse.fromResult(result, _card);
      }),
    );

    router.add(
      'PATCH',
      Routes.aiPersona,
      (request) => _handle(request, (scope, ai) async {
        final json = _body(request, const {
          'expectedVersion',
          'reason',
          'diff',
        });
        if (json == null || json.length != 3) return _bad();
        final version = json['expectedVersion'];
        final reason = json['reason'];
        final rawDiff = json['diff'];
        if (version is! int ||
            version < 1 ||
            reason is! String ||
            rawDiff is! Map ||
            rawDiff.keys.any(
              (key) => !const {'p0', 'p1', 'p2', 'v2'}.contains(key),
            )) {
          return _bad();
        }
        Map<String, String?>? layer(String name) => rawDiff.containsKey(name)
            ? _map(rawDiff[name], nullable: true)
            : <String, String?>{};
        final p0 = layer('p0');
        final p1 = layer('p1');
        final p2 = layer('p2');
        if (p0 == null || p1 == null || p2 == null) return _bad();
        final PersonaCardV2? v2;
        try {
          v2 = rawDiff.containsKey('v2') && rawDiff['v2'] != null
              ? PersonaCardV2.fromJson(rawDiff['v2'])
              : null;
        } on FormatException {
          return _bad();
        }
        final result = await scope.persona.edit(
          ai,
          PersonaDiff(
            p0: p0,
            p1: p1,
            p2: p2,
            v2: v2,
            replaceV2: rawDiff.containsKey('v2'),
          ),
          expectedVersion: version,
          reason: reason,
        );
        return HostResponse.fromResult(result, (change) => _change(ai, change));
      }),
    );

    router.put(
      Routes.aiPersonaLock,
      (request) => _handle(request, (scope, ai) async {
        final json = _body(request, const {'expectedVersion', 'locked'});
        if (json == null || json.length != 2) return _bad();
        final version = json['expectedVersion'];
        final locked = json['locked'];
        if (version is! int || version < 1 || locked is! bool) return _bad();
        final result = await scope.persona.lock(
          ai,
          locked: locked,
          expectedVersion: version,
        );
        return HostResponse.fromResult(result, (change) => _change(ai, change));
      }),
    );

    // v2.1 §4：回不回开关（persona card v2.reply，同一 CAS/历史）。
    router.get(
      Routes.aiReplyPolicy,
      (request) => _handle(request, (scope, ai) async {
        if (_hasBody(request)) return _bad();
        return _replyPolicyView(scope, ai);
      }),
    );

    router.put(
      Routes.aiReplyPolicy,
      (request) => _handle(request, (scope, ai) async {
        final json = _body(request, const {
          'policy',
          'forceAfterSkips',
          'expectedRevision',
        });
        if (json == null || json.length < 2 || json.length > 3) return _bad();
        final rawPolicy = json['policy'];
        final revision = json['expectedRevision'];
        final rawForce = json['forceAfterSkips'];
        if (rawPolicy is! String ||
            revision is! int ||
            revision < 1 ||
            (json.containsKey('forceAfterSkips') && rawForce is! bool)) {
          return _bad();
        }
        final ReplyPolicy policy;
        try {
          policy = ReplyPolicy.parse(rawPolicy);
        } on FormatException {
          return _bad();
        }
        final current = await scope.replyPolicy.read(ai);
        if (current case Err<ReplyPolicyView>(:final failure)) {
          return HostResponse.failure(failure);
        }
        // Absent forceAfterSkips keeps the current value (PATCH-style body).
        final force = rawForce is bool
            ? rawForce
            : current.value.forceAfterSkips;
        // Idempotent PUT: identical current value at the expected revision is a
        // success without a new persona version/history entry.
        if (current.value.revision == revision &&
            current.value.policy == policy &&
            current.value.forceAfterSkips == force) {
          return _replyPolicyView(scope, ai);
        }
        final written = await scope.replyPolicy.write(
          ai,
          policy: policy,
          forceAfterSkips: force,
          expectedRevision: revision,
        );
        if (written case Err<ReplyPolicyView>(:final failure)) {
          return HostResponse.failure(failure);
        }
        return _replyPolicyView(scope, ai);
      }),
    );

    // v2.1 §4：她略过的消息（judge 模式下每一条都可见、可清空）。
    router.get(
      Routes.aiSkippedMessages,
      (request) => _handle(request, (scope, ai) async {
        final limit = _decimal(request.query['limit'], 50);
        if (limit == null || limit < 1 || limit > 100) return _bad();
        return HostResponse.fromResult(
          await scope.skips.list(ai, limit: limit),
          _skippedPage,
        );
      }, allowedQuery: const {'limit'}),
    );

    router.delete(
      Routes.aiSkippedMessages,
      (request) => _handle(request, (scope, ai) async {
        if (_hasBody(request)) return _bad();
        return HostResponse.fromResult(
          await scope.skips.clear(ai),
          (cleared) => {'cleared': cleared},
        );
      }),
    );
  }
}
