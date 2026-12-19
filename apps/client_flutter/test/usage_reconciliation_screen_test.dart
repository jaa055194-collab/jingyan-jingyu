import 'dart:async';

import 'package:client_flutter/app/app_theme.dart';
import 'package:client_flutter/features/model_center/usage_reconciliation_screen.dart';
import 'package:client_flutter/net/usage_attempts_api.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';

Map<String, Object?> _bucket({
  String bucketKind = 'dailyTokens',
  String scope = 'daily',
  String unit = 'token',
  Object? currency,
  Object? limit = '100000',
  Object? settled = '70000',
  Object? held = '20000',
  Object? available = '10000',
  String boundState = 'known',
}) => {
  'bucketKind': bucketKind,
  'scope': scope,
  'unit': unit,
  'currency': currency,
  'limit': limit,
  'settled': settled,
  'held': held,
  'available': available,
  'boundState': boundState,
};

Map<String, Object?> _attempt({
  String publicId = 'att-1',
  String startedAtUtc = '2026-12-19T12:00:00.000Z',
  String capability = 'tts',
  String state = 'pendingReview',
  Object? reason = 'awaitingReceipt',
  String costStatus = 'unknown',
  List<Map<String, Object?>>? measures,
  List<Map<String, Object?>>? holds,
}) => {
  'publicId': publicId,
  'startedAtUtc': startedAtUtc,
  'budgetDay': '2026-12-19',
  'capability': capability,
  'budgetLayer': 'b2DeepChat',
  'origin': 'owner',
  'executor': 'host',
  'backend': 'cloud',
  'state': state,
  'reason': reason,
  'measures':
      measures ??
      [
        {
          'metric': 'characters',
          'unit': 'character',
          'actual': '120',
          'conversionVersion': 'tts-char-v1',
        },
      ],
  'holds':
      holds ??
      [
        {
          'bucketKind': 'dailyTokens',
          'scope': 'daily',
          'unit': 'token',
          'currency': null,
          'initialBound': '20000',
          'remainingHold': '20000',
          'charged': '0',
        },
      ],
  'costStatus': costStatus,
  'revision': 3,
};

Map<String, Object?> _page({
  List<Map<String, Object?>>? buckets,
  int pendingCount = 1,
  bool outsideWindow = false,
  List<Map<String, Object?>> items = const [],
  String? nextCursor,
}) => {
  'schemaVersion': usageAttemptsSchemaVersion,
  'asOfUtc': '2026-12-19T13:00:00.000Z',
  'budgetDay': '2026-12-19',
  'zoneRevision': 'zone-7',
  'summary': {
    'startDay': '2026-12-13',
    'endDay': '2026-12-19',
    'buckets': buckets ?? [_bucket()],
  },
  'outstanding': {
    'pendingCount': pendingCount,
    'oldestStartedAtUtc': pendingCount == 0
        ? null
        : '2026-12-18T01:00:00.000Z',
    'affectedCapabilities': pendingCount == 0 ? const <Object?>[] : ['tts'],
    'affectedBuckets': pendingCount == 0
        ? const <Object?>[]
        : [
            {'bucketKind': 'capabilityTokens', 'scope': 'tts'},
          ],
    'outsideWindow': outsideWindow,
  },
  'items': items.isEmpty && pendingCount > 0 ? [_attempt()] : items,
  'nextCursor': nextCursor,
};

UsageAttemptsLoaded _loaded(
  Map<String, Object?> json, {
  int expectedLimit = 20,
}) => UsageAttemptsLoaded(
  UsageAttemptsPage.fromJson(json, expectedLimit: expectedLimit),
);

/// Read-only fake: the port has no write method at all, so a page that tried
/// to fill a cost, clear a hold or force a release could not compile.
final class _FakeApi implements UsageAttemptsApi {
  _FakeApi(this.reply);

  Future<UsageAttemptsRead> Function(UsageAttemptsQuery query) reply;
  final calls = <UsageAttemptsQuery>[];

