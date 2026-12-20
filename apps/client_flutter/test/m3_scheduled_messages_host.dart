import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:client_flutter/app/runtime.dart';

import 'support/chat_pins_fixture.dart';

/// R3/M3 独立验收用的定时消息假宿主（新增文件，不改既有夹具）。
///
/// 它按 `main@87142df4` 的宿主契约应答（`apps/host/lib/src/messages/scheduled.dart`
/// 的 `readOwn` 与 `apps/host/lib/src/messages/messages_module.dart` 的路由校验）：
///
/// - 允许的 query：`scheduledId` / `status` / `limit` / `cursor` / `timeZoneId`；
///   其他键 → 400 `bad query`。
/// - `scheduledId` 与 `status`/`cursor`/`limit` 互斥（`timeZoneId` 除外）→ 400 `bad query`。
/// - `cursor` 没有 `status` → 400 `bad cursor`；`limit` 非 1..100 → 400 `bad limit`；
///   未知 `status` → 400 `bad status`；未知 `timeZoneId` → 400 `bad timeZoneId`。
/// - 带 `status`：按 `(deliver_at_us, id)` 升序，`cursor` 为 base64url
///   `{"v":1,"s":status,"u":微秒,"i":id}`，只在 `hasMore` 时返回 `nextCursor`。
/// - 不带 `status`（新宿主）：待发送先按到期升序，终态再按 rowid 倒序（`hasMore`）。
/// - 单 ID：只返回该行，`hasMore: false`；不存在或被隐藏 → 404。
/// - DELETE：非 pending → 400 `not pending`；成功 → `{"cancelled": true}`。
///
/// [M3HostMode.legacy] 模拟 1508497 之前的旧宿主：除 `scheduledId` 外的任何 query
/// 一律 400 `bad query`，列表按 rowid 倒序返回最近 50 条。
///
/// 行数据只带 4 个旧键（`id`/`conversationId`/`deliverAt`/`status`），与 BEFORE
/// 捕获用的既有夹具逐字节一致；T3 的逐 ID 投影字段两阶段都不提供（证据在
/// batch1/T3），本目录只比对分页、筛选与取消。
const m3SchedulePath = '/api/v1/conversations/$pinsChat/scheduled-messages';
const m3DirectChat = 'fixture-direct-chat';

// ---------------------------------------------------------------------------
// 固定数据（capture driver 与独立验收共用；两阶段逐字节一致）
// ---------------------------------------------------------------------------

/// 「第 51 条」：最先入库、最远到期。
const m3FarFutureId = 'm3-far-future';
const m3FarFutureAt = '2090-12-31T09:00:00.000Z';

String m3PendingId(int i) => 'm3-pending-${i.toString().padLeft(2, '0')}';
String m3DueAt(int i) =>
    DateTime.parse('2090-06-15T01:00:00.000Z')
        .add(Duration(minutes: i))
        .toIso8601String();

String m3DeliveredId(int i) => 'm3-delivered-${i.toString().padLeft(2, '0')}';
String m3CancelledId(int i) => 'm3-cancelled-${i.toString().padLeft(2, '0')}';

/// 历史行比待发送更早；取消行取后 25 分钟段。
String m3HistoryAt(int i) =>
    DateTime.parse('2090-05-01T01:00:00.000Z')
        .add(Duration(minutes: i))
        .toIso8601String();

Map<String, Object?> m3Row(String id, String at, String status) => {
  'id': id,
  'conversationId': pinsChat,
  'deliverAt': at,
  'status': status,
};

/// 51 条待发送：先入库远期的第 51 条，再入库 50 条更早到期的待发送。
void m3SeedPending51(Map<String, Map<String, Object?>> rows) {
  rows[m3FarFutureId] = m3Row(m3FarFutureId, m3FarFutureAt, 'pending');
  for (var i = 0; i < 50; i++) {
    rows[m3PendingId(i)] = m3Row(m3PendingId(i), m3DueAt(i), 'pending');
  }
}

