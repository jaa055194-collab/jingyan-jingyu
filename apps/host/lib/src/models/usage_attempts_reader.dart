/// Owner-scoped read model for R3/T4 capability usage attempts and
/// reconciliation.
///
/// The response shape is frozen by the T4 contract §7 and consumed by the
/// strict client parser: exact keys, canonical non-negative decimal strings
/// (`null` = unknown, never 0), closed reason/state enums, and no request
/// bodies, prompts, credentials or provider metadata beyond public ids.
library;

import 'dart:convert';

import 'package:crypto/crypto.dart';
import 'package:jingyu_core/jingyu_core.dart';

import '../storage/database.dart';
import '../storage/owner_ai_time_zones.dart';
import '../storage/usage_accounting_store.dart';
import '../storage/usage_reservation.dart';
import 'provider_registry.dart';

const String usageAttemptsSchemaVersion = 'usageAttempts/1';

const Set<String> _queryKeys = {
  'days',
  'capability',
  'state',
  'executor',
  'origin',
  'limit',
  'cursor',
};
const Set<String> _states = {'reserved', 'settled', 'noCharge', 'pendingReview'};
const Set<String> _executors = {'host', 'android'};
const Set<String> _origins = {
  'owner',
  'agent',
  'proactive',
  'group',
  'call',
  'room',
  'preview',
  'transcription',
};
const Set<String> _reasons = {
  'limitExceeded',
  'boundUnavailable',
  'awaitingReceipt',
  'evidenceConflict',
  'legacyUnknownUnbounded',
  'offlineAllocationRequired',
};
const Set<String> _backends = {'cloud', 'hostLocal', 'deviceLocal'};
const Set<String> _bucketKinds = {
  'dailyTokens',
  'layerTokens',
  'capabilityTokens',
  'capabilityUnit',
  'parentTask',
};
const Set<String> _budgetLayers = {
  'b0Life',
  'b1FastBrain',
  'b2DeepChat',
  'b3Proactive',
  'b4Maintenance',
};
const String _layerFilterSql =
    "budget_layer IN ('b0Life','b1FastBrain','b2DeepChat','b3Proactive','b4Maintenance')";
const String _attemptLayerFilterSql =
    "a.budget_layer IN ('b0Life','b1FastBrain','b2DeepChat','b3Proactive','b4Maintenance')";
final RegExp _decimal = RegExp(r'^(0|[1-9][0-9]*)$');
final RegExp _positive = RegExp(r'^[1-9][0-9]*$');
final RegExp _publicId = RegExp(r'^att_[1-9][0-9]*$');
final RegExp _cursorSafe = RegExp(r'^[A-Za-z0-9_-]+$');

BigInt? _optionalBig(Object? value) {
  if (value is! String || !_decimal.hasMatch(value)) return null;
  return BigInt.parse(value);
}

BigInt _big(Object? value) => _optionalBig(value) ?? BigInt.zero;

String _scopeDisplay(String kind, String scope, String bucketId, String aiId) {
  if (kind == 'dailyTokens') return aiId;
  if (kind == 'capabilityUnit') {
    final parts = bucketId.split('|');
    if (parts.length >= 3) return '${parts[1]}:${parts[2]}';
  }
  return scope;
}

String? _unitFromBucket(String kind, String bucketId) {
  if (kind == 'capabilityUnit') {
    final parts = bucketId.split('|');
    if (parts.length >= 4) return parts[3];
  }
  return null;
}

final class _Config {
  const _Config({
    required this.daily,
    required this.layers,
    required this.capabilities,
    required this.offsetMinutes,
  });
  final BigInt daily;
  final Map<BudgetLayer, BigInt> layers;
  final Map<ProviderCapability, BigInt> capabilities;
  final int offsetMinutes;
}

final class _Cursor {
  const _Cursor({
    required this.startedAtUtc,
    required this.attemptPk,
    required this.maxPk,
  });
  final String startedAtUtc;
  final int attemptPk;
  final int maxPk;
}

