import 'dart:convert';
import 'dart:io';

import 'package:client_flutter/app/runtime.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:jingyu_protocol/jingyu_protocol.dart';

/// R3/M4 PR2: the unified search/notification locate uses three states
/// (locating -> shown / unavailable) and only advances the read position to what
/// was actually displayed. The chat pane is not mounted here: the test plays the
/// pane's part by calling the same public callbacks the real ChatPane calls.
const _g = 'g-group';
const _h = 'h-group';
const _platform = 'jingyu/platform';
const _channel = MethodChannel(_platform);

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  HttpOverrides.global = null;

  test('locating pauses reading; shown commits through the target; arrivals '
      'never pass the ceiling until the newest edge', () async {
    final host = await _Host.start();
    host.addRows(_g, 1, 80);
    final runtime = await host.open();
    try {
      runtime.setChatVisible(true);
      await runtime.selectConversation(_g);
      await _waitFor(() => runtime.shell.readSeqFor(_g) == 80);
      await _waitFor(
        () =>
            host.acks.length == 1 &&
            runtime.shell.pendingReadReceiptFor(_g) == 0,
      );
      expect(host.acks.single, (_g, 80));

      // New rows arrive while the chat is not visible: they stay unread.
      runtime.setChatVisible(false);
      host.addRows(_g, 81, 120);
      await runtime.refreshConversations();
      expect(runtime.shell.lastSeqFor(_g), 120);
      expect(runtime.shell.readSeqFor(_g), 80);
      expect(host.acks, hasLength(1));

      // Locate 95 (search and notification share this entry): locating pauses
      // automatic advancement and does not release the read ceiling.
      expect(
        await runtime.openSearchHit(
          conversationId: _g,
          messageId: '$_g-95',
          seq: 95,
        ),
        isTrue,
      );
      final request = runtime.notificationOpenRequest!;
      expect(request.conversationId, _g);
      expect(request.messageId, '$_g-95');
      expect(request.seq, 95);
      expect(request.hasLocate, isTrue);
      expect(runtime.messageLocatePhase, MessageLocatePhase.locating);
      expect(runtime.selectedConversationId, _g);
      expect(runtime.shell.readSeqFor(_g), 80);

      // The chat becomes visible while the target is not displayed yet: the
      // automatic visible read must not move and nothing is acked.
      runtime.setChatVisible(true);
      await _settle();
      expect(
        runtime.shell.readSeqFor(_g),
        80,
        reason: 'locating pauses automatic read advancement',
      );
      expect(host.acks, hasLength(1));

      // A message arriving during locating is not marked read either.
      host.addRows(_g, 121, 121);
      await runtime.refreshConversations();
      await _waitFor(() => runtime.shell.lastSeqFor(_g) == 121);
      await _settle();
      expect(runtime.shell.readSeqFor(_g), 80);
      expect(host.acks, hasLength(1));

      // The target is shown: only now is the read committed through seq 95.
      runtime.chatLocatedTarget(
        _g,
        messageId: '$_g-95',
        seq: 95,
        revision: request.revision,
      );
      await _waitFor(() => runtime.shell.readSeqFor(_g) == 95);
      await _waitFor(
        () =>
            host.acks.length == 2 &&
            runtime.shell.pendingReadReceiptFor(_g) == 0,
      );
      expect(host.acks.last, (_g, 95));
      expect(runtime.messageLocatePhase, MessageLocatePhase.shown);

      // A newer message arriving after the target was shown must not pass the
      // target ceiling while the chat is still at the located older row.
      host.addRows(_g, 122, 122);
      await runtime.refreshConversations();
      await _waitFor(() => runtime.shell.lastSeqFor(_g) == 122);
      await _settle();
      expect(runtime.shell.readSeqFor(_g), 95);
      expect(host.acks, hasLength(2));

      // Stale or out-of-order callbacks are ignored; a shown target never
      // degrades to unavailable.
      runtime.chatLocatedTarget(
        _g,
        messageId: '$_g-95',
        seq: 95,
        revision: request.revision - 1,
      );
      runtime.chatLocateFailed(
        _g,
        messageId: '$_g-95',
        seq: 95,
        revision: request.revision,
      );
      runtime.chatLocatedTarget(
        _g,
        messageId: '$_g-95',
        seq: 95,
        revision: request.revision,
      );
      await _settle();
      expect(runtime.messageLocatePhase, MessageLocatePhase.shown);
      expect(runtime.shell.readSeqFor(_g), 95);
      expect(host.acks, hasLength(2));

      // Truly returning to the newest edge advances to the head.
      runtime.chatReachedNewestEdge(_g);
      await _waitFor(() => runtime.shell.readSeqFor(_g) == 122);
      await _waitFor(
        () =>
            host.acks.length == 3 &&
            runtime.shell.pendingReadReceiptFor(_g) == 0,
      );
      expect(host.acks.last, (_g, 122));
      expect(runtime.messageLocatePhase, MessageLocatePhase.idle);
    } finally {
      runtime.dispose();
      await host.close();
    }
  });

  test('an unavailable target keeps the read position until the newest edge',
      () async {
    final host = await _Host.start();
    host.addRows(_g, 1, 80);
    final runtime = await host.open();
    try {
      runtime.setChatVisible(true);
      await runtime.selectConversation(_g);
      await _waitFor(() => runtime.shell.readSeqFor(_g) == 80);
      await _waitFor(
        () =>
            host.acks.length == 1 &&
            runtime.shell.pendingReadReceiptFor(_g) == 0,
      );

      runtime.setChatVisible(false);
      host.addRows(_g, 81, 120);
      await runtime.refreshConversations();
      expect(runtime.shell.readSeqFor(_g), 80);

      expect(
        await runtime.openSearchHit(
          conversationId: _g,
          messageId: '$_g-125',
          seq: 125,
        ),
        isTrue,
      );
      final request = runtime.notificationOpenRequest!;
      runtime.setChatVisible(true);
      await _settle();
      expect(runtime.shell.readSeqFor(_g), 80);

      // The pane reports the target cannot be shown (missing after bounded
      // history load, or recalled/deleted).
      runtime.chatLocateFailed(
        _g,
        messageId: '$_g-125',
        seq: 125,
        revision: request.revision,
      );
      await _settle();
      expect(runtime.messageLocatePhase, MessageLocatePhase.unavailable);
      expect(runtime.shell.readSeqFor(_g), 80);
      expect(host.acks, hasLength(1));

      // New messages and a visible sync do not advance the read: the original
      // reading position is preserved.
      host.addRows(_g, 121, 122);
      await runtime.refreshConversations();
      await _waitFor(() => runtime.shell.lastSeqFor(_g) == 122);
      await _settle();
      expect(runtime.shell.readSeqFor(_g), 80);
      expect(host.acks, hasLength(1));
      expect(
        runtime.conversations.firstWhere((row) => row.id == _g).unread,
        42,
        reason: 'no unread may be cleared by a failed locate',
      );
      // A late "shown" for the failed locate is ignored.
      runtime.chatLocatedTarget(
        _g,
        messageId: '$_g-125',
        seq: 125,
        revision: request.revision,
      );
      await _settle();
      expect(runtime.messageLocatePhase, MessageLocatePhase.unavailable);
      expect(runtime.shell.readSeqFor(_g), 80);

      // Only really returning to the newest edge releases the hold.
      runtime.chatReachedNewestEdge(_g);
      await _waitFor(() => runtime.shell.readSeqFor(_g) == 122);
      await _waitFor(() => host.acks.length == 2);
      expect(host.acks.last, (_g, 122));
      expect(runtime.messageLocatePhase, MessageLocatePhase.idle);
    } finally {
      runtime.dispose();
      await host.close();
    }
  });

  test(
      'another device advancing the account read max-merges and never marks '
      'the local read; re-locating an old hit never rewinds', () async {
    final host = await _Host.start();
    host.addRows(_g, 1, 80);
    final runtime = await host.open();
    try {
      runtime.setChatVisible(true);
      await runtime.selectConversation(_g);
      await _waitFor(() => runtime.shell.readSeqFor(_g) == 80);
      await _waitFor(
        () =>
            host.acks.length == 1 &&
            runtime.shell.pendingReadReceiptFor(_g) == 0,
      );

      runtime.setChatVisible(false);
      host.addRows(_g, 81, 120);
      await runtime.refreshConversations();
      expect(runtime.shell.readSeqFor(_g), 80);

      expect(
        await runtime.openSearchHit(
          conversationId: _g,
          messageId: '$_g-95',
          seq: 95,
        ),
        isTrue,
      );
      final request = runtime.notificationOpenRequest!;
      runtime.setChatVisible(true);
      await _settle();
      expect(runtime.shell.readSeqFor(_g), 80);

      runtime.chatLocatedTarget(
        _g,
        messageId: '$_g-95',
        seq: 95,
        revision: request.revision,
      );
      await _waitFor(() => runtime.shell.readSeqFor(_g) == 95);
      await _waitFor(
        () =>
            host.acks.length == 2 &&
            runtime.shell.pendingReadReceiptFor(_g) == 0,
      );

      // Another device read up to 110, and a new message 121 arrives. The
      // account merged read advances, the local device read does NOT (it is not
      // this user's reading), and the shown ceiling still caps this device.
      host.accountRead[_g] = 110;
      host.addRows(_g, 121, 121);
      await runtime.refreshConversations();
      await _waitFor(() => runtime.shell.lastSeqFor(_g) == 121);
      await _waitFor(() => runtime.shell.accountReadSeqFor(_g) == 110);
      await _settle();
      expect(runtime.shell.readSeqFor(_g), 95);
      expect(runtime.messageLocatePhase, MessageLocatePhase.shown);
      expect(host.acks, hasLength(2));
      expect(
        runtime.conversations.firstWhere((row) => row.id == _g).unread,
        11,
        reason: 'unread follows max(local 95, account 110) against head 121',
      );

      // Reaching the newest edge advances the local read and the ack merges the
      // server side to the maximum (121 > 110).
      runtime.chatReachedNewestEdge(_g);
      await _waitFor(() => runtime.shell.readSeqFor(_g) == 121);
      await _waitFor(() => host.acks.length == 3);
      expect(host.acks.last, (_g, 121));
      expect(host.accountRead[_g], 121);
      await runtime.refreshConversations();
      await _waitFor(() => runtime.shell.accountReadSeqFor(_g) == 121);
      await _settle();
      expect(runtime.shell.readSeqFor(_g), 121);
      expect(
        runtime.conversations.firstWhere((row) => row.id == _g).unread,
        0,
      );

      // A later search for an older message (30) starts a fresh locate. It must
      // never rewind the read, emit a lower receipt, or clear the read.
      expect(
        await runtime.openSearchHit(
          conversationId: _g,
          messageId: '$_g-30',
          seq: 30,
        ),
        isTrue,
      );
      final second = runtime.notificationOpenRequest!;
      await _settle();
      expect(runtime.messageLocatePhase, MessageLocatePhase.locating);
      expect(runtime.shell.readSeqFor(_g), 121);
      runtime.chatLocatedTarget(
        _g,
        messageId: '$_g-30',
        seq: 30,
        revision: second.revision,
      );
      await _settle();
      expect(runtime.shell.readSeqFor(_g), 121);
      expect(host.acks, hasLength(3));
      runtime.chatReachedNewestEdge(_g);
      await _settle();
      expect(runtime.shell.readSeqFor(_g), 121);
      expect(host.acks, hasLength(3));
    } finally {
      runtime.dispose();
      await host.close();
    }
  });

  test('switching conversation mid-locate cancels safely', () async {
    final host = await _Host.start();
    host.addRows(_g, 1, 10);
    host.addRows(_h, 1, 5);
    final runtime = await host.open();
    try {
      runtime.setChatVisible(true);
      await runtime.selectConversation(_g);
      await _waitFor(() => runtime.shell.readSeqFor(_g) == 10);
      await _waitFor(
        () =>
            host.acks.length == 1 &&
            runtime.shell.pendingReadReceiptFor(_g) == 0,
      );

      expect(
        await runtime.openSearchHit(
          conversationId: _g,
          messageId: '$_g-99',
          seq: 99,
        ),
        isTrue,
      );
      final request = runtime.notificationOpenRequest!;
      expect(runtime.messageLocatePhase, MessageLocatePhase.locating);

      await runtime.selectConversation(_h);
      await _waitFor(() => runtime.shell.readSeqFor(_h) == 5);
      await _waitFor(
        () =>
            host.acks.length == 2 &&
            runtime.shell.pendingReadReceiptFor(_h) == 0,
      );
      expect(runtime.messageLocatePhase, MessageLocatePhase.idle);
      expect(runtime.messageLocateConversationId, isNull);

      // A pending pane callback for the old conversation is stale.
      runtime.chatLocateFailed(
        _g,
        messageId: '$_g-99',
        seq: 99,
        revision: request.revision,
      );
      runtime.chatLocatedTarget(
        _g,
        messageId: '$_g-99',
        seq: 99,
        revision: request.revision,
      );
      await _settle();
      expect(runtime.messageLocatePhase, MessageLocatePhase.idle);
      expect(runtime.shell.readSeqFor(_g), 10);
      expect(host.acks, hasLength(2));

      // New rows in the old conversation stay unread while it is not selected.
      host.addRows(_g, 11, 11);
      await runtime.refreshConversations();
      await _waitFor(() => runtime.shell.lastSeqFor(_g) == 11);
      await _settle();
      expect(runtime.shell.readSeqFor(_g), 10);

      // Returning to it without a locate reads visibly to head again.
      await runtime.selectConversation(_g);
      await _waitFor(() => runtime.shell.readSeqFor(_g) == 11);
      await _waitFor(
        () =>
            host.acks.length == 3 &&
            runtime.shell.pendingReadReceiptFor(_g) == 0,
      );
      expect(host.acks.last, (_g, 11));
    } finally {
      runtime.dispose();
      await host.close();
    }
  });

  test('logout mid-locate cancels safely and marks nothing', () async {
    final host = await _Host.start();
    host.addRows(_g, 1, 5);
    final runtime = await host.open();
    try {
      runtime.setChatVisible(true);
      await runtime.selectConversation(_g);
      await _waitFor(() => runtime.shell.readSeqFor(_g) == 5);
      await _waitFor(
        () =>
            host.acks.length == 1 &&
            runtime.shell.pendingReadReceiptFor(_g) == 0,
      );
      expect(
        await runtime.openSearchHit(
          conversationId: _g,
          messageId: '$_g-99',
          seq: 99,
        ),
        isTrue,
      );
      final request = runtime.notificationOpenRequest!;

      await runtime.logout();
      expect(runtime.messageLocatePhase, MessageLocatePhase.idle);
      expect(runtime.notificationOpenRequest, isNull);
      expect(runtime.selectedConversationId, isNull);
      expect(runtime.authenticated, isFalse);

      runtime.chatLocatedTarget(
        _g,
        messageId: '$_g-99',
        seq: 99,
        revision: request.revision,
      );
      runtime.chatLocateFailed(
        _g,
        messageId: '$_g-99',
        seq: 99,
        revision: request.revision,
      );
      await _settle();
      expect(runtime.messageLocatePhase, MessageLocatePhase.idle);
      expect(host.acks, hasLength(1));
      expect(
        await runtime.openSearchHit(
          conversationId: _g,
          messageId: '$_g-1',
          seq: 1,
        ),
        isFalse,
        reason: 'a signed-out session cannot locate',
      );
    } finally {
      runtime.dispose();
      await host.close();
    }
  });

  test('a target beyond the local cursor is caught up by a bounded history load',
      () async {
    final host = await _Host.start();
    host.addRows(_g, 1, 80);
    final runtime = await host.open();
    try {
      runtime.setChatVisible(true);
      await runtime.selectConversation(_g);
      await _waitFor(() => runtime.shell.readSeqFor(_g) == 80);
      await _waitFor(
        () =>
            host.acks.length == 1 &&
            runtime.shell.pendingReadReceiptFor(_g) == 0,
      );

      // Rows 81..120 exist on the host but are not in the local cache yet.
      runtime.setChatVisible(false);
      host.addRows(_g, 81, 120);
      expect(runtime.shell.lastSeqFor(_g), 80);
      expect(
        runtime.shell.messagesFor(_g).any((row) => row.seq == 95),
        isFalse,
      );

      expect(
        await runtime.openSearchHit(
          conversationId: _g,
          messageId: '$_g-95',
          seq: 95,
        ),
        isTrue,
      );
      final request = runtime.notificationOpenRequest!;
      runtime.setChatVisible(true);
      await _settle();
      expect(runtime.shell.readSeqFor(_g), 80);

      // The chat pane calls this before declaring the target unavailable.
      final loadedBefore = runtime.shell.lastSeqFor(_g);
      final loaded = await runtime.loadMessageHistoryAround(
        conversationId: _g,
        messageId: '$_g-95',
        seq: 95,
      );
      expect(loaded, isTrue);
      expect(loadedBefore, 80);
      expect(
        runtime.shell.messagesFor(_g).any(
          (row) => row.seq == 95 && row.messageId == '$_g-95',
        ),
        isTrue,
      );
      // The load alone never advances the read; only the shown callback does.
      await _settle();
      expect(runtime.shell.readSeqFor(_g), 80);
      expect(runtime.messageLocatePhase, MessageLocatePhase.locating);

      runtime.chatLocatedTarget(
        _g,
        messageId: '$_g-95',
        seq: 95,
        revision: request.revision,
      );
      await _waitFor(() => runtime.shell.readSeqFor(_g) == 95);
      await _waitFor(
        () =>
            host.acks.length == 2 &&
            runtime.shell.pendingReadReceiptFor(_g) == 0,
      );
      expect(host.acks.last, (_g, 95));
    } finally {
      runtime.dispose();
      await host.close();
    }
  });

  test('repeated locate is idempotent and invalid requests are refused',
      () async {
    final host = await _Host.start();
    host.addRows(_g, 1, 120);
    final runtime = await host.open();
    try {
      // Invalid requests are refused before anything is published.
      expect(
        await runtime.openSearchHit(
          conversationId: 'missing-conversation',
          messageId: 'x-1',
          seq: 1,
        ),
        isFalse,
      );
      expect(
        await runtime.openSearchHit(conversationId: _g, messageId: '', seq: 1),
        isFalse,
      );
      expect(
        await runtime.openSearchHit(
          conversationId: _g,
          messageId: '$_g-1',
          seq: -1,
        ),
        isFalse,
      );
      expect(runtime.messageLocatePhase, MessageLocatePhase.idle);
      expect(runtime.notificationOpenRequest, isNull);

      // A hit without a usable seq only opens the conversation: no locate
      // state and no read ceiling (the shape a favorite hit uses).
      expect(
        await runtime.openSearchHit(
          conversationId: _g,
          messageId: '$_g-1',
          seq: 0,
        ),
        isTrue,
      );
      expect(runtime.messageLocatePhase, MessageLocatePhase.idle);
      expect(runtime.messageLocateSeq, 0);
      expect(runtime.notificationOpenRequest?.hasLocate, isFalse);
      expect(runtime.selectedConversationId, _g);

      runtime.setChatVisible(true);
      // Without a locate the visible read advances to head exactly once.
      await _waitFor(() => runtime.shell.readSeqFor(_g) == 120);
      await _waitFor(
        () =>
            host.acks.length == 1 &&
            runtime.shell.pendingReadReceiptFor(_g) == 0,
      );

      // Locate the newest message 120 twice: the second request replaces the
      // first, and the read stays at the target without a second receipt.
      expect(
        await runtime.openSearchHit(
          conversationId: _g,
          messageId: '$_g-120',
          seq: 120,
        ),
        isTrue,
      );
      final first = runtime.notificationOpenRequest!;
      expect(runtime.messageLocatePhase, MessageLocatePhase.locating);
      runtime.chatLocatedTarget(
        _g,
        messageId: '$_g-120',
        seq: 120,
        revision: first.revision,
      );
      await _waitFor(
        () => runtime.messageLocatePhase == MessageLocatePhase.shown,
      );
      await _settle();
      expect(runtime.shell.readSeqFor(_g), 120);
      expect(host.acks, hasLength(1));

      expect(
        await runtime.openSearchHit(
          conversationId: _g,
          messageId: '$_g-120',
          seq: 120,
        ),
        isTrue,
      );
      final second = runtime.notificationOpenRequest!;
      expect(second.revision, greaterThan(first.revision));
      runtime.chatLocatedTarget(
        _g,
        messageId: '$_g-120',
        seq: 120,
        revision: second.revision,
      );
      runtime.chatLocatedTarget(
        _g,
        messageId: '$_g-120',
        seq: 120,
        revision: second.revision,
      );
      // The first request's late callback is stale and ignored.
      runtime.chatLocatedTarget(
        _g,
        messageId: '$_g-120',
        seq: 120,
        revision: first.revision,
      );
      await _settle();
      expect(runtime.shell.readSeqFor(_g), 120);
      expect(host.acks, hasLength(1));
      expect(runtime.messageLocatePhase, MessageLocatePhase.shown);

      runtime.chatReachedNewestEdge(_g);
      await _settle();
      expect(runtime.shell.readSeqFor(_g), 120);
      expect(host.acks, hasLength(1));
    } finally {
      runtime.dispose();
      await host.close();
    }
  });

  test(
      'a conversation open publishes no locate ceiling and clears an earlier '
      'locate', () async {
    final host = await _Host.start();
    host.addRows(_g, 1, 80);
    host.addRows(_h, 1, 5);
    final runtime = await host.open();
    try {
      runtime.setChatVisible(true);
      await runtime.selectConversation(_g);
      await _waitFor(() => runtime.shell.readSeqFor(_g) == 80);
      await _waitFor(
        () =>
            host.acks.length == 1 &&
            runtime.shell.pendingReadReceiptFor(_g) == 0,
      );

      // Empty, malformed and unknown conversation hits are refused before
      // anything is published or selected.
      expect(await runtime.openSearchConversation(conversationId: ''), isFalse);
      expect(
        await runtime.openSearchConversation(conversationId: 'bad id'),
        isFalse,
      );
      expect(
        await runtime.openSearchConversation(
          conversationId: 'missing-conversation',
        ),
        isFalse,
      );
      expect(runtime.notificationOpenRequest, isNull);

      // Rows 81..120 arrive while the chat is not visible, so they stay unread.
      runtime.setChatVisible(false);
      host.addRows(_g, 81, 120);
      await runtime.refreshConversations();
      expect(runtime.shell.readSeqFor(_g), 80);
      expect(host.acks, hasLength(1));

      // An earlier locate ceiling is active for this conversation.
      expect(
        await runtime.openSearchHit(
          conversationId: _g,
          messageId: '$_g-95',
          seq: 95,
        ),
        isTrue,
      );
      final locate = runtime.notificationOpenRequest!;
      expect(runtime.messageLocatePhase, MessageLocatePhase.locating);
      runtime.setChatVisible(true);
      await _settle();
      expect(runtime.shell.readSeqFor(_g), 80,
          reason: 'locating alone never advances the read');
      runtime.chatLocatedTarget(
        _g,
        messageId: '$_g-95',
        seq: 95,
        revision: locate.revision,
      );
      await _waitFor(() => runtime.shell.readSeqFor(_g) == 95);
      await _waitFor(
        () =>
            host.acks.length == 2 &&
            runtime.shell.pendingReadReceiptFor(_g) == 0,
      );
      expect(runtime.messageLocatePhase, MessageLocatePhase.shown);

      // A newer row arrives while the ceiling holds the read at 95.
      host.addRows(_g, 121, 121);
      await runtime.refreshConversations();
      await _waitFor(() => runtime.shell.lastSeqFor(_g) == 121);
      await _settle();
      expect(runtime.shell.readSeqFor(_g), 95);
      expect(host.acks, hasLength(2));

      // A conversation hit opens it without any locate ceiling.
      expect(await runtime.openSearchConversation(conversationId: _g), isTrue);
      expect(runtime.messageLocatePhase, MessageLocatePhase.idle);
      expect(runtime.messageLocateConversationId, isNull);
      expect(runtime.messageLocateSeq, 0);
      expect(runtime.notificationOpenRequest?.conversationId, _g);
      expect(runtime.notificationOpenRequest?.hasLocate, isFalse);
      expect(runtime.selectedConversationId, _g);
      await _waitFor(() => runtime.shell.readSeqFor(_g) == 121);
      await _waitFor(
        () =>
            host.acks.length == 3 &&
            runtime.shell.pendingReadReceiptFor(_g) == 0,
      );
      expect(host.acks.last, (_g, 121));

      // A stale pane callback from the earlier locate cannot re-apply a
      // ceiling.
      runtime.chatLocatedTarget(
        _g,
        messageId: '$_g-95',
        seq: 95,
        revision: locate.revision,
      );
      runtime.chatLocateFailed(
        _g,
        messageId: '$_g-95',
        seq: 95,
        revision: locate.revision,
      );
      await _settle();
      expect(runtime.messageLocatePhase, MessageLocatePhase.idle);
      expect(runtime.shell.readSeqFor(_g), 121);
      expect(host.acks, hasLength(3));

      // A locate for another conversation is cleared by a conversation open as
      // well, and its stale callback never touches the old conversation.
      expect(
        await runtime.openSearchHit(
          conversationId: _g,
          messageId: '$_g-95',
          seq: 95,
        ),
        isTrue,
      );
      final second = runtime.notificationOpenRequest!;
      expect(runtime.messageLocatePhase, MessageLocatePhase.locating);
      expect(await runtime.openSearchConversation(conversationId: _h), isTrue);
      expect(runtime.messageLocatePhase, MessageLocatePhase.idle);
      expect(runtime.selectedConversationId, _h);
      expect(runtime.notificationOpenRequest?.conversationId, _h);
      expect(runtime.notificationOpenRequest?.hasLocate, isFalse);
      runtime.chatLocatedTarget(
        _g,
        messageId: '$_g-95',
        seq: 95,
        revision: second.revision,
      );
      await _settle();
      expect(runtime.messageLocatePhase, MessageLocatePhase.idle);
      await _waitFor(() => runtime.shell.readSeqFor(_h) == 5);
      await _waitFor(
        () =>
            host.acks.length == 4 &&
            runtime.shell.pendingReadReceiptFor(_h) == 0,
      );
      expect(runtime.shell.readSeqFor(_g), 121);
    } finally {
      runtime.dispose();
      await host.close();
    }
  });
}

