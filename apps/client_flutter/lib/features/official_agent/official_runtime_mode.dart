/// R3/G7 PR1 runtime mode: host-bound vs independent local-only.
///
/// The public client must be usable with **no account and no host connection
/// config** (G3a local profile path). [OfficialRuntimeModeState] is the single
/// source of truth for which runtime is active:
///
///  * [OfficialRuntimeMode.hostBound] — signed in to an account and bound to a
///    host connection. The host remains authoritative for history, write-back
///    and identity (existing G3/G4 behaviour is unchanged);
///  * [OfficialRuntimeMode.localOnly] — independent local runtime. The reason is
///    [OfficialRuntimeModeReason.noAccount] (new device, not signed in),
///    [OfficialRuntimeModeReason.noHostConfig] (account exists but no host
///    connection is configured) or [OfficialRuntimeModeReason.userLocalOnly]
///    (the user explicitly chose local-only).
///
/// In local-only mode a stable synthetic owner id (`local_<random>`) is
/// persisted in the account-scoped encrypted [ClientPersistence] section
/// [officialRuntimeModeSection]. It is the local profile/runtime account, so
/// the native runtime, the web entry and the local material ledger can use the
/// same owner checks without a host. The synthetic owner is **never** a host
/// binding: [OfficialRuntimeModeStore.bindHost] requires an explicit real
/// account + host binding id, allocates a fresh binding generation and does
/// not carry any local profile credentials or material across the switch.
///
/// Leaving `userLocalOnly` requires [OfficialRuntimeModeStore.bindHost]; a
/// plain [OfficialRuntimeModeStore.resolve] never overrides an explicit user
/// choice. Signing in and configuring a host are themselves explicit binding
/// steps, so `resolve` may move `noAccount`/`noHostConfig` to host-bound once
/// both are present — it never turns a local profile into a host-bound profile
/// without them. Logout / revoke / delete drop the host binding via
/// [OfficialRuntimeModeStore.clearHostBinding] and return to local-only.
///
/// Guards in the official modules take an optional `bool Function()? isLocalOnly`
/// and call [officialIsLocalOnly]; `null` means host-bound so all existing
/// call sites keep their behaviour.
library;

import 'dart:convert';
import 'dart:math';

import 'package:jingyu_client_kit/jingyu_client_kit.dart'
    show ClientPersistence, writeClientSection;

/// Section name used inside the account-scoped encrypted persistence.
const String officialRuntimeModeSection = 'officialAgentRuntimeMode';

/// Current schema version of the runtime-mode section.
const int officialRuntimeModeSchemaVersion = 1;

/// Which official runtime is active.
enum OfficialRuntimeMode {
  hostBound('host_bound'),
  localOnly('local_only');

  const OfficialRuntimeMode(this.wire);
  final String wire;

  bool get isLocalOnly => this == OfficialRuntimeMode.localOnly;
  bool get isHostBound => this == OfficialRuntimeMode.hostBound;

  static OfficialRuntimeMode parse(Object? raw) {
    for (final mode in values) {
      if (mode.wire == raw) return mode;
    }
    throw const FormatException('invalid_field: runtimeMode.mode');
  }
}

/// Why the runtime is in [OfficialRuntimeMode.localOnly]. Host-bound has no
/// local reason ([OfficialRuntimeModeState.reason] is null).
enum OfficialRuntimeModeReason {
  noAccount('no_account'),
  noHostConfig('no_host_config'),
  userLocalOnly('user_local_only');

  const OfficialRuntimeModeReason(this.wire);
  final String wire;

  static OfficialRuntimeModeReason parse(Object? raw) {
    for (final reason in values) {
      if (reason.wire == raw) return reason;
    }
    throw const FormatException('invalid_field: runtimeMode.reason');
  }
}

/// Injected local-only guard used by the official modules. `null` means
/// host-bound (legacy default).
typedef OfficialLocalOnlyCheck = bool Function();

/// Injected mode provider for callers that need the whole mode.
typedef OfficialRuntimeModeProvider = OfficialRuntimeMode Function();

/// Evaluates an optional local-only guard; absent guard means host-bound.
bool officialIsLocalOnly(OfficialLocalOnlyCheck? check) =>
    check?.call() ?? false;

