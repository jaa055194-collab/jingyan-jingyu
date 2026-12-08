library;

import 'dart:async';
import 'dart:io';

import 'package:jingyu_core/jingyu_core.dart';
import 'package:jingyu_protocol/jingyu_protocol.dart';

import 'host_connection.dart';

/// 群投票 / 群接龙 / 群待办只做宿主权威结果的严格投影。客户端不计算票数、
/// 不推断权限、不伪造截止状态：所有计数、`status`、`myChoice`、成员归属都由
/// 宿主给出，解析失败按无效响应整体拒绝（不做部分解析）。

// ---------------------------------------------------------------------------
// 严格 JSON 解析助手
// ---------------------------------------------------------------------------

final RegExp _utcPattern = RegExp(
  r'^\d{4}-\d\d-\d\dT\d\d:\d\d:\d\d(?:\.\d{1,6})?Z$',
);

Map<String, Object?> _object(Object? value) {
  if (value is! Map<String, Object?>) {
    throw const FormatException('群工具响应无效');
  }
  return value;
}

void _expectShape(
  Map<String, Object?> map, {
  required Set<String> allowed,
  required Set<String> required,
}) {
  if (!map.keys.every(allowed.contains)) {
    throw const FormatException('群工具响应包含未知字段');
  }
  if (!required.every(map.containsKey)) {
    throw const FormatException('群工具响应缺少字段');
  }
}

String _string(Object? value) {
  if (value is! String) throw const FormatException('群工具响应字段类型无效');
  return value;
}

String? _optionalString(Object? value) =>
    value == null ? null : _string(value);

String _id(Object? value, {required String kind}) {
  if (value is! String) throw const FormatException('群工具响应标识无效');
  try {
    return validateId(value, kind: kind);
  } on FormatException {
    throw const FormatException('群工具响应标识无效');
  }
}

int _int(Object? value, {int min = 0, int? max}) {
  if (value is! int || value < min || (max != null && value > max)) {
    throw const FormatException('群工具响应数字无效');
  }
  return value;
}

bool _bool(Object? value) {
  if (value is! bool) throw const FormatException('群工具响应布尔字段无效');
  return value;
}

DateTime _utc(Object? value) {
  if (value is! String || !_utcPattern.hasMatch(value)) {
    throw const FormatException('群工具响应时间无效');
  }
  final parsed = DateTime.tryParse(value);
  if (parsed == null || !parsed.isUtc) {
    throw const FormatException('群工具响应时间无效');
  }
  return parsed;
}

DateTime? _optionalUtc(Object? value) => value == null ? null : _utc(value);

String _checkedText(
  Object? value, {
  required int minLength,
  required int maxLength,
}) {
  final text = _string(value);
  if (text.trim().length < minLength || text.length > maxLength) {
    throw const FormatException('群工具响应正文长度无效');
  }
  return text;
}

String? _optionalCheckedText(
  Object? value, {
  required int maxLength,
}) {
  final text = _optionalString(value);
  if (text != null && text.length > maxLength) {
    throw const FormatException('群工具响应正文长度无效');
  }
  return text;
}

String _status(Object? value) {
  final status = _string(value);
  if (status != 'open' && status != 'closed') {
    throw const FormatException('群工具响应状态无效');
  }
  return status;
}

String _isoWire(DateTime value) => value.toUtc().toIso8601String();

String _path(
  String template,
  String conversationId, {
  String? pollId,
  String? chainId,
  String? todoId,
}) {
  var path = template.replaceAll('{conversationId}', conversationId);
  if (pollId != null) path = path.replaceAll('{pollId}', pollId);
  if (chainId != null) path = path.replaceAll('{chainId}', chainId);
  if (todoId != null) path = path.replaceAll('{todoId}', todoId);
  return path;
}

String _conversationWire(String conversationId) => _id(
  conversationId,
  kind: 'conversation',
);

String _entityWire(String id, String kind) => _id(id, kind: kind);

int _limitWire(int limit) {
  if (limit < 1 || limit > 50) {
    throw const FormatException('列表数量须为1–50');
  }
  return limit;
}

// ---------------------------------------------------------------------------
// 群投票
// ---------------------------------------------------------------------------

/// 宿主返回的投票摘要。`counts` 与 `options` 等长，`myChoice` 为 0 起下标。
class PollSummary {
  const PollSummary({
    required this.id,
    required this.conversationId,
    required this.creatorId,
    required this.question,
    required this.options,
    required this.multiSelect,
    required this.anonymous,
    required this.closesAt,
    required this.closedAt,
    required this.status,
    required this.createdAt,
    required this.totalVotes,
    required this.counts,
    required this.myChoice,
  });

