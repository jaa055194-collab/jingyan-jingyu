import 'dart:async';
import 'dart:convert';
import 'dart:math';

import 'package:crypto/crypto.dart' show sha256;
import 'package:jingyu_core/jingyu_core.dart';

import '../audit/audit_log.dart';
import '../storage/cipher.dart';
import '../storage/database.dart';
import '../storage/message_append_port.dart';
import 'push_gateway.dart';

export '../storage/message_append_port.dart'
    show MessageAckFollowUps, PushDeliverySink, PushDispatchEvent;

/// Visibility lookup wired from the composition root: returns the account's
/// first visible seq for a conversation, or null when the account may not read
/// it. Mirrors `CombinedMembership.firstVisibleSeqInTransaction`.
typedef PushVisibilityCheck =
    Future<int?> Function(Tx tx, String accountId, String conversationId);

/// Read-only view of one push device binding. Never contains the vendor token
/// or its sealed/digested form.
class PushBindingView {
  const PushBindingView({
    required this.accountId,
    required this.deviceId,
    required this.provider,
    required this.platform,
    required this.appVersion,
    required this.generation,
    required this.state,
    required this.registeredAt,
    required this.updatedAt,
    this.invalidatedAt,
    this.invalidReason,
  });

  final String accountId;
  final String deviceId;
  final String provider;
  final String platform;
  final String appVersion;
  final int generation;
  final String state;
  final int? registeredAt;
  final int? updatedAt;
  final int? invalidatedAt;
  final String? invalidReason;

  static String? _iso(int? ms) => ms == null
      ? null
      : DateTime.fromMillisecondsSinceEpoch(ms, isUtc: true).toIso8601String();

  Map<String, Object?> toJson() => {
    'accountId': accountId,
    'deviceId': deviceId,
    'provider': provider,
    'platform': platform,
    'appVersion': appVersion,
    'generation': generation,
    'state': state,
    'registeredAt': _iso(registeredAt),
    'updatedAt': _iso(updatedAt),
    'invalidatedAt': _iso(invalidatedAt),
    if (invalidReason != null) 'invalidReason': invalidReason,
  };
}

enum PushReceiptStatus {
  recorded('recorded'),
  duplicate('duplicate'),
  rejected('rejected');

  const PushReceiptStatus(this.wire);

  final String wire;
}

/// Outcome of one receipt item in a batch. `rejected` items never reveal
/// whether an unknown/foreign delivery exists.
class PushReceiptApplyResult {
  const PushReceiptApplyResult({
    required this.index,
    required this.status,
    required this.kind,
    this.deliveryId,
    this.state,
  });

  final int index;
  final PushReceiptStatus status;
  final PushReceiptKind kind;
  final String? deliveryId;
  final String? state;

  Map<String, Object?> toJson() => {
    'index': index,
    'status': status.wire,
    'kind': kind.wire,
    if (deliveryId != null) 'deliveryId': deliveryId,
    if (state != null) 'state': state,
  };
}

/// R3/N2 host push service: device bindings, per-device delivery timeline,
/// gateway execution with bounded retry, receipt intake, read-ACK coverage and
/// authorised timeline queries.
///
/// Single writer for push bindings/deliveries/receipts. M1's accepted-message
/// dispatcher calls [onMessageDispatch] as an independent destination; a
/// separate executor pass ([executeDue]) claims due deliveries and performs
/// gateway I/O outside any database transaction. Receipts may arrive before the
/// dispatch job runs (event stream / sync diff): they create or update the
/// delivery row and the executor then skips an already-received delivery.
class PushService implements PushDeliverySink, MessageAckFollowUps<Tx> {
  PushService({
    required Database database,
    required ColumnCipher cipher,
    required Clock clock,
    required PushGatewayRegistry gateways,
    PushVisibilityCheck? visibility,
    AuditLog? audit,
    String Function()? newId,
    Duration leaseDuration = const Duration(seconds: 30),
  }) : _db = database,
       _cipher = cipher,
       _clock = clock,
       _gateways = gateways,
       _visibility = visibility,
       _audit = audit,
       _newId = newId ?? _randomDeliveryId,
       _leaseDuration = leaseDuration;

  final Database _db;
  final ColumnCipher _cipher;
  final Clock _clock;
  final PushGatewayRegistry _gateways;
  final PushVisibilityCheck? _visibility;
  final AuditLog? _audit;
  final String Function() _newId;
  final Duration _leaseDuration;

  Completer<void>? _wake;
  Timer? _timer;
  bool _executing = false;
  bool _started = false;

  static final Random _random = Random.secure();

  static String _randomDeliveryId() {
    final bytes = List<int>.generate(12, (_) => _random.nextInt(256));
    final hex = bytes.map((b) => b.toRadixString(16).padLeft(2, '0')).join();
    return 'pd_$hex';
  }

  static String _tokenDigest(PushProviderKind provider, String token) =>
      sha256.convert(utf8.encode('${provider.wire}\n$token')).toString();

  int _nowMs() => _clock.now().toUtc().millisecondsSinceEpoch;

  // -------------------------------------------------------------------------
  // Lifecycle (executor)
  // -------------------------------------------------------------------------

  /// Starts the periodic gateway executor. The default host calls this from
  /// its module; tests can call [executeDue] deterministically instead.
  void start({Duration interval = const Duration(milliseconds: 500)}) {
    if (_started) return;
    _started = true;
    _timer = Timer.periodic(interval, (_) {
      unawaited(executeDue());
    });
  }

  Future<void> stop() async {
    _started = false;
    _timer?.cancel();
    _timer = null;
    final wake = _wake;
    _wake = null;
    if (wake != null && !wake.isCompleted) wake.complete();
  }

  void _signal() {
    final wake = _wake;
    if (wake != null && !wake.isCompleted) wake.complete();
  }

  // -------------------------------------------------------------------------
  // Device binding registration
  // -------------------------------------------------------------------------

