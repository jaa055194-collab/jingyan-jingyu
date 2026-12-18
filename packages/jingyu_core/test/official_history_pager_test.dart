// R3/G3b PR2 core tests: first-screen + loadOlder paging over complete turns.
//
// Synthetic complete turns T001..T120 only. No host, DSH runtime, WebView or
// real history content is involved; the fixture integration uses the same
// scenario shape.

import 'package:jingyu_core/official_session.dart';
import 'package:test/test.dart';

const String _owner = 'owner-1';
const String _aiAccount = 'ai-account-1';

OfficialHistoryTurn _turn(int number) => OfficialHistoryTurn(
  userMessageId: 'u-${number.toString().padLeft(3, '0')}',
  assistantMessageId: 'a-${number.toString().padLeft(3, '0')}',
  userSeq: number * 2 - 1,
  assistantSeq: number * 2,
  userText: 'T${number.toString().padLeft(3, '0')} 用户',
  assistantText: 'T${number.toString().padLeft(3, '0')} 回复',
  userSenderId: _owner,
  assistantSenderId: _aiAccount,
);

List<OfficialHistoryTurn> _turns(int count) => <OfficialHistoryTurn>[
  for (var i = 1; i <= count; i++) _turn(i),
];

OfficialHistorySeed _seedFor(List<OfficialHistoryTurn> turns) =>
    buildOfficialHistorySeed(
      metadata: OfficialHistorySeedMetadata(
        ownerAccountId: _owner,
        aiProfileId: 'profile-1',
        aiAccountId: _aiAccount,
        aiDisplayName: '小鲸',
        conversationId: 'conv-1',
        personaVersion: 1,
        authGeneration: 1,
        sessionGeneration: 1,
        importBatchId: 'batch-1',
        sourceCutoffSeq: 241,
        sourceRevision: 1,
        bindingDigest: 'b' * 64,
      ),
      turns: turns,
    );