  factory PollSummary.fromJson(Object? value) =>
      _summaryFromBase(_parsePoll(value, detail: false));

  final String id;
  final String conversationId;
  final String creatorId;
  final String question;
  final List<String> options;
  final bool multiSelect;
  final bool anonymous;
  final DateTime? closesAt;
  final DateTime? closedAt;
  final String status;
  final DateTime createdAt;
  final int totalVotes;
  final List<int> counts;
  final List<int> myChoice;

  bool get closed => status == 'closed';
  bool get voted => myChoice.isNotEmpty;
}

/// 未投票的账号：一个投票人只带一个 `choice`（升序、唯一、0 起）。
class PollVoter {
  const PollVoter({
    required this.accountId,
    required this.choice,
    required this.at,
  });

  final String accountId;
  final List<int> choice;
  final DateTime at;

  factory PollVoter.fromJson(Object? value, {required int optionCount}) {
    final map = _object(value);
    _expectShape(
      map,
      allowed: const {'accountId', 'choice', 'at'},
      required: const {'accountId', 'choice', 'at'},
    );
    return PollVoter(
      accountId: _id(map['accountId'], kind: 'account'),
      choice: _choiceIndices(map['choice'], optionCount: optionCount),
      at: _utc(map['at']),
    );
  }
}

/// 投票详情 = 摘要 + 非匿名时可选的全部投票人。
class PollDetail extends PollSummary {
  const PollDetail({
    required super.id,
    required super.conversationId,
    required super.creatorId,
    required super.question,
    required super.options,
    required super.multiSelect,
    required super.anonymous,
    required super.closesAt,
    required super.closedAt,
    required super.status,
    required super.createdAt,
    required super.totalVotes,
    required super.counts,
    required super.myChoice,
    required this.voters,
  });

  factory PollDetail.fromJson(Object? value) {
    final base = _parsePoll(value, detail: true);
    final map = _object(value);
    final rawVoters = map['voters'];
    if (base.anonymous && rawVoters != null) {
      throw const FormatException('匿名投票不应返回投票人');
    }
    final voters = <PollVoter>[];
    if (rawVoters != null) {
      if (rawVoters is! List) throw const FormatException('投票人列表无效');
      final accounts = <String>{};
      for (final row in rawVoters) {
        final voter = PollVoter.fromJson(row, optionCount: base.options.length);
        if (!accounts.add(voter.accountId)) {
          throw const FormatException('投票人重复');
        }
        voters.add(voter);
      }
    }
    return PollDetail(
      id: base.id,
      conversationId: base.conversationId,
      creatorId: base.creatorId,
      question: base.question,
      options: base.options,
      multiSelect: base.multiSelect,
      anonymous: base.anonymous,
      closesAt: base.closesAt,
      closedAt: base.closedAt,
      status: base.status,
      createdAt: base.createdAt,
      totalVotes: base.totalVotes,
      counts: base.counts,
      myChoice: base.myChoice,
      voters: List.unmodifiable(voters),
    );
  }

  /// 匿名投票时为空；`null` 与空列表同义（宿主可省略该字段）。
  final List<PollVoter> voters;
}

/// 由严格解析的字段组装摘要（供 [PollSummary] 与 [PollDetail] 共用）。
PollSummary _summaryFromBase(_PollBase base) => PollSummary(
  id: base.id,
  conversationId: base.conversationId,
  creatorId: base.creatorId,
  question: base.question,
  options: base.options,
  multiSelect: base.multiSelect,
  anonymous: base.anonymous,
  closesAt: base.closesAt,
  closedAt: base.closedAt,
  status: base.status,
  createdAt: base.createdAt,
  totalVotes: base.totalVotes,
  counts: base.counts,
  myChoice: base.myChoice,
);

class _PollBase {
  _PollBase({
    required this.id,
    required this.conversationId,
    required this.creatorId,
    required this.question,
    required this.options,
    required this.multiSelect,
    required this.anonymous,
    required this.closesAt,
    required this.closedAt,
    required this.status,
    required this.createdAt,
    required this.totalVotes,
    required this.counts,
    required this.myChoice,
  });

  final String id;
  final String conversationId;
  final String creatorId;
  final String question;
  final List<String> options;
  final bool multiSelect;
  final bool anonymous;
  final DateTime? closesAt;
  final DateTime? closedAt;
  final String status;
  final DateTime createdAt;
  final int totalVotes;
  final List<int> counts;
  final List<int> myChoice;
}