  /// `PUT /push/devices/current`: registers or rotates the current device's
  /// vendor binding. Same provider + same token is idempotent and keeps the
  /// generation; a new token/provider increments [PushBindingView.generation]
  /// and cancels still-pending deliveries of the old generation.
  Future<Result<PushBindingView>> registerDevice(
    String accountId,
    String deviceId,
    PushDeviceRegistration input,
  ) async {
    final digest = _tokenDigest(input.provider, input.token);
    final sealed = _cipher.encrypt(
      input.token,
      aad: 'push:token:$accountId:$deviceId',
    );
    final nowMs = _nowMs();
    try {
      final view = await _db.transaction((tx) async {
        final deviceRows = await tx.query(
          'SELECT d.id FROM device d JOIN account a ON a.id=d.account_id '
          'WHERE d.id=? AND d.account_id=? AND a.disabled=0',
          [deviceId, accountId],
        );
        if (deviceRows.isEmpty) return null;
        final existing = await _bindingRow(tx, accountId, deviceId);
        if (existing == null) {
          await tx.execute(
            'INSERT INTO push_device_bindings(account_id,device_id,provider,'
            'token_sealed,token_digest,platform,app_version,generation,state,'
            'created_at,updated_at) VALUES(?,?,?,?,?,?,?,1,\'active\',?,?)',
            [
              accountId,
              deviceId,
              input.provider.wire,
              sealed,
              digest,
              input.platform,
              input.appVersion,
              nowMs,
              nowMs,
            ],
          );
        } else {
          final sameActive =
              existing['state'] == 'active' &&
              existing['provider'] == input.provider.wire &&
              existing['token_digest'] == digest;
          if (sameActive) {
            await tx.execute(
              'UPDATE push_device_bindings SET platform=?,app_version=?,'
              'updated_at=? WHERE account_id=? AND device_id=?',
              [input.platform, input.appVersion, nowMs, accountId, deviceId],
            );
          } else {
            final oldGeneration = existing['generation'] as int;
            await _cancelPendingForBinding(
              tx,
              accountId,
              deviceId,
              oldGeneration,
              nowMs,
              'binding_rotated',
            );
            await tx.execute(
              'UPDATE push_device_bindings SET provider=?,token_sealed=?,'
              'token_digest=?,platform=?,app_version=?,generation=?,'
              'state=\'active\',invalid_reason=NULL,invalidated_at=NULL,'
              'updated_at=? WHERE account_id=? AND device_id=?',
              [
                input.provider.wire,
                sealed,
                digest,
                input.platform,
                input.appVersion,
                oldGeneration + 1,
                nowMs,
                accountId,
                deviceId,
              ],
            );
          }
        }
        // A vendor token belongs to one app installation at a time. Registering
        // it under this account/device means any other active binding still
        // holding the same token is stale — e.g. an offline logout that could
        // not call DELETE before the next account signed in on the same phone,
        // or a token refresh that moved to a new device row. Invalidate those
        // generations and cancel their pending rows; the new binding is never
        // affected by them.
        final reassigned = await tx.query(
          'SELECT account_id,device_id,generation FROM push_device_bindings '
          'WHERE provider=? AND token_digest=? AND state=\'active\' '
          'AND NOT (account_id=? AND device_id=?)',
          [input.provider.wire, digest, accountId, deviceId],
        );
        for (final row in reassigned) {
          await _invalidateBindingRow(
            tx,
            row['account_id'] as String,
            row['device_id'] as String,
            row['generation'] as int,
            'token_reassigned',
            nowMs,
          );
        }
        return _bindingViewFromRow(
          (await _bindingRow(tx, accountId, deviceId))!,
        );
      });
      if (view == null) return err(FailureCode.notFound, 'device not found');
      await _recordAudit(
        'push.device.register',
        accountId,
        'device',
        deviceId,
        {'provider': view.provider, 'generation': view.generation},
      );
      return Ok(view);
    } catch (_) {
      return err(FailureCode.internal, 'push device registration failed');
    }
  }

  /// `DELETE /push/devices/current`: unregisters the current device binding,
  /// invalidates its generation and cancels still-pending deliveries. Idempotent.
  Future<Result<PushBindingView?>> unregisterDevice(
    String accountId,
    String deviceId,
  ) async {
    final nowMs = _nowMs();
    try {
      final view = await _db.transaction((tx) async {
        final existing = await _bindingRow(tx, accountId, deviceId);
        if (existing == null) return null;
        if (existing['state'] == 'active') {
          final generation = existing['generation'] as int;
          await _cancelPendingForBinding(
            tx,
            accountId,
            deviceId,
            generation,
            nowMs,
            'unregistered',
          );
          await tx.execute(
            'UPDATE push_device_bindings SET state=\'unregistered\','
            'invalid_reason=\'unregistered\',invalidated_at=?,updated_at=? '
            'WHERE account_id=? AND device_id=? AND generation=?',
            [nowMs, nowMs, accountId, deviceId, generation],
          );
        }
        return _bindingViewFromRow(
          (await _bindingRow(tx, accountId, deviceId))!,
        );
      });
      if (view != null) {
        await _recordAudit(
          'push.device.unregister',
          accountId,
          'device',
          deviceId,
          {'provider': view.provider, 'generation': view.generation},
        );
      }
      return Ok(view);
    } catch (_) {
      return err(FailureCode.internal, 'push device unregister failed');
    }
  }

  /// Invalidates the active binding that still owns [token] (vendor feedback
  /// callback). A token rotated away from the binding matches no active row, so
  /// a late invalidation callback for the old token affects the new binding by
  /// zero rows. Returns the number of invalidated bindings.
  Future<int> invalidateBindingByToken({
    required PushProviderKind provider,
    required String token,
    String reason = 'invalid_token',
  }) async {
    final digest = _tokenDigest(provider, token);
    final nowMs = _nowMs();
    final invalidated = await _db.transaction((tx) async {
      final rows = await tx.query(
        'SELECT account_id,device_id,generation FROM push_device_bindings '
        'WHERE provider=? AND token_digest=? AND state=\'active\'',
        [provider.wire, digest],
      );
      for (final row in rows) {
        await _invalidateBindingRow(
          tx,
          row['account_id'] as String,
          row['device_id'] as String,
          row['generation'] as int,
          reason,
          nowMs,
        );
      }
      return rows.length;
    });
    if (invalidated > 0) {
      await _recordAudit(
        'push.binding.invalidated',
        'system',
        'provider',
        provider.wire,
        {'count': invalidated, 'reason': reason},
      );
    }
    return invalidated;
  }

  /// Current binding view for a device (token never included); null if none.
  Future<PushBindingView?> currentBinding(String accountId, String deviceId) async {
    final rows = await _db.query(
      'SELECT * FROM push_device_bindings WHERE account_id=? AND device_id=?',
      [accountId, deviceId],
    );
    return rows.isEmpty ? null : _bindingViewFromRow(rows.single);
  }

  // -------------------------------------------------------------------------
  // M1 push destination: create / supersede / recall delivery rows
  // -------------------------------------------------------------------------