final class UsageAttemptsReader {
  UsageAttemptsReader.forOwner({
    required String ownerId,
    required AiId ai,
    required Database db,
    required Clock clock,
  }) : _ownerId = validateId(ownerId, kind: 'owner'),
       _ai = ai,
       _db = db,
       _clock = clock;

  final String _ownerId;
  final AiId _ai;
  final Database _db;
  final Clock _clock;
  final UsageAccountingStore _store = const UsageAccountingStore();

  Future<bool> _owns(Tx tx) async => (await tx.query(
    '''
SELECT p.id FROM ai_profile p
JOIN account a ON a.id = p.account_id AND a.kind = 'ai' AND a.disabled = 0
JOIN ai_operator o ON o.ai_id = a.id
JOIN account owner ON owner.id = o.operator_id AND owner.disabled = 0 AND owner.kind = 'human'
WHERE p.id = ? AND o.operator_id = ?
''',
    [_ai.value, _ownerId],
  )).isNotEmpty;

  Result<T> _hidden<T>() => err(FailureCode.notFound, 'AI identity not found');

  Future<_Config?> _config(Tx tx) async {
    final rows = await tx.query(
      'SELECT * FROM usage_budget WHERE owner_id=? AND ai_id=?',
      [_ownerId, _ai.value],
    );
    if (rows.isEmpty) return null;
    final row = rows.single;
    final offset = row['offset_minutes'];
    if (offset is! int || offset < -840 || offset > 840) return null;
    try {
      final daily = _optionalBig(row['daily_tokens']);
      if (daily == null) return null;
      final layersRaw = jsonDecode(row['layer_limits']! as String) as Map;
      final capsRaw = jsonDecode(row['capability_limits']! as String) as Map;
      if (layersRaw.length != BudgetLayer.values.length ||
          capsRaw.length != ProviderCapability.values.length) {
        return null;
      }
      final layers = <BudgetLayer, BigInt>{};
      var layerSum = BigInt.zero;
      for (final layer in BudgetLayer.values) {
        final value = _optionalBig(layersRaw[layer.name]);
        if (value == null) return null;
        layers[layer] = value;
        layerSum += value;
      }
      final caps = <ProviderCapability, BigInt>{};
      var capSum = BigInt.zero;
      for (final capability in ProviderCapability.values) {
        final value = _optionalBig(capsRaw[capability.name]);
        if (value == null) return null;
        caps[capability] = value;
        capSum += value;
      }
      if (layerSum > daily || capSum > daily) return null;
      return _Config(
        daily: daily,
        layers: layers,
        capabilities: caps,
        offsetMinutes: offset,
      );
    } catch (_) {
      return null;
    }
  }