Future<void> _waitFor(
  bool Function() condition, {
  Duration timeout = const Duration(seconds: 10),
  String? reason,
}) async {
  final deadline = DateTime.now().add(timeout);
  while (!condition()) {
    if (DateTime.now().isAfter(deadline)) {
      fail('Timed out waiting${reason == null ? '' : ' for $reason'}');
    }
    await Future<void>.delayed(const Duration(milliseconds: 10));
  }
}

Future<void> _settle() =>
    Future<void>.delayed(const Duration(milliseconds: 150));

class _Host {
  _Host(this.root, this.server);

  final Directory root;
  final HttpServer server;
  final rows = <Map<String, Object?>>[];
  final acks = <(String, int)>[];
  final accountRead = <String, int>{};
  String? secure;
  bool _closed = false;

  static Future<_Host> start() async {
    final root = await Directory.systemTemp.createTemp('m4-locate-');
    final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    final host = _Host(root, server);
    final origin = 'http://127.0.0.1:${server.port}';
    host.secure = jsonEncode({
      'host': origin,
      'accountId': 'alice',
      'deviceId': 'phone',
      'accessToken': 'access-secret',
      'refreshToken': 'refresh-secret',
      'onboarded': true,
    });
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(_channel, (call) async {
      switch (call.method) {
        case 'initialize':
          return <String, Object?>{
            'platform': 'android',
            'notificationPermission': true,
            'notificationConversationId': null,
          };
        case 'getDataDirectory':
          return root.path;
        case 'readSession':
          return host.secure;
        case 'hasPin':
          return false;
        case 'storeSession':
          host.secure = (call.arguments as Map)['json'] as String;
          return null;
        case 'clearSession':
          host.secure = null;
          return null;
        case 'setForegroundService':
          return true;
        case 'showMessageNotification':
          return true;
        case 'cancelMessageNotifications':
          return null;
        case 'listActiveMessageNotifications':
          return <String>[];
        default:
          return null;
      }
    });
    server.listen(host._serve);
    return host;
  }