  @override
  Future<void> onMessageDispatch(PushDispatchEvent event) async {
    // Flash messages never enter any notification/push surface (C-2).
    if (event.kindWire == 'flash') return;
    if (event.recalled && event.operation == MessageOperation.append) return;
    final nowMs = _nowMs();
    switch (event.operation) {
      case MessageOperation.append:
        await _onAppend(event, nowMs);
      case MessageOperation.edit:
        if (event.recalled) {
          await _onRecallOrDelete(event, nowMs);
        } else {
          await _onEdit(event, nowMs);
        }
      case MessageOperation.recall:
      case MessageOperation.delete:
        await _onRecallOrDelete(event, nowMs);
    }
    _signal();
  }

  Future<void> _onAppend(PushDispatchEvent event, int nowMs) async {
    final senderId = event.senderId;
    final seq = event.seq;
    if (senderId == null || seq == null) return;
    if (event.recalled) return;
    final channel = PushChannelWire.forMessageSource(
      event.source,
      origin: event.origin,
    );
    await _db.transaction((tx) async {
      final recipients = await _recipientAccounts(
        tx,
        conversationId: event.conversationId,
        senderId: senderId,
        seq: seq,
      );
      for (final accountId in recipients) {
        if (await _readThroughInTx(
              tx,
              accountId: accountId,
              conversationId: event.conversationId,
            ) >=
            seq) {
          continue;
        }
        final bindings = await _activeBindings(tx, accountId);
        for (final binding in bindings) {
          final deviceId = binding['device_id'] as String;
          final generation = binding['generation'] as int;
          final intentKey = pushMessageIntentKey(
            accountId,
            event.conversationId,
            seq,
          );
          // A sync-path receipt may already have created a generation-0 row for
          // this message; never push a message the device already received.
          if (await _hasObservedDelivery(
            tx,
            accountId: accountId,
            deviceId: deviceId,
            intentKey: intentKey,
            revision: event.revision,
          )) {
            continue;
          }
          await _insertDelivery(
            tx,
            accountId: accountId,
            deviceId: deviceId,
            bindingGeneration: generation,
            provider: binding['provider'] as String,
            intentKey: intentKey,
            revision: event.revision,
            operation: MessageOperation.append,
            channel: channel,
            conversationId: event.conversationId,
            messageId: event.messageId,
            seq: seq,
            source: event.source ?? '',
            nowMs: nowMs,
          );
        }
      }
    });
  }

  Future<void> _onEdit(PushDispatchEvent event, int nowMs) async {
    final senderId = event.senderId;
    final seq = event.seq;
    if (senderId == null || seq == null) return;
    final channel = PushChannelWire.forMessageSource(
      event.source,
      origin: event.origin,
    );
    await _db.transaction((tx) async {
      final recipients = await _recipientAccounts(
        tx,
        conversationId: event.conversationId,
        senderId: senderId,
        seq: seq,
      );
      for (final accountId in recipients) {
        if (await _readThroughInTx(
              tx,
              accountId: accountId,
              conversationId: event.conversationId,
            ) >=
            seq) {
          continue;
        }
        final bindings = await _activeBindings(tx, accountId);
        for (final binding in bindings) {
          final deviceId = binding['device_id'] as String;
          final generation = binding['generation'] as int;
          final intentKey = pushMessageIntentKey(
            accountId,
            event.conversationId,
            seq,
          );
          // Older revisions that were never accepted are superseded by the new
          // revision; delivered rows keep their facts and the new revision's
          // wake hint lets the device merge silently through N1.
          await tx.execute(
            'UPDATE notification_deliveries SET state=\'superseded\','
            'updated_at=? WHERE account_id=? AND device_id=? '
            'AND binding_generation=? AND intent_key=? AND revision<? '
            'AND state IN (\'pending\',\'retry\')',
            [nowMs, accountId, deviceId, generation, intentKey, event.revision],
          );
          if (await _hasObservedDelivery(
            tx,
            accountId: accountId,
            deviceId: deviceId,
            intentKey: intentKey,
            revision: event.revision,
          )) {
            continue;
          }
          await _insertDelivery(
            tx,
            accountId: accountId,
            deviceId: deviceId,
            bindingGeneration: generation,
            provider: binding['provider'] as String,
            intentKey: intentKey,
            revision: event.revision,
            operation: MessageOperation.edit,
            channel: channel,
            conversationId: event.conversationId,
            messageId: event.messageId,
            seq: seq,
            source: event.source ?? '',
            nowMs: nowMs,
          );
        }
      }
    });
  }

  /// Recall or hard delete: cancel undelivered rows for the message. For each
  /// (account, device, intentKey) that had at least one exposed delivery, an
  /// active binding receives a wake hint so the device syncs the revision and
  /// cancels its local row; a device that never saw the message gets nothing.
  Future<void> _onRecallOrDelete(PushDispatchEvent event, int nowMs) async {
    await _db.transaction((tx) async {
      final prior = await tx.query(
        'SELECT * FROM notification_deliveries '
        'WHERE conversation_id=? AND message_id=?',
        [event.conversationId, event.messageId],
      );
      if (prior.isEmpty) return;
      // Cancel every still-pending row for this message (any revision).
      await tx.execute(
        'UPDATE notification_deliveries SET state=\'cancelled\','
        'cancelled_at=COALESCE(cancelled_at,?),updated_at=?,'
        'last_error=COALESCE(last_error,?) '
        'WHERE conversation_id=? AND message_id=? '
        'AND state IN (\'pending\',\'retry\')',
        [
          nowMs,
          nowMs,
          event.operation == MessageOperation.delete ? 'deleted' : 'recalled',
          event.conversationId,
          event.messageId,
        ],
      );
      // Which receivers may already hold a row? Group by account+device+intent.
      final exposed = <String, Map<String, Object?>>{};
      for (final row in prior) {
        final exposedBefore =
            row['accepted_at'] != null ||
            row['hint_received_at'] != null ||
            row['received_at'] != null ||
            row['displayed_at'] != null ||
            row['read_at'] != null;
        if (!exposedBefore) continue;
        final key =
            '${row['account_id']}\u0000${row['device_id']}\u0000${row['intent_key']}';
        exposed[key] = row;
      }
      for (final row in exposed.values) {
        final accountId = row['account_id'] as String;
        final deviceId = row['device_id'] as String;
        final intentKey = row['intent_key'] as String;
        final binding = await _bindingRow(tx, accountId, deviceId);
        if (binding == null || binding['state'] != 'active') continue;
        final generation = binding['generation'] as int;
        final existing = await tx.query(
          'SELECT delivery_id FROM notification_deliveries WHERE account_id=? '
          'AND device_id=? AND binding_generation=? AND intent_key=? '
          'AND revision=?',
          [accountId, deviceId, generation, intentKey, event.revision],
        );
        if (existing.isNotEmpty) continue;
        await _insertDelivery(
          tx,
          accountId: accountId,
          deviceId: deviceId,
          bindingGeneration: generation,
          provider: binding['provider'] as String,
          intentKey: intentKey,
          revision: event.revision,
          operation: event.operation,
          channel: row['channel'] as String? ?? PushChannelWire.normal,
          conversationId: event.conversationId,
          messageId: event.messageId,
          seq: row['seq'] as int? ?? 0,
          source: row['source'] as String? ?? '',
          nowMs: nowMs,
        );
      }
    });
  }