const Set<String> _pollKeys = {
  'id',
  'conversationId',
  'creatorId',
  'question',
  'options',
  'multiSelect',
  'anonymous',
  'closesAt',
  'closedAt',
  'status',
  'createdAt',
  'totalVotes',
  'counts',
  'myChoice',
};

const Set<String> _pollRequired = {
  'id',
  'conversationId',
  'creatorId',
  'question',
  'options',
  'multiSelect',
  'anonymous',
  'status',
  'createdAt',
  'totalVotes',
  'counts',
  'myChoice',
};

List<String> _pollOptions(Object? value) {
  if (value is! List || value.length < 2 || value.length > 10) {
    throw const FormatException('投票选项数量无效');
  }
  final options = <String>[];
  final seen = <String>{};
  for (final row in value) {
    final text = _checkedText(row, minLength: 1, maxLength: 100);
    if (!seen.add(text.trim())) throw const FormatException('投票选项重复');
    options.add(text);
  }
  return List.unmodifiable(options);
}

List<int> _choiceIndices(Object? value, {required int optionCount}) {
  if (value is! List || value.length > optionCount) {
    throw const FormatException('投票选择无效');
  }
  final result = <int>[];
  var previous = -1;
  for (final row in value) {
    final index = _int(row, max: optionCount - 1);
    if (index <= previous) throw const FormatException('投票选择未升序去重');
    previous = index;
    result.add(index);
  }
  return List.unmodifiable(result);
}

_PollBase _parsePoll(Object? value, {required bool detail}) {
  final map = _object(value);
  _expectShape(
    map,
    allowed: detail ? {..._pollKeys, 'voters'} : _pollKeys,
    required: _pollRequired,
  );
  final options = _pollOptions(map['options']);
  final countsRaw = map['counts'];
  if (countsRaw is! List || countsRaw.length != options.length) {
    throw const FormatException('投票计数无效');
  }
  final counts = List<int>.unmodifiable(
    countsRaw.map((row) => _int(row)),
  );
  final totalVotes = _int(map['totalVotes']);
  if (totalVotes < counts.fold<int>(0, (sum, row) => sum + row)) {
    throw const FormatException('投票总数无效');
  }
  return _PollBase(
    id: _id(map['id'], kind: 'groupPoll'),
    conversationId: _id(map['conversationId'], kind: 'conversation'),
    creatorId: _id(map['creatorId'], kind: 'account'),
    question: _checkedText(map['question'], minLength: 1, maxLength: 200),
    options: options,
    multiSelect: _bool(map['multiSelect']),
    anonymous: _bool(map['anonymous']),
    closesAt: _optionalUtc(map['closesAt']),
    closedAt: _optionalUtc(map['closedAt']),
    status: _status(map['status']),
    createdAt: _utc(map['createdAt']),
    totalVotes: totalVotes,
    counts: counts,
    myChoice: _choiceIndices(
      map['myChoice'],
      optionCount: options.length,
    ),
  );
}

/// 群投票：列表 / 新建 / 详情 / 投票 / 撤销 / 关闭。所有写操作都只在宿主
/// 回执后由调用方更新界面；写请求不自动重试（可能已经生效）。
class GroupPollApi {
  const GroupPollApi(this.connection);

  final HostConnection connection;

  static const int maxResponseBytes = 1024 * 1024;

  Future<List<PollSummary>> list(
    String conversationId, {
    int limit = 20,
  }) async {
    final conversation = _conversationWire(conversationId);
    final body = await connection.getBoundedJsonWithQuery(
      _path(Routes.groupPolls, conversation),
      query: {'limit': '${_limitWire(limit)}'},
      maxResponseBytes: maxResponseBytes,
    );
    if (body.length != 1 || body['items'] is! List) {
      throw const FormatException('群投票列表响应无效');
    }
    final ids = <String>{};
    final polls = <PollSummary>[];
    for (final row in body['items'] as List) {
      final poll = PollSummary.fromJson(row);
      if (!ids.add(poll.id)) throw const FormatException('群投票列表重复');
      polls.add(poll);
    }
    return List.unmodifiable(polls);
  }

  Future<PollDetail> read(String conversationId, String pollId) async {
    final conversation = _conversationWire(conversationId);
    final poll = _entityWire(pollId, 'groupPoll');
    final body = await connection.getBoundedJson(
      _path(Routes.groupPoll, conversation, pollId: poll),
      maxResponseBytes: maxResponseBytes,
    );
    return PollDetail.fromJson(body);
  }