  /// Read one page plus current-day bucket availability and outstanding
  /// pending-review summary. [query] is the raw, already URL-decoded query map;
  /// only the contract whitelist is accepted and every value is re-validated.
  Future<Result<Map<String, Object?>>> read(Map<String, String> query) async {
    // ---- strict query validation (before touching storage) ------------------
    for (final key in query.keys) {
      if (!_queryKeys.contains(key)) {
        return err(
          FailureCode.invalidArgument,
          'Unknown usage attempts query parameter',
        );
      }
    }
    int? days = 7;
    if (query.containsKey('days')) {
      final raw = query['days']!;
      if (!_positive.hasMatch(raw) || raw.length > 2) {
        return err(FailureCode.invalidArgument, 'Invalid usage days');
      }
      days = int.parse(raw);
      if (days < 1 || days > 30) {
        return err(FailureCode.invalidArgument, 'Invalid usage days');
      }
    }
    int limit = 20;
    if (query.containsKey('limit')) {
      final raw = query['limit']!;
      if (!_positive.hasMatch(raw) || raw.length > 3) {
        return err(FailureCode.invalidArgument, 'Invalid usage limit');
      }
      limit = int.parse(raw);
      if (limit < 1 || limit > 100) {
        return err(FailureCode.invalidArgument, 'Invalid usage limit');
      }
    }
    String? capability;
    if (query.containsKey('capability')) {
      capability = query['capability'];
      if (!ProviderCapability.values.any((c) => c.name == capability)) {
        return err(FailureCode.invalidArgument, 'Invalid usage capability');
      }
    }
    String? state;
    if (query.containsKey('state')) {
      state = query['state'];
      if (!_states.contains(state)) {
        return err(FailureCode.invalidArgument, 'Invalid usage state');
      }
    }
    String? executor;
    if (query.containsKey('executor')) {
      executor = query['executor'];
      if (!_executors.contains(executor)) {
        return err(FailureCode.invalidArgument, 'Invalid usage executor');
      }
    }
    String? origin;
    if (query.containsKey('origin')) {
      origin = query['origin'];
      if (!_origins.contains(origin)) {
        return err(FailureCode.invalidArgument, 'Invalid usage origin');
      }
    }
    String? rawCursor;
    if (query.containsKey('cursor')) {
      rawCursor = query['cursor'];
      if (rawCursor == null ||
          rawCursor.isEmpty ||
          rawCursor.length > 512 ||
          !_cursorSafe.hasMatch(rawCursor)) {
        return err(FailureCode.invalidArgument, 'Invalid usage cursor');
      }
    }
    try {
      return await _db.transaction((tx) async {
        if (!await _owns(tx)) return _hidden<Map<String, Object?>>();
        final config = await _config(tx);
        if (config == null) {
          return err<Map<String, Object?>>(
            FailureCode.budgetExhausted,
            'Budget configuration required',
            {'configurationRequired': true},
          );
        }
        final now = _clock.now().toUtc();
        final hasZoneTable = (await tx.query(
          "SELECT 1 FROM sqlite_master WHERE type='table' AND name='owner_ai_time_zones'",
        )).isNotEmpty;
        final zone = hasZoneTable
            ? await OwnerAiTimeZones.readInTx(tx, _ownerId, _ai.value)
            : null;
        final resolver = OwnerAiTimeZones.resolverFor(
          zone,
          legacyOffsetMinutes: config.offsetMinutes,
        );
        final offset = resolver.offsetMinutesAt(now) ?? config.offsetMinutes;
        final today =
            resolver.localDayKey(now) ??
            dayKey(now.add(Duration(minutes: offset)));
        final startDay = dayKey(
          DateTime.parse('${today}T00:00:00Z').subtract(
            Duration(days: days! - 1),
          ),
        );
        final asOfUtc = now.toIso8601String();
        final zoneRevision = zone?.zoneRevision.toString();
        final scopeDigest = _scopeDigest(
          capability: capability,
          state: state,
          executor: executor,
          origin: origin,
          startDay: startDay,
          endDay: today,
        );
        _Cursor? cursor;
        if (rawCursor != null) {
          final decoded = _decodeCursor(rawCursor);
          if (decoded == null || decoded.digest != scopeDigest) {
            return err<Map<String, Object?>>(
              FailureCode.invalidArgument,
              'Usage cursor does not match this query',
            );
          }
          cursor = decoded.cursor;
        }
        final maxPk = cursor?.maxPk ?? await _maxAttemptPk(tx);
        final page = await _pageAttempts(
          tx,
          today: today,
          startDay: startDay,
          capability: capability,
          state: state,
          executor: executor,
          origin: origin,
          limit: limit,
          cursor: cursor,
          maxPk: maxPk,
        );
        final hasMore = page.length > limit;
        final pageRows = hasMore ? page.sublist(0, limit) : page;
        final items = <Map<String, Object?>>[];
        for (final row in pageRows) {
          items.add(await _itemView(tx, row));
        }
        String? nextCursor;
        if (hasMore && pageRows.isNotEmpty) {
          final last = pageRows.last;
          nextCursor = _encodeCursor(
            _Cursor(
              startedAtUtc: last['started_at_utc']! as String,
              attemptPk: last['attempt_pk']! as int,
              maxPk: maxPk,
            ),
            scopeDigest,
          );
        }
        final buckets = await _summaryBuckets(
          tx,
          config: config,
          today: today,
          now: now,
        );
        final outstanding = await _outstanding(
          tx,
          startDay: startDay,
          capability: capability,
          executor: executor,
          origin: origin,
        );
        return Ok<Map<String, Object?>>({
          'schemaVersion': usageAttemptsSchemaVersion,
          'asOfUtc': asOfUtc,
          'budgetDay': today,
          'zoneRevision': zoneRevision,
          'summary': {
            'startDay': startDay,
            'endDay': today,
            'buckets': buckets,
          },
          'outstanding': outstanding,
          'items': items,
          'nextCursor': nextCursor,
        });
      });
    } catch (_) {
      return err(FailureCode.internal, 'Usage attempts unavailable');
    }
  }