/// Explicit account + host binding that makes the runtime host-bound. It holds
/// ids only: never a token, credential, cookie or local profile material.
final class OfficialHostBinding {
  const OfficialHostBinding({
    required this.ownerAccountId,
    required this.hostId,
    required this.generation,
    required this.boundAtMs,
  }) : assert(generation >= 1);

  /// Real signed-in account that owns this host binding.
  final String ownerAccountId;

  /// Stable host connection/config id (for example the host base URL or the
  /// persisted connection id); not a credential.
  final String hostId;

  /// Monotonic explicit-binding generation. A new binding after logout/revoke
  /// or an account/host change gets a strictly higher generation.
  final int generation;

  final int boundAtMs;

  Map<String, Object?> toJson() => <String, Object?>{
    'ownerAccountId': ownerAccountId,
    'hostId': hostId,
    'generation': generation,
    'boundAtMs': boundAtMs,
  };

  factory OfficialHostBinding.fromJson(Object? raw) {
    final json = _map(raw, 'hostBinding');
    return OfficialHostBinding(
      ownerAccountId: _text(json['ownerAccountId'], 'hostBinding.ownerAccountId'),
      hostId: _text(json['hostId'], 'hostBinding.hostId'),
      generation: _int(
        json['generation'],
        'hostBinding.generation',
        min: 1,
      ),
      boundAtMs: _int(json['boundAtMs'], 'hostBinding.boundAtMs'),
    );
  }

  bool sameAs(OfficialHostBinding other) =>
      ownerAccountId == other.ownerAccountId &&
      hostId == other.hostId &&
      generation == other.generation &&
      boundAtMs == other.boundAtMs;

  @override
  String toString() =>
      'OfficialHostBinding($ownerAccountId, $hostId, generation=$generation)';
}

/// Effective runtime mode plus its local-only reason and identities.
///
/// Invariants (enforced when decoding and by the resolver):
///  * local-only: [reason] and [localOwnerAccountId] are non-null and
///    [hostBinding] is null;
///  * host-bound: [reason] and [localOwnerAccountId] are null and
///    [hostBinding] is non-null.
final class OfficialRuntimeModeState {
  const OfficialRuntimeModeState({
    required this.mode,
    this.reason,
    this.localOwnerAccountId,
    this.hostBinding,
    required this.updatedAtMs,
  }) : assert(
         mode == OfficialRuntimeMode.localOnly
             ? reason != null &&
                   localOwnerAccountId != null &&
                   hostBinding == null
             : reason == null &&
                   localOwnerAccountId == null &&
                   hostBinding != null,
       );

  final OfficialRuntimeMode mode;

  /// Local-only reason; null in host-bound mode.
  final OfficialRuntimeModeReason? reason;

  /// Stable synthetic local owner id in local-only mode; null in host-bound
  /// mode. Generated once as `local_<random hex>` and persisted.
  final String? localOwnerAccountId;

  /// Explicit host binding in host-bound mode; null in local-only mode.
  final OfficialHostBinding? hostBinding;

  final int updatedAtMs;

  bool get isLocalOnly => mode.isLocalOnly;
  bool get isHostBound => mode.isHostBound;

  /// The real account of the current host binding, or null in local-only mode.
  String? get hostOwnerAccountId => hostBinding?.ownerAccountId;

  /// True when both states describe the same mode/identity (ignoring the
  /// timestamp). Used to avoid pointless persistence writes.
  bool sameAs(OfficialRuntimeModeState other) =>
      mode == other.mode &&
      reason == other.reason &&
      localOwnerAccountId == other.localOwnerAccountId &&
      (hostBinding == null
          ? other.hostBinding == null
          : other.hostBinding != null && hostBinding!.sameAs(other.hostBinding!));

  Map<String, Object?> toJson() => <String, Object?>{
    'mode': mode.wire,
    if (reason != null) 'reason': reason!.wire,
    if (localOwnerAccountId != null)
      'localOwnerAccountId': localOwnerAccountId,
    if (hostBinding != null) 'hostBinding': hostBinding!.toJson(),
    'updatedAtMs': updatedAtMs,
  };

