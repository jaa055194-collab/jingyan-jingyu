import 'package:client_flutter/net/ai_config_write_api.dart';
import 'package:client_flutter/net/host_connection.dart';
import 'package:client_flutter/net/local_model_api.dart';
import 'package:client_flutter/net/moments_api.dart';
import 'package:client_flutter/net/owner_model_proactive_api.dart';
import 'package:client_flutter/net/owner_reply_preferences_api.dart';
import 'package:client_flutter/net/owner_rule_greeting_api.dart';
import 'package:client_flutter/net/owner_visibility_api.dart';
import 'package:client_flutter/net/proactive_plan_projection.dart';
import 'package:client_flutter/net/reply_policy_api.dart';
import 'package:client_flutter/net/scheduled_messages_api.dart';
import 'package:client_flutter/net/skipped_messages_api.dart';
import 'package:client_flutter/net/strict_json.dart';
import 'package:client_flutter/net/time_zone_fields.dart';
import 'package:flutter_test/flutter_test.dart';

const _ai = 'profile-a';

void _expectRejects(void Function() action, String reason) {
  expect(action, throwsA(isA<FormatException>()), reason: reason);
}

void _expectRejectsRequiredFields(
  Map<String, Object?> payload,
  Set<String> requiredFields,
  void Function(Map<String, Object?> payload) parse,
) {
  for (final field in requiredFields) {
    final missing = Map<String, Object?>.of(payload)..remove(field);
    _expectRejects(() => parse(missing), '必填字段 $field 缺失时必须拒绝');
  }
}

