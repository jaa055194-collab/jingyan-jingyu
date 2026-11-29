/// CR-02 时间胶囊页面 widget 测试：状态渲染、未到期不请求/不显示正文、
/// 到期显式查看、创建校验、取消确认、空/失败/未连接/会话失效诚实态。
library;

import 'package:client_flutter/features/capsules/time_capsules_screen.dart';
import 'package:client_flutter/net/host_connection.dart';
import 'package:client_flutter/net/own_ai_api.dart';
import 'package:client_flutter/net/time_capsules_api.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:jingyu_core/jingyu_core.dart';
import 'package:material_ui/material_ui.dart';

final _now = DateTime.utc(2026, 11, 29, 12);

TimeCapsuleSummary _capsule({
  String id = 'capsule-locked',
  String aiAccountId = 'ai-1',
  DateTime? openAt,
  String status = 'sealed',
  String createdAt = '2026-11-29T10:00:00.000Z',
}) => TimeCapsuleSummary(
  id: id,
  aiAccountId: aiAccountId,
  openAt: openAt ?? DateTime.utc(2029, 12, 31, 20),
  status: status,
  createdAt: DateTime.parse(createdAt),
);

TimeCapsuleList _page(List<TimeCapsuleSummary> capsules) =>
    TimeCapsuleList(capsules: capsules, serverNow: _now);

const _owned = [
  OwnedAiAccount(accountId: 'ai-1', displayName: '小鲸', disabled: false),
];

Widget _app(Widget child) => MaterialApp(home: child);

