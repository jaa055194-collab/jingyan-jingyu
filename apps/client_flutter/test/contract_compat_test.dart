import 'package:client_flutter/net/ai_config_write_api.dart';
import 'package:client_flutter/net/host_connection.dart';
import 'package:client_flutter/net/local_model_api.dart';
import 'package:client_flutter/net/moments_api.dart';
import 'package:client_flutter/net/owner_model_proactive_api.dart';
import 'package:client_flutter/net/owner_reply_preferences_api.dart';
import 'package:client_flutter/net/owner_rule_greeting_api.dart';
import 'package:client_flutter/net/reply_policy_api.dart';
import 'package:client_flutter/net/skipped_messages_api.dart';
import 'package:client_flutter/net/strict_json.dart';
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

    test('该 DTO 没有已知可选字段', () {
      final state = OwnerRuleGreetingSettings.fromJson(_ai, payload());
      expect(state.offsetMinutes, 480);
      expect(state.socialLevel, 'L3');
      expect(state.chatRevision, 1);
      expect(state.lastSentAt, isNotNull);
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