void main() {
  group('120 complete turns', () {
    late OfficialHistoryPager pager;
    setUp(() => pager = OfficialHistoryPager(turns: _turns(120)));

    test('first screen loads the newest 25 complete turns (50 counted messages, turn/start spans)', () {
      final first = pager.firstScreen;
      expect(first.outcome, OfficialHistoryPageOutcome.loaded);
      expect(first.addedTurns, 25);
      expect(first.firstTurnNumber, 96);
      expect(first.lastTurnNumber, 120);
      expect(first.turns.first.userText, 'T096 用户');
      expect(first.turns.last.assistantText, 'T120 回复');
      expect(pager.loadedTurnCount, 25);
      expect(pager.loadedMessageCount, 50);
      expect(pager.loadedTurnStartCount, 25);
      expect(pager.loadedTurnStartCount, greaterThanOrEqualTo(2));
      expect(pager.hasOlder, isTrue);
      expect(pager.exhausted, isFalse);
      expect(pager.firstLoadedTurnNumber, 96);
      expect(pager.lastLoadedTurnNumber, 120);

      // The first-screen seed events contain 25 turn/start events and 50
      // message events: complete turns only, in ascending order.
      final seed = _seedFor(first.turns);
      expect(
        seed.events.where((e) => e.type == OfficialHistorySeedContract.turnStart),
        hasLength(25),
      );
      expect(
        seed.events.where((e) => e.type == OfficialHistorySeedContract.message),
        hasLength(50),
      );
    });

    test('loadOlder walks 25/25/25/20 turns to the first turn without duplicates', () {
      final page1 = pager.loadOlder();
      expect(page1.outcome, OfficialHistoryPageOutcome.loaded);
      expect(page1.addedTurns, 25);
      expect(page1.firstTurnNumber, 71);
      expect(page1.lastTurnNumber, 95);
      expect(page1.turns.first.userText, 'T071 用户');
      expect(page1.turns.last.userText, 'T095 用户');
      expect(pager.firstLoadedTurnNumber, 71);
      expect(pager.hasOlder, isTrue);

      final page2 = pager.loadOlder();
      expect(page2.addedTurns, 25);
      expect(page2.firstTurnNumber, 46);
      expect(page2.lastTurnNumber, 70);
      expect(pager.firstLoadedTurnNumber, 46);

      final page3 = pager.loadOlder();
      expect(page3.addedTurns, 25);
      expect(page3.firstTurnNumber, 21);
      expect(page3.lastTurnNumber, 45);
      expect(pager.firstLoadedTurnNumber, 21);

      final page4 = pager.loadOlder();
      expect(page4.outcome, OfficialHistoryPageOutcome.loaded);
      expect(page4.addedTurns, 20);
      expect(page4.firstTurnNumber, 1);
      expect(page4.lastTurnNumber, 20);
      expect(page4.turns.first.userText, 'T001 用户');
      expect(pager.exhausted, isTrue);
      expect(pager.hasOlder, isFalse);
      expect(pager.firstLoadedTurnNumber, 1);
      expect(pager.lastLoadedTurnNumber, 120);
      expect(pager.loadedTurnCount, 120);
      expect(pager.loadedMessageCount, 240);

      // First and last turn are present exactly once, in ascending order.
      final loaded = pager.loadedTurns;
      expect(loaded.first.userMessageId, 'u-001');
      expect(loaded.last.assistantMessageId, 'a-120');
      expect(loaded.map((t) => t.userMessageId).toSet(), hasLength(120));
      expect(loaded.map((t) => t.assistantMessageId).toSet(), hasLength(120));
      for (var i = 1; i <= 120; i++) {
        expect(pager.countTurnsWithSourceId('u-${i.toString().padLeft(3, '0')}'), 1);
        expect(pager.countTurnsWithSourceId('a-${i.toString().padLeft(3, '0')}'), 1);
      }
      for (var i = 1; i < loaded.length; i++) {
        expect(loaded[i].userSeq, greaterThan(loaded[i - 1].userSeq));
      }
    });

    test('duplicate/loop-back loadOlder at the start is idempotent', () {
      for (var i = 0; i < 4; i++) {
        expect(pager.loadOlder().outcome, OfficialHistoryPageOutcome.loaded);
      }
      final before = pager.loadedTurns.length;
      final duplicate = pager.loadOlder();
      expect(duplicate.outcome, OfficialHistoryPageOutcome.exhausted);
      expect(duplicate.addedTurns, 0);
      expect(duplicate.turns, isEmpty);
      expect(pager.loadedTurns.length, before);
      expect(pager.firstLoadedTurnNumber, 1);
      expect(pager.lastLoadedTurnNumber, 120);
      // A repeated call stays idempotent and never duplicates a turn.
      expect(pager.loadOlder().outcome, OfficialHistoryPageOutcome.exhausted);
      expect(pager.loadedTurnCount, 120);
    });

    test('a failed older page leaves the cursor untouched and retry loads the same page', () {
      final fresh = OfficialHistoryPager(turns: _turns(120));
      final before = fresh.firstLoadedTurnNumber;
      final failed = fresh.loadOlder(fail: true);
      expect(failed.outcome, OfficialHistoryPageOutcome.failed);
      expect(failed.addedTurns, 0);
      expect(failed.turns, isEmpty);
      expect(fresh.firstLoadedTurnNumber, before);
      expect(fresh.hasOlder, isTrue);

      final retried = fresh.loadOlder();
      expect(retried.outcome, OfficialHistoryPageOutcome.loaded);
      expect(retried.firstTurnNumber, 71);
      expect(retried.lastTurnNumber, 95);
      expect(retried.addedTurns, 25);
      expect(fresh.firstLoadedTurnNumber, 71);
      expect(fresh.loadedTurnCount, 50);

      // A failure on a later page behaves the same way.
      expect(fresh.loadOlder(fail: true).outcome, OfficialHistoryPageOutcome.failed);
      expect(fresh.firstLoadedTurnNumber, 71);
      final next = fresh.loadOlder();
      expect(next.firstTurnNumber, 46);
      expect(next.lastTurnNumber, 70);
      expect(fresh.firstLoadedTurnNumber, 46);
    });
  });

  group('smaller histories and validation', () {
    test('a history shorter than the first screen is fully loaded at once', () {
      final pager = OfficialHistoryPager(turns: _turns(5));
      expect(pager.loadedTurnCount, 5);
      expect(pager.loadedMessageCount, 10);
      expect(pager.exhausted, isTrue);
      expect(pager.firstLoadedTurnNumber, 1);
      expect(pager.lastLoadedTurnNumber, 5);
      expect(pager.loadOlder().outcome, OfficialHistoryPageOutcome.exhausted);
    });

    test('a 30-turn history loads 25 then 5', () {
      final pager = OfficialHistoryPager(turns: _turns(30));
      expect(pager.firstLoadedTurnNumber, 6);
      expect(pager.lastLoadedTurnNumber, 30);
      final older = pager.loadOlder();
      expect(older.firstTurnNumber, 1);
      expect(older.lastTurnNumber, 5);
      expect(older.addedTurns, 5);
      expect(pager.exhausted, isTrue);
      expect(pager.loadedTurnCount, 30);
    });

    test('an empty history loads an empty first screen', () {
      final pager = OfficialHistoryPager(turns: const <OfficialHistoryTurn>[]);
      expect(pager.loadedTurnCount, 0);
      expect(pager.loadedMessageCount, 0);
      expect(pager.exhausted, isTrue);
      expect(pager.firstScreen.addedTurns, 0);
      expect(pager.firstLoadedTurnNumber, 0);
      expect(pager.lastLoadedTurnNumber, 0);
      expect(pager.loadOlder().outcome, OfficialHistoryPageOutcome.exhausted);
    });

    test('invalid page sizes fail closed', () {
      expect(
        () => OfficialHistoryPager(turns: _turns(2), firstScreenTurns: 0),
        throwsFormatException,
      );
      expect(
        () => OfficialHistoryPager(turns: _turns(2), loadOlderTurns: 0),
        throwsFormatException,
      );
    });
  });
}