  /// Single attempt detail plus its sanitized receipt history. Only the
  /// owner's own AI attempts are visible; an unknown id and another owner's id
  /// are indistinguishable (`notFound`).
  Future<Result<Map<String, Object?>>> detail(String publicId) async {
    if (!_publicId.hasMatch(publicId) || publicId.length > 128) {
      return err(FailureCode.invalidArgument, 'Invalid usage attempt id');
    }
    final pk = int.tryParse(publicId.substring(4));
    if (pk == null) {
      return err(FailureCode.invalidArgument, 'Invalid usage attempt id');
    }
    try {
      return await _db.transaction((tx) async {
        if (!await _owns(tx)) return _hidden<Map<String, Object?>>();
        final row = await _attemptByPk(tx, pk);
        if (row == null ||
            !_budgetLayers.contains(row['budget_layer'] as String?)) {
          // Agent-layer attempts (`budget_layer = 'agent'`) stay on the legacy
          // Agent report and are not part of this BudgetLayer-only surface.
          return err<Map<String, Object?>>(
            FailureCode.notFound,
            'Usage attempt not found',
          );
        }
        final item = await _itemView(tx, row);
        final receipts = await _store.receiptsForAttempt(tx, pk);
        return Ok<Map<String, Object?>>({
          'schemaVersion': usageAttemptsSchemaVersion,
          'asOfUtc': _clock.now().toUtc().toIso8601String(),
          'item': item,
          'receipts': [
            for (final receipt in receipts)
              {
                'evidenceSource': receipt.evidenceSource,
                'eventId': receipt.eventId,
                'revision': receipt.revision,
                'kind': receipt.kind,
                'receivedAt': receipt.receivedAt,
                'reason': receipt.reason,
                'actor': receipt.actor,
                'priorRevision': receipt.priorRevision,
              },
          ],
        });
      });
    } catch (_) {
      return err(FailureCode.internal, 'Usage attempt unavailable');
    }
  }

  Future<Map<String, Object?>?> _attemptByPk(Tx tx, int pk) async {
    final rows = await tx.query(
      'SELECT * FROM usage_attempts WHERE attempt_pk=? AND owner_id=? AND ai_id=?',
      [pk, _ownerId, _ai.value],
    );
    return rows.isEmpty ? null : rows.single;
  }

  Future<int> _maxAttemptPk(Tx tx) async {
    final rows = await tx.query(
      'SELECT COALESCE(MAX(attempt_pk),0) AS m FROM usage_attempts '
      'WHERE owner_id=? AND ai_id=?',
      [_ownerId, _ai.value],
    );
    return rows.single['m']! as int;
  }