  factory OfficialRuntimeModeState.fromJson(Object? raw) {
    final json = _map(raw, 'runtimeMode.state');
    final mode = OfficialRuntimeMode.parse(json['mode']);
    final reason = json['reason'] == null
        ? null
        : OfficialRuntimeModeReason.parse(json['reason']);
    final localOwner = json['localOwnerAccountId'] == null
        ? null
        : _text(
            json['localOwnerAccountId'],
            'runtimeMode.state.localOwnerAccountId',
          );
    final host = json['hostBinding'] == null
        ? null
        : OfficialHostBinding.fromJson(json['hostBinding']);
    final updatedAtMs = _int(
      json['updatedAtMs'],
      'runtimeMode.state.updatedAtMs',
    );
    switch (mode) {
      case OfficialRuntimeMode.localOnly:
        if (reason == null || localOwner == null || host != null) {
          throw const FormatException('invalid_field: runtimeMode.state');
        }
      case OfficialRuntimeMode.hostBound:
        if (reason != null || localOwner != null || host == null) {
          throw const FormatException('invalid_field: runtimeMode.state');
        }
    }
    return OfficialRuntimeModeState(
      mode: mode,
      reason: reason,
      localOwnerAccountId: localOwner,
      hostBinding: host,
      updatedAtMs: updatedAtMs,
    );
  }
}

/// Pure mode resolution from runtime signals + the current persisted state.
///
/// * an explicit [OfficialRuntimeModeReason.userLocalOnly] choice is sticky
///   until [OfficialRuntimeModeStore.bindHost] (or [enterLocalOnly] with a
///   different reason, which is a deliberate caller action);
/// * no signed-in account -> local-only `noAccount`;
/// * no host connection config -> local-only `noHostConfig`;
/// * both present -> host-bound with an explicit host binding (reused when the
///   account and host id are unchanged, otherwise a fresh generation);
/// * no local profile credentials are ever read or copied here.
final class OfficialRuntimeModeResolver {
  const OfficialRuntimeModeResolver();

  OfficialRuntimeModeState resolve({
    required String? signedInAccountId,
    required bool hostConfigured,
    required String? hostId,
    OfficialRuntimeModeState? current,
    String? localOwnerAccountId,
    int hostBindingGenerationFloor = 0,
    int? nowMs,
  }) {
    final now = nowMs ?? DateTime.now().toUtc().millisecondsSinceEpoch;
    final localOwner = current?.localOwnerAccountId ?? localOwnerAccountId;
    final account = (signedInAccountId ?? '').trim();
    final host = (hostId ?? '').trim();
    final userLocalOnly =
        current?.mode == OfficialRuntimeMode.localOnly &&
        current?.reason == OfficialRuntimeModeReason.userLocalOnly;

    OfficialRuntimeModeState local(OfficialRuntimeModeReason reason) {
      if (localOwner == null || localOwner.trim().isEmpty) {
        throw StateError('local-only mode requires a local owner id');
      }
      return OfficialRuntimeModeState(
        mode: OfficialRuntimeMode.localOnly,
        reason: reason,
        localOwnerAccountId: localOwner,
        updatedAtMs: now,
      );
    }

    final OfficialRuntimeModeState next;
    if (userLocalOnly) {
      next = local(OfficialRuntimeModeReason.userLocalOnly);
    } else if (account.isEmpty) {
      next = local(OfficialRuntimeModeReason.noAccount);
    } else if (!hostConfigured || host.isEmpty) {
      next = local(OfficialRuntimeModeReason.noHostConfig);
    } else {
      final existing = current?.hostBinding;
      final binding =
          existing != null &&
              existing.ownerAccountId == account &&
              existing.hostId == host
          ? existing
          : OfficialHostBinding(
              ownerAccountId: account,
              hostId: host,
              generation:
                  max(
                    existing?.generation ?? 0,
                    hostBindingGenerationFloor,
                  ) +
                  1,
              boundAtMs: now,
            );
      next = OfficialRuntimeModeState(
        mode: OfficialRuntimeMode.hostBound,
        hostBinding: binding,
        updatedAtMs: now,
      );
    }
    if (current != null && next.sameAs(current)) return current;
    return next;
  }
}

/// Persistence seam for the runtime-mode section.
abstract interface class OfficialRuntimeModePersistence {
  Future<Map<String, Object?>?> read();
  Future<void> write(Map<String, Object?> data);
}