void main() {
  group('StrictJsonObject 共享严格解析工具', () {
    test('未知键一律拒绝，便于发现契约漂移', () {
      _expectRejects(
        () => StrictJsonObject(
          {'id': 'a', 'drifted': true},
          requiredFields: const {'id'},
        ),
        '未声明的字段必须拒绝',
      );
    });

    test('必填字段缺失时拒绝', () {
      _expectRejects(
        () => StrictJsonObject(
          <String, Object?>{'kind': 'cloud'},
          requiredFields: const {'id'},
          optionalFields: const {'kind': 'cloud'},
        ),
        '必填键缺失必须拒绝',
      );
    });

    test('已知可选字段缺失时采用文档默认值', () {
      final json = StrictJsonObject(
        {'id': 'a'},
        requiredFields: const {'id'},
        optionalFields: const {'kind': 'cloud', 'note': null},
      );
      expect(json.requiredString('id'), 'a');
      expect(json.contains('kind'), isFalse);
      expect(json.optionalString('kind'), 'cloud');
      expect(json.optionalString('note'), isNull);
    });

    test('可选字段存在时保留宿主值并校验类型', () {
      final json = StrictJsonObject(
        {'id': 'a', 'kind': 'local', 'note': null},
        requiredFields: const {'id'},
        optionalFields: const {'kind': 'cloud', 'note': null},
      );
      expect(json.optionalString('kind'), 'local');
      expect(json.optionalString('note'), isNull);
      _expectRejects(
        () => StrictJsonObject(
          {'id': 'a', 'kind': 1},
          requiredFields: const {'id'},
          optionalFields: const {'kind': 'cloud'},
        ).optionalString('kind'),
        '可选键类型错误必须拒绝',
      );
    });

    test('数值助手同时校验类型与上下界', () {
      final json = StrictJsonObject(
        {'revision': 3},
        requiredFields: const {'revision'},
      );
      expect(json.requiredInt('revision', min: 0), 3);
      _expectRejects(
        () => StrictJsonObject(
          {'revision': -1},
          requiredFields: const {'revision'},
        ).requiredInt('revision', min: 0),
        '越界必须拒绝',
      );
      _expectRejects(
        () => StrictJsonObject(
          {'revision': '3'},
          requiredFields: const {'revision'},
        ).requiredInt('revision'),
        '类型错误必须拒绝',
      );
    });

    test('UTC 时间助手拒绝非规范时间戳', () {
      final json = StrictJsonObject(
        {'at': '2026-12-01T00:00:00.000Z'},
        requiredFields: const {'at'},
      );
      expect(
        json.requiredUtc('at').toIso8601String(),
        '2026-12-01T00:00:00.000Z',
      );
      for (final raw in [
        '2026-12-01T08:00:00+08:00',
        '2026-99-01T00:00:00.000Z',
        'not-a-date',
      ]) {
        _expectRejects(
          () => StrictJsonObject(
            {'at': raw},
            requiredFields: const {'at'},
          ).requiredUtc('at'),
          '非规范 UTC 时间必须拒绝：$raw',
        );
      }
    });
  });

  group('ReplyPolicyState', () {
    Map<String, Object?> payload() => {
      'policy': 'judge',
      'forceAfterSkips': true,
      'revision': 0,
      'skippedSinceReply': 0,
    };

    test('未知额外键仍被拒绝', () {
      _expectRejects(
        () => ReplyPolicyState.fromJson(_ai, {...payload(), 'extra': 1}),
        '未知键必须拒绝',
      );
    });

    test('该 DTO 没有已知可选字段', () {
      final state = ReplyPolicyState.fromJson(_ai, payload());
      expect(state.policy, ReplyPolicy.judge);
      expect(state.forceAfterSkips, isTrue);
    });

    test('每个必填键缺失时拒绝', () {
      _expectRejectsRequiredFields(payload(), const {
        'policy',
        'forceAfterSkips',
        'revision',
        'skippedSinceReply',
      }, (missing) => ReplyPolicyState.fromJson(_ai, missing));
    });
  });

  group('SkippedMessage / SkippedMessagePage', () {
    Map<String, Object?> row() => {
      'id': 1,
      'at': '2026-11-30T02:00:00.000Z',
      'conversationId': 'conversation-1',
      'senderAccountId': 'account-1',
      'reason': '这条像刷屏',
      'policy': 'judge',
    };

    Map<String, Object?> page() => {
      'items': [row()],
      'total': 1,
    };

    test('未知额外键仍被拒绝', () {
      _expectRejects(
        () => SkippedMessage.fromJson({...row(), 'extra': true}),
        '行未知键必须拒绝',
      );
      _expectRejects(
        () => SkippedMessagePage.fromJson({...page(), 'extra': true}),
        '页未知键必须拒绝',
      );
    });

    test('该 DTO 没有已知可选字段', () {
      final parsed = SkippedMessagePage.fromJson(page());
      expect(parsed.total, 1);
      expect(parsed.items.single.id, '1');
    });

    test('每个必填键缺失时拒绝', () {
      _expectRejectsRequiredFields(row(), const {
        'id',
        'at',
        'conversationId',
        'senderAccountId',
        'reason',
        'policy',
      }, (missing) => SkippedMessage.fromJson(missing));
      _expectRejectsRequiredFields(page(), const {
        'items',
        'total',
      }, (missing) => SkippedMessagePage.fromJson(missing));
    });

    test('清空回执未知键与必填键缺失时仍拒绝', () async {
      for (final (response, reason) in [
        (<String, Object?>{'cleared': 3, 'extra': true}, '未知键必须拒绝'),
        (<String, Object?>{}, '必填键缺失必须拒绝'),
      ]) {
        final host = _FakeConnection('skipped-clear', response: response);
        addTearDown(host.close);
        final result = await SkippedMessagesApi(host).clear(_ai);
        expect(result, isA<SkippedMessagesUnavailable>(), reason: reason);
      }
    });
  });

  group('OwnerRuleGreetingSettings', () {
    Map<String, Object?> payload() => {
      'revision': 0,
      'enabled': false,
      'localMinute': 540,
      'offsetMinutes': 480,
      'quietStartMinute': 1380,
      'quietEndMinute': 480,
      'globalBlocked': false,
      'globalRevision': 0,
      'socialLevel': 'L3',
      'chatRevision': 1,
      'budgetReady': true,
      'lastSentAt': '2026-12-01T00:00:00.000Z',
    };

    test('未知额外键仍被拒绝', () {
      _expectRejects(
        () => OwnerRuleGreetingSettings.fromJson(_ai, {
          ...payload(),
          'extra': true,
        }),
        '未知键必须拒绝',
      );
    });

    test('该 DTO 的 T3 字段整体缺失时按 null 默认值解析', () {
      final state = OwnerRuleGreetingSettings.fromJson(_ai, payload());
      expect(state.offsetMinutes, 480);
      expect(state.socialLevel, 'L3');
      expect(state.chatRevision, 1);
      expect(state.lastSentAt, isNotNull);
      expect(state.plan.timeZoneId, isNull);
      expect(state.plan.timeZoneSource, isNull);
      expect(state.plan.nextDueUtc, isNull);
      expect(state.plan.nextNominalLocal, isNull);
      expect(state.plan.pendingState, isNull);
      expect(state.plan.lastSkipReason, isNull);
      expect(state.plan.hasNextPlan, isFalse);
    });

    test('每个必填键缺失时拒绝', () {
      _expectRejectsRequiredFields(payload(), const {
        'revision',
        'enabled',
        'localMinute',
        'offsetMinutes',
        'quietStartMinute',
        'quietEndMinute',
        'globalBlocked',
        'globalRevision',
        'socialLevel',
        'chatRevision',
        'budgetReady',
        'lastSentAt',
      }, (missing) => OwnerRuleGreetingSettings.fromJson(_ai, missing));
    });

    test('GlobalGreetingStop 未知键与必填缺失仍拒绝', () {
      const payload = {'revision': 0, 'blocked': false};
      _expectRejects(
        () => GlobalGreetingStop.fromJson({...payload, 'extra': true}),
        '未知键必须拒绝',
      );
      _expectRejectsRequiredFields(payload, const {
        'revision',
        'blocked',
      }, GlobalGreetingStop.fromJson);
    });
  });

  group('OwnerModelProactiveSettings', () {
    Map<String, Object?> payload() => {
      'revision': 0,
      'enabled': false,
      'localMinute': 540,
      'offsetMinutes': 480,
      'quietStartMinute': 1380,
      'quietEndMinute': 480,
      'intervalMinutes': 1440,
      'globalBlocked': false,
      'globalRevision': 0,
      'socialLevel': 'L3',
      'chatRevision': 1,
      'budgetReady': true,
      'lastSentAt': '2026-12-01T00:00:00.000Z',
      'actor': 'owner',
      'changedAt': '2026-12-01T00:00:00.000Z',
      'reason': '主人调整主动消息设置',
      'dailyLimit': 3,
    };

    test('未知额外键仍被拒绝', () {
      _expectRejects(
        () => OwnerModelProactiveSettings.fromJson(_ai, {
          ...payload(),
          'extra': true,
        }),
        '未知键必须拒绝',
      );
    });

    test('actor/changedAt 成对可选；reason 与 dailyLimit 可单独缺省', () {
      final withoutSource = Map<String, Object?>.of(payload())
        ..remove('actor')
        ..remove('changedAt');
      final state = OwnerModelProactiveSettings.fromJson(_ai, withoutSource);
      expect(state.actor, isNull);
      expect(state.changedAt, isNull);

      final withoutReason = Map<String, Object?>.of(payload())
        ..remove('reason');
      expect(
        OwnerModelProactiveSettings.fromJson(_ai, withoutReason).reason,
        isNull,
      );

      // dailyLimit 只做边界校验、不进入展示模型；缺失时按默认值忽略。
      final withoutDailyLimit = Map<String, Object?>.of(payload())
        ..remove('dailyLimit');
      expect(
        OwnerModelProactiveSettings.fromJson(_ai, withoutDailyLimit).revision,
        0,
      );
    });

    test('每个必填键缺失时拒绝', () {
      _expectRejectsRequiredFields(payload(), const {
        'revision',
        'enabled',
        'localMinute',
        'offsetMinutes',
        'quietStartMinute',
        'quietEndMinute',
        'intervalMinutes',
        'globalBlocked',
        'globalRevision',
        'socialLevel',
        'chatRevision',
        'budgetReady',
        'lastSentAt',
      }, (missing) => OwnerModelProactiveSettings.fromJson(_ai, missing));
    });

    test('GlobalProactiveStop 未知键与必填缺失仍拒绝', () {
      const payload = {'revision': 0, 'blocked': false};
      _expectRejects(
        () => GlobalProactiveStop.fromJson({...payload, 'extra': true}),
        '未知键必须拒绝',
      );
      _expectRejectsRequiredFields(payload, const {
        'revision',
        'blocked',
      }, GlobalProactiveStop.fromJson);
    });
  });

  group('OwnerReplyPreferences', () {
    const target = <String, Object?>{
      'providerId': 'fixture-provider',
      'model': 'fixture-chat-model',
      'origin': 'https://provider.example.invalid:8443',
      'token': 'fixture-target-A',
    };
    Map<String, Object?> payload() => {
      'revision': 0,
      'enabled': false,
      'length': 'brief',
      'format': 'bullets',
      'target': target,
    };

    Future<OwnerReplyPreferenceResult> read(Map<String, Object?> response) {
      final host = _FakeConnection('preferences', response: response);
      addTearDown(host.close);
      return OwnerReplyPreferencesApi(host).read(_ai);
    }

    test('未知额外键仍被拒绝', () async {
      final result = await read({...payload(), 'extra': true});
      expect(result.state, isNull);
      expect(result.problem, OwnerReplyPreferenceProblem.malformed);
    });

    test('该 DTO 没有已知可选字段', () async {
      final result = await read(payload());
      expect(result.state, isNotNull);
      expect(result.state!.length, OwnerReplyLength.brief);
      expect(result.state!.format, OwnerReplyFormat.bullets);
      expect(result.state!.target, isNotNull);
    });

    test('每个必填键缺失时拒绝', () async {
      for (final field in const {
        'revision',
        'enabled',
        'length',
        'format',
        'target',
      }) {
        final missing = Map<String, Object?>.of(payload())..remove(field);
        final result = await read(missing);
        expect(result.state, isNull, reason: '$field 缺失时必须拒绝');
        expect(result.problem, OwnerReplyPreferenceProblem.malformed);
      }
    });
  });

  group('LocalModelStatus', () {
    Map<String, Object?> payload() => {
      'backend': 'flash',
      'configured': true,
      'installed': false,
      'model': 'qwen2.5-0.6b',
      'displayName': '本机小模型',
      'endpointMasked': '127.0.0.1:11434/v1',
      'lastChangedAt': '2026-12-01T00:00:00.000Z',
      'lastChangedBy': '主人',
    };

    test('未知额外键仍被拒绝', () {
      _expectRejects(
        () => LocalModelStatus.fromJson({...payload(), 'extra': true}),
        '未知键必须拒绝',
      );
    });

    test('该 DTO 没有已知可选字段', () {
      final status = LocalModelStatus.fromJson(payload());
      expect(status.model, 'qwen2.5-0.6b');
      expect(status.lastChangedAt, isNotNull);
    });

    test('每个必填键缺失时拒绝', () {
      _expectRejectsRequiredFields(payload(), const {
        'backend',
        'configured',
        'installed',
        'model',
        'displayName',
        'endpointMasked',
        'lastChangedAt',
        'lastChangedBy',
      }, LocalModelStatus.fromJson);
    });
  });

  group('ProviderConfigView', () {
    Map<String, Object?> payload() => {
      'id': 'prov-1',
      'name': 'P',
      'base_url': 'https://provider.example/v1',
      'key_mask': '****abcd',
      'enabled': true,
      'capabilities': ['chat'],
    };

    test('未知额外键仍被拒绝', () {
      _expectRejects(
        () => ProviderConfigView.fromJson({...payload(), 'api_key': 'leak'}),
        '未知键必须拒绝',
      );
    });

    test('kind 缺失时按 cloud 默认值解析', () {
      final view = ProviderConfigView.fromJson(payload());
      expect(view.id, 'prov-1');
      expect(view.name, 'P');
      expect(
        () => ProviderConfigView.fromJson({...payload(), 'kind': 'cloud'}),
        returnsNormally,
      );
      expect(
        () => ProviderConfigView.fromJson({...payload(), 'kind': 'local'}),
        returnsNormally,
      );
      _expectRejects(
        () => ProviderConfigView.fromJson({...payload(), 'kind': 'proxy'}),
        '未知 kind 必须拒绝',
      );
    });

    test('每个必填键缺失时拒绝', () {
      _expectRejectsRequiredFields(payload(), const {
        'id',
        'name',
        'base_url',
        'key_mask',
        'enabled',
        'capabilities',
      }, ProviderConfigView.fromJson);
    });
  });

  group('Moment', () {
    Map<String, Object?> payload() => {
      'id': 'moment-1',
      'authorId': 'owner',
      'authorName': '小鲸',
      'visibility': 'friends',
      'text': '今天的晚霞很好看',
      'topics': ['旅行'],
      'seq': 1,
      'createdAt': '2026-11-20T08:00:00.000Z',
      'likeCount': 0,
      'commentCount': 0,
      'likedByMe': false,
    };

    test('未知额外键仍被拒绝', () {
      _expectRejects(
        () => Moment.fromJson({...payload(), 'extra': true}),
        '未知键必须拒绝',
      );
    });

    test('配图三元组整体缺失时按无配图默认值解析', () {
      final moment = Moment.fromJson(payload());
      expect(moment.attachmentId, isNull);
      expect(moment.generated, isFalse);
      expect(moment.generatedLabel, isNull);
    });

    test('配图三元组只出现一部分时仍拒绝，避免半成品元数据', () {
      for (final partial in [
        {...payload(), 'attachmentId': 'attachment-1'},
        {...payload(), 'generated': true},
        {...payload(), 'generatedLabel': '生成'},
      ]) {
        _expectRejects(() => Moment.fromJson(partial), '不完整的配图扩展必须拒绝');
      }
    });

    test('每个必填键缺失时拒绝', () {
      _expectRejectsRequiredFields(payload(), const {
        'id',
        'authorId',
        'authorName',
        'visibility',
        'text',
        'topics',
        'seq',
        'createdAt',
        'likeCount',
        'commentCount',
        'likedByMe',
      }, Moment.fromJson);
    });
  });

  group('R3/T3 计划投影可选字段（设置读写路由）', () {
    Map<String, Object?> proactivePayload() => {
      'revision': 4,
      'enabled': true,
      'localMinute': 150,
      'offsetMinutes': -300,
      'quietStartMinute': 1380,
      'quietEndMinute': 480,
      'intervalMinutes': 1440,
      'globalBlocked': false,
      'globalRevision': 0,
      'socialLevel': 'L3',
      'chatRevision': 1,
      'budgetReady': true,
      'lastSentAt': null,
    };

    Map<String, Object?> greetingPayload() => {
      'revision': 4,
      'enabled': true,
      'localMinute': 150,
      'offsetMinutes': -300,
      'quietStartMinute': 1380,
      'quietEndMinute': 480,
      'globalBlocked': false,
      'globalRevision': 0,
      'socialLevel': 'L3',
      'chatRevision': 1,
      'budgetReady': true,
      'lastSentAt': null,
    };

    /// 宿主在旧设置响应上只增可选字段（纽约 2026-03-08 春季切夏令时示例）。
    Map<String, Object?> planPayload() => {
      'timeZoneId': 'America/New_York',
      'zoneRevision': 2,
      'timeZoneSource': 'iana',
      'effectiveOffsetMinutes': -300,
      'zoneDataVersion': '2026e',
      'catchUpMinutes': 15,
      'nextPlanLocalDay': '2026-03-08',
      'nextPlanSlot': 150,
      'nextNominalLocal': '2026-03-08 02:30',
      'nextNominalAtUtc': '2026-03-08T07:00:00.000Z',
      'nextDueLocal': '2026-03-08 08:00',
      'nextDueUtc': '2026-03-08T12:00:00.000Z',
      'nextCatchUpUntilUtc': '2026-03-08T12:15:00.000Z',
      'nextDeferredByQuiet': true,
      'pendingState': 'scheduled',
      'pendingReason': null,
      'lastAttemptAt': null,
      'lastSkipReason': null,
      'lastSkipDetail': null,
      'lastSkipAt': null,
      'asOf': '2026-03-07T13:00:00.000Z',
    };

    OwnerModelProactiveSettings parseProactive(Map<String, Object?> json) =>
        OwnerModelProactiveSettings.fromJson(_ai, json);

    OwnerRuleGreetingSettings parseGreeting(Map<String, Object?> json) =>
        OwnerRuleGreetingSettings.fromJson(_ai, json);

    test('未知额外键仍被拒绝', () {
      _expectRejects(
        () => parseProactive({...proactivePayload(), ...planPayload(), 'x': 1}),
        '未知键必须拒绝',
      );
      _expectRejects(
        () => parseGreeting({...greetingPayload(), ...planPayload(), 'x': 1}),
        '未知键必须拒绝',
      );
      _expectRejects(
        () => parseProactive({...proactivePayload(), 'nextPlan': 'oops'}),
        '未列入白名单的 T3 键必须拒绝',
      );
    });

    test('新可选字段整体缺失时按默认值解析（旧宿主）', () {
      final plans = [
        parseProactive(proactivePayload()).plan,
        parseGreeting(greetingPayload()).plan,
      ];
      for (final plan in plans) {
        expect(plan.timeZoneId, isNull);
        expect(plan.zoneRevision, isNull);
        expect(plan.timeZoneSource, isNull);
        expect(plan.effectiveOffsetMinutes, isNull);
        expect(plan.zoneDataVersion, isNull);
        expect(plan.catchUpMinutes, isNull);
        expect(plan.nextNominalLocal, isNull);
        expect(plan.nextDueLocal, isNull);
        expect(plan.nextNominalAtUtc, isNull);
        expect(plan.nextDueUtc, isNull);
        expect(plan.nextCatchUpUntilUtc, isNull);
        expect(plan.nextPlanLocalDay, isNull);
        expect(plan.nextPlanSlot, isNull);
        expect(plan.nextDeferredByQuiet, isNull);
        expect(plan.pendingState, isNull);
        expect(plan.pendingReason, isNull);
        expect(plan.lastAttemptAt, isNull);
        expect(plan.lastSkipAt, isNull);
        expect(plan.lastSkipReason, isNull);
        expect(plan.lastSkipDetail, isNull);
        expect(plan.asOf, isNull);
        expect(plan.hasNextPlan, isFalse);
      }
    });

    test('新可选字段存在时严格解析并保留宿主值', () {
      final proactive = OwnerModelProactiveSettings.fromJson(_ai, {
        ...proactivePayload(),
        ...planPayload(),
      });
      final greeting = OwnerRuleGreetingSettings.fromJson(_ai, {
        ...greetingPayload(),
        ...planPayload(),
      });
      for (final plan in [proactive.plan, greeting.plan]) {
        expect(plan.timeZoneId, 'America/New_York');
        expect(plan.zoneRevision, 2);
        expect(plan.timeZoneSource, TimeZoneSource.iana);
        expect(plan.effectiveOffsetMinutes, -300);
        expect(plan.zoneDataVersion, '2026e');
        expect(plan.catchUpMinutes, 15);
        expect(plan.nextNominalLocal, '2026-03-08 02:30');
        expect(plan.nextDueLocal, '2026-03-08 08:00');
        expect(
          plan.nextNominalAtUtc!.toIso8601String(),
          '2026-03-08T07:00:00.000Z',
        );
        expect(plan.nextDueUtc!.toIso8601String(), '2026-03-08T12:00:00.000Z');
        expect(
          plan.nextCatchUpUntilUtc!.toIso8601String(),
          '2026-03-08T12:15:00.000Z',
        );
        expect(plan.nextPlanLocalDay, '2026-03-08');
        expect(plan.nextPlanSlot, 150);
        expect(plan.nextDeferredByQuiet, isTrue);
        expect(plan.pendingState, ProactivePendingState.scheduled);
        expect(plan.pendingReason, isNull);
        expect(plan.asOf!.toIso8601String(), '2026-03-07T13:00:00.000Z');
        expect(plan.hasNextPlan, isTrue);
      }
    });

    test('跳过原因与待处理状态覆盖 T3 口径枚举', () {
      for (final (raw, expected) in [
        ('quiet', ProactiveSkipReason.quiet),
        ('expired', ProactiveSkipReason.expired),
        ('quota', ProactiveSkipReason.quota),
        ('budget', ProactiveSkipReason.budget),
        ('grant_revoked', ProactiveSkipReason.grantRevoked),
        ('plan_disabled', ProactiveSkipReason.planDisabled),
        ('level', ProactiveSkipReason.level),
        ('global_stop', ProactiveSkipReason.globalStop),
        ('zone_unknown', ProactiveSkipReason.zoneUnknown),
        ('zone_changed', ProactiveSkipReason.zoneChanged),
        ('model_unavailable', ProactiveSkipReason.modelUnavailable),
        ('failed', ProactiveSkipReason.failed),
        ('cancelled', ProactiveSkipReason.cancelled),
        ('superseded', ProactiveSkipReason.superseded),
      ]) {
        final state = OwnerModelProactiveSettings.fromJson(_ai, {
          ...proactivePayload(),
          'lastSkipReason': raw,
          'lastSkipDetail': 'quota_ai_cooldown',
        });
        expect(state.plan.lastSkipReason, expected, reason: raw);
        expect(state.plan.lastSkipDetail, 'quota_ai_cooldown');
      }
      for (final (raw, expected) in [
        ('disabled', ProactivePendingState.disabled),
        ('blocked', ProactivePendingState.blocked),
        ('scheduled', ProactivePendingState.scheduled),
        ('deferred', ProactivePendingState.deferred),
        ('claimed', ProactivePendingState.claimed),
        ('due', ProactivePendingState.due),
      ]) {
        final state = OwnerRuleGreetingSettings.fromJson(_ai, {
          ...greetingPayload(),
          'pendingState': raw,
          'pendingReason': 'quota_ai_cooldown',
        });
        expect(state.plan.pendingState, expected, reason: raw);
        expect(state.plan.pendingReason, 'quota_ai_cooldown');
      }
      // 未知枚举值仍拒绝（含与新值拼写相近的写法）。
      for (final unknown in const [
        'zoneChanged',
        'zone-changed',
        'cooldown',
        '',
      ]) {
        _expectRejects(
          () => parseProactive({
            ...proactivePayload(),
            'lastSkipReason': unknown,
          }),
          '未知 lastSkipReason 必须拒绝：$unknown',
        );
      }
    });

    test('新可选字段类型、范围、格式或枚举错误时拒绝', () {
      for (final invalid in <Map<String, Object?>>[
        {'timeZoneSource': 'utc'},
        {'timeZoneId': 'America//New_York'},
        {'timeZoneId': 'Not A Zone'},
        {'zoneRevision': -1},
        {'effectiveOffsetMinutes': 900},
        {'zoneDataVersion': '2026 e'},
        {'catchUpMinutes': -1},
        {'nextNominalLocal': '2026-03-08T02:30'},
        {'nextNominalLocal': '2026-02-30 02:30'},
        {'nextDueLocal': '2026-03-08 24:00'},
        {'nextPlanLocalDay': '2026-13-08'},
        {'nextPlanSlot': 1440},
        {'nextDueUtc': '2026-03-08T12:00:00+08:00'},
        {'nextCatchUpUntilUtc': 'soon'},
        {'nextDeferredByQuiet': 'true'},
        {'pendingState': 'queued'},
        {'lastSkipReason': 'cooldown'},
        {'lastSkipDetail': 'baddetail'},
        {'lastSkipDetail': List.filled(201, 'x').join()},
        {'asOf': '2026-03-07T13:00:00Z'},
      ]) {
        _expectRejects(
          () => parseProactive({
            ...proactivePayload(),
            ...planPayload(),
            ...invalid,
          }),
          'T3 字段无效必须拒绝：$invalid',
        );
        _expectRejects(
          () => parseGreeting({
            ...greetingPayload(),
            ...planPayload(),
            ...invalid,
          }),
          'T3 字段无效必须拒绝：$invalid',
        );
      }
    });

    test('跨字段不变量被拒绝', () {
      for (final invalid in <Map<String, Object?>>[
        // 静默顺延只会把到期推后。
        {'nextNominalAtUtc': '2026-03-08T12:30:00.000Z'},
        // 补发窗截止不早于到期。
        {'nextCatchUpUntilUtc': '2026-03-08T11:59:00.000Z'},
        // 时区来源与时区名不能自相矛盾。
        {'timeZoneSource': 'iana', 'timeZoneId': null},
        {'timeZoneId': 'America/New_York', 'timeZoneSource': 'legacy_offset'},
      ]) {
        _expectRejects(
          () => parseProactive({
            ...proactivePayload(),
            ...planPayload(),
            ...invalid,
          }),
          'T3 跨字段不一致必须拒绝：$invalid',
        );
      }
    });

    test('启用态仅凭 IANA 时区（offsetMinutes 为 null）可解析', () {
      final proactive = {
        ...proactivePayload(),
        'offsetMinutes': null,
        'timeZoneId': 'America/New_York',
        'timeZoneSource': 'iana',
      };
      final greeting = {
        ...greetingPayload(),
        'offsetMinutes': null,
        'timeZoneId': 'America/New_York',
        'timeZoneSource': 'iana',
      };
      expect(parseProactive(proactive).plan.timeZoneId, 'America/New_York');
      expect(parseGreeting(greeting).plan.timeZoneId, 'America/New_York');
      // 二者皆缺仍拒绝。
      _expectRejects(
        () => parseProactive({...proactivePayload(), 'offsetMinutes': null}),
        '无时区可解析时必须拒绝',
      );
      _expectRejects(
        () => parseGreeting({...greetingPayload(), 'offsetMinutes': null}),
        '无时区可解析时必须拒绝',
      );
    });

    test('每个必填键缺失时拒绝', () {
      _expectRejectsRequiredFields(
        {...proactivePayload(), ...planPayload()},
        const {
          'revision',
          'enabled',
          'localMinute',
          'offsetMinutes',
          'quietStartMinute',
          'quietEndMinute',
          'intervalMinutes',
          'globalBlocked',
          'globalRevision',
          'socialLevel',
          'chatRevision',
          'budgetReady',
          'lastSentAt',
        },
        parseProactive,
      );
      _expectRejectsRequiredFields(
        {...greetingPayload(), ...planPayload()},
        const {
          'revision',
          'enabled',
          'localMinute',
          'offsetMinutes',
          'quietStartMinute',
          'quietEndMinute',
          'globalBlocked',
          'globalRevision',
          'socialLevel',
          'chatRevision',
          'budgetReady',
          'lastSentAt',
        },
        parseGreeting,
      );
    });

    test('PUT 仅在用户实际选择时带 timeZoneId', () async {
      final response = {...proactivePayload(), 'revision': 5};
      final host = _RecordingConnection('t3-write', response: response);
      addTearDown(host.close);
      final api = OwnerModelProactiveApi(host);
      final current = OwnerModelProactiveSettings.fromJson(
        _ai,
        proactivePayload(),
      );

      // 缺省：整键省略。
      final unchanged = await api.writeSettings(
        _ai,
        current: current,
        enabled: true,
        localMinute: 150,
        offsetMinutes: -300,
        quietStartMinute: 1380,
        quietEndMinute: 480,
        intervalMinutes: 1440,
      );
      expect(unchanged, isA<ProactiveSettingsWritten>());
      expect(host.bodies.single.containsKey('timeZoneId'), isFalse);

      // 写入 IANA：回执必须回显同一时区。
      host.response = {
        ...response,
        'timeZoneId': 'America/New_York',
        'timeZoneSource': 'iana',
      };
      final set = await api.writeSettings(
        _ai,
        current: current,
        enabled: true,
        localMinute: 150,
        offsetMinutes: -300,
        quietStartMinute: 1380,
        quietEndMinute: 480,
        intervalMinutes: 1440,
        timeZone: const ProactiveTimeZoneSet('America/New_York'),
      );
      expect(set, isA<ProactiveSettingsWritten>());
      expect(host.bodies.last['timeZoneId'], 'America/New_York');

      // 清除：显式 null，回执不得仍带时区。
      host.response = response;
      final cleared = await api.writeSettings(
        _ai,
        current: current,
        enabled: true,
        localMinute: 150,
        offsetMinutes: -300,
        quietStartMinute: 1380,
        quietEndMinute: 480,
        intervalMinutes: 1440,
        timeZone: const ProactiveTimeZoneCleared(),
      );
      expect(cleared, isA<ProactiveSettingsWritten>());
      expect(host.bodies.last.containsKey('timeZoneId'), isTrue);
      expect(host.bodies.last['timeZoneId'], isNull);

      // 回执未回显所写时区：结果未知，不伪造成功。
      final mismatch = await api.writeSettings(
        _ai,
        current: current,
        enabled: true,
        localMinute: 150,
        offsetMinutes: -300,
        quietStartMinute: 1380,
        quietEndMinute: 480,
        intervalMinutes: 1440,
        timeZone: const ProactiveTimeZoneSet('Asia/Shanghai'),
      );
      expect(
        (mismatch as ProactiveUnavailable).problem,
        ProactiveProblem.unknown,
      );

      // 非法 IANA：本地拒绝，不发请求。
      final before = host.bodies.length;
      final refused = await api.writeSettings(
        _ai,
        current: current,
        enabled: true,
        localMinute: 150,
        offsetMinutes: -300,
        quietStartMinute: 1380,
        quietEndMinute: 480,
        intervalMinutes: 1440,
        timeZone: const ProactiveTimeZoneSet('Not A Zone'),
      );
      expect(
        (refused as ProactiveUnavailable).problem,
        ProactiveProblem.refused,
      );
      expect(host.bodies.length, before);
    });

    test('仅 IANA 时区（offsetMinutes 为 null）可授权；三者皆缺本地拒绝', () async {
      final ianaOnly = {
        ...proactivePayload(),
        'offsetMinutes': null,
        'timeZoneId': 'America/New_York',
        'timeZoneSource': 'iana',
      };
      final host = _RecordingConnection(
        't3-iana-only',
        response: {...ianaOnly, 'revision': 5},
      );
      addTearDown(host.close);
      final api = OwnerModelProactiveApi(host);
      final current = OwnerModelProactiveSettings.fromJson(_ai, ianaOnly);
      final written = await api.writeSettings(
        _ai,
        current: current,
        enabled: true,
        localMinute: 150,
        offsetMinutes: null,
        quietStartMinute: 1380,
        quietEndMinute: 480,
        intervalMinutes: 1440,
        timeZone: const ProactiveTimeZoneSet('America/New_York'),
      );
      expect(written, isA<ProactiveSettingsWritten>());
      expect(host.bodies.single['offsetMinutes'], isNull);
      expect(host.bodies.single['timeZoneId'], 'America/New_York');

      // 已存 IANA + 不带 timeZoneId 的授权同样可写。
      final stored = await api.writeSettings(
        _ai,
        current: current,
        enabled: true,
        localMinute: 150,
        offsetMinutes: null,
        quietStartMinute: 1380,
        quietEndMinute: 480,
        intervalMinutes: 1440,
      );
      expect(stored, isA<ProactiveSettingsWritten>());
      expect(host.bodies.last.containsKey('timeZoneId'), isFalse);

      // 偏移、已存 IANA、本次 timeZoneId 三者皆缺：本地拒绝，不发请求。
      final noZone = {...proactivePayload(), 'offsetMinutes': null, 'enabled': false};
      final withoutZone = OwnerModelProactiveSettings.fromJson(_ai, noZone);
      final before = host.bodies.length;
      final refused = await api.writeSettings(
        _ai,
        current: withoutZone,
        enabled: true,
        localMinute: 150,
        offsetMinutes: null,
        quietStartMinute: 1380,
        quietEndMinute: 480,
        intervalMinutes: 1440,
      );
      expect(
        (refused as ProactiveUnavailable).problem,
        ProactiveProblem.refused,
      );
      expect(host.bodies.length, before);
    });

    test('规则问候 PUT 同样只增可选 timeZoneId', () async {
      final response = {...greetingPayload(), 'revision': 5};
      final host = _RecordingConnection(
        't3-greeting-write',
        response: response,
      );
      addTearDown(host.close);
      final api = OwnerRuleGreetingApi(host);
      final current = OwnerRuleGreetingSettings.fromJson(
        _ai,
        greetingPayload(),
      );
      final unchanged = await api.writeSettings(
        _ai,
        current: current,
        enabled: true,
        localMinute: 150,
        offsetMinutes: -300,
        quietStartMinute: 1380,
        quietEndMinute: 480,
      );
      expect(unchanged, isA<GreetingSettingsWritten>());
      expect(host.bodies.single.containsKey('timeZoneId'), isFalse);

      host.response = {
        ...response,
        'timeZoneId': 'Asia/Shanghai',
        'timeZoneSource': 'iana',
      };
      final set = await api.writeSettings(
        _ai,
        current: current,
        enabled: true,
        localMinute: 150,
        offsetMinutes: -300,
        quietStartMinute: 1380,
        quietEndMinute: 480,
        timeZone: const ProactiveTimeZoneSet('Asia/Shanghai'),
      );
      expect(set, isA<GreetingSettingsWritten>());
      expect(host.bodies.last['timeZoneId'], 'Asia/Shanghai');
    });
  });

  group('ScheduledMessage（R3/T3 逐条可选字段）', () {
    Map<String, Object?> row() => {
      'id': 'scheduled-1',
      'conversationId': 'conversation-1',
      'deliverAt': '2026-12-20T00:00:00.000Z',
      'status': 'pending',
    };

    test('未知额外键仍被拒绝', () {
      expect(
        ScheduledMessage.tryParse({...row(), 'extra': true}, 'conversation-1'),
        isNull,
        reason: '未知键必须拒绝',
      );
    });

    test('新可选字段缺失时按默认值解析', () {
      final item = ScheduledMessage.tryParse(row(), 'conversation-1')!;
      expect(item.nextDueLocal, isNull);
      expect(item.catchUpUntilUtc, isNull);
      expect(item.pendingState, isNull);
      expect(item.lastSkipReason, isNull);
      expect(item.lastSkipDetail, isNull);
    });

    test('新可选字段存在时严格解析', () {
      final item = ScheduledMessage.tryParse({
        ...row(),
        'nextDueLocal': '2026-12-20 08:00',
        'catchUpUntilUtc': '2026-12-20T00:15:00.000Z',
        'pendingState': 'scheduled',
        'lastSkipReason': 'expired',
        'lastSkipDetail': 'validity_elapsed',
      }, 'conversation-1')!;
      expect(item.nextDueLocal, '2026-12-20 08:00');
      expect(
        item.catchUpUntilUtc!.toIso8601String(),
        '2026-12-20T00:15:00.000Z',
      );
      expect(item.pendingState, ScheduledPendingState.scheduled);
      expect(item.lastSkipReason, ScheduledSkipReason.expired);
      expect(item.lastSkipDetail, 'validity_elapsed');
    });

    test('新可选字段类型、格式或枚举错误时拒绝', () {
      for (final invalid in <Map<String, Object?>>[
        {'nextDueLocal': '2026-12-20T08:00'},
        {'nextDueLocal': '2026-02-30 08:00'},
        {'catchUpUntilUtc': '2026-12-20T00:15:00+08:00'},
        {'pendingState': 'pending'},
        {'lastSkipReason': 'quota'},
        {'lastSkipDetail': 3},
      ]) {
        expect(
          ScheduledMessage.tryParse({...row(), ...invalid}, 'conversation-1'),
          isNull,
          reason: 'T3 字段无效必须拒绝：$invalid',
        );
      }
    });

    test('每个必填键缺失时拒绝', () {
      for (final field in const {
        'id',
        'conversationId',
        'deliverAt',
        'status',
      }) {
        final missing = Map<String, Object?>.of(row())..remove(field);
        expect(
          ScheduledMessage.tryParse(missing, 'conversation-1'),
          isNull,
          reason: '必填字段 $field 缺失时必须拒绝',
        );
      }
    });
  });

  group('AgentScheduleItem（R3/T3 逐条可选字段）', () {
    Map<String, Object?> row() => {
      'scheduleId': 's-1',
      'prompt': '每天早上提醒我喝水',
      'dueAt': '2026-12-20T00:00:00.000Z',
      'recurrence': 'daily',
      'enabled': true,
      'deliverToChat': false,
    };

    test('未知额外键仍被拒绝', () {
      _expectRejects(
        () => AgentScheduleItem.fromJson({...row(), 'extra': true}),
        '未知键必须拒绝',
      );
    });

    test('宿主既有投影键与 T3 字段缺失时按默认值解析', () {
      final item = AgentScheduleItem.fromJson(row());
      expect(item.scheduleId, 's-1');
      expect(item.lastStatus, isNull);
      expect(item.nextDueUtc, isNull);
      expect(item.nextDueLocal, isNull);
      expect(item.pendingState, isNull);
      expect(item.lastSkipReason, isNull);
    });

    test('宿主既有投影键与 T3 字段存在时严格解析', () {
      final item = AgentScheduleItem.fromJson({
        ...row(),
        'aiId': 'profile-a',
        'allowedToolIds': const <String>['read'],
        'budgetCaps': const <String, Object?>{'maxSteps': 4},
        'lastRunId': 'run-1',
        'lastStatus': 'succeeded',
        'lastDeliveryStatus': 'delivered',
        'lastFiredAt': '2026-12-19T00:00:00.000Z',
        'consumedAt': null,
        'createdAt': '2026-12-01T00:00:00.000Z',
        'updatedAt': '2026-12-19T00:00:00.000Z',
        'nextDueUtc': '2026-12-20T00:00:00.000Z',
        'nextDueLocal': '2026-12-20 08:00',
        'pendingState': 'scheduled',
        'lastSkipReason': 'plan_disabled',
      });
      expect(item.lastStatus, 'succeeded');
      expect(item.nextDueUtc!.toIso8601String(), '2026-12-20T00:00:00.000Z');
      expect(item.nextDueLocal, '2026-12-20 08:00');
      expect(item.pendingState, AgentSchedulePendingState.scheduled);
      expect(item.lastSkipReason, AgentScheduleSkipReason.planDisabled);
    });

    test('T3 字段类型、格式或枚举错误时拒绝', () {
      for (final invalid in <Map<String, Object?>>[
        {'nextDueUtc': '2026-12-20T00:00:00+08:00'},
        {'nextDueLocal': '2026-12-20T08:00'},
        {'pendingState': 'due'},
        {'lastSkipReason': 'quiet'},
      ]) {
        _expectRejects(
          () => AgentScheduleItem.fromJson({...row(), ...invalid}),
          'T3 字段无效必须拒绝：$invalid',
        );
      }
    });

    test('每个必填键缺失时拒绝', () {
      _expectRejectsRequiredFields(row(), const {
        'scheduleId',
        'prompt',
        'dueAt',
        'recurrence',
        'enabled',
        'deliverToChat',
      }, AgentScheduleItem.fromJson);
    });
  });
}