  Future<List<Map<String, Object?>>> _pageAttempts(
    Tx tx, {
    required String today,
    required String startDay,
    required String? capability,
    required String? state,
    required String? executor,
    required String? origin,
    required int limit,
    required _Cursor? cursor,
    required int maxPk,
  }) {
    final args = <Object?>[_ownerId, _ai.value, startDay, today];
    final buffer = StringBuffer(
      'SELECT * FROM usage_attempts WHERE owner_id=? AND ai_id=? '
      'AND $_layerFilterSql '
      'AND budget_day >= ? AND budget_day <= ? AND attempt_pk <= ?',
    );
    args.add(maxPk);
    if (capability != null) {
      buffer.write(' AND capability=?');
      args.add(capability);
    }
    if (state != null) {
      buffer.write(' AND state=?');
      args.add(state);
    }
    if (executor != null) {
      buffer.write(' AND executor=?');
      args.add(executor);
    }
    if (origin != null) {
      buffer.write(' AND origin=?');
      args.add(origin);
    }
    if (cursor != null) {
      buffer.write(
        ' AND (started_at_utc < ? OR (started_at_utc = ? AND attempt_pk < ?))',
      );
      args
        ..add(cursor.startedAtUtc)
        ..add(cursor.startedAtUtc)
        ..add(cursor.attemptPk);
    }
    buffer.write(' ORDER BY started_at_utc DESC, attempt_pk DESC LIMIT ?');
    args.add(limit + 1);
    return tx.query(buffer.toString(), args);
  }

  String _scopeDigest({
    required String? capability,
    required String? state,
    required String? executor,
    required String? origin,
    required String startDay,
    required String endDay,
  }) => sha256
      .convert(
        utf8.encode(
          jsonEncode([
            _ownerId,
            _ai.value,
            capability,
            state,
            executor,
            origin,
            startDay,
            endDay,
          ]),
        ),
      )
      .toString();

  String _encodeCursor(_Cursor cursor, String scopeDigest) {
    final body = jsonEncode({
      'v': 1,
      't': cursor.startedAtUtc,
      'p': cursor.attemptPk,
      'm': cursor.maxPk,
      's': scopeDigest,
    });
    return base64Url.encode(utf8.encode(body)).replaceAll('=', '');
  }

  ({_Cursor cursor, String digest})? _decodeCursor(String raw) {
    try {
      final padded = raw.padRight((raw.length + 3) ~/ 4 * 4, '=');
      final decoded = jsonDecode(
        utf8.decode(base64Url.decode(padded)),
      );
      if (decoded is! Map || decoded.length != 5) return null;
      if (decoded['v'] != 1) return null;
      final t = decoded['t'];
      final p = decoded['p'];
      final m = decoded['m'];
      final s = decoded['s'];
      if (t is! String ||
          t.length > 64 ||
          !t.endsWith('Z') ||
          DateTime.tryParse(t) == null) {
        return null;
      }
      if (p is! int || p < 1 || m is! int || m < 1) return null;
      if (s is! String || !RegExp(r'^[0-9a-f]{64}$').hasMatch(s)) return null;
      return (
        cursor: _Cursor(startedAtUtc: t, attemptPk: p, maxPk: m),
        digest: s,
      );
    } catch (_) {
      return null;
    }
  }