/// 51 条待发送 + 50 条终态（25 已发送 + 25 已取消），入库顺序是「最新→最旧」的逆序。
///
/// 无 `status` 的旧列表从新到旧为 `delivered-00, pending-49, cancelled-00,
/// pending-48, delivered-01, …`；`m3-far-future` 排在第 101 位。
void m3SeedMixedHistory(Map<String, Map<String, Object?>> rows) {
  final terminals = <String>[
    for (var i = 0; i < 12; i++) ...[m3DeliveredId(i), m3CancelledId(i)],
    m3DeliveredId(12),
  ];
  final newestFirst = <String>[
    for (var i = 0; i < 25; i++) ...[terminals[i], m3PendingId(49 - i)],
    for (var i = 12; i < 25; i++) m3CancelledId(i),
    for (var i = 13; i < 25; i++) m3DeliveredId(i),
    for (var i = 24; i >= 0; i--) m3PendingId(i),
    m3FarFutureId,
  ];
  for (final id in newestFirst.reversed) {
    if (id == m3FarFutureId) {
      rows[id] = m3Row(id, m3FarFutureAt, 'pending');
    } else if (id.startsWith('m3-pending-')) {
      final i = int.parse(id.substring('m3-pending-'.length));
      rows[id] = m3Row(id, m3DueAt(i), 'pending');
    } else if (id.startsWith('m3-delivered-')) {
      final i = int.parse(id.substring('m3-delivered-'.length));
      rows[id] = m3Row(id, m3HistoryAt(i), 'delivered');
    } else {
      final i = int.parse(id.substring('m3-cancelled-'.length));
      rows[id] = m3Row(id, m3HistoryAt(25 + i), 'cancelled');
    }
  }
}

/// 同微秒并列：3 条 `deliverAt` 完全相同的待发送，靠 id 稳定排序与续页。
void m3SeedSameInstant(Map<String, Map<String, Object?>> rows) {
  const at = '2090-07-01T02:00:00.000Z';
  for (final id in ['m3-same-b', 'm3-same-a', 'm3-same-c']) {
    rows[id] = m3Row(id, at, 'pending');
  }
}

/// 「核对中」场景：3 条待发送，行数少便于在同一屏看到行内状态。
void m3SeedSmallPending(Map<String, Map<String, Object?>> rows) {
  for (var i = 0; i < 3; i++) {
    rows[m3PendingId(i)] = m3Row(m3PendingId(i), m3DueAt(i), 'pending');
  }
}

/// 旧宿主 · 待发仍在最近 50 条窗口内：2 条待发送先入库，3 条终态后入库。
void m3SeedLegacyMixed(Map<String, Map<String, Object?>> rows) {
  rows['m3-legacy-pending-0'] = m3Row(
    'm3-legacy-pending-0',
    m3DueAt(0),
    'pending',
  );
  rows['m3-legacy-pending-1'] = m3Row(
    'm3-legacy-pending-1',
    m3DueAt(1),
    'pending',
  );
  rows['m3-legacy-delivered'] = m3Row(
    'm3-legacy-delivered',
    m3HistoryAt(0),
    'delivered',
  );
  rows['m3-legacy-cancelled'] = m3Row(
    'm3-legacy-cancelled',
    m3HistoryAt(25),
    'cancelled',
  );
  rows['m3-legacy-expired'] = m3Row(
    'm3-legacy-expired',
    m3HistoryAt(50),
    'expired',
  );
}

/// 旧宿主 · 最近 50 条里没有待发：3 条待发送先入库，50 条终态后入库。
void m3SeedLegacyNoPendingInWindow(Map<String, Map<String, Object?>> rows) {
  for (var i = 0; i < 3; i++) {
    rows['m3-hidden-pending-$i'] = m3Row(
      'm3-hidden-pending-$i',
      m3DueAt(i),
      'pending',
    );
  }
  for (var i = 0; i < 25; i++) {
    rows[m3DeliveredId(i)] = m3Row(
      m3DeliveredId(i),
      m3HistoryAt(i),
      'delivered',
    );
    rows[m3CancelledId(i)] = m3Row(
      m3CancelledId(i),
      m3HistoryAt(25 + i),
      'cancelled',
    );
  }
}