  Future<PollDetail> create(
    String conversationId, {
    required String question,
    required List<String> options,
    bool multiSelect = false,
    bool anonymous = false,
    DateTime? closesAt,
  }) async {
    final conversation = _conversationWire(conversationId);
    final trimmedQuestion = question.trim();
    if (trimmedQuestion.isEmpty || trimmedQuestion.length > 200) {
      throw const FormatException('投票问题须为1–200个字符');
    }
    if (options.length < 2 || options.length > 10) {
      throw const FormatException('投票选项须为2–10个');
    }
    final trimmed = <String>[];
    final seen = <String>{};
    for (final option in options) {
      final text = option.trim();
      if (text.isEmpty || text.length > 100) {
        throw const FormatException('投票选项须为1–100个字符');
      }
      if (!seen.add(text)) throw const FormatException('投票选项不能重复');
      trimmed.add(text);
    }
    final receipt = await connection.request(
      'POST',
      _path(Routes.groupPolls, conversation),
      body: {
        'question': trimmedQuestion,
        'options': trimmed,
        'multiSelect': multiSelect,
        'anonymous': anonymous,
        if (closesAt != null) 'closesAt': _isoWire(closesAt),
      },
      retryAuthentication: false,
    );
    return PollDetail.fromJson(receipt);
  }

  Future<PollDetail> vote(
    String conversationId,
    String pollId,
    List<int> choice,
  ) async {
    final conversation = _conversationWire(conversationId);
    final poll = _entityWire(pollId, 'groupPoll');
    if (choice.length > 10) throw const FormatException('投票选择无效');
    final receipt = await connection.request(
      'POST',
      _path(Routes.groupPollVotes, conversation, pollId: poll),
      body: {'choice': choice},
      retryAuthentication: false,
    );
    return PollDetail.fromJson(receipt);
  }

  Future<PollDetail> retractVote(
    String conversationId,
    String pollId,
  ) async {
    final conversation = _conversationWire(conversationId);
    final poll = _entityWire(pollId, 'groupPoll');
    final receipt = await connection.request(
      'DELETE',
      _path(Routes.groupPollVotes, conversation, pollId: poll),
      retryAuthentication: false,
    );
    return PollDetail.fromJson(receipt);
  }

  Future<PollDetail> close(String conversationId, String pollId) async {
    final conversation = _conversationWire(conversationId);
    final poll = _entityWire(pollId, 'groupPoll');
    final receipt = await connection.request(
      'PATCH',
      _path(Routes.groupPoll, conversation, pollId: poll),
      body: {'action': 'close'},
      retryAuthentication: false,
    );
    return PollDetail.fromJson(receipt);
  }
}

// ---------------------------------------------------------------------------
// 群接龙
// ---------------------------------------------------------------------------

/// 本人条目摘要（不改位置，只替换文本）。
class ChainEntrySummary {
  const ChainEntrySummary({
    required this.id,
    required this.text,
    required this.position,
  });

  final String id;
  final String text;
  final int position;

  factory ChainEntrySummary.fromJson(Object? value) {
    final map = _object(value);
    _expectShape(
      map,
      allowed: const {'id', 'text', 'position'},
      required: const {'id', 'text', 'position'},
    );
    return ChainEntrySummary(
      id: _id(map['id'], kind: 'groupChainEntry'),
      text: _checkedText(map['text'], minLength: 1, maxLength: 200),
      position: _int(map['position'], min: 1),
    );
  }
}

class ChainSummary {
  const ChainSummary({
    required this.id,
    required this.conversationId,
    required this.creatorId,
    required this.title,
    required this.note,
    required this.closesAt,
    required this.closedAt,
    required this.status,
    required this.createdAt,
    required this.entryCount,
    required this.myEntry,
  });

  factory ChainSummary.fromJson(Object? value) =>
      _chainSummaryFromBase(_parseChain(value, detail: false));

  final String id;
  final String conversationId;
  final String creatorId;
  final String title;
  final String? note;
  final DateTime? closesAt;
  final DateTime? closedAt;
  final String status;
  final DateTime createdAt;
  final int entryCount;
  final ChainEntrySummary? myEntry;

  bool get closed => status == 'closed';
}

/// 按 position 升序的一条接龙条目。
class ChainEntry {
  const ChainEntry({
    required this.id,
    required this.accountId,
    required this.text,
    required this.position,
    required this.createdAt,
    required this.updatedAt,
  });

  final String id;
  final String accountId;
  final String text;
  final int position;
  final DateTime createdAt;
  final DateTime updatedAt;