Map<String, Object?> _cloneSection(Map<String, Object?> data) =>
    (jsonDecode(jsonEncode(data)) as Map).cast<String, Object?>();

/// Durable test/offline double.
final class InMemoryOfficialRuntimeModePersistence
    implements OfficialRuntimeModePersistence {
  InMemoryOfficialRuntimeModePersistence([Map<String, Object?>? initial])
    : _data = initial == null ? null : _cloneSection(initial);

  Map<String, Object?>? _data;
  int writeAttempts = 0;

  @override
  Future<Map<String, Object?>?> read() async =>
      _data == null ? null : _cloneSection(_data!);

  @override
  Future<void> write(Map<String, Object?> data) async {
    writeAttempts++;
    _data = _cloneSection(data);
  }
}

/// Stores the runtime mode in the existing account-scoped encrypted
/// [ClientPersistence] (Android: Keystore vault).
final class ClientPersistenceOfficialRuntimeModePersistence
    implements OfficialRuntimeModePersistence {
  ClientPersistenceOfficialRuntimeModePersistence(
    this._persistence, {
    this.section = officialRuntimeModeSection,
  });

  static const String defaultSection = officialRuntimeModeSection;

  final ClientPersistence _persistence;
  final String section;

  @override
  Future<Map<String, Object?>?> read() async {
    final snapshot = await _persistence.read();
    final raw = snapshot?[section];
    if (raw == null) return null;
    if (raw is! Map) {
      throw const FormatException('invalid_field: runtimeModeSection');
    }
    final out = <String, Object?>{};
    for (final entry in raw.entries) {
      if (entry.key is! String) {
        throw const FormatException('invalid_field: runtimeModeSection');
      }
      out[entry.key as String] = entry.value;
    }
    return out;
  }

  @override
  Future<void> write(Map<String, Object?> data) =>
      writeClientSection(_persistence, section, data);
}

/// Durable runtime-mode store with explicit transitions.
///
/// The store fails closed (throws [FormatException]) on a malformed section or
/// an unsupported schema version; callers should then treat the runtime as
/// local-only (never fall back to host-bound on an unreadable mode archive).
final class OfficialRuntimeModeStore {
  OfficialRuntimeModeStore._(
    this._persistence,
    this._state,
    this._localOwnerId,
    this._lastHostBindingGeneration,
    this._nowMs,
    this._newLocalOwnerId,
  );

  static const int schemaVersion = officialRuntimeModeSchemaVersion;

  static const OfficialRuntimeModeResolver _resolver =
      OfficialRuntimeModeResolver();

  /// Loads the persisted mode. A missing section yields an unresolved store
  /// (`state == null`, `isLocalOnly == false`): legacy host-bound behaviour is
  /// unchanged until the caller calls [resolve].
  static Future<OfficialRuntimeModeStore> load(
    OfficialRuntimeModePersistence persistence, {
    int Function()? nowMs,
    String Function()? newLocalOwnerId,
  }) async {
    final raw = await persistence.read();
    if (raw == null) {
      return OfficialRuntimeModeStore._(
        persistence,
        null,
        null,
        0,
        nowMs ?? _systemNowMs,
        newLocalOwnerId ?? _defaultLocalOwnerId,
      );
    }
    final json = _map(raw, 'runtimeMode');
    final version = json['schemaVersion'];
    if (version is! int || version != schemaVersion) {
      throw const FormatException('unsupported_runtime_mode_schema');
    }
    if (json['state'] == null) {
      throw const FormatException('invalid_field: runtimeMode.state');
    }
    final state = OfficialRuntimeModeState.fromJson(json['state']);
    var localOwnerId = json['localOwnerId'] == null
        ? null
        : _text(json['localOwnerId'], 'runtimeMode.localOwnerId');
    if (state.isLocalOnly) {
      if (localOwnerId != null && localOwnerId != state.localOwnerAccountId) {
        throw const FormatException('invalid_field: runtimeMode.localOwnerId');
      }
      localOwnerId ??= state.localOwnerAccountId;
    }
    final lastGeneration = json['lastHostBindingGeneration'] == null
        ? 0
        : _int(
            json['lastHostBindingGeneration'],
            'runtimeMode.lastHostBindingGeneration',
          );
    if (lastGeneration < (state.hostBinding?.generation ?? 0)) {
      throw const FormatException(
        'invalid_field: runtimeMode.lastHostBindingGeneration',
      );
    }
    return OfficialRuntimeModeStore._(
      persistence,
      state,
      localOwnerId,
      lastGeneration,
      nowMs ?? _systemNowMs,
      newLocalOwnerId ?? _defaultLocalOwnerId,
    );
  }