  Future<Map<String, Object?>> _itemView(
    Tx tx,
    Map<String, Object?> row,
  ) async {
    final pk = row['attempt_pk']! as int;
    final attempt = UsageAttemptRecord.fromRow(row);
    final items = await _store.itemsForAttempt(tx, pk);
    final allocations = await _store.allocationsForAttempt(tx, pk);
    final state = attempt.state;
    if (!_states.contains(state)) {
      throw const FormatException('Invalid stored attempt state');
    }
    if (attempt.reason != null && !_reasons.contains(attempt.reason)) {
      throw const FormatException('Invalid stored attempt reason');
    }
    if (!ProviderCapability.values.any((c) => c.name == attempt.capability)) {
      throw const FormatException('Invalid stored capability');
    }
    if (attempt.budgetLayer != 'agent' &&
        !_budgetLayers.contains(attempt.budgetLayer)) {
      throw const FormatException('Invalid stored budget layer');
    }
    if (attempt.origin == null || !_origins.contains(attempt.origin)) {
      throw const FormatException('Invalid stored origin');
    }
    if (!_executors.contains(attempt.executor) ||
        !_backends.contains(attempt.backend)) {
      throw const FormatException('Invalid stored executor');
    }
    for (final allocation in allocations) {
      for (final value in [
        allocation.initialBound,
        allocation.remainingHold,
        allocation.charged,
      ]) {
        if (value != null && !_decimal.hasMatch(value)) {
          throw const FormatException('Invalid stored allocation amount');
        }
      }
    }
    final currencyItems = items
        .where((item) => item.currency != null)
        .toList(growable: false);
    final String costStatus;
    if (attempt.backend != 'cloud') {
      costStatus = 'notApplicable';
    } else if (state == 'noCharge') {
      costStatus =
          currencyItems.isNotEmpty &&
              currencyItems.every((item) => item.actual == '0')
          ? 'known'
          : 'unknown';
    } else {
      costStatus =
          currencyItems.isNotEmpty &&
              currencyItems.every((item) => item.actual != null)
          ? 'known'
          : 'unknown';
    }
    final measures = <Map<String, Object?>>[];
    for (final item in items) {
      if (item.actual != null && !_decimal.hasMatch(item.actual!)) {
        throw const FormatException('Invalid stored measured amount');
      }
      measures.add({
        'metric': item.metric,
        'unit': item.unit,
        'actual': item.actual,
        'conversionVersion': item.conversionVersion,
      });
    }
    final holds = <Map<String, Object?>>[];
    for (final allocation in allocations) {
      if (!_bucketKinds.contains(allocation.bucketKind)) {
        throw const FormatException('Invalid stored bucket');
      }
      holds.add({
        'bucketKind': allocation.bucketKind,
        'scope': _scopeDisplay(
          allocation.bucketKind,
          allocation.scope,
          allocation.bucketId,
          _ai.value,
        ),
        'unit': _unitFromBucket(allocation.bucketKind, allocation.bucketId) ??
            'token',
        'currency': null,
        'initialBound': allocation.initialBound,
        'remainingHold': allocation.remainingHold,
        'charged': allocation.charged,
      });
    }
    return <String, Object?>{
      'publicId': 'att_$pk',
      'startedAtUtc': attempt.startedAtUtc,
      'budgetDay': attempt.budgetDay,
      'capability': attempt.capability,
      'budgetLayer': attempt.budgetLayer,
      'origin': attempt.origin,
      'executor': attempt.executor,
      'backend': attempt.backend,
      'state': state,
      'reason': attempt.reason,
      'measures': measures,
      'holds': holds,
      'costStatus': costStatus,
      'revision': attempt.revision,
    };
  }

  // --- Summary buckets (current budget day) ----------------------------------