// ---------------------------------------------------------------------------
// 假宿主
// ---------------------------------------------------------------------------

enum M3HostMode {
  /// `main@87142df4` 的契约：status/limit/cursor/nextCursor。
  modern,

  /// 1508497 之前的旧宿主：除 `scheduledId` 外的 query 一律 400，列表 rowid 倒序取 50。
  legacy,
}

enum M3CancelMode {
  /// 宿主确认取消（200 `{"cancelled": true}`）。
  applies,

  /// 状态冲突：投递先提交，宿主回 400 `not pending`（行状态保持不变）。
  notPending,

  /// 409 冲突。
  conflict,

  /// 取消已生效但回执异常（500）——结果未知。
  unknownReceipt,

  /// 回执异常（500）且取消**未**生效——按 ID 回读仍是 pending。
  unknownReceiptKeepsPending,

  /// 200 但响应体为空——回执异常。
  emptyReceipt,

  /// 一直不回应，直到测试放行 [M3ScheduledHost.releaseHang]。
  hang,
}

class M3ScheduledHost {
  M3ScheduledHost._(this.chat, this._original, this.mode);

  final ChatPinsFixture chat;
  final Future<void> Function(HttpRequest) _original;
  M3HostMode mode;

  /// 入库顺序即 rowid 顺序。
  final rows = <String, Map<String, Object?>>{};
  final calls = <(String method, String uri, String body)>[];
  M3CancelMode cancelMode = M3CancelMode.applies;

  /// 单 ID 读取一律 404（模拟该行已不可见）。
  bool hideKnown = false;

  /// 每个请求在应答前等待（用于在途请求废弃的测试）。
  Future<void> Function(String method, String uri)? beforeResponse;

  Completer<void>? _hang;
  Completer<void>? get hang => _hang;

  /// 放行被 [M3CancelMode.hang] 卡住的取消请求。
  void releaseHang() {
    final gate = _hang;
    _hang = null;
    if (gate != null && !gate.isCompleted) gate.complete();
  }

  static const _statuses = {'pending', 'delivered', 'cancelled', 'expired'};

  static Future<M3ScheduledHost> create({
    M3HostMode mode = M3HostMode.modern,
  }) async {
    final chat = await ChatPinsFixture.create();
    final original = chat.host.serve!;
    final host = M3ScheduledHost._(chat, original, mode);
    chat.host.serve = host._serve;
    return host;
  }

  Future<ClientRuntime> open() => chat.openRuntime();

  Future<void> cleanup() async {
    try {
      await chat.cleanup();
    } on PathAccessException {
      // 宿主已关闭；待写快照可能短暂占用临时目录，与本验收无关。
    }
  }

  bool get hasMutations => calls.any((entry) => entry.$1 != 'GET');

  List<String> get readUris => [
    for (final call in calls)
      if (call.$1 == 'GET') call.$2,
  ];

  Future<void> _serve(HttpRequest request) async {
    final path = request.uri.path;
    if (path == m3SchedulePath || path.startsWith('$m3SchedulePath/')) {
      await _scheduled(request);
    } else if (path == '/api/v1/direct-conversations') {
      await request.drain<void>();
      await chat.host.reply(request, {
        'conversations': [
          {
            'id': m3DirectChat,
            'peerAccountId': 'bob',
            'peerDisplayName': '示例联系人',
          },
        ],
      });
    } else if (path == '/api/v1/conversations/$m3DirectChat/sync') {
      await request.drain<void>();
      await chat.host.reply(request, {'messages': [], 'hasMore': false});
    } else {
      await _original(request);
    }
  }

