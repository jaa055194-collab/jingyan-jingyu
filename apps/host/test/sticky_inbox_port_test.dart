/// FR-56 ↔ CR-12 分层端口回归测试。
///
/// M06 的 ProposalInboxService 只依赖本模块定义的 [StickyInboxPort]；M09
/// StickyNoteService 实现该端口。这里用替换实现证明：
/// * list/decide 通过三个事务内端口方法聚合与裁决，不依赖 M09 具体类；
/// * 缺省 sticky 为 null 时，旧构造器/旧三类收件箱行为不受影响；
/// * 真实便利贴服务满足端口契约（默认装配可继续直接注入）。
library;

import 'dart:io';

import 'package:jingyu_core/jingyu_core.dart';
import 'package:jingyu_host/src/accounts/accounts_migrations.dart';
import 'package:jingyu_host/src/ai/companion/about_me.dart';
import 'package:jingyu_host/src/ai/companion/commitments.dart';
import 'package:jingyu_host/src/ai/companion/companion_migrations.dart';
import 'package:jingyu_host/src/ai/companion/diary.dart';
import 'package:jingyu_host/src/ai/companion/proposal_inbox.dart';
import 'package:jingyu_host/src/creative/sticky/sticky_migrations.dart';
import 'package:jingyu_host/src/creative/sticky/sticky_service.dart';
import 'package:jingyu_host/src/models/ai_identity.dart';
import 'package:jingyu_host/src/storage/cipher.dart';
import 'package:jingyu_host/src/storage/database.dart';
import 'package:jingyu_host/src/storage/migrations.dart';
import 'package:jingyu_host/src/storage/sqlite_database.dart';
import 'package:test/test.dart';

final class _FakeStickyInboxPort implements StickyInboxPort {
  int expireCalls = 0;
  int pendingCalls = 0;
  int decideCalls = 0;
  String? lastDecision;

  static const Map<String, Object?> note = <String, Object?>{
    'id': 'note-1',
    'kind': 'todo',
    'text': '待办：端口替换',
    'revision': 1,
    'dueAt': null,
    'createdAt': '2026-11-29T02:00:00.000Z',
    'proposalExpiresAt': '2026-12-06T02:00:00.000Z',
  };

  @override
  Future<void> expireCandidatesInTransaction(
    Tx tx, {
    required String ownerAccountId,
    required String aiAccountId,
    required DateTime now,
  }) async {
    expireCalls++;
  }

  @override
  Future<Result<List<Map<String, Object?>>>> pendingForInboxInTransaction(
    Tx tx, {
    required String ownerAccountId,
    required String aiAccountId,
  }) async {
    pendingCalls++;
    return Ok(List<Map<String, Object?>>.unmodifiable([note]));
  }

  @override
  Future<Result<Map<String, Object?>>> decideInTransaction(
    Tx tx, {
    required String ownerAccountId,
    required String aiAccountId,
    required String noteId,
    required String decision,
    required DateTime now,
  }) async {
    decideCalls++;
    lastDecision = decision;
    return Ok(<String, Object?>{
      'note': {...note, 'id': noteId, 'status': 'confirmed'},
      'boardRevision': 1,
    });
  }
}

void main() {
  late Directory dir;
  late SqliteDatabase db;
  late AesGcmColumnCipher cipher;
  late FakeClock clock;
  late AboutMeService aboutMe;
  late DiaryService diary;
  late CommitmentService commitments;

  ProposalInboxService inbox({StickyInboxPort? sticky}) => ProposalInboxService(
    database: db,
    aboutMe: aboutMe,
    diary: diary,
    commitments: commitments,
    sticky: sticky,
    clock: clock,
  );

  setUp(() async {
    dir = await Directory.systemTemp.createTemp('sticky-inbox-port-');
    db = await SqliteDatabase.open(
      '${dir.path}/host.sqlite',
      migrations: [
        ...allMigrations,
        ...accountsMigrations,
        aiIdentityMigration,
        companionMigration,
        stickyNoteMigration,
      ],
    );
    cipher = AesGcmColumnCipher(List<int>.generate(32, (i) => i + 1));
    clock = FakeClock(DateTime.utc(2026, 11, 29, 2));
    await db.execute('''INSERT INTO account
(id,display_name,kind,is_admin,disabled,password_hash,failed_passwords,locked_until)
VALUES('owner','Owner','human',0,0,'test',0,0)''');
    await db.execute(
      "INSERT INTO account VALUES('ai-account','小鲸','ai',0,0,NULL,0,0)",
    );
    await db.execute("INSERT INTO ai_operator VALUES('ai-account','owner')");
    await db.execute("INSERT INTO ai_profile VALUES('profile','ai-account')");
    aboutMe = AboutMeService(database: db, cipher: cipher, clock: clock);
    diary = DiaryService(database: db, cipher: cipher, clock: clock);
    commitments = CommitmentService(database: db, cipher: cipher, clock: clock);
  });

  tearDown(() async {
    cipher.dispose();
    await db.close();
    await dir.delete(recursive: true);
  });

  test(
    'ProposalInboxService aggregates and decides through the replaceable port only',
    () async {
      final port = _FakeStickyInboxPort();
      final service = inbox(sticky: port);
      final listed = await service.list(
        ownerAccountId: 'owner',
        aiAccountId: 'ai-account',
      );
      expect(listed.isOk, isTrue, reason: '${listed.failureOrNull}');
      expect(port.expireCalls, 1);
      expect(port.pendingCalls, 1);
      final items = (listed.value['items']! as List)
          .map((raw) => (raw as Map).cast<String, Object?>())
          .toList();
      expect(items, hasLength(1));
      expect(items.single['type'], 'sticky_candidate');
      expect(items.single['itemId'], 'sticky_candidate:note-1');
      expect(items.single['title'], '她提议生成便利贴：待办：端口替换');
      expect((items.single['metadata']! as Map)['noteId'], 'note-1');

      final decided = await service.decide(
        ownerAccountId: 'owner',
        aiAccountId: 'ai-account',
        itemId: 'sticky_candidate:note-1',
        decision: 'approve',
      );
      expect(decided.isOk, isTrue, reason: '${decided.failureOrNull}');
      expect(port.decideCalls, 1);
      expect(port.lastDecision, 'approve');
      expect((decided.value['note']! as Map)['status'], 'confirmed');
    },
  );

  test('omitting sticky preserves the old three-type inbox contract', () async {
    final service = inbox();
    final listed = await service.list(
      ownerAccountId: 'owner',
      aiAccountId: 'ai-account',
    );
    expect(listed.isOk, isTrue, reason: '${listed.failureOrNull}');
    expect(listed.value['items'], isEmpty);
    expect(listed.value['counts'], {
      'about_me': 0,
      'diary_share': 0,
      'commitment_candidate': 0,
      'sticky_candidate': 0,
    });
    expect(
      (await service.decide(
        ownerAccountId: 'owner',
        aiAccountId: 'ai-account',
        itemId: 'sticky_candidate:note-1',
        decision: 'approve',
      )).failureOrNull?.code,
      FailureCode.invalidArgument,
    );
  });

  test('the concrete CR-12 service implements the companion port', () async {
    final concrete = StickyNoteService(
      database: db,
      cipher: cipher,
      clock: clock,
    );
    expect(concrete, isA<StickyInboxPort>());
    expect(inbox(sticky: concrete).sticky, same(concrete));
  });
}
