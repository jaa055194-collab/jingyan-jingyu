/// R3/A4-1 HTTP 路由契约：旧上传预检/记用量与真实上传共用配额账本，
/// `/lifecycle/quota` 返回真实用量、在途预占、80% 告警与阈值事件。
library;

import 'dart:io';

import 'package:jingyu_core/jingyu_core.dart';
import 'package:jingyu_host/src/lifecycle/departure.dart';
import 'package:jingyu_host/src/lifecycle/export.dart';
import 'package:jingyu_host/src/lifecycle/import.dart';
import 'package:jingyu_host/src/lifecycle/lifecycle_migrations.dart';
import 'package:jingyu_host/src/lifecycle/lifecycle_module.dart';
import 'package:jingyu_host/src/lifecycle/quota.dart';
import 'package:jingyu_host/src/lifecycle/quota_ledger.dart';
import 'package:jingyu_host/src/lifecycle/quota_migrations.dart';
import 'package:jingyu_host/src/lifecycle/quota_service.dart';
import 'package:jingyu_host/src/lifecycle/sqlite_quota_store.dart';
import 'package:jingyu_host/src/messages/messages_migrations.dart';
import 'package:jingyu_host/src/storage/migrations.dart';
import 'package:jingyu_host/src/storage/sqlite_database.dart';
import 'package:jingyu_host_kit/jingyu_host_kit.dart';
import 'package:jingyu_protocol/jingyu_protocol.dart';
import 'package:test/test.dart';

class _Stub extends HostModule {
  _Stub(this.name);
  @override
  final String name;
}

Principal? _principalFor(HostRequest request) {
  switch (request.headers['authorization']) {
    case 'Bearer token-a':
      return const Principal(accountId: 'a', deviceId: 'da');
    case 'Bearer token-b':
      return const Principal(accountId: 'b', deviceId: 'db');
    default:
      return null;
  }
}

