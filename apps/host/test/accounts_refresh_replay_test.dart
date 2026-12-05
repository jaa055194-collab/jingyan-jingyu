@Timeout(Duration(minutes: 5))
library;

import 'dart:convert';

import 'package:crypto/crypto.dart';
import 'package:jingyu_core/jingyu_core.dart';
import 'package:jingyu_host/src/accounts/accounts_migrations.dart';
import 'package:jingyu_host/src/accounts/accounts_sql_store.dart';
import 'package:jingyu_host/src/accounts/accounts_store.dart';
import 'package:jingyu_host/src/accounts/db_authenticator.dart';
import 'package:jingyu_host/src/accounts/device_service.dart';
import 'package:jingyu_host/src/accounts/password_hasher.dart';
import 'package:jingyu_host/src/storage/migrations.dart';
import 'package:jingyu_host/src/storage/sqlite_database.dart';
import 'package:test/test.dart';

/// Fast deterministic hasher; counts verifications so the invalid-account
/// dummy-verification path can be observed.
class _FastHasher extends PasswordHasher {
  int verifications = 0;

  @override
  Future<String> hashAsync(String password) async =>
      'fixture:${sha256.convert(utf8.encode(password))}';

  @override
  Future<bool> verifyAsync(String password, String hash) async {
    verifications++;
    return hash == 'fixture:${sha256.convert(utf8.encode(password))}';
  }
}

void main() {
  const password = 'replay-test-password';

  Future<({AccountsDomain domain, FakeClock clock, _FastHasher hasher})>
  openMemory() async {
    final clock = FakeClock(DateTime.utc(2026, 12, 5, 12));
    final hasher = _FastHasher();
    final domain = AccountsDomain(
      store: InMemoryAccountsStore(),
      clock: clock,
      hasher: hasher,
    );
    return (domain: domain, clock: clock, hasher: hasher);
  }

  Future<({AccountsDomain domain, FakeClock clock, _FastHasher hasher})>
  openSqlite(SqliteDatabase database) async {
    final clock = FakeClock(DateTime.utc(2026, 12, 5, 12));
    final hasher = _FastHasher();
    final domain = AccountsDomain(
      store: SqlAccountsStore(database),
      clock: clock,
      hasher: hasher,
    );
    await domain.store.snapshot();
    return (domain: domain, clock: clock, hasher: hasher);
  }

  Future<DeviceTokens> login(AccountsDomain domain) async {
    final admin = await domain.bootstrapAdmin(
      displayName: 'Root',
      password: password,
    );
    final tokens = await domain.login(
      admin.valueOrNull!,
      password,
      deviceName: 'Replay device',
    );
    return tokens.valueOrNull!;
  }

  test('memory: reusing a rotated refresh token revokes the device', () async {
    final opened = await openMemory();
    final domain = opened.domain;
    final tokens = await login(domain);

    final rotated = await domain.refresh(tokens.refreshToken);
    expect(rotated.isOk, isTrue);
    expect(rotated.valueOrNull!.refreshToken, isNot(tokens.refreshToken));

    final replay = await domain.refresh(tokens.refreshToken);
    expect(replay.isErr, isTrue);
    expect(replay.failureOrNull!.code, FailureCode.unauthenticated);

    final snapshot = await domain.store.snapshot();
    expect(snapshot.devices, isEmpty);
    final entries = (domain.store as InMemoryAccountsStore).auditEntries;
    expect(
      entries.where((entry) => entry.action == 'auth.refresh.replay'),
      hasLength(1),
    );

    final rotatedAgain = await domain.refresh(rotated.valueOrNull!.refreshToken);
    expect(rotatedAgain.isErr, isTrue);
  });

  test('SQLite: replay history persists across store instances', () async {
    final database = await SqliteDatabase.open(
      ':memory:',
      migrations: [...allMigrations, ...accountsMigrations],
    );
    addTearDown(database.close);
    final first = await openSqlite(database);
    final tokens = await login(first.domain);
    final rotated = await first.domain.refresh(tokens.refreshToken);
    expect(rotated.isOk, isTrue);

    // A fresh store/domain on the same database must still see the used hash.
    final second = await openSqlite(database);
    final replay = await second.domain.refresh(tokens.refreshToken);
    expect(replay.isErr, isTrue);
    final snapshot = await second.domain.store.snapshot();
    expect(snapshot.devices, isEmpty);
  });

  test('refresh is rejected after seven idle days', () async {
    final opened = await openMemory();
    final tokens = await login(opened.domain);
    opened.clock.advance(const Duration(days: 8));
    final idle = await opened.domain.refresh(tokens.refreshToken);
    expect(idle.isErr, isTrue);
    expect(idle.failureOrNull!.code, FailureCode.unauthenticated);
    // Idle expiry does not revoke the device; a fresh login replaces it.
    final snapshot = await opened.domain.store.snapshot();
    expect(snapshot.devices, hasLength(1));
  });

  test('refresh activity resets the idle window', () async {
    final opened = await openMemory();
    final tokens = await login(opened.domain);
    opened.clock.advance(const Duration(days: 6));
    final rotated = await opened.domain.refresh(tokens.refreshToken);
    expect(rotated.isOk, isTrue);
    opened.clock.advance(const Duration(days: 6));
    final rotatedAgain = await opened.domain.refresh(
      rotated.valueOrNull!.refreshToken,
    );
    expect(rotatedAgain.isOk, isTrue);
  });

  test('unknown account login performs a dummy verification', () async {
    final opened = await openMemory();
    final result = await opened.domain.login(
      AccountId.parse('AAAAAAAAAAAAAAAAAAAAAA'),
      password,
      deviceName: 'Unknown device',
    );
    expect(result.isErr, isTrue);
    expect(result.failureOrNull!.code, FailureCode.unauthenticated);
    expect(opened.hasher.verifications, 1);
  });
}