void main() {
  testWidgets('without a host binding the screen is an honest unknown state', (
    tester,
  ) async {
    await tester.pumpWidget(_app(const TimeCapsulesScreen()));
    await tester.pumpAndSettle();
    expect(find.byKey(const Key('capsules-unbound')), findsOneWidget);
    expect(find.text('还没有连接宿主'), findsOneWidget);
    expect(find.byType(FloatingActionButton), findsNothing);
  });

  testWidgets(
    'renders four states with no content request and no plaintext preview',
    (tester) async {
      // 视口足够高，四张胶囊卡片全部落在懒加载视口内（状态文案全部可见）。
      tester.view.physicalSize = const Size(500, 1500);
      tester.view.devicePixelRatio = 1;
      addTearDown(tester.view.resetPhysicalSize);
      addTearDown(tester.view.resetDevicePixelRatio);
      var reads = 0;
      await tester.pumpWidget(
        _app(
          TimeCapsulesScreen(
            loadCapsules: () async => _page([
              _capsule(),
              _capsule(
                id: 'capsule-waiting',
                openAt: DateTime.utc(2026, 11, 20, 20),
              ),
              _capsule(
                id: 'capsule-delivered',
                status: 'delivered',
                openAt: DateTime.utc(2026, 11, 20, 20),
              ),
              _capsule(
                id: 'capsule-cancelled',
                status: 'cancelled',
                openAt: DateTime.utc(2027, 1, 1),
              ),
            ]),
            listOwnedAi: () async => _owned,
            createCapsule: ({
              required String aiAccountId,
              required String content,
              required DateTime openAt,
            }) async => _capsule(id: 'capsule-created'),
            cancelCapsule: (_) async {},
            readContent: (_) async {
              reads++;
              return TimeCapsuleContent(
                id: 'capsule-waiting',
                content: '正文',
                status: 'sealed',
                openAt: _now.subtract(const Duration(days: 9)),
              );
            },
          ),
        ),
      );
      await tester.pumpAndSettle();

      expect(find.text('未到开启时间 · 内容已加密'), findsOneWidget);
      expect(find.text('已到期 · 等待投递'), findsOneWidget);
      expect(find.text('已投递'), findsOneWidget);
      expect(find.text('已取消'), findsOneWidget);
      expect(find.textContaining('小鲸'), findsNWidgets(4));
      expect(reads, 0, reason: '列表渲染不得请求正文');

      // 未到期：没有查看入口；未到期 sealed 有取消入口。
      expect(
        find.byKey(const Key('capsule-view-capsule-locked')),
        findsNothing,
      );
      expect(
        find.byKey(const Key('capsule-cancel-capsule-locked')),
        findsOneWidget,
      );
      expect(
        find.byKey(const Key('capsule-view-capsule-waiting')),
        findsOneWidget,
      );
      expect(
        find.byKey(const Key('capsule-view-capsule-delivered')),
        findsOneWidget,
      );
      // 已投递/已取消：不可再取消。
      expect(
        find.byKey(const Key('capsule-cancel-capsule-waiting')),
        findsNothing,
      );
      expect(
        find.byKey(const Key('capsule-cancel-capsule-delivered')),
        findsNothing,
      );
      expect(
        find.byKey(const Key('capsule-view-capsule-cancelled')),
        findsNothing,
      );
      // 页面文字里不得出现任何正文（本测试的正文是“正文”）。
      expect(find.text('正文'), findsNothing);
    },
  );

  testWidgets('due capsule shows content only after an explicit confirmation', (
    tester,
  ) async {
    var reads = 0;
    await tester.pumpWidget(
      _app(
        TimeCapsulesScreen(
          loadCapsules: () async => _page([
            _capsule(id: 'capsule-due', openAt: DateTime.utc(2026, 11, 20, 20)),
          ]),
          listOwnedAi: () async => _owned,
          createCapsule: ({
            required String aiAccountId,
            required String content,
            required DateTime openAt,
          }) async => _capsule(),
          cancelCapsule: (_) async {},
          readContent: (id) async {
            reads++;
            return TimeCapsuleContent(
              id: id,
              content: '宿主解密后的正文。',
              status: 'sealed',
              openAt: DateTime.utc(2026, 11, 20, 20),
            );
          },
        ),
      ),
    );
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(const Key('capsule-view-capsule-due')));
    await tester.pumpAndSettle();
    expect(find.byKey(const Key('capsule-view-dialog')), findsOneWidget);
    expect(find.byKey(const Key('capsule-view-confirm')), findsOneWidget);
    expect(reads, 0, reason: '确认前不得请求正文');
    expect(find.text('宿主解密后的正文。'), findsNothing);

    await tester.tap(find.byKey(const Key('capsule-view-confirm')));
    await tester.pumpAndSettle();
    expect(reads, 1);
    expect(find.byKey(const Key('capsule-view-content')), findsOneWidget);
    expect(find.text('宿主解密后的正文。'), findsOneWidget);
  });

  testWidgets('locked host refusal is shown honestly, never guessed', (
    tester,
  ) async {
    var reads = 0;
    await tester.pumpWidget(
      _app(
        TimeCapsulesScreen(
          loadCapsules: () async => _page([
            _capsule(id: 'capsule-due', openAt: DateTime.utc(2026, 11, 20, 20)),
          ]),
          listOwnedAi: () async => _owned,
          createCapsule: ({
            required String aiAccountId,
            required String content,
            required DateTime openAt,
          }) async => _capsule(),
          cancelCapsule: (_) async {},
          readContent: (_) async {
            reads++;
            throw const HostRequestException(
              Failure(FailureCode.conflict, 'conflict'),
            );
          },
        ),
      ),
    );
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(const Key('capsule-view-capsule-due')));
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(const Key('capsule-view-confirm')));
    await tester.pumpAndSettle();
    expect(reads, 1);
    expect(find.byKey(const Key('capsule-view-error')), findsOneWidget);
    expect(find.textContaining('正文不会提前显示'), findsOneWidget);
    expect(find.byKey(const Key('capsule-view-content')), findsNothing);
  });

  testWidgets('create validates locally and only then calls the host once', (
    tester,
  ) async {
    var creates = 0;
    var loads = 0;
    String? createdAi;
    String? createdContent;
    DateTime? createdOpenAt;
    await tester.pumpWidget(
      _app(
        TimeCapsulesScreen(
          loadCapsules: () async {
            loads++;
            return _page(const []);
          },
          listOwnedAi: () async => _owned,
          createCapsule:
              ({
                required String aiAccountId,
                required String content,
                required DateTime openAt,
              }) async {
                creates++;
                createdAi = aiAccountId;
                createdContent = content;
                createdOpenAt = openAt;
                return _capsule(id: 'capsule-created');
              },
          cancelCapsule: (_) async {},
          readContent: (_) async => throw StateError('unused'),
        ),
      ),
    );
    await tester.pumpAndSettle();
    expect(loads, 1, reason: '初次加载一次');

    await tester.tap(find.byKey(const Key('capsules-create')));
    await tester.pumpAndSettle();
    expect(find.byKey(const Key('capsule-create-content')), findsOneWidget);
    expect(find.byKey(const Key('capsule-create-ai')), findsOneWidget);

    // 空正文：本地拒绝，不触达宿主。
    await tester.tap(find.byKey(const Key('capsule-create-submit')));
    await tester.pumpAndSettle();
    expect(find.byKey(const Key('capsule-create-error')), findsOneWidget);
    expect(find.text('正文不能为空。'), findsOneWidget);
    expect(creates, 0);

    await tester.enterText(
      find.byKey(const Key('capsule-create-content')),
      '三年后再看到这段话。',
    );
    await tester.tap(find.byKey(const Key('capsule-create-submit')));
    await tester.pumpAndSettle();
    expect(creates, 1);
    expect(createdAi, 'ai-1');
    expect(createdContent, '三年后再看到这段话。');
    expect(createdOpenAt, isNotNull);
    expect(createdOpenAt!.isAfter(_now), isTrue, reason: '默认开启时间应晚于服务端当前时刻');
    // 成功后关闭 sheet 并按宿主回执重新读取列表。
    expect(find.byKey(const Key('capsule-create-content')), findsNothing);
    expect(loads, 2);
  });

  testWidgets('empty AI list disables creation honestly', (tester) async {
    var creates = 0;
    await tester.pumpWidget(
      _app(
        TimeCapsulesScreen(
          loadCapsules: () async => _page(const []),
          listOwnedAi: () async => const <OwnedAiAccount>[],
          createCapsule:
              ({
                required String aiAccountId,
                required String content,
                required DateTime openAt,
              }) async {
                creates++;
                return _capsule();
              },
          cancelCapsule: (_) async {},
          readContent: (_) async => throw StateError('unused'),
        ),
      ),
    );
    await tester.pumpAndSettle();
    expect(find.byKey(const Key('capsules-empty')), findsOneWidget);
    await tester.tap(find.byKey(const Key('capsules-create')));
    await tester.pumpAndSettle();
    expect(find.byKey(const Key('capsule-create-ai-empty')), findsOneWidget);
    await tester.enterText(
      find.byKey(const Key('capsule-create-content')),
      '你好',
    );
    await tester.tap(find.byKey(const Key('capsule-create-submit')));
    await tester.pumpAndSettle();
    expect(find.text('请先创建并选择一个自己的 AI 账户。'), findsOneWidget);
    expect(creates, 0);
  });

  testWidgets(
    'cancel requires explicit confirmation and refreshes only after receipt',
    (tester) async {
      var cancels = 0;
      var loads = 0;
      await tester.pumpWidget(
        _app(
          TimeCapsulesScreen(
            loadCapsules: () async {
              loads++;
              return _page([_capsule()]);
            },
            listOwnedAi: () async => _owned,
            createCapsule: ({
              required String aiAccountId,
              required String content,
              required DateTime openAt,
            }) async => _capsule(),
            cancelCapsule: (id) async {
              cancels++;
              expect(id, 'capsule-locked');
            },
            readContent: (_) async => throw StateError('unused'),
          ),
        ),
      );
      await tester.pumpAndSettle();
      await tester.tap(find.byKey(const Key('capsule-cancel-capsule-locked')));
      await tester.pumpAndSettle();
      expect(find.byKey(const Key('capsule-cancel-dialog')), findsOneWidget);
      expect(cancels, 0);
      await tester.tap(find.byKey(const Key('capsule-cancel-confirm')));
      await tester.pumpAndSettle();
      expect(cancels, 1);
      expect(loads, 2, reason: '取消后必须按宿主回执重新读取');
    },
  );

  testWidgets('failed load offers a manual retry and then shows the list', (
    tester,
  ) async {
    var attempts = 0;
    await tester.pumpWidget(
      _app(
        TimeCapsulesScreen(
          loadCapsules: () async {
            attempts++;
            if (attempts == 1) {
              throw const HostRequestException(
                Failure(FailureCode.unavailable, 'offline'),
              );
            }
            return _page([_capsule()]);
          },
          listOwnedAi: () async => _owned,
          createCapsule: ({
            required String aiAccountId,
            required String content,
            required DateTime openAt,
          }) async => _capsule(),
          cancelCapsule: (_) async {},
          readContent: (_) async => throw StateError('unused'),
        ),
      ),
    );
    await tester.pumpAndSettle();
    expect(find.byKey(const Key('capsules-failed')), findsOneWidget);
    expect(attempts, 1);
    await tester.tap(find.byKey(const Key('capsules-retry')));
    await tester.pumpAndSettle();
    expect(attempts, 2);
    expect(find.byKey(const Key('capsules-content')), findsOneWidget);
    expect(find.text('未到开启时间 · 内容已加密'), findsOneWidget);
  });

  testWidgets('a locked or switched session clears loaded capsules', (
    tester,
  ) async {
    final session = ValueNotifier<Object?>(Object());
    await tester.pumpWidget(
      _app(
        TimeCapsulesScreen(
          loadCapsules: () async => _page([_capsule()]),
          listOwnedAi: () async => _owned,
          createCapsule: ({
            required String aiAccountId,
            required String content,
            required DateTime openAt,
          }) async => _capsule(),
          cancelCapsule: (_) async {},
          readContent: (_) async => throw StateError('unused'),
          sessionContext: () => session.value,
          sessionChanges: session,
        ),
      ),
    );
    await tester.pumpAndSettle();
    expect(find.text('未到开启时间 · 内容已加密'), findsOneWidget);
    session.value = Object();
    await tester.pumpAndSettle();
    expect(find.byKey(const Key('capsules-session-invalid')), findsOneWidget);
    expect(find.text('未到开启时间 · 内容已加密'), findsNothing);
    session.dispose();
  });

  testWidgets('an open content sheet closes when the session stops matching', (
    tester,
  ) async {
    final session = ValueNotifier<Object?>(Object());
    await tester.pumpWidget(
      _app(
        TimeCapsulesScreen(
          loadCapsules: () async => _page([
            _capsule(id: 'capsule-due', openAt: DateTime.utc(2026, 11, 20, 20)),
          ]),
          listOwnedAi: () async => _owned,
          createCapsule: ({
            required String aiAccountId,
            required String content,
            required DateTime openAt,
          }) async => _capsule(),
          cancelCapsule: (_) async {},
          readContent: (id) async => TimeCapsuleContent(
            id: id,
            content: '宿主解密后的正文。',
            status: 'sealed',
            openAt: DateTime.utc(2026, 11, 20, 20),
          ),
          sessionContext: () => session.value,
          sessionChanges: session,
        ),
      ),
    );
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(const Key('capsule-view-capsule-due')));
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(const Key('capsule-view-confirm')));
    await tester.pumpAndSettle();
    expect(find.text('宿主解密后的正文。'), findsOneWidget);

    // Lock/account switch while a decrypted sheet is open: the sheet must be
    // dismissed instead of floating above the lock surface.
    session.value = Object();
    await tester.pumpAndSettle();
    expect(find.byKey(const Key('capsule-view-dialog')), findsNothing);
    expect(find.text('宿主解密后的正文。'), findsNothing);
    session.dispose();
  });
}