void main() {
  late Directory dir;
  late SqliteDatabase db;
  late FakeClock clock;
  late QuotaLedger ledger;
  late Registry registry;
  late Pipeline pipeline;

  setUp(() async {
    dir = await Directory.systemTemp.createTemp('jingyu-quota-http-');
    clock = FakeClock(DateTime.utc(2026, 12, 20, 12));
    db = await SqliteDatabase.open(
      '${dir.path}/host.sqlite',
      migrations: [
        ...allMigrations,
        ...messagesMigrations,
        ...lifecycleMigrations,
        ...quotaMigrations,
      ],
    );
    ledger = QuotaLedger(
      database: db,
      clock: clock,
      quotaBytes: 1000,
      diskProbe: () async => (freeBytes: 1 << 40, totalBytes: 1 << 40),
    );
    registry = Registry();
    registry.register(_Stub('storage'));
    registry.register(_Stub('messages'));
    registry.register(
      LifecycleModule(
        clock: clock,
        quota: QuotaService(
          store: SqliteQuotaStore(database: db, clock: clock),
          ledger: ledger,
        ),
        exportService: ExportService(
          source: InMemoryExportSource(),
          clock: clock,
        ),
        importService: ImportService(),
        departure: DepartureService(
          store: InMemoryDepartureStore(),
          clock: clock,
        ),
      ),
    );
    await registry.boot();
    pipeline = Pipeline(
      router: registry.router,
      authenticate: (request) async => _principalFor(request),
    );
  });

  tearDown(() async {
    await registry.shutdown();
    await db.close();
    await dir.delete(recursive: true);
  });

  Map<String, String> bearer(String token) => {'authorization': 'Bearer $token'};

  Future<HostResponse> get(String path, {String? token}) => pipeline.handle(
    HostRequest(
      method: 'GET',
      path: path,
      headers: token == null ? const {} : bearer(token),
    ),
  );

  Future<HostResponse> post(String path, {String? token, Object? body}) =>
      pipeline.handle(
        HostRequest(
          method: 'POST',
          path: path,
          headers: token == null ? const {} : bearer(token),
          body: body,
        ),
      );

  test('quota 状态返回真实用量、在途预占、告警与阈值事件（owner 隔离）', () async {
    final initial = await get(Routes.lifecycleQuota, token: 'token-a');
    expect(initial.status, 200);
    expect(initial.json, {
      'usedBytes': 0,
      'quotaBytes': 1000,
      'reservedBytes': 0,
      'quotaWarning': false,
      'diskWarning': false,
      'diskFreeBytes': 1 << 40,
      'diskTotalBytes': 1 << 40,
      'alerts': <Object?>[],
    });

    final preview = await post(
      Routes.lifecycleUploadPreview,
      token: 'token-a',
      body: {'kind': 'file', 'uploadBytes': 850},
    );
    expect(preview.status, 200);
    final permitId = (preview.json as Map)['permitId'] as String;
    final during = await get(Routes.lifecycleQuota, token: 'token-a');
    final duringJson = during.json as Map;
    expect(duringJson['usedBytes'], 0);
    expect(duringJson['reservedBytes'], 850);
    expect(duringJson['quotaWarning'], isTrue);

    final commit = await post(
      Routes.lifecycleUploadCommit,
      token: 'token-a',
      body: {'permitId': permitId},
    );
    expect(commit.status, 200);
    expect((commit.json as Map)['countedBytes'], 850);
    expect((commit.json as Map)['usedBytes'], 850);
    expect((commit.json as Map)['reservedBytes'], 0);

    final after = (await get(Routes.lifecycleQuota, token: 'token-a')).json
        as Map;
    expect(after['usedBytes'], 850);
    expect(after['reservedBytes'], 0);
    expect(after['quotaWarning'], isTrue);
    final alerts = after['alerts'] as List;
    expect(alerts, hasLength(1));
    expect((alerts.single as Map)['threshold'], 'warning_80');
    expect((alerts.single as Map)['usedBytes'], 850);

    final other = (await get(Routes.lifecycleQuota, token: 'token-b')).json
        as Map;
    expect(other['usedBytes'], 0);
    expect(other['alerts'], isEmpty);
  });

  test('满额后旧路由同样拦截 >50 MiB 新文件，且文本/小文件仍可记账', () async {
    // Fill the account to 100% through the shared ledger.
    final reserve = await ledger.reserveCompat(
      ownerAccountId: 'a',
      permitId: 'seed',
      kind: UploadKind.file,
      declaredBytes: 1000,
    );
    expect(reserve.isOk, isTrue);
    expect(
      (await ledger.settleCompat(
        ownerAccountId: 'a',
        permitId: 'seed',
        kind: UploadKind.file,
        actualBytes: 1000,
      )).isOk,
      isTrue,
    );

    final big = await post(
      Routes.lifecycleUploadPreview,
      token: 'token-a',
      body: {'kind': 'file', 'uploadBytes': 50 * 1024 * 1024 + 1},
    );
    expect(big.status, isNot(200));
    expect(big.json, containsPair('error', 'budget_exhausted'));

    final small = await post(
      Routes.lifecycleUploadPreview,
      token: 'token-a',
      body: {'kind': 'file', 'uploadBytes': 10},
    );
    expect(small.status, 200);
    final smallCommit = await post(
      Routes.lifecycleUploadCommit,
      token: 'token-a',
      body: {'permitId': (small.json as Map)['permitId']},
    );
    expect(smallCommit.status, 200);
    expect((smallCommit.json as Map)['usedBytes'], 1010);

    final text = await post(
      Routes.lifecycleUploadPreview,
      token: 'token-a',
      body: {'kind': 'text', 'uploadBytes': 50 * 1024 * 1024},
    );
    expect(text.status, 200);
    final textCommit = await post(
      Routes.lifecycleUploadCommit,
      token: 'token-a',
      body: {'permitId': (text.json as Map)['permitId']},
    );
    expect(textCommit.status, 200);
    final after = (await get(Routes.lifecycleQuota, token: 'token-a')).json
        as Map;
    expect(after['usedBytes'], 1010, reason: '文字不计聊天配额');
    expect(
      (after['alerts'] as List).map((a) => (a as Map)['threshold']),
      containsAll(['warning_80', 'full_100']),
    );
  });

  test('预占超时后提交被拒且释放，不产生用量', () async {
    final preview = await post(
      Routes.lifecycleUploadPreview,
      token: 'token-a',
      body: {'kind': 'file', 'uploadBytes': 400},
    );
    expect(preview.status, 200);
    final permitId = (preview.json as Map)['permitId'] as String;
    clock.advance(const Duration(minutes: 16));

    final commit = await post(
      Routes.lifecycleUploadCommit,
      token: 'token-a',
      body: {'permitId': permitId},
    );
    expect(commit.status, isNot(200));
    final after = (await get(Routes.lifecycleQuota, token: 'token-a')).json
        as Map;
    expect(after['usedBytes'], 0);
    expect(after['reservedBytes'], 0);
  });
}