  // -------------------------------------------------------------------------
  // Gateway executor
  // -------------------------------------------------------------------------

  /// Claims and executes up to [limit] due deliveries. Gateway I/O runs outside
  /// any database transaction (and outside M1's dispatch worker).
  Future<int> executeDue({int limit = 20}) async {
    if (_executing) return 0;
    _executing = true;
    var processed = 0;
    try {
      while (processed < limit) {
        final claimed = await _claimNext();
        if (claimed == null) break;
        processed++;
        try {
          await _executeClaimed(claimed);
        } catch (_) {
          await _releaseLease(claimed['delivery_id'] as String);
        }
      }
    } finally {
      _executing = false;
    }
    return processed;
  }

  Future<Map<String, Object?>?> _claimNext() async {
    final nowMs = _nowMs();
    try {
      return await _db.transaction((tx) async {
        final rows = await tx.query(
          'SELECT * FROM notification_deliveries '
          'WHERE state IN (\'pending\',\'retry\') '
          'AND (next_attempt_at IS NULL OR next_attempt_at<=?) '
          'AND (lease_until IS NULL OR lease_until<=?) '
          'ORDER BY created_at, rowid LIMIT 1',
          [nowMs, nowMs],
        );
        if (rows.isEmpty) return null;
        final row = rows.single;
        final deliveryId = row['delivery_id'] as String;
        final leaseUntil = nowMs + _leaseDuration.inMilliseconds;
        final changed = await tx.execute(
          'UPDATE notification_deliveries SET lease_until=?,'
          'attempts=attempts+1,updated_at=? WHERE delivery_id=? '
          'AND state IN (\'pending\',\'retry\') '
          'AND (lease_until IS NULL OR lease_until<=?)',
          [leaseUntil, nowMs, deliveryId, nowMs],
        );
        if (changed != 1) return null;
        return {...row, 'attempts': (row['attempts'] as int) + 1};
      });
    } catch (_) {
      return null;
    }
  }

  Future<void> _executeClaimed(Map<String, Object?> delivery) async {
    final deliveryId = delivery['delivery_id'] as String;
    final accountId = delivery['account_id'] as String;
    final deviceId = delivery['device_id'] as String;
    final generation = delivery['binding_generation'] as int;
    final nowMs = _nowMs();

    var binding = await _bindingRowOutsideTx(accountId, deviceId);
    if (binding != null &&
        binding['state'] == 'active' &&
        binding['generation'] == generation) {
      // A revoked/evicted device may keep a binding row when the reduced
      // schema has no FK cascade; revalidate the device/account before sending.
      final device = await _db.query(
        'SELECT 1 FROM device d JOIN account a ON a.id=d.account_id '
        'WHERE d.id=? AND d.account_id=? AND a.disabled=0',
        [deviceId, accountId],
      );
      if (device.isEmpty) {
        await _db.transaction((tx) async {
          await _invalidateBindingRow(
            tx,
            accountId,
            deviceId,
            generation,
            'device_removed',
            nowMs,
          );
        });
        binding = await _bindingRowOutsideTx(accountId, deviceId);
      }
    }
    if (binding == null ||
        binding['state'] != 'active' ||
        binding['generation'] != generation) {
      await _finishGatewayWithoutSend(
        deliveryId,
        accountId: accountId,
        deviceId: deviceId,
        generation: generation,
        nowMs: nowMs,
        terminal: PushDeliveryState.cancelled,
        error: 'binding_inactive',
      );
      return;
    }
    final provider = PushProviderKind.tryParse(binding['provider']);
    if (provider == null) {
      await _finishGatewayWithoutSend(
        deliveryId,
        accountId: accountId,
        deviceId: deviceId,
        generation: generation,
        nowMs: nowMs,
        terminal: PushDeliveryState.failed,
        error: 'invalid_provider',
      );
      return;
    }
    final opened = _cipher.decrypt(
      binding['token_sealed'] as String,
      aad: 'push:token:$accountId:$deviceId',
    );
    if (opened.isErr) {
      await _finishGatewayWithoutSend(
        deliveryId,
        accountId: accountId,
        deviceId: deviceId,
        generation: generation,
        nowMs: nowMs,
        terminal: PushDeliveryState.failed,
        error: 'token_unreadable',
      );
      return;
    }
    final gateway = _gateways.resolve(provider);
    final PushGatewayResult result;
    try {
      result = await gateway.send(
        PushGatewayRequest(
          deliveryId: deliveryId,
          provider: provider,
          token: opened.value,
        ),
      );
    } catch (_) {
      // A transport exception after dispatch may mean the vendor accepted the
      // request; keep the result unknown instead of blind-retrying.
      await _applyGatewayFailure(
        deliveryId,
        accountId: accountId,
        deviceId: deviceId,
        generation: generation,
        attempts: delivery['attempts'] as int,
        failure: PushGatewayFailure.unknown,
      );
      return;
    }
    if (result.accepted) {
      await _applyGatewayAccepted(deliveryId, nowMs);
    } else {
      await _applyGatewayFailure(
        deliveryId,
        accountId: accountId,
        deviceId: deviceId,
        generation: generation,
        attempts: delivery['attempts'] as int,
        failure: result.failure ?? PushGatewayFailure.unknown,
        retryAfter: result.retryAfter,
      );
    }
  }