  factory ChainEntry.fromJson(Object? value) {
    final map = _object(value);
    _expectShape(
      map,
      allowed: const {
        'id',
        'accountId',
        'text',
        'position',
        'createdAt',
        'updatedAt',
      },
      required: const {
        'id',
        'accountId',
        'text',
        'position',
        'createdAt',
        'updatedAt',
      },
    );
    return ChainEntry(
      id: _id(map['id'], kind: 'groupChainEntry'),
      accountId: _id(map['accountId'], kind: 'account'),
      text: _checkedText(map['text'], minLength: 1, maxLength: 200),
      position: _int(map['position'], min: 1),
      createdAt: _utc(map['createdAt']),
      updatedAt: _utc(map['updatedAt']),
    );
  }
}

class ChainDetail extends ChainSummary {
  const ChainDetail({
    required super.id,
    required super.conversationId,
    required super.creatorId,
    required super.title,
    required super.note,
    required super.closesAt,
    required super.closedAt,
    required super.status,
    required super.createdAt,
    required super.entryCount,
    required super.myEntry,
    required this.entries,
  });

  factory ChainDetail.fromJson(Object? value) {
    final base = _parseChain(value, detail: true);
    final map = _object(value);
    final raw = map['entries'];
    if (raw is! List) throw const FormatException('接龙条目响应无效');
    final entries = <ChainEntry>[];
    final ids = <String>{};
    final accounts = <String>{};
    final positions = <int>{};
    for (final row in raw) {
      final entry = ChainEntry.fromJson(row);
      if (!ids.add(entry.id) ||
          !accounts.add(entry.accountId) ||
          !positions.add(entry.position)) {
        throw const FormatException('接龙条目重复');
      }
      entries.add(entry);
    }
    for (var index = 1; index < entries.length; index++) {
      if (entries[index].position <= entries[index - 1].position) {
        throw const FormatException('接龙条目顺序无效');
      }
    }
    if (entries.length != base.entryCount) {
      throw const FormatException('接龙条目数量不一致');
    }
    return ChainDetail(
      id: base.id,
      conversationId: base.conversationId,
      creatorId: base.creatorId,
      title: base.title,
      note: base.note,
      closesAt: base.closesAt,
      closedAt: base.closedAt,
      status: base.status,
      createdAt: base.createdAt,
      entryCount: base.entryCount,
      myEntry: base.myEntry,
      entries: List.unmodifiable(entries),
    );
  }

  final List<ChainEntry> entries;
}

/// 由严格解析的字段组装接龙摘要。
ChainSummary _chainSummaryFromBase(_ChainBase base) => ChainSummary(
  id: base.id,
  conversationId: base.conversationId,
  creatorId: base.creatorId,
  title: base.title,
  note: base.note,
  closesAt: base.closesAt,
  closedAt: base.closedAt,
  status: base.status,
  createdAt: base.createdAt,
  entryCount: base.entryCount,
  myEntry: base.myEntry,
);

class _ChainBase {
  _ChainBase({
    required this.id,
    required this.conversationId,
    required this.creatorId,
    required this.title,
    required this.note,
    required this.closesAt,
    required this.closedAt,
    required this.status,
    required this.createdAt,
    required this.entryCount,
    required this.myEntry,
  });

  final String id;
  final String conversationId;
  final String creatorId;
  final String title;
  final String? note;
  final DateTime? closesAt;
  final DateTime? closedAt;
  final String status;
  final DateTime createdAt;
  final int entryCount;
  final ChainEntrySummary? myEntry;
}

const Set<String> _chainKeys = {
  'id',
  'conversationId',
  'creatorId',
  'title',
  'note',
  'closesAt',
  'closedAt',
  'status',
  'createdAt',
  'entryCount',
  'myEntry',
};

const Set<String> _chainRequired = {
  'id',
  'conversationId',
  'creatorId',
  'title',
  'status',
  'createdAt',
  'entryCount',
};

_ChainBase _parseChain(Object? value, {required bool detail}) {
  final map = _object(value);
  _expectShape(
    map,
    allowed: detail ? {..._chainKeys, 'entries'} : _chainKeys,
    required: _chainRequired,
  );
  final myEntryRaw = map['myEntry'];
  return _ChainBase(
    id: _id(map['id'], kind: 'groupChain'),
    conversationId: _id(map['conversationId'], kind: 'conversation'),
    creatorId: _id(map['creatorId'], kind: 'account'),
    title: _checkedText(map['title'], minLength: 1, maxLength: 100),
    note: _optionalCheckedText(map['note'], maxLength: 500),
    closesAt: _optionalUtc(map['closesAt']),
    closedAt: _optionalUtc(map['closedAt']),
    status: _status(map['status']),
    createdAt: _utc(map['createdAt']),
    entryCount: _int(map['entryCount']),
    myEntry: myEntryRaw == null ? null : ChainEntrySummary.fromJson(myEntryRaw),
  );
}

