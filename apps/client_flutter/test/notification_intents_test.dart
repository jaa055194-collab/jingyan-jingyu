import 'package:client_flutter/app/notifications/notification_center.dart';
import 'package:client_flutter/app/notifications/notification_intent.dart';
import 'package:client_flutter/app/notifications/notification_policy.dart';
import 'package:flutter_test/flutter_test.dart';

/// R3/N1 pure notification-intent contract: channels, dedupe keys + maximum
/// revision, route (system / task page / suppressed), recall + read linkage,
/// account scope and the Agent notification switch.
void main() {
  NotificationIntentCenter center({
    String? account = 'owner',
    bool agentNotificationsEnabled = true,
  }) {
    final result = NotificationIntentCenter(
      agentNotificationsEnabled: agentNotificationsEnabled,
    );
    if (account != null) result.setAccount(account);
    return result;
  }

  NotificationDecision offer(
    NotificationIntentCenter target, {
    String conversationId = 'c1',
    int seq = 1,
    String messageId = 'm-1',
    int revision = 0,
    String senderId = 'peer',
    String selfAccountId = 'owner',
    String kindWire = 'text',
    Map<String, Object?> body = const {'text': '你好'},
    String title = '家族群',
    bool appForeground = false,
    bool locked = false,
    bool hideNotificationBody = false,
    int unread = 1,
    bool inCurrentConversation = false,
    bool systemAllowed = true,
  }) => target.offerMessage(
    conversationId: conversationId,
    seq: seq,
    messageId: messageId,
    revision: revision,
    senderId: senderId,
    selfAccountId: selfAccountId,
    kindWire: kindWire,
    body: body,
    conversationTitle: title,
    appForeground: appForeground,
    locked: locked,
    hideNotificationBody: hideNotificationBody,
    unread: unread,
    inCurrentConversation: inCurrentConversation,
    systemAllowed: systemAllowed,
  );

  NotificationEffect? edit(
    NotificationIntentCenter target, {
    String conversationId = 'c1',
    int seq = 1,
    String messageId = 'm-1',
    int revision = 2,
    String senderId = 'peer',
    String kindWire = 'text',
    Map<String, Object?> body = const {'text': '改过的'},
    String title = '家族群',
    bool locked = false,
    bool hideNotificationBody = false,
    int unread = 1,
    bool inCurrentConversation = false,
  }) => target.onEditMessage(
    conversationId: conversationId,
    seq: seq,
    messageId: messageId,
    revision: revision,
    senderId: senderId,
    selfAccountId: 'owner',
    kindWire: kindWire,
    body: body,
    conversationTitle: title,
    locked: locked,
    hideNotificationBody: hideNotificationBody,
    unread: unread,
    inCurrentConversation: inCurrentConversation,
  );

  group('channels', () {
    test('five product channels carry stable wire, Android id and label', () {
      expect(NotificationChannel.values, hasLength(5));
      expect(
        {
          for (final channel in NotificationChannel.values)
            channel.wire: channel.androidChannelId,
        },
        {
          'normal': 'jingyu_messages',
          'proactive': 'jingyu_proactive',
          'call': 'jingyu_calls',
          'task': 'jingyu_tasks',
          'persistent': 'jingyu_connection',
        },
      );
      expect(NotificationChannel.fromWire('task'), NotificationChannel.task);
      expect(
        NotificationChannel.fromWire('unknown'),
        NotificationChannel.normal,
      );
    });

    test('message sources map onto ordinary, proactive and task channels', () {
      expect(channelForMessageSource(null), NotificationChannel.normal);
      expect(channelForMessageSource('s2'), NotificationChannel.normal);
      expect(
        channelForMessageSource('owner_model_proactive'),
        NotificationChannel.proactive,
      );
      expect(
        channelForMessageSource('owner_rule_greeting'),
        NotificationChannel.proactive,
      );
      expect(channelForMessageSource('scheduled'), NotificationChannel.task);
      expect(channelForMessageSource('agent'), NotificationChannel.task);
    });

    test('payload carries channel, dedupe key, revision and locate fields', () {
      final target = center();
      final decision = offer(
        target,
        seq: 2,
        messageId: 'm-2',
        revision: 3,
        body: const {'text': '早上好', 'source': 's2'},
        title: '群聊',
        unread: 4,
      );
      expect(decision.route, NotificationRoute.system);
      expect(decision.showsSystem, isTrue);
      expect(decision.effect!.intent!.toPlatformPayload(), {
        'conversationId': 'c1',
        'title': '群聊',
        'body': '早上好',
        'unreadCount': 4,
        'channel': 'normal',
        'intentKey': 'msg:owner:c1:2',
        'revision': 3,
        'accountId': 'owner',
        'messageId': 'm-2',
        'seq': 2,
        'targetKind': 'conversation',
      });
    });

    test('neutral sources never preview their text on any channel', () {
      for (final source in const [
        'owner_model_proactive',
        'owner_rule_greeting',
        'scheduled',
        'agent',
      ]) {
        final target = center();
        final decision = offer(
          target,
          body: {'text': '私密内容', 'source': source},
          messageId: 'm-$source',
        );
        expect(decision.showsSystem, isTrue, reason: source);
        expect(decision.effect!.intent!.body, '新消息', reason: source);
      }
    });

    test('proactive, task and ordinary rows are separate per channel', () {
      final target = center();
      expect(offer(target, seq: 1, messageId: 'm-1').showsSystem, isTrue);
      expect(
        offer(
          target,
          seq: 2,
          messageId: 'm-2',
          body: const {'text': '主动', 'source': 'owner_model_proactive'},
        ).effect!.intent!.channel,
        NotificationChannel.proactive,
      );
      expect(
        offer(
          target,
          seq: 3,
          messageId: 'm-3',
          body: const {'text': '任务', 'source': 'scheduled'},
        ).effect!.intent!.channel,
        NotificationChannel.task,
      );
      expect(
        target.activeRows.map((row) => row.rowKey).toSet(),
        {'normal:c1', 'proactive:c1', 'task:c1'},
      );
    });

    test('call, task and persistent intents are modeled on the same contract',
        () {
      final target = center();
      final call = target.offer(
        NotificationIntent(
          channel: NotificationChannel.call,
          accountId: 'owner',
          dedupeKey: callDedupeKey('owner', 'call-1'),
          revision: 1,
          target: const NotificationTarget.call('call-1'),
          title: '来电',
          body: '来电提醒',
          unread: 1,
        ),
        appForeground: false,
      );
      expect(call.showsSystem, isTrue);
      expect(call.effect!.intent!.rowKey, 'call:call-1');
      expect(call.effect!.intent!.toPlatformPayload()['channel'], 'call');
      expect(
        target
            .offer(
              NotificationIntent(
                channel: NotificationChannel.call,
                accountId: 'owner',
                dedupeKey: callDedupeKey('owner', 'call-1'),
                revision: 1,
                target: const NotificationTarget.call('call-1'),
                title: '来电',
                body: '来电提醒',
                unread: 1,
              ),
              appForeground: false,
            )
            .suppression,
        NotificationSuppression.duplicate,
      );

      final schedule = target.offer(
        NotificationIntent(
          channel: NotificationChannel.task,
          accountId: 'owner',
          dedupeKey: taskScheduleDedupeKey('owner', 'sch-1', '2026-12-19'),
          revision: 1,
          target: const NotificationTarget.taskSchedule('sch-1'),
          title: 'Agent 定时任务',
          body: '新消息',
          unread: 1,
          agentNotification: true,
        ),
        appForeground: false,
      );
      expect(schedule.showsSystem, isTrue);
      expect(schedule.effect!.intent!.rowKey, 'task:schedule:sch-1');

      final persistent = target.offer(
        NotificationIntent(
          channel: NotificationChannel.persistent,
          accountId: 'owner',
          dedupeKey: persistentDedupeKey('owner'),
          revision: 1,
          target: const NotificationTarget.none(),
          title: '鲸言鲸语连接中',
          body: '保持消息连接',
          unread: 1,
        ),
        appForeground: false,
      );
      expect(persistent.showsSystem, isTrue);
      expect(persistent.effect!.intent!.rowKey, 'persistent');
    });
  });

  group('dedupe key and maximum revision', () {
    test('the same seq and revision never notifies twice', () {
      final target = center();
      expect(offer(target, seq: 1).showsSystem, isTrue);
      final duplicate = offer(target, seq: 1);
      expect(duplicate.effect, isNull);
      expect(duplicate.accepted, isFalse);
      expect(duplicate.suppression, NotificationSuppression.duplicate);
    });

    test('a higher revision of the displayed message updates it in place', () {
      final target = center();
      expect(
        offer(target, seq: 1, body: const {'text': '原稿'}).showsSystem,
        isTrue,
      );
      final edited = offer(
        target,
        seq: 1,
        revision: 2,
        body: const {'text': '改稿'},
      );
      expect(edited.showsSystem, isTrue);
      expect(edited.effect!.intent!.body, '改稿');
      expect(edited.effect!.intent!.revision, 2);
      expect(target.activeRows.single.intent.body, '改稿');

      final stale = offer(
        target,
        seq: 1,
        revision: 1,
        body: const {'text': '旧稿'},
      );
      expect(stale.effect, isNull);
      expect(stale.suppression, NotificationSuppression.staleRevision);
      expect(target.activeRows.single.intent.body, '改稿');
    });

    test('an older seq arriving late never replaces a newer row', () {
      final target = center();
      expect(offer(target, seq: 5, messageId: 'm-5').showsSystem, isTrue);
      final older = offer(target, seq: 4, messageId: 'm-4');
      expect(older.effect, isNull);
      expect(older.suppression, NotificationSuppression.olderSeq);
      expect(target.activeRows.single.intent.target.seq, 5);

      final newer = offer(target, seq: 6, messageId: 'm-6');
      expect(newer.showsSystem, isTrue);
      expect(target.activeRows.single.intent.target.seq, 6);
    });

    test('recall before the original is terminal and never notifies', () {
      final target = center();
      expect(target.onRecall(conversationId: 'c1', seq: 2, revision: 2), isNull);
      final late = offer(target, seq: 2, revision: 0, body: const {'text': '迟到原文'});
      expect(late.effect, isNull);
      expect(late.suppression, NotificationSuppression.recalled);
      expect(target.activeRows, isEmpty);

      final revived = offer(target, seq: 2, revision: 9, body: const {'text': '更晚修订'});
      expect(revived.effect, isNull);
      expect(revived.suppression, NotificationSuppression.recalled);
    });

    test('recall is terminal after the displayed message was shown', () {
      final target = center();
      expect(offer(target, seq: 1).showsSystem, isTrue);
      final cancel = target.onRecall(conversationId: 'c1', seq: 1, revision: 2);
      expect(cancel, isNotNull);
      expect(cancel!.kind, NotificationEffectKind.cancel);
      expect(cancel.cancelReason, NotificationCancelReason.recalled);
      expect(cancel.channel, NotificationChannel.normal);
      expect(target.activeRows, isEmpty);

      expect(
        offer(target, seq: 1, revision: 5, body: const {'text': '复活'}).effect,
        isNull,
      );
      expect(edit(target, seq: 1, revision: 6), isNull);
    });

    test('an edit before the original waits for the first real delivery', () {
      final target = center();
      expect(edit(target, seq: 1, revision: 2), isNull);
      final first = offer(target, seq: 1, revision: 2, body: const {'text': '改稿'});
      expect(first.showsSystem, isTrue);
      expect(first.effect!.intent!.body, '改稿');
      expect(
        offer(target, seq: 1, revision: 2, body: const {'text': '改稿'}).effect,
        isNull,
      );
      expect(
        offer(target, seq: 1, revision: 1, body: const {'text': '旧稿'}).suppression,
        NotificationSuppression.staleRevision,
      );
    });

    test('only the displayed message may be edited in place', () {
      final target = center();
      expect(offer(target, seq: 1, messageId: 'm-1').showsSystem, isTrue);
      expect(edit(target, seq: 1, revision: 2)!.intent!.body, '改过的');
      expect(edit(target, seq: 1, revision: 2), isNull);

      expect(offer(target, seq: 2, messageId: 'm-2').showsSystem, isTrue);
      expect(edit(target, seq: 1, revision: 5), isNull);
      expect(target.activeRows.single.intent.target.seq, 2);
    });

    test('a silent edit keeps lock-screen masking', () {
      final target = center();
      expect(offer(target, seq: 1, locked: true, hideNotificationBody: true).showsSystem, isTrue);
      final effect = edit(
        target,
        seq: 1,
        revision: 2,
        body: const {'text': '机密'},
        locked: true,
        hideNotificationBody: true,
      );
      expect(effect, isNotNull);
      expect(effect!.silent, isTrue);
      expect(effect.intent!.body, '新消息');
    });
  });

  group('read and recall linkage', () {
    test('read cancels covered rows and suppresses late covered messages', () {
      final target = center();
      expect(offer(target, seq: 3, messageId: 'm-3').showsSystem, isTrue);
      final cancels = target.onRead('c1', 3);
      expect(cancels, hasLength(1));
      expect(cancels.single.cancelReason, NotificationCancelReason.read);
      expect(cancels.single.conversationId, 'c1');
      expect(cancels.single.channel, NotificationChannel.normal);
      expect(target.activeRows, isEmpty);

      // The same already-recorded message stays a duplicate; a read bound
      // that arrives before any message is what suppresses a read-covered seq.
      expect(
        offer(target, seq: 3, messageId: 'm-3').suppression,
        NotificationSuppression.duplicate,
      );
      final fresh = center();
      fresh.onRead('c1', 3);
      expect(
        offer(fresh, seq: 3, messageId: 'm-3').suppression,
        NotificationSuppression.readThrough,
      );

      final newer = offer(target, seq: 4, messageId: 'm-4');
      expect(newer.showsSystem, isTrue);
    });

    test('a read bound before any message suppresses every covered seq', () {
      final target = center();
      expect(target.onRead('c1', 5), isEmpty);
      expect(
        offer(target, seq: 4, messageId: 'm-4').suppression,
        NotificationSuppression.readThrough,
      );
      expect(offer(target, seq: 6, messageId: 'm-6').showsSystem, isTrue);
    });

    test('read only clears its own conversation above the floor', () {
      final target = center();
      expect(offer(target, conversationId: 'c1', seq: 4).showsSystem, isTrue);
      expect(offer(target, conversationId: 'c2', seq: 1).showsSystem, isTrue);
      expect(target.onRead('c1', 2), isEmpty);
      expect(target.activeRows.map((row) => row.intent.conversationId),
          unorderedEquals(['c1', 'c2']));
      final cancels = target.onRead('c1', 4);
      expect(cancels, hasLength(1));
      expect(target.activeRows.single.intent.conversationId, 'c2');
    });

    test('recall cancels only the recalled row, never a newer one', () {
      final target = center();
      expect(offer(target, seq: 5, messageId: 'm-5').showsSystem, isTrue);
      expect(offer(target, seq: 6, messageId: 'm-6').showsSystem, isTrue);
      expect(
        target.onRecall(conversationId: 'c1', seq: 5, revision: 2),
        isNull,
      );
      expect(target.activeRows.single.intent.target.seq, 6);

      final cancel = target.onRecall(conversationId: 'c1', seq: 6, revision: 2);
      expect(cancel, isNotNull);
      expect(target.activeRows, isEmpty);
    });

    test('a recall matches the recalled message across channels only', () {
      final target = center();
      expect(offer(target, seq: 5, messageId: 'm-5').showsSystem, isTrue);
      expect(
        offer(
          target,
          seq: 6,
          messageId: 'm-6',
          body: const {'text': '主动', 'source': 'owner_model_proactive'},
        ).showsSystem,
        isTrue,
      );
      expect(target.onRecall(conversationId: 'c1', seq: 5, revision: 2), isNotNull);
      expect(
        target.activeRows.single.intent.channel,
        NotificationChannel.proactive,
      );
    });
  });

  group('Agent notification switch', () {
    test('task intents route to the task page when Agent notifications are off',
        () {
      final target = center(agentNotificationsEnabled: false);
      final scheduled = offer(
        target,
        seq: 1,
        body: const {'text': '定时结果', 'source': 'scheduled'},
      );
      expect(scheduled.route, NotificationRoute.taskPage);
      expect(scheduled.effect, isNull);
      expect(scheduled.suppression, NotificationSuppression.agentNotificationsOff);
      expect(target.activeRows, isEmpty);
      expect(target.taskPageIntents, hasLength(1));
      expect(target.taskPageIntents.single.channel, NotificationChannel.task);
      expect(target.taskPageIntents.single.body, '新消息');

      // A replay of the same task intent is deduped and never re-added.
      expect(
        offer(target, seq: 1, body: const {'text': '定时结果', 'source': 'scheduled'})
            .suppression,
        NotificationSuppression.duplicate,
      );
      expect(target.taskPageIntents, hasLength(1));

      // Ordinary and proactive messages still notify as system rows.
      expect(
        offer(target, seq: 2, body: const {'text': '普通消息', 'source': 's2'})
            .showsSystem,
        isTrue,
      );
      expect(
        offer(
          target,
          seq: 3,
          body: const {'text': '主动', 'source': 'owner_model_proactive'},
        ).showsSystem,
        isTrue,
      );
    });

    test('turning Agent notifications off cancels task rows to the task page',
        () {
      final target = center();
      expect(
        offer(
          target,
          seq: 1,
          body: const {'text': '任务', 'source': 'scheduled'},
        ).showsSystem,
        isTrue,
      );
      expect(
        offer(target, seq: 2, body: const {'text': '普通', 'source': 's2'})
            .showsSystem,
        isTrue,
      );
      final cancels = target.setAgentNotificationsEnabled(false);
      expect(cancels, hasLength(1));
      expect(cancels.single.channel, NotificationChannel.task);
      expect(cancels.single.cancelReason, NotificationCancelReason.agentNotificationsOff);
      expect(target.taskPageIntents, hasLength(1));
      expect(
        target.activeRows.map((row) => row.intent.channel),
        [NotificationChannel.normal],
      );

      // Re-enabling never replays the old task intent.
      expect(target.setAgentNotificationsEnabled(true), isEmpty);
      expect(target.activeRows, hasLength(1));
      expect(target.taskPageIntents, hasLength(1));
      expect(
        offer(
          target,
          seq: 3,
          body: const {'text': '新任务', 'source': 'agent'},
        ).showsSystem,
        isTrue,
      );
    });
  });

  group('suppression and account scope', () {
    test('foreground suppresses but advances dedupe and watermark', () {
      final target = center();
      final foreground = offer(target, seq: 1, appForeground: true);
      expect(foreground.effect, isNull);
      expect(foreground.suppression, NotificationSuppression.foreground);
      expect(target.activeRows, isEmpty);

      expect(offer(target, seq: 1).suppression, NotificationSuppression.duplicate);
      expect(offer(target, seq: 2).showsSystem, isTrue);
    });

    test('the conversation actually on screen is explicitly exempt', () {
      final target = center();
      final current = offer(
        target,
        seq: 1,
        appForeground: true,
        inCurrentConversation: true,
      );
      expect(current.suppression, NotificationSuppression.currentConversation);
      expect(current.effect, isNull);
      expect(target.activeRows, isEmpty);

      // Background/unfocused selected conversation is not on screen: it may
      // still notify.
      expect(
        offer(target, seq: 2, appForeground: false, inCurrentConversation: false)
            .showsSystem,
        isTrue,
      );
    });

    test('a denied permission suppresses without replaying old intents', () {
      final target = center();
      final denied = offer(target, seq: 1, systemAllowed: false);
      expect(denied.suppression, NotificationSuppression.permissionDenied);
      expect(denied.effect, isNull);
      expect(target.activeRows, isEmpty);

      expect(offer(target, seq: 1).suppression, NotificationSuppression.duplicate);
      expect(offer(target, seq: 2).showsSystem, isTrue);
    });

    test('own rows and flash photos never notify but advance the watermark',
        () {
      final target = center();
      expect(offer(target, seq: 2, senderId: 'owner').suppression,
          NotificationSuppression.self);
      expect(offer(target, seq: 2).suppression, NotificationSuppression.duplicate);
      expect(
        offer(target, seq: 3, kindWire: 'flash', body: const {}).suppression,
        NotificationSuppression.flash,
      );
      expect(offer(target, seq: 3).suppression, NotificationSuppression.duplicate);
      expect(offer(target, seq: 4).showsSystem, isTrue);
    });

    test('account switch cancels old rows and rejects the old account', () {
      final target = center(account: 'alice');
      expect(offer(target, seq: 1, selfAccountId: 'alice').showsSystem, isTrue);

      final cancels = target.setAccount('bob');
      expect(cancels, hasLength(1));
      expect(cancels.single.cancelReason, NotificationCancelReason.accountChanged);
      expect(cancels.single.conversationId, 'c1');
      expect(target.activeRows, isEmpty);

      final oldAccount = offer(target, seq: 2, selfAccountId: 'alice');
      expect(oldAccount.suppression, NotificationSuppression.accountMismatch);
      expect(oldAccount.effect, isNull);

      expect(offer(target, seq: 2, selfAccountId: 'bob').showsSystem, isTrue);
    });

    test('logout clears the account and cancels every row', () {
      final target = center(account: 'alice');
      expect(offer(target, seq: 1, selfAccountId: 'alice').showsSystem, isTrue);
      final cancels = target.setAccount(null);
      expect(cancels, hasLength(1));
      expect(target.activeRows, isEmpty);
      expect(
        offer(target, seq: 2, selfAccountId: 'alice').suppression,
        NotificationSuppression.accountMismatch,
      );
    });

    test('the first intent binds a fresh center to its account', () {
      final target = NotificationIntentCenter();
      expect(offer(target, selfAccountId: 'alice', seq: 1).showsSystem, isTrue);
      expect(
        offer(target, selfAccountId: 'bob', seq: 2).suppression,
        NotificationSuppression.accountMismatch,
      );
    });

    test('invalid rows are rejected without touching the ledger', () {
      final target = center();
      expect(offer(target, seq: 0).suppression, NotificationSuppression.invalid);
      expect(
        offer(target, conversationId: '').suppression,
        NotificationSuppression.invalid,
      );
      expect(target.activeRows, isEmpty);
      expect(offer(target, seq: 1).showsSystem, isTrue);
    });
  });
}
