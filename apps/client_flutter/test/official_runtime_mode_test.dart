// R3/G7 PR1 runtime mode tests: hostBound vs localOnly, no-account/no-host
// resolution, explicit local-only preference, persistence round-trip through
// the account-scoped ClientPersistence section, explicit binding to leave
// local-only (fresh epoch, no credential inheritance), logout/revoke clear and
// fail-closed decoding. Pure Dart + in-memory fakes; no host, platform channel
// or network.

import 'dart:convert';

import 'package:client_flutter/features/official_agent/official_runtime_mode.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:jingyu_client_kit/jingyu_client_kit.dart' show ClientPersistence;

const String _owner = 'owner-1';
const String _hostId = 'https://host.example';

class _MemoryClientPersistence implements ClientPersistence {
  _MemoryClientPersistence([Map<String, Object?>? initial])
    : _data = initial == null
          ? null
          : (jsonDecode(jsonEncode(initial)) as Map).cast<String, Object?>();

  Map<String, Object?>? _data;
  int writes = 0;

  @override
  Future<Map<String, Object?>?> read() async => _data == null
      ? null
      : (jsonDecode(jsonEncode(_data)) as Map).cast<String, Object?>();

  @override
  Future<void> write(Map<String, Object?> snapshot) async {
    writes++;
    _data = (jsonDecode(jsonEncode(snapshot)) as Map).cast<String, Object?>();
  }
}

class _FailingModePersistence implements OfficialRuntimeModePersistence {
  _FailingModePersistence(this.inner);
  final InMemoryOfficialRuntimeModePersistence inner;
  bool failNextWrite = false;

  @override
  Future<Map<String, Object?>?> read() => inner.read();

  @override
  Future<void> write(Map<String, Object?> data) async {
    if (failNextWrite) {
      failNextWrite = false;
      throw StateError('disk full');
    }
    await inner.write(data);
  }
}

Future<OfficialRuntimeModeStore> _load(
  OfficialRuntimeModePersistence persistence, {
  String Function()? newLocalOwnerId,
  int Function()? nowMs,
}) =>
    OfficialRuntimeModeStore.load(
      persistence,
      newLocalOwnerId: newLocalOwnerId ?? () => 'local_device-1',
      nowMs: nowMs ?? () => 1000,
    );