/// 群接龙：列表 / 新建 / 详情 / 关闭 / 删除 / 追加或替换本人条目 / 撤销。
class GroupChainApi {
  const GroupChainApi(this.connection);

  final HostConnection connection;

  static const int maxResponseBytes = 1024 * 1024;

  Future<List<ChainSummary>> list(
    String conversationId, {
    int limit = 20,
  }) async {
    final conversation = _conversationWire(conversationId);
    final body = await connection.getBoundedJsonWithQuery(
      _path(Routes.groupChains, conversation),
      query: {'limit': '${_limitWire(limit)}'},
      maxResponseBytes: maxResponseBytes,
    );
    if (body.length != 1 || body['items'] is! List) {
      throw const FormatException('群接龙列表响应无效');
    }
    final ids = <String>{};
    final chains = <ChainSummary>[];
    for (final row in body['items'] as List) {
      final chain = ChainSummary.fromJson(row);
      if (!ids.add(chain.id)) throw const FormatException('群接龙列表重复');
      chains.add(chain);
    }
    return List.unmodifiable(chains);
  }

  Future<ChainDetail> read(String conversationId, String chainId) async {
    final conversation = _conversationWire(conversationId);
    final chain = _entityWire(chainId, 'groupChain');
    final body = await connection.getBoundedJson(
      _path(Routes.groupChain, conversation, chainId: chain),
      maxResponseBytes: maxResponseBytes,
    );
    return ChainDetail.fromJson(body);
  }

  Future<ChainDetail> create(
    String conversationId, {
    required String title,
    String? note,
    DateTime? closesAt,
  }) async {
    final conversation = _conversationWire(conversationId);
    final trimmedTitle = title.trim();
    if (trimmedTitle.isEmpty || trimmedTitle.length > 100) {
      throw const FormatException('接龙标题须为1–100个字符');
    }
    final trimmedNote = note?.trim();
    if (trimmedNote != null && trimmedNote.length > 500) {
      throw const FormatException('接龙说明不能超过500个字符');
    }
    final receipt = await connection.request(
      'POST',
      _path(Routes.groupChains, conversation),
      body: {
        'title': trimmedTitle,
        if (trimmedNote != null && trimmedNote.isNotEmpty) 'note': trimmedNote,
        if (closesAt != null) 'closesAt': _isoWire(closesAt),
      },
      retryAuthentication: false,
    );
    return ChainDetail.fromJson(receipt);
  }

  Future<ChainDetail> close(String conversationId, String chainId) async {
    final conversation = _conversationWire(conversationId);
    final chain = _entityWire(chainId, 'groupChain');
    final receipt = await connection.request(
      'PATCH',
      _path(Routes.groupChain, conversation, chainId: chain),
      body: {'action': 'close'},
      retryAuthentication: false,
    );
    return ChainDetail.fromJson(receipt);
  }

  /// 删除整条接龙（仅创建者或群主，宿主判定）。响应正文不作为权威数据。
  Future<void> delete(String conversationId, String chainId) async {
    final conversation = _conversationWire(conversationId);
    final chain = _entityWire(chainId, 'groupChain');
    await connection.request(
      'DELETE',
      _path(Routes.groupChain, conversation, chainId: chain),
      retryAuthentication: false,
      allowEmptySuccess: true,
    );
  }

  Future<ChainDetail> writeEntry(
    String conversationId,
    String chainId,
    String text,
  ) async {
    final conversation = _conversationWire(conversationId);
    final chain = _entityWire(chainId, 'groupChain');
    final trimmed = text.trim();
    if (trimmed.isEmpty || trimmed.length > 200) {
      throw const FormatException('接龙内容须为1–200个字符');
    }
    final receipt = await connection.request(
      'POST',
      _path(Routes.groupChainEntries, conversation, chainId: chain),
      body: {'text': trimmed},
      retryAuthentication: false,
    );
    return ChainDetail.fromJson(receipt);
  }

  Future<ChainDetail> deleteEntry(
    String conversationId,
    String chainId,
  ) async {
    final conversation = _conversationWire(conversationId);
    final chain = _entityWire(chainId, 'groupChain');
    final receipt = await connection.request(
      'DELETE',
      _path(Routes.groupChainEntries, conversation, chainId: chain),
      retryAuthentication: false,
    );
    return ChainDetail.fromJson(receipt);
  }
}