  @override
  Future<UsageAttemptsRead> readPage({
    required String aiId,
    required UsageAttemptsQuery query,
  }) {
    calls.add(query);
    return reply(query);
  }
}

Future<void> _pump(
  WidgetTester tester,
  UsageAttemptsApi? api, {
  bool Function()? isSessionCurrent,
  String? aiLabel = '鲸 A',
}) async {
  tester.view.physicalSize = const Size(390, 844);
  tester.view.devicePixelRatio = 1;
  addTearDown(tester.view.resetPhysicalSize);
  addTearDown(tester.view.resetDevicePixelRatio);
  await tester.pumpWidget(
    MaterialApp(
      theme: buildAppTheme(Brightness.light),
      home: UsageReconciliationScreen(
        api: api,
        aiId: 'profile-a',
        aiLabel: aiLabel,
        isSessionCurrent: isSessionCurrent,
      ),
    ),
  );
  await tester.pump();
}

/// Brings a control into the 390x844 viewport before tapping it.
Future<void> _reveal(WidgetTester tester, String key) async {
  await tester.scrollUntilVisible(
    find.byKey(Key(key)),
    200,
    scrollable: find.byType(Scrollable).first,
  );
  await tester.pumpAndSettle();
}

void main() {
  testWidgets('shows a loading state while the host read is pending', (
    tester,
  ) async {
    final pending = Completer<UsageAttemptsRead>();
    await _pump(tester, _FakeApi((_) => pending.future));
    expect(find.byKey(const Key('usage-reconciliation-loading')), findsOneWidget);
    expect(find.byKey(const Key('usage-reconciliation-screen')), findsOneWidget);
    pending.complete(_loaded(_page()));
    await tester.pumpAndSettle();
    expect(find.byKey(const Key('usage-reconciliation-loading')), findsNothing);
  });

  testWidgets('a populated page shows amounts in their own unit and currency', (
    tester,
  ) async {
    final api = _FakeApi(
      (_) async => _loaded(
        _page(
          buckets: [
            _bucket(),
            _bucket(
              bucketKind: 'capabilityUnit',
              scope: 'tts',
              unit: 'character',
              limit: null,
              settled: '120',
              held: '180',
              available: null,
            ),
            _bucket(
              bucketKind: 'parentTask',
              scope: 'run-7',
              unit: 'micro',
              currency: 'USD',
              limit: '300',
              settled: '0',
              held: '300',
              available: '0',
            ),
          ],
        ),
      ),
    );
    await _pump(tester, api);
    await tester.pumpAndSettle();

    expect(find.text('用量与对账'), findsOneWidget);
    expect(find.textContaining('2026-12-13 至 2026-12-19'), findsOneWidget);
    expect(find.textContaining('仅显示 鲸 A 的用量与对账'), findsOneWidget);
    // Confirmed / still reserved / remaining, each with its own unit.
    expect(find.text('70000 token'), findsOneWidget);
    expect(find.text('20000 token'), findsWidgets);
    expect(find.text('10000 token'), findsOneWidget);
    expect(find.text('120 字符'), findsOneWidget);
    expect(find.text('180 字符'), findsOneWidget);
    // A currency bucket is shown in its currency and never summed with tokens:
    // 300 micro（USD） appears twice — still reserved and the limit.
    expect(find.text('0 micro（USD）'), findsWidgets);
    expect(find.text('300 micro（USD）'), findsNWidgets(2));
    expect(find.text('本轮无显式上限'), findsOneWidget);
    expect(
      find.textContaining('不同单位或币种不会相加'),
      findsOneWidget,
    );

    // Outstanding hint: count, oldest time and affected scope.
    expect(find.byKey(const Key('usage-reconciliation-pending-count')), findsOneWidget);
    expect(find.text('2026-12-18 01:00:00 UTC'), findsOneWidget);
    expect(find.text('语音合成'), findsWidgets);
    expect(find.text('能力额度 · 语音合成'), findsOneWidget);

    // The attempt row: capability, layer, executor, budget day, start, state.
    expect(find.text('语音合成 · B2 深聊'), findsOneWidget);
    expect(
      find.textContaining('待核实 · 预算日 2026-12-19 · 发起 2026-12-19 12:00:00 UTC'),
      findsOneWidget,
    );
    expect(find.text('主人发起 · 执行端 宿主 · 云端'), findsOneWidget);
    expect(
      find.textContaining('计量 characters：120 字符 · 换算 tts-char-v1'),
      findsOneWidget,
    );
    expect(
      find.textContaining('每日额度 · daily：预留 20000 token · 已结 0 token · 仍预留 20000 token'),
      findsOneWidget,
    );
    expect(find.textContaining('请求编号 att-1'), findsOneWidget);
  });

  testWidgets('an unknown amount is shown as 未知, never as 0', (tester) async {
    await _pump(
      tester,
      _FakeApi(
        (_) async => _loaded(
          _page(
            buckets: [
              _bucket(
                limit: null,
                settled: null,
                held: null,
                available: null,
                boundState: 'unknown',
              ),
            ],
          ),
        ),
      ),
    );
    await tester.pumpAndSettle();

    expect(find.text('上界未知，已暂停此额度'), findsOneWidget);
    // The three amount lines of this bucket are unknown; no fake zero.
    final bucket = find.byKey(const Key('usage-reconciliation-bucket-0'));
    expect(
      find.descendant(of: bucket, matching: find.text('未知')),
      findsNWidgets(3),
    );
    expect(
      find.descendant(of: bucket, matching: find.textContaining('0 token')),
      findsNothing,
    );
    expect(find.text('费用未知（待核实），不显示为 0'), findsOneWidget);
  });

  testWidgets('a native-unit bucket is scoped <capability>:<metric>', (
    tester,
  ) async {
    await _pump(
      tester,
      _FakeApi(
        (_) async => _loaded(
          _page(
            buckets: [
              _bucket(
                bucketKind: 'capabilityUnit',
                scope: 'tts:characters',
                unit: 'character',
                limit: null,
                settled: '120',
                held: '180',
                available: null,
                boundState: 'notApplicable',
              ),
            ],
            items: [
              _attempt(
                holds: [
                  {
                    'bucketKind': 'capabilityUnit',
                    'scope': 'tts:characters',
                    'unit': 'character',
                    'currency': null,
                    'initialBound': '300',
                    'remainingHold': '180',
                    'charged': '120',
                  },
                ],
              ),
            ],
          ),
        ),
      ),
    );
    await tester.pumpAndSettle();

    // Summary bucket, hold row and the affected bucket all name the
    // capability and the metric without inventing a limit.
    expect(find.text('能力单位额度 · 语音合成 · characters'), findsOneWidget);
    expect(find.text('此额度不适用上界'), findsOneWidget);
    expect(find.text('本轮无显式上限'), findsOneWidget);
    expect(
      find.textContaining(
        '能力单位额度 · 语音合成 · characters：预留 300 字符 · 已结 120 字符 · 仍预留 180 字符',
      ),
      findsOneWidget,
    );
  });

  testWidgets('a pending attempt states its reason and its unknown cost', (
    tester,
  ) async {
    await _pump(
      tester,
      _FakeApi(
        (_) async => _loaded(
          _page(
            pendingCount: 2,
            outsideWindow: true,
            items: [
              _attempt(
                measures: [
                  {
                    'metric': 'characters',
                    'unit': 'character',
                    'actual': null,
                    'conversionVersion': 'tts-char-v1',
                  },
                ],
              ),
            ],
          ),
        ),
      ),
    );
    await tester.pumpAndSettle();

    expect(
      find.byKey(const Key('usage-reconciliation-reason-att-1')),
      findsOneWidget,
    );
    expect(find.text('原因：等待供应商回单'), findsOneWidget);
    expect(find.textContaining('计量 characters：未知'), findsOneWidget);
    expect(find.text('费用未知（待核实），不显示为 0'), findsOneWidget);
    expect(
      find.textContaining('另有待核实记录在所选窗口之外'),
      findsOneWidget,
    );
    // Read-only: no way to fill a cost, clear a hold or force a release.
    expect(find.textContaining('强制释放'), findsNothing);
    expect(find.textContaining('清零'), findsNothing);
    expect(find.textContaining('填写费用'), findsNothing);
  });

  testWidgets('an empty range is reported as empty, not as zero', (
    tester,
  ) async {
    await _pump(
      tester,
      _FakeApi((_) async => _loaded(_page(pendingCount: 0, buckets: []))),
    );
    await tester.pumpAndSettle();
    expect(find.byKey(const Key('usage-reconciliation-empty')), findsOneWidget);
    expect(find.text('所选窗口内没有已记录的用量尝试'), findsOneWidget);
    expect(find.byKey(const Key('usage-reconciliation-load-more')), findsNothing);
  });

  testWidgets('a host without a budget configuration shows the gap, not zero', (
    tester,
  ) async {
    await _pump(
      tester,
      _FakeApi((_) async => const UsageAttemptsUnconfigured()),
    );
    await tester.pumpAndSettle();
    expect(
      find.byKey(const Key('usage-reconciliation-unconfigured')),
      findsOneWidget,
    );
    expect(find.text('尚未配置预算'), findsOneWidget);
    expect(find.byKey(const Key('usage-reconciliation-empty')), findsNothing);
    expect(find.textContaining('token'), findsNothing);
  });

  testWidgets('a disconnected host keeps the page honest and inert', (
    tester,
  ) async {
    await _pump(tester, null);
    await tester.pumpAndSettle();
    expect(find.text('未连接到宿主，无法读取用量与对账。'), findsOneWidget);
    expect(find.byKey(const Key('usage-reconciliation-empty')), findsNothing);
  });

  testWidgets('a failed read shows an honest error and retry recovers', (
    tester,
  ) async {
    var fail = true;
    final api = _FakeApi((_) async {
      if (fail) throw StateError('offline');
      return _loaded(_page());
    });
    await _pump(tester, api);
    await tester.pumpAndSettle();
    expect(
      find.text('无法读取用量与对账；请检查连接后重试。'),
      findsOneWidget,
    );
    // The failure replaces the page: no cached window, no fabricated numbers.
    expect(find.byKey(const Key('usage-reconciliation-outstanding')), findsNothing);

    fail = false;
    await tester.tap(find.byKey(const Key('usage-reconciliation-retry')));
    await tester.pumpAndSettle();
    expect(find.byKey(const Key('usage-reconciliation-outstanding')), findsOneWidget);
    expect(api.calls, hasLength(2));
  });

  testWidgets('an unparseable answer never renders numbers', (tester) async {
    final api = _FakeApi((_) async => throw const FormatException('bad'));
    await _pump(tester, api);
    await tester.pumpAndSettle();
    expect(find.text('无法解析宿主返回的用量与对账数据。'), findsOneWidget);
    expect(find.textContaining('token'), findsNothing);
    expect(find.byKey(const Key('usage-reconciliation-outstanding')), findsNothing);
  });

  testWidgets('choosing another window re-reads that window length', (
    tester,
  ) async {
    final api = _FakeApi(
      (query) async => _loaded(_page(pendingCount: 0, buckets: [])),
    );
    await _pump(tester, api);
    await tester.pumpAndSettle();
    expect(api.calls.single.days, defaultUsageAttemptsDays);

    await tester.tap(find.byKey(const Key('usage-reconciliation-window-14')));
    await tester.pumpAndSettle();
    expect(api.calls.last.days, 14);

    await tester.tap(find.byKey(const Key('usage-reconciliation-window-30')));
    await tester.pumpAndSettle();
    expect(api.calls.last.days, 30);
    expect(api.calls, hasLength(3));
  });

  testWidgets('load more appends the next keyset page of the same filters', (
    tester,
  ) async {
    final api = _FakeApi((query) async {
      if (query.cursor == null) {
        return _loaded(
          _page(items: [_attempt(publicId: 'att-1')], nextCursor: 'cursor-2'),
        );
      }
      return _loaded(
        _page(
          pendingCount: 2,
          items: [_attempt(publicId: 'att-2', capability: 'chat')],
        ),
      );
    });
    await _pump(tester, api);
    await tester.pumpAndSettle();
    expect(find.byKey(const Key('usage-reconciliation-item-att-1')), findsOneWidget);
    expect(find.byKey(const Key('usage-reconciliation-load-more')), findsOneWidget);

    await _reveal(tester, 'usage-reconciliation-load-more');
    await tester.tap(find.byKey(const Key('usage-reconciliation-load-more')));
    await tester.pumpAndSettle();

    expect(api.calls, hasLength(2));
    expect(api.calls.last.cursor, 'cursor-2');
    expect(api.calls.last.days, api.calls.first.days);
    expect(api.calls.last.limit, api.calls.first.limit);
    expect(find.byKey(const Key('usage-reconciliation-item-att-1')), findsOneWidget);
    expect(find.byKey(const Key('usage-reconciliation-item-att-2')), findsOneWidget);
    // The last page carries no cursor, so there is nothing left to load.
    expect(find.byKey(const Key('usage-reconciliation-load-more')), findsNothing);
  });

  testWidgets('a repeated page stops paging instead of looping', (
    tester,
  ) async {
    final api = _FakeApi(
      (query) async => _loaded(
        _page(items: [_attempt()], nextCursor: query.cursor == null ? 'c' : 'c'),
      ),
    );
    await _pump(tester, api);
    await tester.pumpAndSettle();
    await _reveal(tester, 'usage-reconciliation-load-more');
    await tester.tap(find.byKey(const Key('usage-reconciliation-load-more')));
    await tester.pumpAndSettle();
    expect(find.textContaining('已停止翻页'), findsOneWidget);
    expect(find.byKey(const Key('usage-reconciliation-load-more')), findsNothing);
    expect(api.calls, hasLength(2));
  });

  testWidgets('the page only ever reads', (tester) async {
    final api = _FakeApi((_) async => _loaded(_page()));
    await _pump(tester, api);
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(const Key('usage-reconciliation-refresh')));
    await tester.pumpAndSettle();
    // Two reads and nothing else: the port exposes no write method.
    expect(api.calls, hasLength(2));
    expect(find.byType(TextButton), findsNothing);
    expect(find.byType(FilledButton), findsNothing);
  });

  testWidgets('a session change discards the answer in flight', (
    tester,
  ) async {
    var current = true;
    final pending = Completer<UsageAttemptsRead>();
    await _pump(
      tester,
      _FakeApi((_) => pending.future),
      isSessionCurrent: () => current,
    );
    current = false;
    pending.complete(_loaded(_page()));
    await tester.pumpAndSettle();
    expect(
      find.text('登录、解锁或账号状态已变更，请重新打开此页。'),
      findsOneWidget,
    );
    expect(find.byKey(const Key('usage-reconciliation-outstanding')), findsNothing);
    expect(find.textContaining('token'), findsNothing);
  });

  testWidgets('the desensitized request id can be copied', (tester) async {
    final messenger =
        TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
    final calls = <MethodCall>[];
    messenger.setMockMethodCallHandler(SystemChannels.platform, (call) async {
      calls.add(call);
      return null;
    });
    addTearDown(
      () => messenger.setMockMethodCallHandler(SystemChannels.platform, null),
    );

    await _pump(tester, _FakeApi((_) async => _loaded(_page())));
    await tester.pumpAndSettle();
    await _reveal(tester, 'usage-reconciliation-copy-att-1');
    await tester.tap(find.byKey(const Key('usage-reconciliation-copy-att-1')));
    await tester.pumpAndSettle();

    final copied = calls
        .where((call) => call.method == 'Clipboard.setData')
        .toList();
    expect(copied, hasLength(1));
    expect(copied.single.arguments, {'text': 'att-1'});
    expect(find.text('已复制请求编号'), findsOneWidget);
  });
}