  Future<void> _applyGatewayAccepted(String deliveryId, int nowMs) async {
    await _db.transaction((tx) async {
      final rows = await tx.query(
        'SELECT * FROM notification_deliveries WHERE delivery_id=?',
        [deliveryId],
      );
      if (rows.isEmpty) return;
      final row = rows.single;
      final current = PushDeliveryState.parse(row['state']);
      final acceptedAt = (row['accepted_at'] as int?) ?? nowMs;
      final facts = pushStateFromFacts(
        acceptedAt: acceptedAt,
        receivedAt: row['received_at'] as int?,
        displayedAt: row['displayed_at'] as int?,
        readAt: row['read_at'] as int?,
      );
      final keepTerminal =
          current == PushDeliveryState.cancelled ||
          current == PushDeliveryState.superseded;
      final next = keepTerminal ? current : facts;
      await tx.execute(
        'UPDATE notification_deliveries SET accepted_at=?,state=?,'
        'last_error=NULL,next_attempt_at=NULL,lease_until=NULL,updated_at=? '
        'WHERE delivery_id=?',
        [acceptedAt, next.wire, nowMs, deliveryId],
      );
    });
  }

  Future<void> _applyGatewayFailure(
    String deliveryId, {
    required String accountId,
    required String deviceId,
    required int generation,
    required int attempts,
    required PushGatewayFailure failure,
    Duration? retryAfter,
  }) async {
    final nowMs = _nowMs();
    final decision = decidePushRetry(
      failure: failure,
      failedAttempts: attempts,
      retryAfter: retryAfter,
    );
    await _db.transaction((tx) async {
      final rows = await tx.query(
        'SELECT * FROM notification_deliveries WHERE delivery_id=?',
        [deliveryId],
      );
      if (rows.isEmpty) {
        if (decision.invalidateBinding) {
          await _invalidateBindingRow(
            tx,
            accountId,
            deviceId,
            generation,
            failure.wire,
            nowMs,
          );
        }
        return;
      }
      final current = PushDeliveryState.parse(rows.single['state']);
      final keepFacts =
          current == PushDeliveryState.accepted ||
          current == PushDeliveryState.received ||
          current == PushDeliveryState.displayed ||
          current == PushDeliveryState.read ||
          current == PushDeliveryState.cancelled ||
          current == PushDeliveryState.superseded;
      if (decision.invalidateBinding) {
        // The triggering delivery is a permanent token failure. Update it
        // FIRST, then invalidate only the binding generation it was sent to
        // (a rotated binding with a newer generation is untouched); the
        // invalidation cancels the remaining pending rows of that generation.
        await tx.execute(
          'UPDATE notification_deliveries SET state=?,last_error=?,'
          'next_attempt_at=NULL,lease_until=NULL,updated_at=? '
          'WHERE delivery_id=?',
          [
            keepFacts ? current.wire : PushDeliveryState.failed.wire,
            failure.wire,
            nowMs,
            deliveryId,
          ],
        );
        await _invalidateBindingRow(
          tx,
          accountId,
          deviceId,
          generation,
          failure.wire,
          nowMs,
        );
        return;
      }
      if (keepFacts) {
        await tx.execute(
          'UPDATE notification_deliveries SET last_error=?,lease_until=NULL,'
          'updated_at=? WHERE delivery_id=?',
          [failure.wire, nowMs, deliveryId],
        );
        return;
      }
      if (decision.unavailable) {
        await tx.execute(
          'UPDATE notification_deliveries SET state=\'unavailable\','
          'last_error=\'channel_unavailable\',next_attempt_at=NULL,'
          'lease_until=NULL,updated_at=? WHERE delivery_id=?',
          [nowMs, deliveryId],
        );
        return;
      }
      if (decision.retry) {
        final nextAt = nowMs + (decision.delay ?? pushBaseRetryDelay).inMilliseconds;
        await tx.execute(
          'UPDATE notification_deliveries SET state=\'retry\',last_error=?,'
          'next_attempt_at=?,lease_until=NULL,updated_at=? '
          'WHERE delivery_id=?',
          [failure.wire, nextAt, nowMs, deliveryId],
        );
        return;
      }
      final terminal = failure == PushGatewayFailure.unknown
          ? PushDeliveryState.unknown
          : PushDeliveryState.failed;
      await tx.execute(
        'UPDATE notification_deliveries SET state=?,last_error=?,'
        'next_attempt_at=NULL,lease_until=NULL,updated_at=? '
        'WHERE delivery_id=?',
        [terminal.wire, failure.wire, nowMs, deliveryId],
      );
    });
  }

  Future<void> _finishGatewayWithoutSend(
    String deliveryId, {
    required String accountId,
    required String deviceId,
    required int generation,
    required int nowMs,
    required PushDeliveryState terminal,
    required String error,
  }) async {
    await _db.transaction((tx) async {
      if (terminal == PushDeliveryState.cancelled) {
        await _cancelPendingForBinding(
          tx,
          accountId,
          deviceId,
          generation,
          nowMs,
          error,
        );
      }
      await tx.execute(
        'UPDATE notification_deliveries SET state=?,last_error=?,'
        'next_attempt_at=NULL,lease_until=NULL,updated_at=? '
        'WHERE delivery_id=? AND state IN (\'pending\',\'retry\')',
        [terminal.wire, error, nowMs, deliveryId],
      );
    });
  }

  Future<void> _releaseLease(String deliveryId) async {
    try {
      await _db.execute(
        'UPDATE notification_deliveries SET lease_until=NULL WHERE delivery_id=?',
        [deliveryId],
      );
    } catch (_) {
      // The next claim reclaims after the stale lease expires.
    }
  }

  // -------------------------------------------------------------------------
  // Receipts
  // -------------------------------------------------------------------------

  /// `POST /push/receipts`: applies a bounded batch of device facts. Every item
  /// is validated against the authenticated account/device; invalid or foreign
  /// references are `rejected` without affecting the other items and without
  /// revealing whether a delivery exists. Duplicate uploads are `duplicate` and
  /// never overwrite the first recorded fact.
  Future<Result<List<PushReceiptApplyResult>>> applyReceipts({
    required String accountId,
    required String deviceId,
    required List<PushReceiptFact> facts,
  }) async {
    if (facts.isEmpty || facts.length > pushMaxReceiptBatch) {
      return err(FailureCode.invalidArgument, 'receipts must be 1-50 items');
    }
    final now = _clock.now().toUtc();
    final nowMs = now.millisecondsSinceEpoch;
    try {
      final results = await _db.transaction((tx) async {
        final out = <PushReceiptApplyResult>[];
        for (var i = 0; i < facts.length; i++) {
          final result = await _applyReceiptInTx(
            tx,
            accountId: accountId,
            deviceId: deviceId,
            index: i,
            fact: facts[i],
            now: now,
            nowMs: nowMs,
          );
          out.add(result);
        }
        return out;
      });
      for (final item in results) {
        if (item.status == PushReceiptStatus.recorded) {
          await _recordAudit(
            'push.receipt.${item.kind.wire}',
            accountId,
            'delivery',
            item.deliveryId ?? '',
            {'state': item.state ?? ''},
          );
        }
      }
      return Ok(results);
    } catch (_) {
      return err(FailureCode.internal, 'push receipts failed');
    }
  }