// ---------------------------------------------------------------------------
// 群待办
// ---------------------------------------------------------------------------

class GroupTodo {
  const GroupTodo({
    required this.id,
    required this.conversationId,
    required this.creatorId,
    required this.title,
    required this.note,
    required this.assigneeAccountId,
    required this.dueAt,
    required this.status,
    required this.completedBy,
    required this.completedAt,
    required this.createdAt,
    required this.updatedAt,
  });

  final String id;
  final String conversationId;
  final String creatorId;
  final String title;
  final String? note;
  final String? assigneeAccountId;
  final DateTime? dueAt;
  final String status;
  final String? completedBy;
  final DateTime? completedAt;
  final DateTime createdAt;
  final DateTime updatedAt;

  bool get done => status == 'done';

  factory GroupTodo.fromJson(Object? value) {
    final map = _object(value);
    _expectShape(
      map,
      allowed: const {
        'id',
        'conversationId',
        'creatorId',
        'title',
        'note',
        'assigneeAccountId',
        'dueAt',
        'status',
        'completedBy',
        'completedAt',
        'createdAt',
        'updatedAt',
      },
      required: const {
        'id',
        'conversationId',
        'creatorId',
        'title',
        'status',
        'createdAt',
        'updatedAt',
      },
    );
    final status = _string(map['status']);
    if (status != 'open' && status != 'done') {
      throw const FormatException('群待办状态无效');
    }
    final assignee = map['assigneeAccountId'];
    final completedBy = map['completedBy'];
    return GroupTodo(
      id: _id(map['id'], kind: 'groupTodo'),
      conversationId: _id(map['conversationId'], kind: 'conversation'),
      creatorId: _id(map['creatorId'], kind: 'account'),
      title: _checkedText(map['title'], minLength: 1, maxLength: 200),
      note: _optionalCheckedText(map['note'], maxLength: 1000),
      assigneeAccountId: assignee == null
          ? null
          : _id(assignee, kind: 'account'),
      dueAt: _optionalUtc(map['dueAt']),
      status: status,
      completedBy: completedBy == null
          ? null
          : _id(completedBy, kind: 'account'),
      completedAt: _optionalUtc(map['completedAt']),
      createdAt: _utc(map['createdAt']),
      updatedAt: _utc(map['updatedAt']),
    );
  }
}

/// 群待办：列表（open/done/all 过滤）/ 新建 / 状态切换 / 编辑 / 删除。
class GroupTodoApi {
  const GroupTodoApi(this.connection);

  final HostConnection connection;

  static const int maxResponseBytes = 1024 * 1024;

  static bool validStatusFilter(String status) =>
      status == 'open' || status == 'done' || status == 'all';

  Future<List<GroupTodo>> list(
    String conversationId, {
    String status = 'open',
    int limit = 20,
  }) async {
    final conversation = _conversationWire(conversationId);
    if (!validStatusFilter(status)) {
      throw const FormatException('待办过滤状态无效');
    }
    final body = await connection.getBoundedJsonWithQuery(
      _path(Routes.groupTodos, conversation),
      query: {'status': status, 'limit': '${_limitWire(limit)}'},
      maxResponseBytes: maxResponseBytes,
    );
    if (body.length != 1 || body['items'] is! List) {
      throw const FormatException('群待办列表响应无效');
    }
    final ids = <String>{};
    final todos = <GroupTodo>[];
    for (final row in body['items'] as List) {
      final todo = GroupTodo.fromJson(row);
      if (!ids.add(todo.id)) throw const FormatException('群待办列表重复');
      todos.add(todo);
    }
    return List.unmodifiable(todos);
  }

  Future<GroupTodo> create(
    String conversationId, {
    required String title,
    String? note,
    String? assigneeAccountId,
    DateTime? dueAt,
  }) async {
    final conversation = _conversationWire(conversationId);
    final body = _todoEditableBody(
      title: title,
      note: note,
      assigneeAccountId: assigneeAccountId,
      dueAt: dueAt,
    );
    final receipt = await connection.request(
      'POST',
      _path(Routes.groupTodos, conversation),
      body: body,
      retryAuthentication: false,
    );
    return GroupTodo.fromJson(receipt);
  }

  Future<GroupTodo> setStatus(
    String conversationId,
    String todoId, {
    required bool done,
  }) async {
    final conversation = _conversationWire(conversationId);
    final todo = _entityWire(todoId, 'groupTodo');
    final receipt = await connection.request(
      'PATCH',
      _path(Routes.groupTodo, conversation, todoId: todo),
      body: {'status': done ? 'done' : 'open'},
      retryAuthentication: false,
    );
    return GroupTodo.fromJson(receipt);
  }