  Future<void> _scheduled(HttpRequest req) async {
    final raw = await utf8.decoder.bind(req).join();
    final uri = req.uri;
    calls.add((req.method, uri.toString(), raw));
    await beforeResponse?.call(req.method, uri.toString());
    switch (req.method) {
      case 'GET':
        await _read(req);
      case 'DELETE':
        await _cancel(req, raw);
      case 'POST':
        await _create(req, raw);
      default:
        await _fail(req, 404, 'not_found', 'not found');
    }
  }

  Future<void> _fail(
    HttpRequest req,
    int status,
    String code,
    String message,
  ) =>
      chat.host.reply(req, {'error': code, 'message': message}, status: status);

  Future<void> _read(HttpRequest req) async {
    final query = req.uri.queryParameters;
    final keys = query.keys.toSet();
    final id = query['scheduledId'];

    if (mode == M3HostMode.legacy) {
      if (keys.any((key) => key != 'scheduledId')) {
        return _fail(req, 400, 'invalid_argument', 'bad query');
      }
      if (id != null) return _single(req, id);
      final newestFirst = rows.values.toList().reversed.toList();
      return chat.host.reply(req, {
        'scheduledMessages': newestFirst.take(50).toList(),
        'hasMore': newestFirst.length > 50,
      });
    }

    const allowed = {'scheduledId', 'status', 'limit', 'cursor', 'timeZoneId'};
    if (keys.any((key) => !allowed.contains(key))) {
      return _fail(req, 400, 'invalid_argument', 'bad query');
    }
    final timeZoneId = query['timeZoneId'];
    if (timeZoneId != null &&
        (timeZoneId.length > 64 ||
            !(timeZoneId == 'UTC' || timeZoneId.contains('/')))) {
      return _fail(req, 400, 'invalid_argument', 'bad timeZoneId');
    }
    if (id != null &&
        keys.any((key) => key != 'scheduledId' && key != 'timeZoneId')) {
      return _fail(req, 400, 'invalid_argument', 'bad query');
    }
    final status = query['status'];
    final cursor = query['cursor'];
    if (cursor != null && status == null) {
      return _fail(req, 400, 'invalid_argument', 'bad cursor');
    }
    final limitRaw = query['limit'];
    final limit = limitRaw == null ? 50 : int.tryParse(limitRaw);
    if (limit == null || limit < 1 || limit > 100) {
      return _fail(req, 400, 'invalid_argument', 'bad limit');
    }
    if (id != null) return _single(req, id);
    if (status != null && !_statuses.contains(status)) {
      return _fail(req, 400, 'invalid_argument', 'bad status');
    }
    if (status == null) {
      // 新宿主的无 status 视图：待发送按到期升序在前，终态按 rowid 倒序在后。
      final pending =
          rows.values.where((row) => row['status'] == 'pending').toList()
            ..sort(_byDueThenId);
      final terminal = rows.values
          .where((row) => row['status'] != 'pending')
          .toList()
          .reversed
          .toList();
      final all = [...pending, ...terminal];
      return chat.host.reply(req, {
        'scheduledMessages': all.take(limit).toList(),
        'hasMore': all.length > limit,
      });
    }

    final sorted = rows.values.where((row) => row['status'] == status).toList()
      ..sort(_byDueThenId);
    var page = sorted;
    if (cursor != null) {
      final after = _decodeCursor(cursor, status);
      if (after == null) {
        return _fail(req, 400, 'invalid_argument', 'bad cursor');
      }
      page = sorted.where((row) {
        final us = _us(row);
        final rowId = row['id'] as String;
        return us > after.$1 ||
            (us == after.$1 && rowId.compareTo(after.$2) > 0);
      }).toList();
    }
    final hasMore = page.length > limit;
    final visible = page.take(limit).toList();
    return chat.host.reply(req, {
      'scheduledMessages': visible,
      'hasMore': hasMore,
      if (hasMore) 'nextCursor': _encodeCursor(status, visible.last),
    });
  }