  Future<PushReceiptApplyResult> _applyReceiptInTx(
    Tx tx, {
    required String accountId,
    required String deviceId,
    required int index,
    required PushReceiptFact fact,
    required DateTime now,
    required int nowMs,
  }) async {
    PushReceiptApplyResult reject() => PushReceiptApplyResult(
      index: index,
      status: PushReceiptStatus.rejected,
      kind: fact.kind,
    );

    final binding = await _bindingRow(tx, accountId, deviceId);
    final bindingActive = binding != null && binding['state'] == 'active';
    final int bindingGeneration = bindingActive
        ? binding['generation'] as int
        : 0;
    final String bindingProvider = bindingActive
        ? binding['provider'] as String
        : 'none';

    String? deliveryId;
    if (fact.hasDeliveryRef) {
      final rows = await tx.query(
        'SELECT * FROM notification_deliveries WHERE delivery_id=?',
        [fact.deliveryId],
      );
      if (rows.isEmpty) return reject();
      final row = rows.single;
      if (row['account_id'] != accountId ||
          row['device_id'] != deviceId ||
          row['binding_generation'] != bindingGeneration) {
        return reject();
      }
      deliveryId = row['delivery_id'] as String;
    } else {
      final conversationId = fact.conversationId!;
      final seq = fact.seq!;
      final messageId = fact.messageId!;
      final revision = fact.revision!;
      if (fact.intentKey !=
          pushMessageIntentKey(accountId, conversationId, seq)) {
        return reject();
      }
      if (!await _mayReadInTx(tx, accountId, conversationId, seq)) {
        return reject();
      }
      final messageRows = await tx.query(
        'SELECT * FROM messages WHERE conversation_id=? AND message_id=? '
        'AND seq=?',
        [conversationId, messageId, seq],
      );
      if (messageRows.isEmpty) return reject();
      final message = messageRows.single;
      // Own messages never have recipient deliveries; recalled rows are
      // terminal and cannot gain received/displayed/read facts.
      if (message['sender_id'] == accountId) return reject();
      if (message['recalled_at'] != null) return reject();
      final currentRevision = (message['revision'] as int?) ?? 0;
      if (revision > currentRevision) return reject();
      final sealedBody = message['body'] as String? ?? '';
      final opened = _cipher.decrypt(
        sealedBody,
        aad: 'messages:body:$messageId',
      );
      if (opened.isErr) return reject();
      String? source;
      try {
        final decoded = jsonDecode(opened.value);
        if (decoded is Map && decoded['source'] is String) {
          source = decoded['source'] as String;
        }
      } on FormatException {
        source = null;
      }
      final intentKey = fact.intentKey!;
      final existing = await tx.query(
        'SELECT delivery_id FROM notification_deliveries WHERE account_id=? '
        'AND device_id=? AND binding_generation=? AND intent_key=? '
        'AND revision=?',
        [accountId, deviceId, bindingGeneration, intentKey, revision],
      );
      if (existing.isNotEmpty) {
        deliveryId = existing.single['delivery_id'] as String;
      } else {
        deliveryId = _newId();
        await tx.execute(
          'INSERT INTO notification_deliveries(delivery_id,account_id,'
          'device_id,binding_generation,intent_key,revision,operation,'
          'provider,channel,conversation_id,message_id,seq,source,state,'
          'attempts,next_attempt_at,created_at,updated_at) '
          'VALUES(?,?,?,?,?,?,?,?,?,?,?,?,?,\'pending\',0,NULL,?,?)',
          [
            deliveryId,
            accountId,
            deviceId,
            bindingGeneration,
            intentKey,
            revision,
            MessageOperation.append,
            bindingProvider,
            PushChannelWire.forMessageSource(source),
            conversationId,
            messageId,
            seq,
            source ?? '',
            nowMs,
            nowMs,
          ],
        );
      }
    }

    final occurredMs = sanitizePushOccurredAt(fact.occurredAt, now)
        .millisecondsSinceEpoch;
    final inserted = await tx.execute(
      'INSERT OR IGNORE INTO notification_receipts(delivery_id,kind,'
      'occurred_at,received_at) VALUES(?,?,?,?)',
      [deliveryId, fact.kind.wire, occurredMs, nowMs],
    );
    if (inserted == 1) {
      final column = switch (fact.kind) {
        PushReceiptKind.hint => 'hint_received_at',
        PushReceiptKind.received => 'received_at',
        PushReceiptKind.displayed => 'displayed_at',
        PushReceiptKind.read => 'read_at',
      };
      await tx.execute(
        'UPDATE notification_deliveries SET $column=COALESCE($column,?),'
        'updated_at=? WHERE delivery_id=?',
        [occurredMs, nowMs, deliveryId],
      );
      await _refreshStateAfterFact(tx, deliveryId, nowMs);
    }
    final state = (await tx.query(
      'SELECT state FROM notification_deliveries WHERE delivery_id=?',
      [deliveryId],
    )).single['state'] as String;
    return PushReceiptApplyResult(
      index: index,
      status: inserted == 1
          ? PushReceiptStatus.recorded
          : PushReceiptStatus.duplicate,
      kind: fact.kind,
      deliveryId: deliveryId,
      state: state,
    );
  }

  Future<void> _refreshStateAfterFact(
    Tx tx,
    String deliveryId,
    int nowMs,
  ) async {
    final rows = await tx.query(
      'SELECT * FROM notification_deliveries WHERE delivery_id=?',
      [deliveryId],
    );
    if (rows.isEmpty) return;
    final row = rows.single;
    final current = PushDeliveryState.parse(row['state']);
    if (current == PushDeliveryState.cancelled ||
        current == PushDeliveryState.superseded) {
      return;
    }
    final facts = pushStateFromFacts(
      acceptedAt: row['accepted_at'] as int?,
      hintReceivedAt: row['hint_received_at'] as int?,
      receivedAt: row['received_at'] as int?,
      displayedAt: row['displayed_at'] as int?,
      readAt: row['read_at'] as int?,
    );
    if (facts == PushDeliveryState.pending) {
      // A hint alone never advances the business stage, but it does prove the
      // wake path works; stop any further gateway retry for this delivery.
      if (row['hint_received_at'] != null &&
          (current == PushDeliveryState.pending ||
              current == PushDeliveryState.retry)) {
        await tx.execute(
          'UPDATE notification_deliveries SET next_attempt_at=NULL,'
          'lease_until=NULL,updated_at=? WHERE delivery_id=?',
          [nowMs, deliveryId],
        );
      }
      return;
    }
    await tx.execute(
      'UPDATE notification_deliveries SET state=?,next_attempt_at=NULL,'
      'lease_until=NULL,updated_at=? WHERE delivery_id=?',
      [facts.wire, nowMs, deliveryId],
    );
  }