  Future<List<Map<String, Object?>>> _summaryBuckets(
    Tx tx, {
    required _Config config,
    required String today,
    required DateTime now,
  }) async {
    final allocations = await tx.query(
      '''
SELECT al.* FROM usage_allocations al
JOIN usage_attempts a ON a.attempt_pk = al.attempt_pk
WHERE a.owner_id=? AND a.ai_id=? AND al.period=? AND $_attemptLayerFilterSql
ORDER BY al.attempt_pk, al.bucket_id''',
      [_ownerId, _ai.value, today],
    );
    final legacy = await _store.legacyHistoryForDay(
      tx,
      ownerId: _ownerId,
      aiId: _ai.value,
      budgetDay: today,
    );
    // Active legacy unknown/unbounded rows (all days; agent rows expire 24h).
    // New media/native attempts never fail closed this way; only legacy rows
    // carry unbounded unknown exposure.
    final legacyUnknown = await _store.legacyUnknownRows(
      tx,
      ownerId: _ownerId,
      aiId: _ai.value,
    );
    final activeLegacy = legacyUnknown
        .where(
          (row) => usageReservationBlocks(
            layer: row.layer,
            budgetDay: row.budgetDay,
            offsetMinutes: row.offsetMinutes,
            now: now,
          ),
        )
        .toList(growable: false);

    BigInt legacySettledFor({String? capability, String? layer}) {
      var total = BigInt.zero;
      for (final row in legacy) {
        if (row.sourceUsageUnknown != 0) continue;
        if (capability != null && row.capability != capability) continue;
        if (layer != null && row.layer != layer) continue;
        total += _optionalBig(row.totalTokens) ?? BigInt.zero;
      }
      return total;
    }

    bool capUnknown(String capability) =>
        activeLegacy.any((row) => row.capability == capability);

    bool layerUnknown(String layer) =>
        activeLegacy.any((row) => row.layer == layer);

    // Every active legacy unknown row exposes the shared daily token bucket
    // (and its own layer's token bucket for non-agent B layers).
    final dailyUnknown = activeLegacy.isNotEmpty;

    BigInt settledFor(String kind, String? scope) {
      var total = BigInt.zero;
      for (final row in allocations) {
        if (row['bucket_kind'] != kind) continue;
        if (scope != null && row['scope'] != scope) continue;
        total += _big(row['charged']);
      }
      return total;
    }

    BigInt heldFor(String kind, String? scope) {
      var total = BigInt.zero;
      for (final row in allocations) {
        if (row['bucket_kind'] != kind) continue;
        if (scope != null && row['scope'] != scope) continue;
        total += _big(row['remaining_hold']);
      }
      return total;
    }

    Map<String, Object?> bucket({
      required String kind,
      required String scope,
      required String unit,
      required BigInt? limit,
      required BigInt settled,
      required BigInt held,
      required bool unknown,
    }) {
      final boundState = limit == null
          ? 'notApplicable'
          : unknown
          ? 'unknown'
          : 'known';
      String? available;
      if (limit != null && boundState == 'known') {
        final left = limit - settled - held;
        available = (left < BigInt.zero ? BigInt.zero : left).toString();
      }
      return {
        'bucketKind': kind,
        'scope': scope,
        'unit': unit,
        'currency': null,
        'limit': limit?.toString(),
        'settled': settled.toString(),
        'held': held.toString(),
        'available': available,
        'boundState': boundState,
      };
    }

    final buckets = <Map<String, Object?>>[];
    buckets.add(
      bucket(
        kind: 'dailyTokens',
        scope: _ai.value,
        unit: 'token',
        limit: config.daily,
        settled:
            settledFor('dailyTokens', null) +
            legacySettledFor(),
        held: heldFor('dailyTokens', null),
        unknown: dailyUnknown,
      ),
    );
    for (final layer in BudgetLayer.values) {
      buckets.add(
        bucket(
          kind: 'layerTokens',
          scope: layer.name,
          unit: 'token',
          limit: config.layers[layer],
          settled:
              settledFor('layerTokens', layer.name) +
              legacySettledFor(layer: layer.name),
          held: heldFor('layerTokens', layer.name),
          unknown: layerUnknown(layer.name),
        ),
      );
    }
    for (final capability in ProviderCapability.values) {
      buckets.add(
        bucket(
          kind: 'capabilityTokens',
          scope: capability.name,
          unit: 'token',
          limit: config.capabilities[capability],
          settled:
              settledFor('capabilityTokens', capability.name) +
              legacySettledFor(capability: capability.name),
          held: heldFor('capabilityTokens', capability.name),
          unknown: capUnknown(capability.name),
        ),
      );
    }
    // Native-unit buckets: no limit this round, occupancy only. Group by
    // capability + metric + unit (the bucket id carries all three).
    final native = <String, Map<String, Object?>>{};
    for (final row in allocations) {
      if (row['bucket_kind'] != 'capabilityUnit') continue;
      final bucketId = row['bucket_id']! as String;
      final parts = bucketId.split('|');
      if (parts.length < 6) {
        throw const FormatException('Invalid stored unit bucket');
      }
      final key = '${parts[1]}|${parts[2]}|${parts[3]}';
      final current =
          native[key] ??
          <String, Object?>{
            'capability': parts[1],
            'metric': parts[2],
            'unit': parts[3],
            'settled': BigInt.zero,
            'held': BigInt.zero,
          };
      current['settled'] = (current['settled']! as BigInt) + _big(row['charged']);
      current['held'] =
          (current['held']! as BigInt) + _big(row['remaining_hold']);
      native[key] = current;
    }
    final nativeKeys = native.keys.toList()..sort();
    for (final key in nativeKeys) {
      final entry = native[key]!;
      buckets.add(
        bucket(
          kind: 'capabilityUnit',
          scope: '${entry['capability']}:${entry['metric']}',
          unit: entry['unit']! as String,
          limit: null,
          settled: entry['settled']! as BigInt,
          held: entry['held']! as BigInt,
          unknown: false,
        ),
      );
    }
    return buckets;
  }