  Future<void> _single(HttpRequest req, String id) async {
    final row = rows[id];
    if (hideKnown || row == null) {
      return _fail(req, 404, 'not_found', 'not found');
    }
    await chat.host.reply(req, {
      'scheduledMessages': [Map<String, Object?>.from(row)],
      'hasMore': false,
    });
  }

  Future<void> _cancel(HttpRequest req, String raw) async {
    if (raw.isNotEmpty) {
      return _fail(req, 400, 'invalid_argument', 'unexpected body');
    }
    final id = req.uri.pathSegments.last;
    final row = rows[id];
    if (row == null) return _fail(req, 404, 'not_found', 'not found');
    if (row['status'] != 'pending' || cancelMode == M3CancelMode.notPending) {
      return _fail(req, 400, 'invalid_argument', 'not pending');
    }
    if (cancelMode == M3CancelMode.conflict) {
      return _fail(req, 409, 'conflict', 'not pending');
    }
    if (cancelMode == M3CancelMode.hang) {
      final gate = _hang = Completer<void>();
      await gate.future;
    }
    if (cancelMode == M3CancelMode.unknownReceiptKeepsPending) {
      // 回执异常且取消没有生效：按 ID 回读仍是 pending。
      return _fail(req, 500, 'internal', 'synthetic ambiguous result');
    }
    row['status'] = 'cancelled';
    switch (cancelMode) {
      case M3CancelMode.unknownReceipt:
        return _fail(req, 500, 'internal', 'synthetic ambiguous result');
      case M3CancelMode.emptyReceipt:
        req.response.statusCode = 200;
        req.response.headers.contentType = ContentType.json;
        return req.response.close();
      case M3CancelMode.applies:
      case M3CancelMode.notPending:
      case M3CancelMode.conflict:
      case M3CancelMode.hang:
      case M3CancelMode.unknownReceiptKeepsPending:
        return chat.host.reply(req, {'cancelled': true});
    }
  }

  Future<void> _create(HttpRequest req, String raw) async {
    final body = jsonDecode(raw) as Map<String, Object?>;
    if (body.keys.toSet().difference(const {
      'kind',
      'body',
      'deliverAt',
    }).isNotEmpty) {
      return _fail(req, 400, 'invalid_argument', 'bad body');
    }
    final id = 'm3-created-${rows.length + 1}';
    rows[id] = m3Row(id, body['deliverAt'] as String, 'pending');
    await chat.host.reply(req, Map<String, Object?>.from(rows[id]!));
  }

  static int _us(Map<String, Object?> row) =>
      DateTime.parse(row['deliverAt'] as String).toUtc().microsecondsSinceEpoch;

  static int _byDueThenId(Map<String, Object?> a, Map<String, Object?> b) {
    final byDue = _us(a).compareTo(_us(b));
    if (byDue != 0) return byDue;
    return (a['id'] as String).compareTo(b['id'] as String);
  }

  static String _encodeCursor(String status, Map<String, Object?> row) =>
      base64Url.encode(
        utf8.encode(
          jsonEncode({'v': 1, 's': status, 'u': _us(row), 'i': row['id']}),
        ),
      );

  static (int, String)? _decodeCursor(String raw, String status) {
    if (raw.isEmpty || raw.length > 4096) return null;
    try {
      final decoded = jsonDecode(
        utf8.decode(base64Url.decode(base64Url.normalize(raw))),
      );
      if (decoded is! Map ||
          decoded['v'] != 1 ||
          decoded['s'] != status ||
          decoded['u'] is! int ||
          decoded['i'] is! String ||
          (decoded['i'] as String).isEmpty) {
        return null;
      }
      return (decoded['u'] as int, decoded['i'] as String);
    } catch (_) {
      return null;
    }
  }
}