  final OfficialRuntimeModePersistence _persistence;
  OfficialRuntimeModeState? _state;
  String? _localOwnerId;
  int _lastHostBindingGeneration;
  final int Function() _nowMs;
  final String Function() _newLocalOwnerId;

  static int _systemNowMs() => DateTime.now().toUtc().millisecondsSinceEpoch;

  static String _defaultLocalOwnerId() {
    final random = Random.secure();
    final bytes = List<int>.generate(16, (_) => random.nextInt(256));
    final hex = bytes
        .map((byte) => byte.toRadixString(16).padLeft(2, '0'))
        .join();
    return 'local_$hex';
  }

  /// Current resolved state; null until [resolve] / an explicit transition.
  OfficialRuntimeModeState? get state => _state;

  OfficialRuntimeMode? get mode => _state?.mode;

  /// False before resolution (legacy host-bound default) and in host-bound
  /// mode; true only for an explicit/resolved local-only state.
  bool get isLocalOnly => _state?.isLocalOnly ?? false;

  bool get isHostBound => _state?.isHostBound ?? false;

  /// Synthetic local owner id in local-only mode; null in host-bound mode.
  String? get localOwnerAccountId => _state?.localOwnerAccountId;

  /// Real account of the current host binding, or null in local-only mode.
  String? get hostOwnerAccountId => _state?.hostBinding?.ownerAccountId;

  /// Stable synthetic local owner id, even while host-bound (null until one has
  /// been allocated). Useful to pre-provision the local profile on first launch.
  String? get stableLocalOwnerId => _localOwnerId;

  /// Recomputes the effective mode from the current runtime signals and
  /// persists it when it changed. See [OfficialRuntimeModeResolver].
  Future<OfficialRuntimeModeState> resolve({
    required String? signedInAccountId,
    required bool hostConfigured,
    String? hostId,
    int? nowMs,
  }) async {
    final now = nowMs ?? _nowMs();
    final localOwner = _localOwnerId ??= _newLocalOwnerId();
    final next = _resolver.resolve(
      signedInAccountId: signedInAccountId,
      hostConfigured: hostConfigured,
      hostId: hostId,
      current: _state,
      localOwnerAccountId: localOwner,
      hostBindingGenerationFloor: _lastHostBindingGeneration,
      nowMs: now,
    );
    await _persist(
      next,
      localOwnerId: localOwner,
      lastHostBindingGeneration: max(
        _lastHostBindingGeneration,
        next.hostBinding?.generation ?? 0,
      ),
    );
    return _state!;
  }

  /// Explicit user choice: stay local-only until [bindHost] is called. A
  /// signed-in account/host config never overrides this preference.
  Future<OfficialRuntimeModeState> chooseLocalOnly({int? nowMs}) async {
    final current = _state;
    if (current != null &&
        current.isLocalOnly &&
        current.reason == OfficialRuntimeModeReason.userLocalOnly) {
      return current;
    }
    final now = nowMs ?? _nowMs();
    final localOwner = _localOwnerId ??= _newLocalOwnerId();
    final next = OfficialRuntimeModeState(
      mode: OfficialRuntimeMode.localOnly,
      reason: OfficialRuntimeModeReason.userLocalOnly,
      localOwnerAccountId: localOwner,
      updatedAtMs: now,
    );
    await _persist(next, localOwnerId: localOwner);
    return _state!;
  }