  /// Read-ACK coverage hook, called inside `SqliteMessageStore.ack()`'s
  /// transaction: every delivery of this device in the conversation at or below
  /// the acknowledged seq gains `read_at` (first time only), a `read` receipt
  /// and the `read` state. Other devices' deliveries are untouched; a later sync
  /// of the merged account read bound only clears rows on those devices.
  @override
  Future<void> onAckInTransaction(
    Tx tx, {
    required String accountId,
    required String deviceId,
    required String conversationId,
    required int seq,
    required DateTime at,
  }) async {
    final rows = await tx.query(
      'SELECT delivery_id,state FROM notification_deliveries '
      'WHERE account_id=? AND device_id=? AND conversation_id=? AND seq<=? '
      'AND read_at IS NULL',
      [accountId, deviceId, conversationId, seq],
    );
    if (rows.isEmpty) return;
    final atMs = at.toUtc().millisecondsSinceEpoch;
    for (final row in rows) {
      final state = PushDeliveryState.parse(row['state']);
      if (state == PushDeliveryState.cancelled ||
          state == PushDeliveryState.superseded) {
        continue;
      }
      final deliveryId = row['delivery_id'] as String;
      await tx.execute(
        'INSERT OR IGNORE INTO notification_receipts(delivery_id,kind,'
        'occurred_at,received_at) VALUES(?,\'read\',?,?)',
        [deliveryId, atMs, atMs],
      );
      await tx.execute(
        'UPDATE notification_deliveries SET read_at=COALESCE(read_at,?),'
        'state=\'read\',next_attempt_at=NULL,lease_until=NULL,updated_at=? '
        'WHERE delivery_id=?',
        [atMs, atMs, deliveryId],
      );
    }
  }

  // -------------------------------------------------------------------------
  // Authorised timeline query
  // -------------------------------------------------------------------------

  /// `GET /push/deliveries/{deliveryId}`: account-scoped timeline. Another
  /// account's delivery is indistinguishable from a missing one.
  Future<Result<PushDeliveryTimeline>> getDelivery(
    String accountId,
    String deliveryId,
  ) async {
    if (!NeutralPushPayload.isValidRef(deliveryId)) {
      return err(FailureCode.notFound, 'delivery not found');
    }
    final rows = await _db.query(
      'SELECT * FROM notification_deliveries WHERE delivery_id=? '
      'AND account_id=?',
      [deliveryId, accountId],
    );
    if (rows.isEmpty) return err(FailureCode.notFound, 'delivery not found');
    return Ok(_timelineFromRow(rows.single));
  }

  /// Account-scoped list of deliveries for one conversation (tests/O11 use).
  Future<List<PushDeliveryTimeline>> listDeliveriesForMessage(
    String accountId, {
    required String conversationId,
    required String messageId,
  }) async {
    final rows = await _db.query(
      'SELECT * FROM notification_deliveries WHERE account_id=? '
      'AND conversation_id=? AND message_id=? ORDER BY created_at, rowid',
      [accountId, conversationId, messageId],
    );
    return [for (final row in rows) _timelineFromRow(row)];
  }

  /// Every delivery for one account (O11/O15 reconciliation, tests).
  Future<List<PushDeliveryTimeline>> listDeliveries(String accountId) async {
    final rows = await _db.query(
      'SELECT * FROM notification_deliveries WHERE account_id=? '
      'ORDER BY created_at, rowid',
      [accountId],
    );
    return [for (final row in rows) _timelineFromRow(row)];
  }

  // -------------------------------------------------------------------------
  // Internal helpers
  // -------------------------------------------------------------------------

  Future<Map<String, Object?>?> _bindingRow(
    Tx tx,
    String accountId,
    String deviceId,
  ) async {
    final rows = await tx.query(
      'SELECT * FROM push_device_bindings WHERE account_id=? AND device_id=?',
      [accountId, deviceId],
    );
    return rows.isEmpty ? null : rows.single;
  }

  Future<Map<String, Object?>?> _bindingRowOutsideTx(
    String accountId,
    String deviceId,
  ) async {
    final rows = await _db.query(
      'SELECT * FROM push_device_bindings WHERE account_id=? AND device_id=?',
      [accountId, deviceId],
    );
    return rows.isEmpty ? null : rows.single;
  }

  PushBindingView _bindingViewFromRow(Map<String, Object?> row) =>
      PushBindingView(
        accountId: row['account_id'] as String,
        deviceId: row['device_id'] as String,
        provider: row['provider'] as String,
        platform: row['platform'] as String? ?? 'android',
        appVersion: row['app_version'] as String? ?? '',
        generation: row['generation'] as int,
        state: row['state'] as String,
        registeredAt: row['created_at'] as int?,
        updatedAt: row['updated_at'] as int?,
        invalidatedAt: row['invalidated_at'] as int?,
        invalidReason: row['invalid_reason'] as String?,
      );

  PushDeliveryTimeline _timelineFromRow(Map<String, Object?> row) =>
      PushDeliveryTimeline(
        deliveryId: row['delivery_id'] as String,
        intentKey: row['intent_key'] as String,
        revision: row['revision'] as int,
        channel: row['channel'] as String,
        operation: row['operation'] as String,
        provider: row['provider'] as String,
        state: PushDeliveryState.parse(row['state']),
        conversationId: row['conversation_id'] as String,
        messageId: row['message_id'] as String,
        seq: row['seq'] as int,
        attempts: row['attempts'] as int? ?? 0,
        deviceId: row['device_id'] as String,
        bindingGeneration: row['binding_generation'] as int? ?? 0,
        acceptedAt: row['accepted_at'] as int?,
        hintReceivedAt: row['hint_received_at'] as int?,
        receivedAt: row['received_at'] as int?,
        displayedAt: row['displayed_at'] as int?,
        readAt: row['read_at'] as int?,
        cancelledAt: row['cancelled_at'] as int?,
        createdAt: row['created_at'] as int?,
        updatedAt: row['updated_at'] as int?,
        lastError: row['last_error'] as String?,
      );