class _FakeConnection extends HostConnection {
  _FakeConnection(String host, {this.response = const <String, Object?>{}})
    : super(Uri.parse('http://$host.invalid'), 'synthetic');

  Map<String, Object?> response;

  @override
  Future<Map<String, Object?>> getBoundedJson(
    String path, {
    required int maxResponseBytes,
    HostReadCancellation? cancellation,
  }) async => response;

  @override
  Future<Map<String, Object?>> request(
    String method,
    String path, {
    Map<String, Object?>? body,
    Map<String, String>? query,
    bool retryAuthentication = true,
    bool allowEmptySuccess = false,
  }) async => response;
}

/// 记录写请求体的假宿主，用于验证「只增可选字段」的写侧形状。
class _RecordingConnection extends HostConnection {
  _RecordingConnection(String host, {required this.response})
    : super(Uri.parse('http://$host.invalid'), 'synthetic');

  Map<String, Object?> response;
  final bodies = <Map<String, Object?>>[];

  @override
  Future<Map<String, Object?>> request(
    String method,
    String path, {
    Map<String, Object?>? body,
    Map<String, String>? query,
    bool retryAuthentication = true,
    bool allowEmptySuccess = false,
  }) async {
    if (body != null) bodies.add(Map<String, Object?>.unmodifiable(body));
    return response;
  }
}