  /// Enters local-only for [reason] (for example `noAccount` after logout or
  /// `noHostConfig` when the host config was removed). This drops any host
  /// binding from the active state but keeps the monotonic binding generation
  /// so the next explicit host binding cannot reuse an old epoch.
  Future<OfficialRuntimeModeState> enterLocalOnly({
    required OfficialRuntimeModeReason reason,
    int? nowMs,
  }) async {
    final current = _state;
    if (current != null &&
        current.isLocalOnly &&
        current.reason == reason) {
      return current;
    }
    final now = nowMs ?? _nowMs();
    final localOwner = _localOwnerId ??= _newLocalOwnerId();
    final next = OfficialRuntimeModeState(
      mode: OfficialRuntimeMode.localOnly,
      reason: reason,
      localOwnerAccountId: localOwner,
      updatedAtMs: now,
    );
    await _persist(next, localOwnerId: localOwner);
    return _state!;
  }

  /// Lifecycle hook for logout / revoke / delete: the host binding is dropped
  /// and the runtime returns to local-only. Mapping invalidation and cache
  /// clearing are the lifecycle owner's responsibility; this only updates the
  /// mode so no host-bound page can resolve for the revoked identity.
  Future<OfficialRuntimeModeState> clearHostBinding({
    required OfficialRuntimeModeReason reason,
    int? nowMs,
  }) => enterLocalOnly(reason: reason, nowMs: nowMs);

  /// Explicit local-only -> host-bound binding. Requires a non-empty real
  /// account and host binding id, allocates a fresh binding generation and
  /// clears the user-local-only preference. The synthetic local owner can
  /// never be bound as a host account, and no local profile material or
  /// credential is copied into the host binding.
  Future<OfficialRuntimeModeState> bindHost({
    required String ownerAccountId,
    required String hostId,
    int? nowMs,
  }) async {
    final account = ownerAccountId.trim();
    final host = hostId.trim();
    if (account.isEmpty) {
      throw const FormatException('invalid_field: ownerAccountId');
    }
    if (host.isEmpty) {
      throw const FormatException('invalid_field: hostId');
    }
    final localOwner = _localOwnerId ??= _newLocalOwnerId();
    if (account == localOwner) {
      throw const FormatException('invalid_field: localHostBinding');
    }
    final current = _state;
    final existing = current?.hostBinding;
    if (existing != null &&
        existing.ownerAccountId == account &&
        existing.hostId == host) {
      return current!;
    }
    final now = nowMs ?? _nowMs();
    final generation =
        max(existing?.generation ?? 0, _lastHostBindingGeneration) + 1;
    final next = OfficialRuntimeModeState(
      mode: OfficialRuntimeMode.hostBound,
      hostBinding: OfficialHostBinding(
        ownerAccountId: account,
        hostId: host,
        generation: generation,
        boundAtMs: now,
      ),
      updatedAtMs: now,
    );
    await _persist(
      next,
      localOwnerId: localOwner,
      lastHostBindingGeneration: generation,
    );
    return _state!;
  }

  Future<void> _persist(
    OfficialRuntimeModeState next, {
    String? localOwnerId,
    int? lastHostBindingGeneration,
  }) async {
    final nextLocalOwner = localOwnerId ?? _localOwnerId;
    final nextLastGeneration =
        lastHostBindingGeneration ?? _lastHostBindingGeneration;
    final current = _state;
    if (current != null &&
        next.sameAs(current) &&
        nextLocalOwner == _localOwnerId &&
        nextLastGeneration == _lastHostBindingGeneration) {
      return;
    }
    final doc = <String, Object?>{
      'schemaVersion': schemaVersion,
      'state': next.toJson(),
      'localOwnerId': ?nextLocalOwner,
      'lastHostBindingGeneration': nextLastGeneration,
    };
    await _persistence.write(doc);
    _state = next;
    _localOwnerId = nextLocalOwner;
    _lastHostBindingGeneration = nextLastGeneration;
  }
}

Map<String, Object?> _map(Object? value, String key) {
  if (value is! Map) throw FormatException('invalid_field: $key');
  final out = <String, Object?>{};
  for (final entry in value.entries) {
    if (entry.key is! String) throw FormatException('invalid_field: $key');
    out[entry.key as String] = entry.value;
  }
  return out;
}

String _text(Object? value, String key) {
  if (value is! String || value.trim().isEmpty) {
    throw FormatException('invalid_field: $key');
  }
  return value;
}

int _int(Object? value, String key, {int min = 0}) {
  if (value is! int || value < min) throw FormatException('invalid_field: $key');
  return value;
}