  Future<void> _invalidateBindingRow(
    Tx tx,
    String accountId,
    String deviceId,
    int generation,
    String reason,
    int nowMs,
  ) async {
    final changed = await tx.execute(
      'UPDATE push_device_bindings SET state=\'invalidated\','
      'invalid_reason=?,invalidated_at=?,updated_at=? '
      'WHERE account_id=? AND device_id=? AND generation=? AND state=\'active\'',
      [reason, nowMs, nowMs, accountId, deviceId, generation],
    );
    if (changed == 1) {
      await _cancelPendingForBinding(
        tx,
        accountId,
        deviceId,
        generation,
        nowMs,
        'binding_invalidated',
      );
    }
  }

  Future<void> _cancelPendingForBinding(
    Tx tx,
    String accountId,
    String deviceId,
    int generation,
    int nowMs,
    String reason,
  ) async {
    await tx.execute(
      'UPDATE notification_deliveries SET state=\'cancelled\','
      'cancelled_at=COALESCE(cancelled_at,?),updated_at=?,'
      'last_error=COALESCE(last_error,?) '
      'WHERE account_id=? AND device_id=? AND binding_generation=? '
      'AND state IN (\'pending\',\'retry\')',
      [nowMs, nowMs, reason, accountId, deviceId, generation],
    );
  }

  Future<List<Map<String, Object?>>> _activeBindings(
    Tx tx,
    String accountId,
  ) => tx.query(
    'SELECT b.* FROM push_device_bindings b '
    'JOIN device d ON d.id=b.device_id AND d.account_id=b.account_id '
    'JOIN account a ON a.id=b.account_id AND a.disabled=0 '
    'WHERE b.account_id=? AND b.state=\'active\' ORDER BY b.updated_at DESC',
    [accountId],
  );

  Future<List<String>> _recipientAccounts(
    Tx tx, {
    required String conversationId,
    required String senderId,
    required int seq,
  }) async {
    List<String> candidates;
    final direct = await tx.query(
      'SELECT account_low,account_high FROM direct_conversations WHERE id=?',
      [conversationId],
    );
    if (direct.isNotEmpty) {
      candidates = [
        direct.single['account_low'] as String,
        direct.single['account_high'] as String,
      ];
    } else {
      final members = await tx.query(
        'SELECT account_id FROM social_members WHERE conversation_id=?',
        [conversationId],
      );
      candidates = [for (final row in members) row['account_id'] as String];
    }
    final out = <String>[];
    for (final account in candidates) {
      if (account == senderId) continue;
      final accountRows = await tx.query(
        'SELECT disabled FROM account WHERE id=?',
        [account],
      );
      if (accountRows.isEmpty || accountRows.single['disabled'] == 1) continue;
      if (_visibility != null) {
        final floor = await _visibility(tx, account, conversationId);
        if (floor == null || floor > seq) continue;
      }
      out.add(account);
    }
    return out;
  }

  Future<int> _readThroughInTx(
    Tx tx, {
    required String accountId,
    required String conversationId,
  }) async {
    final rows = await tx.query(
      'SELECT seq FROM message_account_reads WHERE conversation_id=? '
      'AND account_id=?',
      [conversationId, accountId],
    );
    return rows.isEmpty ? 0 : rows.single['seq'] as int;
  }

  /// True when the device already holds a sync-path (generation 0) row with a
  /// business fact for this intent/revision, so no push is needed.
  Future<bool> _hasObservedDelivery(
    Tx tx, {
    required String accountId,
    required String deviceId,
    required String intentKey,
    required int revision,
  }) async {
    final rows = await tx.query(
      'SELECT delivery_id FROM notification_deliveries WHERE account_id=? '
      'AND device_id=? AND intent_key=? AND revision=? '
      'AND binding_generation=0 '
      'AND (received_at IS NOT NULL OR displayed_at IS NOT NULL '
      'OR read_at IS NOT NULL) LIMIT 1',
      [accountId, deviceId, intentKey, revision],
    );
    return rows.isNotEmpty;
  }

  Future<void> _insertDelivery(
    Tx tx, {
    required String accountId,
    required String deviceId,
    required int bindingGeneration,
    required String provider,
    required String intentKey,
    required int revision,
    required String operation,
    required String channel,
    required String conversationId,
    required String messageId,
    required int seq,
    required String source,
    required int nowMs,
  }) async {
    await tx.execute(
      'INSERT OR IGNORE INTO notification_deliveries(delivery_id,account_id,'
      'device_id,binding_generation,intent_key,revision,operation,provider,'
      'channel,conversation_id,message_id,seq,source,state,attempts,'
      'next_attempt_at,created_at,updated_at) '
      'VALUES(?,?,?,?,?,?,?,?,?,?,?,?,?,\'pending\',0,?,?,?)',
      [
        _newId(),
        accountId,
        deviceId,
        bindingGeneration,
        intentKey,
        revision,
        operation,
        provider,
        channel,
        conversationId,
        messageId,
        seq,
        source,
        nowMs,
        nowMs,
        nowMs,
      ],
    );
  }

  Future<bool> _mayReadInTx(
    Tx tx,
    String accountId,
    String conversationId,
    int seq,
  ) async {
    final accountRows = await tx.query(
      'SELECT disabled FROM account WHERE id=?',
      [accountId],
    );
    if (accountRows.isEmpty || accountRows.single['disabled'] == 1) return false;
    final direct = await tx.query(
      'SELECT 1 FROM direct_conversations WHERE id=? '
      'AND (account_low=? OR account_high=?)',
      [conversationId, accountId, accountId],
    );
    final group = direct.isNotEmpty
        ? const <Map<String, Object?>>[]
        : await tx.query(
            'SELECT 1 FROM social_members WHERE conversation_id=? '
            'AND account_id=?',
            [conversationId, accountId],
          );
    if (direct.isEmpty && group.isEmpty) return false;
    if (_visibility != null) {
      final floor = await _visibility(tx, accountId, conversationId);
      if (floor == null || floor > seq) return false;
    }
    return true;
  }

  Future<void> _recordAudit(
    String action,
    String actorId,
    String targetKind,
    String targetId,
    Map<String, Object?> meta,
  ) async {
    final log = _audit;
    if (log == null) return;
    try {
      await log.record(
        AuditEntry(
          at: _clock.now().toUtc(),
          actorId: actorId,
          action: action,
          targetKind: targetKind,
          targetId: targetId,
          meta: meta,
        ),
      );
    } catch (_) {
      // Audit is best-effort for push bookkeeping and never blocks delivery.
    }
  }
}