  // --- Outstanding -----------------------------------------------------------

  Future<Map<String, Object?>> _outstanding(
    Tx tx, {
    required String startDay,
    required String? capability,
    required String? executor,
    required String? origin,
  }) async {
    final args = <Object?>[_ownerId, _ai.value];
    final buffer = StringBuffer(
      "SELECT * FROM usage_attempts WHERE owner_id=? AND ai_id=? "
      "AND $_layerFilterSql AND state='pendingReview'",
    );
    if (capability != null) {
      buffer.write(' AND capability=?');
      args.add(capability);
    }
    if (executor != null) {
      buffer.write(' AND executor=?');
      args.add(executor);
    }
    if (origin != null) {
      buffer.write(' AND origin=?');
      args.add(origin);
    }
    buffer.write(' ORDER BY started_at_utc ASC, attempt_pk ASC');
    final pending = await tx.query(buffer.toString(), args);
    String? oldestStartedAtUtc;
    final capabilities = <String>{};
    final affected = <String, Map<String, String>>{};
    var outsideWindow = false;
    for (final row in pending) {
      final attempt = UsageAttemptRecord.fromRow(row);
      oldestStartedAtUtc ??= attempt.startedAtUtc;
      capabilities.add(attempt.capability);
      if (attempt.budgetDay.compareTo(startDay) < 0) outsideWindow = true;
      final allocations = await _store.allocationsForAttempt(
        tx,
        attempt.attemptPk!,
      );
      for (final allocation in allocations) {
        final nonZeroHold =
            allocation.remainingHold != null &&
            allocation.remainingHold != '0';
        // A pending hold is affected when it still holds a numeric amount, is
        // over-bound, or is an unbounded native-unit hold (no limit this
        // round, so the remainder is unknown rather than zero).
        if (allocation.state != 'exceeded' &&
            !nonZeroHold &&
            allocation.initialBound != null) {
          continue;
        }
        final scope = _scopeDisplay(
          allocation.bucketKind,
          allocation.scope,
          allocation.bucketId,
          _ai.value,
        );
        affected['${allocation.bucketKind}|$scope'] = {
          'bucketKind': allocation.bucketKind,
          'scope': scope,
        };
      }
    }
    final affectedKeys = affected.keys.toList()..sort();
    return {
      'pendingCount': pending.length,
      'oldestStartedAtUtc': pending.isEmpty ? null : oldestStartedAtUtc,
      'affectedCapabilities': capabilities.toList()..sort(),
      'affectedBuckets': [for (final key in affectedKeys) affected[key]!],
      'outsideWindow': pending.isEmpty ? false : outsideWindow,
    };
  }
}