  Future<ClientRuntime> open() async {
    final runtime = ClientRuntime();
    await runtime.initialize();
    runtime.reconnect?.cancel();
    await runtime.refreshConversations();
    expect(runtime.authenticated, isTrue);
    return runtime;
  }

  void addRows(String conversationId, int from, int to) {
    for (var seq = from; seq <= to; seq++) {
      rows.add({
        'conversationId': conversationId,
        'messageId': '$conversationId-$seq',
        'seq': seq,
        'senderId': 'ai-1',
        'kind': 'text',
        'body': {'text': '消息 $seq', 'source': 's2'},
        'sentAt': '2026-12-19T00:00:00Z',
      });
    }
  }

  Future<void> close() async {
    if (_closed) return;
    _closed = true;
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(_channel, null);
    await server.close(force: true);
    // The runtime's local cache files can still be closing on Windows; temp
    // cleanup is best effort and must not fail the test.
    for (var attempt = 0; attempt < 20; attempt++) {
      try {
        await root.delete(recursive: true);
        return;
      } on FileSystemException {
        await Future<void>.delayed(const Duration(milliseconds: 30));
      }
    }
  }

  Future<void> _serve(HttpRequest request) async {
    final segments = request.uri.pathSegments;
    switch ((request.method, request.uri.path)) {
      case ('GET', Routes.hostInfo):
        return _reply(request, {'error': 'forbidden'}, status: 403);
      case ('GET', Routes.conversations):
        return _reply(request, {
          'conversations': [
            {'id': _g, 'name': 'M4 Group'},
            {'id': _h, 'name': 'M4 Other'},
          ],
        });
      case ('GET', Routes.directConversations):
        return _reply(request, {'conversations': []});
    }
    if (request.method == 'GET' &&
        segments.length == 5 &&
        segments[0] == 'api' &&
        segments[1] == 'v1' &&
        segments[2] == 'conversations' &&
        segments[4] == 'sync') {
      final conversationId = segments[3];
      final after = int.parse(request.uri.queryParameters['afterSeq'] ?? '0');
      final account = accountRead[conversationId] ?? 0;
      return _reply(request, {
        'messages': [
          for (final row in rows)
            if (row['conversationId'] == conversationId &&
                (row['seq']! as int) > after)
              row,
        ],
        'hasMore': false,
        if (account > 0) 'accountReadSeq': account,
      });
    }
    if (request.method == 'POST' &&
        segments.length == 5 &&
        segments[0] == 'api' &&
        segments[1] == 'v1' &&
        segments[2] == 'conversations' &&
        segments[4] == 'ack') {
      final raw = await utf8.decoder.bind(request).join();
      final body = (jsonDecode(raw) as Map).cast<String, Object?>();
      final seq = body['seq'];
      final conversationId = segments[3];
      acks.add((conversationId, seq is int ? seq : -1));
      if (seq is int && seq > (accountRead[conversationId] ?? 0)) {
        accountRead[conversationId] = seq;
      }
      return _reply(request, {'acknowledgedSeq': seq is int ? seq : 0});
    }
    await request.drain<void>();
    return _reply(request, {'error': 'not_found'}, status: 404);
  }

  Future<void> _reply(
    HttpRequest request,
    Map<String, Object?> body, {
    int status = 200,
  }) async {
    request.response.statusCode = status;
    request.response.headers.contentType = ContentType.json;
    request.response.write(jsonEncode(body));
    await request.response.close();
  }
}