void main() {
  group('resolution from runtime signals', () {
    test('an empty section is unresolved legacy host-bound until resolved', () async {
      final persistence = InMemoryOfficialRuntimeModePersistence();
      final store = await _load(persistence);
      expect(store.state, isNull);
      expect(store.mode, isNull);
      expect(store.isLocalOnly, isFalse);
      expect(store.isHostBound, isFalse);
      expect(store.localOwnerAccountId, isNull);
      expect(store.hostOwnerAccountId, isNull);
      expect(persistence.writeAttempts, 0);
    });

    test('no account or no host config resolves to local-only with a stable synthetic owner', () async {
      final persistence = InMemoryOfficialRuntimeModePersistence();
      final store = await _load(persistence, nowMs: () => 5000);

      final noAccount = await store.resolve(
        signedInAccountId: null,
        hostConfigured: false,
      );
      expect(noAccount.mode, OfficialRuntimeMode.localOnly);
      expect(noAccount.reason, OfficialRuntimeModeReason.noAccount);
      expect(noAccount.localOwnerAccountId, 'local_device-1');
      expect(noAccount.hostBinding, isNull);
      expect(noAccount.updatedAtMs, 5000);
      expect(noAccount.isLocalOnly, isTrue);
      expect(noAccount.isHostBound, isFalse);
      expect(noAccount.hostOwnerAccountId, isNull);
      expect(store.isLocalOnly, isTrue);
      expect(store.localOwnerAccountId, 'local_device-1');

      final noHost = await store.resolve(
        signedInAccountId: _owner,
        hostConfigured: false,
      );
      expect(noHost.reason, OfficialRuntimeModeReason.noHostConfig);
      expect(noHost.localOwnerAccountId, 'local_device-1');
      expect(store.localOwnerAccountId, 'local_device-1');

      // hostConfigured without an explicit host id is still no-host-config.
      final noHostId = await store.resolve(
        signedInAccountId: _owner,
        hostConfigured: true,
        hostId: '   ',
      );
      expect(noHostId.reason, OfficialRuntimeModeReason.noHostConfig);
      expect(noHostId.isLocalOnly, isTrue);
    });

    test('an account plus host config resolves host-bound; local owner becomes null', () async {
      final store = await _load(InMemoryOfficialRuntimeModePersistence());
      await store.resolve(signedInAccountId: null, hostConfigured: false);
      expect(store.localOwnerAccountId, 'local_device-1');

      final bound = await store.resolve(
        signedInAccountId: _owner,
        hostConfigured: true,
        hostId: _hostId,
      );
      expect(bound.mode, OfficialRuntimeMode.hostBound);
      expect(bound.reason, isNull);
      expect(bound.localOwnerAccountId, isNull);
      expect(bound.hostBinding, isNotNull);
      expect(bound.hostBinding!.ownerAccountId, _owner);
      expect(bound.hostBinding!.hostId, _hostId);
      expect(bound.hostBinding!.generation, 1);
      expect(store.isHostBound, isTrue);
      expect(store.isLocalOnly, isFalse);
      expect(store.localOwnerAccountId, isNull);
      expect(store.hostOwnerAccountId, _owner);
      // The stable local id is kept for a later local-only entry but is not
      // exposed as the active identity while host-bound.
      expect(store.stableLocalOwnerId, 'local_device-1');
    });
  });

  group('explicit local-only preference and binding', () {
    test('userLocalOnly is sticky across account/host signals until bindHost', () async {
      final store = await _load(InMemoryOfficialRuntimeModePersistence());
      await store.resolve(
        signedInAccountId: _owner,
        hostConfigured: true,
        hostId: _hostId,
      );
      expect(store.state!.hostBinding!.generation, 1);

      final chosen = await store.chooseLocalOnly(nowMs: 2000);
      expect(chosen.mode, OfficialRuntimeMode.localOnly);
      expect(chosen.reason, OfficialRuntimeModeReason.userLocalOnly);
      expect(chosen.localOwnerAccountId, 'local_device-1');
      expect(chosen.hostBinding, isNull);

      // A signed-in account and a host config do not override the user choice.
      final stillLocal = await store.resolve(
        signedInAccountId: _owner,
        hostConfigured: true,
        hostId: _hostId,
      );
      expect(stillLocal.reason, OfficialRuntimeModeReason.userLocalOnly);
      expect(stillLocal.isLocalOnly, isTrue);
      expect(store.hostOwnerAccountId, isNull);
      // No account at all keeps the user's explicit local reason.
      final noAccount = await store.resolve(
        signedInAccountId: null,
        hostConfigured: false,
      );
      expect(noAccount.reason, OfficialRuntimeModeReason.userLocalOnly);

      // Only bindHost leaves the explicit local-only preference.
      final bound = await store.bindHost(
        ownerAccountId: _owner,
        hostId: _hostId,
        nowMs: 3000,
      );
      expect(bound.mode, OfficialRuntimeMode.hostBound);
      expect(bound.reason, isNull);
      expect(bound.localOwnerAccountId, isNull);
      expect(bound.hostBinding!.generation, 2);
      expect(bound.hostBinding!.boundAtMs, 3000);
      expect(bound.hostBinding!.ownerAccountId, _owner);
      expect(bound.hostBinding!.hostId, _hostId);
      expect(bound.updatedAtMs, 3000);
    });

    test('bindHost requires explicit account and host and never binds the synthetic local owner', () async {
      final store = await _load(InMemoryOfficialRuntimeModePersistence());
      await store.resolve(signedInAccountId: null, hostConfigured: false);

      await expectLater(
        store.bindHost(ownerAccountId: '', hostId: _hostId),
        throwsFormatException,
      );
      await expectLater(
        store.bindHost(ownerAccountId: _owner, hostId: '  '),
        throwsFormatException,
      );
      await expectLater(
        store.bindHost(ownerAccountId: 'local_device-1', hostId: _hostId),
        throwsFormatException,
      );
      expect(store.isLocalOnly, isTrue);
      expect(store.state!.reason, OfficialRuntimeModeReason.noAccount);
    });

    test('bindHost is idempotent for the same account+host and bumps the generation on a change', () async {
      final store = await _load(InMemoryOfficialRuntimeModePersistence());
      final first = await store.bindHost(
        ownerAccountId: _owner,
        hostId: _hostId,
      );
      expect(first.hostBinding!.generation, 1);
      final again = await store.bindHost(
        ownerAccountId: _owner,
        hostId: _hostId,
      );
      expect(again.hostBinding!.generation, 1);
      expect(again.updatedAtMs, first.updatedAtMs);

      final otherHost = await store.bindHost(
        ownerAccountId: _owner,
        hostId: 'https://other.example',
      );
      expect(otherHost.hostBinding!.generation, 2);
      expect(otherHost.hostBinding!.hostId, 'https://other.example');

      final otherAccount = await store.bindHost(
        ownerAccountId: 'owner-2',
        hostId: 'https://other.example',
      );
      expect(otherAccount.hostBinding!.generation, 3);
      expect(otherAccount.hostBinding!.ownerAccountId, 'owner-2');
      expect(store.hostOwnerAccountId, 'owner-2');
      expect(store.isHostBound, isTrue);
    });
  });

  group('lifecycle: logout / revoke / delete clear the host binding', () {
    test('clearHostBinding returns to local-only and the next binding uses a fresh epoch', () async {
      final store = await _load(InMemoryOfficialRuntimeModePersistence());
      await store.resolve(
        signedInAccountId: _owner,
        hostConfigured: true,
        hostId: _hostId,
      );
      expect(store.state!.hostBinding!.generation, 1);
      final writesBefore = (await store.resolve(
        signedInAccountId: _owner,
        hostConfigured: true,
        hostId: _hostId,
      )).hostBinding!.generation;
      expect(writesBefore, 1);

      final cleared = await store.clearHostBinding(
        reason: OfficialRuntimeModeReason.noAccount,
        nowMs: 7000,
      );
      expect(cleared.mode, OfficialRuntimeMode.localOnly);
      expect(cleared.reason, OfficialRuntimeModeReason.noAccount);
      expect(cleared.hostBinding, isNull);
      expect(cleared.localOwnerAccountId, 'local_device-1');
      expect(cleared.updatedAtMs, 7000);
      expect(store.hostOwnerAccountId, isNull);
      expect(store.isLocalOnly, isTrue);

      // Signing back in + host config is an explicit binding step; the old
      // host binding epoch is never reused.
      final rebound = await store.resolve(
        signedInAccountId: _owner,
        hostConfigured: true,
        hostId: _hostId,
      );
      expect(rebound.mode, OfficialRuntimeMode.hostBound);
      expect(rebound.hostBinding!.generation, 2);

      // A repeated clear for the same reason is a no-op.
      await store.clearHostBinding(reason: OfficialRuntimeModeReason.noAccount);
      final idempotent = await store.clearHostBinding(
        reason: OfficialRuntimeModeReason.noAccount,
      );
      expect(idempotent.reason, OfficialRuntimeModeReason.noAccount);
    });

    test('enterLocalOnly drops the active binding but keeps the stable local owner id', () async {
      final store = await _load(InMemoryOfficialRuntimeModePersistence());
      await store.resolve(
        signedInAccountId: _owner,
        hostConfigured: true,
        hostId: _hostId,
      );
      final local = await store.enterLocalOnly(
        reason: OfficialRuntimeModeReason.noHostConfig,
      );
      expect(local.reason, OfficialRuntimeModeReason.noHostConfig);
      expect(local.hostBinding, isNull);
      expect(local.localOwnerAccountId, 'local_device-1');

      final hostBoundAgain = await store.bindHost(
        ownerAccountId: _owner,
        hostId: _hostId,
      );
      expect(hostBoundAgain.hostBinding!.generation, 2);
      final localAgain = await store.chooseLocalOnly();
      expect(localAgain.localOwnerAccountId, 'local_device-1');
    });
  });

  group('persistence and fail-closed decoding', () {
    test('round-trips through the ClientPersistence section and keeps the local owner stable', () async {
      final client = _MemoryClientPersistence();
      final first = await _load(
        ClientPersistenceOfficialRuntimeModePersistence(client),
        newLocalOwnerId: () => 'local_first',
      );
      await first.resolve(signedInAccountId: null, hostConfigured: false);
      expect(client.writes, 1);
      final snapshot = (await client.read())!;
      expect(snapshot.keys, contains(officialRuntimeModeSection));
      final section =
          snapshot[officialRuntimeModeSection]! as Map<String, Object?>;
      expect(section['schemaVersion'], 1);
      expect(section['localOwnerId'], 'local_first');
      final rawState = section['state']! as Map<String, Object?>;
      expect(rawState['mode'], 'local_only');
      expect(rawState['reason'], 'no_account');
      expect(rawState['localOwnerAccountId'], 'local_first');
      expect(rawState['hostBinding'], isNull);

      // Reload with a different generator: the persisted local owner stays.
      final second = await _load(
        ClientPersistenceOfficialRuntimeModePersistence(client),
        newLocalOwnerId: () => 'local_second',
      );
      expect(second.isLocalOnly, isTrue);
      expect(second.localOwnerAccountId, 'local_first');
      expect(second.state!.reason, OfficialRuntimeModeReason.noAccount);

      // Bind host: the state drops the local owner but the section keeps it.
      final bound = await second.resolve(
        signedInAccountId: _owner,
        hostConfigured: true,
        hostId: _hostId,
      );
      expect(bound.isHostBound, isTrue);
      expect(bound.localOwnerAccountId, isNull);
      final boundSection =
          (await client.read())![officialRuntimeModeSection]!
              as Map<String, Object?>;
      expect(boundSection['localOwnerId'], 'local_first');
      final boundState = boundSection['state']! as Map<String, Object?>;
      expect(boundState['mode'], 'host_bound');
      expect(boundState['hostBinding'], isA<Map>());

      // Reload host-bound, then choose local-only: the same local id returns.
      final third = await _load(
        ClientPersistenceOfficialRuntimeModePersistence(client),
        newLocalOwnerId: () => 'local_third',
      );
      expect(third.isHostBound, isTrue);
      expect(third.localOwnerAccountId, isNull);
      expect(third.hostOwnerAccountId, _owner);
      expect(third.stableLocalOwnerId, 'local_first');
      final localAgain = await third.chooseLocalOnly();
      expect(localAgain.localOwnerAccountId, 'local_first');
    });

    test('unsupported schema and malformed states throw FormatException (fail closed)', () async {
      Future<void> rejects(Map<String, Object?> raw) async {
        final persistence = InMemoryOfficialRuntimeModePersistence(raw);
        await expectLater(
          OfficialRuntimeModeStore.load(persistence),
          throwsFormatException,
        );
      }

      // Unsupported schema version.
      await rejects(<String, Object?>{
        'schemaVersion': 2,
        'state': <String, Object?>{},
      });
      // Missing state.
      await rejects(<String, Object?>{'schemaVersion': 1});
      // local_only without reason/local owner or with a host binding.
      await rejects(<String, Object?>{
        'schemaVersion': 1,
        'state': <String, Object?>{
          'mode': 'local_only',
          'localOwnerAccountId': 'local_x',
          'updatedAtMs': 1,
        },
      });
      await rejects(<String, Object?>{
        'schemaVersion': 1,
        'state': <String, Object?>{
          'mode': 'local_only',
          'reason': 'user_local_only',
          'updatedAtMs': 1,
        },
      });
      await rejects(<String, Object?>{
        'schemaVersion': 1,
        'state': <String, Object?>{
          'mode': 'local_only',
          'reason': 'user_local_only',
          'localOwnerAccountId': 'local_x',
          'hostBinding': <String, Object?>{
            'ownerAccountId': _owner,
            'hostId': _hostId,
            'generation': 1,
            'boundAtMs': 1,
          },
          'updatedAtMs': 1,
        },
      });
      // host_bound with a reason / local owner / missing binding.
      await rejects(<String, Object?>{
        'schemaVersion': 1,
        'state': <String, Object?>{
          'mode': 'host_bound',
          'localOwnerAccountId': 'local_x',
          'hostBinding': <String, Object?>{
            'ownerAccountId': _owner,
            'hostId': _hostId,
            'generation': 1,
            'boundAtMs': 1,
          },
          'updatedAtMs': 1,
        },
      });
      await rejects(<String, Object?>{
        'schemaVersion': 1,
        'state': <String, Object?>{
          'mode': 'host_bound',
          'reason': 'no_account',
          'hostBinding': <String, Object?>{
            'ownerAccountId': _owner,
            'hostId': _hostId,
            'generation': 1,
            'boundAtMs': 1,
          },
          'updatedAtMs': 1,
        },
      });
      await rejects(<String, Object?>{
        'schemaVersion': 1,
        'state': <String, Object?>{'mode': 'host_bound', 'updatedAtMs': 1},
      });
      // Unknown mode / reason / malformed binding generation.
      await rejects(<String, Object?>{
        'schemaVersion': 1,
        'state': <String, Object?>{'mode': 'standalone', 'updatedAtMs': 1},
      });
      await rejects(<String, Object?>{
        'schemaVersion': 1,
        'localOwnerId': 'local_other',
        'state': <String, Object?>{
          'mode': 'local_only',
          'reason': 'no_account',
          'localOwnerAccountId': 'local_x',
          'updatedAtMs': 1,
        },
      });
      await rejects(<String, Object?>{
        'schemaVersion': 1,
        'lastHostBindingGeneration': 0,
        'state': <String, Object?>{
          'mode': 'host_bound',
          'hostBinding': <String, Object?>{
            'ownerAccountId': _owner,
            'hostId': _hostId,
            'generation': 2,
            'boundAtMs': 1,
          },
          'updatedAtMs': 1,
        },
      });
      await rejects(<String, Object?>{
        'schemaVersion': 1,
        'state': <String, Object?>{
          'mode': 'host_bound',
          'hostBinding': <String, Object?>{
            'ownerAccountId': _owner,
            'hostId': _hostId,
            'generation': 0,
            'boundAtMs': 1,
          },
          'updatedAtMs': 1,
        },
      });
      // A non-object section is invalid as well.
      await expectLater(
        OfficialRuntimeModeStore.load(
          InMemoryOfficialRuntimeModePersistence(<String, Object?>{
            'schemaVersion': 1,
            'state': 'host_bound',
          }),
        ),
        throwsFormatException,
      );
    });

    test('a failed write leaves the in-memory mode unchanged and can be retried', () async {
      final inner = InMemoryOfficialRuntimeModePersistence();
      final persistence = _FailingModePersistence(inner);
      final store = await _load(persistence);
      await store.resolve(signedInAccountId: null, hostConfigured: false);
      expect(store.isLocalOnly, isTrue);
      expect(inner.writeAttempts, 1);

      persistence.failNextWrite = true;
      await expectLater(
        store.resolve(
          signedInAccountId: _owner,
          hostConfigured: true,
          hostId: _hostId,
        ),
        throwsStateError,
      );
      // Memory still reports the last successfully persisted state.
      expect(store.isLocalOnly, isTrue);
      expect(store.state!.reason, OfficialRuntimeModeReason.noAccount);
      expect(inner.writeAttempts, 1);

      final bound = await store.resolve(
        signedInAccountId: _owner,
        hostConfigured: true,
        hostId: _hostId,
      );
      expect(bound.isHostBound, isTrue);
      expect(inner.writeAttempts, 2);
      final reloaded = await _load(inner);
      expect(reloaded.isHostBound, isTrue);
      expect(reloaded.hostOwnerAccountId, _owner);
    });

    test('resolve skips redundant writes when signals are unchanged', () async {
      final persistence = InMemoryOfficialRuntimeModePersistence();
      final store = await _load(persistence, nowMs: () => 1000);
      await store.resolve(signedInAccountId: _owner, hostConfigured: false);
      expect(persistence.writeAttempts, 1);
      final again = await store.resolve(
        signedInAccountId: _owner,
        hostConfigured: false,
      );
      expect(again.updatedAtMs, 1000);
      expect(persistence.writeAttempts, 1);

      await store.resolve(
        signedInAccountId: _owner,
        hostConfigured: true,
        hostId: _hostId,
      );
      expect(persistence.writeAttempts, 2);
      await store.resolve(
        signedInAccountId: _owner,
        hostConfigured: true,
        hostId: _hostId,
      );
      expect(persistence.writeAttempts, 2);
    });
  });

  group('state invariants', () {
    test('mode parse and reason parse reject unknown wire values', () {
      expect(OfficialRuntimeMode.parse('host_bound'), OfficialRuntimeMode.hostBound);
      expect(OfficialRuntimeMode.parse('local_only'), OfficialRuntimeMode.localOnly);
      expect(
        OfficialRuntimeModeReason.parse('no_account'),
        OfficialRuntimeModeReason.noAccount,
      );
      expect(
        OfficialRuntimeModeReason.parse('no_host_config'),
        OfficialRuntimeModeReason.noHostConfig,
      );
      expect(
        OfficialRuntimeModeReason.parse('user_local_only'),
        OfficialRuntimeModeReason.userLocalOnly,
      );
      expect(() => OfficialRuntimeMode.parse('local'), throwsFormatException);
      expect(
        () => OfficialRuntimeModeReason.parse('offline'),
        throwsFormatException,
      );
    });

    test('officialIsLocalOnly treats an absent guard as host-bound', () {
      expect(officialIsLocalOnly(null), isFalse);
      expect(officialIsLocalOnly(() => false), isFalse);
      expect(officialIsLocalOnly(() => true), isTrue);
    });
  });
}