  /// 仅创建者或群主可改的字段；宿主仍会复核权限。
  Future<GroupTodo> edit(
    String conversationId,
    String todoId, {
    required String title,
    String? note,
    String? assigneeAccountId,
    DateTime? dueAt,
  }) async {
    final conversation = _conversationWire(conversationId);
    final todo = _entityWire(todoId, 'groupTodo');
    final body = _todoEditableBody(
      title: title,
      note: note,
      assigneeAccountId: assigneeAccountId,
      dueAt: dueAt,
    );
    final receipt = await connection.request(
      'PATCH',
      _path(Routes.groupTodo, conversation, todoId: todo),
      body: body,
      retryAuthentication: false,
    );
    return GroupTodo.fromJson(receipt);
  }

  Future<void> delete(String conversationId, String todoId) async {
    final conversation = _conversationWire(conversationId);
    final todo = _entityWire(todoId, 'groupTodo');
    await connection.request(
      'DELETE',
      _path(Routes.groupTodo, conversation, todoId: todo),
      retryAuthentication: false,
      allowEmptySuccess: true,
    );
  }

  static Map<String, Object?> _todoEditableBody({
    required String title,
    String? note,
    String? assigneeAccountId,
    DateTime? dueAt,
  }) {
    final trimmedTitle = title.trim();
    if (trimmedTitle.isEmpty || trimmedTitle.length > 200) {
      throw const FormatException('待办标题须为1–200个字符');
    }
    final trimmedNote = note?.trim();
    if (trimmedNote != null && trimmedNote.length > 1000) {
      throw const FormatException('待办备注不能超过1000个字符');
    }
    return {
      'title': trimmedTitle,
      if (trimmedNote != null && trimmedNote.isNotEmpty) 'note': trimmedNote,
      if (assigneeAccountId != null && assigneeAccountId.isNotEmpty)
        'assigneeAccountId': _id(assigneeAccountId, kind: 'account'),
      if (dueAt != null) 'dueAt': _isoWire(dueAt),
    };
  }
}

/// API 层的失败分类助手：把宿主异常折叠成页面可直接展示的中文状态；永远不
/// 回显宿主消息里的内部细节。
enum GroupToolFailure {
  /// 宿主拒绝/无权/不存在（不暴露存在性）。
  denied,

  /// 宿主未连接或暂时不可用。
  unavailable,

  /// 宿主或上游触发了请求限流。
  rateLimited,

  /// 请求所需的账户或模型额度已耗尽。
  budgetExhausted,

  /// 宿主已响应，但处理请求时发生内部错误。
  internal,

  /// 写冲突：截止/已关闭/重复操作等。
  conflict,

  /// 入参被宿主拒绝（客户端校验遗漏）。
  invalid,

  /// 宿主响应无法严格解析。
  malformed,
}

GroupToolFailure classifyGroupToolFailure(Object error) {
  if (error is HostRequestException) {
    return switch (error.failure.code) {
      FailureCode.unauthenticated ||
      FailureCode.forbidden ||
      FailureCode.notFound => GroupToolFailure.denied,
      FailureCode.invalidArgument => GroupToolFailure.invalid,
      FailureCode.conflict => GroupToolFailure.conflict,
      FailureCode.rateLimited => GroupToolFailure.rateLimited,
      FailureCode.budgetExhausted => GroupToolFailure.budgetExhausted,
      FailureCode.internal => GroupToolFailure.internal,
      FailureCode.unavailable ||
      FailureCode.modelUnavailable => GroupToolFailure.unavailable,
    };
  }
  if (error is FormatException) return GroupToolFailure.malformed;
  if (error is IOException ||
      error is TimeoutException ||
      error is StateError) {
    return GroupToolFailure.unavailable;
  }
  return GroupToolFailure.unavailable;
}

String groupToolFailureMessage(GroupToolFailure failure) => switch (failure) {
  GroupToolFailure.denied => '宿主拒绝或当前账号无权执行此操作',
  GroupToolFailure.unavailable => '宿主暂不可用，请稍后重试',
  GroupToolFailure.rateLimited => '请求过于频繁，请稍后重试',
  GroupToolFailure.budgetExhausted => '额度不足',
  GroupToolFailure.internal => '宿主内部错误，请稍后重试',
  GroupToolFailure.conflict => '该操作与宿主当前状态冲突（可能已结束或已变更）',
  GroupToolFailure.invalid => '请求参数被宿主拒绝，请检查输入',
  GroupToolFailure.malformed => '宿主响应无效，未采用任何结果',
};
