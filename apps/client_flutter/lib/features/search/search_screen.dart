import 'dart:async';
import 'dart:math' as math;

import 'package:flutter/services.dart' show Clipboard, ClipboardData;
import 'package:jingyu_core/jingyu_core.dart';
import 'package:jingyu_protocol/jingyu_protocol.dart';
import 'package:material_ui/material_ui.dart';

import '../../app/shell_view_model.dart';
import '../../app/status_panel.dart';
import '../../net/host_connection.dart';
import '../../net/search_api.dart';
import '../../ui/ui.dart';

/// Signature the settings entry binds to [SearchApi.searchMessages].
///
/// The screen always requests the paged contract (`paged: true`) so a host
/// that supports it reports truncation; [cursor] is null for the first page
/// and the previous page's `nextCursor` for a continuation. A searcher that
/// predates pagination ignores both and returns a complete result.
typedef SearchRunner = Future<SearchOutcome> Function(
  String query, {
  required int limit,
  String? conversationId,
  String? senderId,
  Object? kind,
  String? tag,
  String? authorId,
  DateTime? from,
  DateTime? to,
  String type,
  bool paged,
  String? cursor,
});

enum _Phase {
  idle,
  loading,
  empty,
  denied,
  invalid,
  unavailable,
  malformed,
  legacyUnsupported,
  ready,
}

class _Filters {
  String conversationId = '';
  String senderId = '';
  String authorId = '';
  String tag = '';
  String kind = '';
  String from = '';
  String to = '';
}

class _DomainState {
  _DomainState(this.domain);
  final SearchDomain domain;
  _Phase phase = _Phase.idle;
  bool busy = false;
  String? query;
  _Filters filters = _Filters();
  List<SearchHit> hits = const <SearchHit>[];
  bool hasMore = false;
  String? nextCursor;
  bool legacyRangeLimited = false;
  bool duplicateCursor = false;
}

const Map<MessageKind, String> _messageKindLabels = {
  MessageKind.text: '文本',
  MessageKind.image: '图片',
  MessageKind.file: '文件',
  MessageKind.audio: '语音',
  MessageKind.generatedImage: '生成图片',
  MessageKind.card: '卡片',
  MessageKind.flash: '闪照',
};

const List<String> _fileKinds = [
  'file',
  'image',
  'video',
  'voice',
  'text',
  'live2d',
];
const List<String> _favoriteKinds = ['text', 'message', 'link', 'file'];

/// Honest, read-only global search over the merged host route (R3/M4).
///
/// Nothing is fetched when the screen opens: the user types a query and submits
/// it explicitly. Six domains each keep their own results, cursor, loading and
/// error state; 「全部」 runs one small first page per domain in parallel and
/// groups the summaries. Every failure is a distinct state — denied,
/// unavailable, malformed, legacy-unsupported and invalid are never collapsed
/// into "no results", and a truncated empty page is not a complete empty result.
///
/// The search itself happens on the host (bounded scan or encrypted blind
/// index). This screen adds no local index, no ranking, no re-matching and no
/// coverage claim; the [SearchHitMode] reported per hit is the host's own.
/// Tapping a hit calls the injected navigation callbacks (or shows an honest
/// unavailable notice when the entry has no real navigation to offer).
class SearchScreen extends StatefulWidget {
  const SearchScreen({
    super.key,
    this.search,
    this.pageSize = 50,
    this.session,
    this.initialDomain = SearchDomain.message,
    this.onOpenConversation,
    this.onOpenHit,
    this.closeOnOpen = false,
  });

  /// Host-backed searcher ([SearchApi.searchMessages] in production).
  final SearchRunner? search;

  /// Optional shell session pin for pushed routes.
  ///
  /// When supplied, the route is private to the account and opaque session
  /// epoch present at first mount. A lock/logout/account change invalidates it
  /// permanently until the route is reopened.
  final ShellViewModel? session;

  /// Page size, 1..100 (host bound).
  final int pageSize;

  /// Domain shown when the route opens.
  final SearchDomain initialDomain;

  /// Opens a conversation hit. Null means no real navigation is wired.
  final Future<void> Function(String conversationId)? onOpenConversation;

  /// Opens/locates a message, link or favorite hit. Null means no real
  /// navigation is wired and the screen says so.
  final Future<void> Function(SearchHit hit)? onOpenHit;

  /// Leaves this pushed route after a successful open so the shell navigation
  /// requested by the callback is actually visible.
  final bool closeOnOpen;

  @override
  State<SearchScreen> createState() => _SearchScreenState();
}

class _SearchScreenState extends State<SearchScreen> {
  static const int _summaryLimit = 5;

  final _query = TextEditingController();
  final _conversation = TextEditingController();
  final _sender = TextEditingController();
  final _author = TextEditingController();
  final _tag = TextEditingController();
  final _kind = TextEditingController();
  final _from = TextEditingController();
  final _to = TextEditingController();

  late final Map<SearchDomain, _DomainState> _states = {
    for (final domain in SearchDomain.searchable) domain: _DomainState(domain),
  };
  late final Map<SearchDomain, _Filters> _filters = {
    for (final domain in SearchDomain.searchable) domain: _Filters(),
  };
  late SearchDomain _active;
  bool _filtersOpen = false;
  String? _filterError;
  String? _actionNotice;

  /// Monotonic request generation. Any new submit, filter edit, domain switch,
  /// session invalidation or reset bumps it; responses from an older generation
  /// are dropped without touching state.
  int _generation = 0;

  late final ShellViewModel? _session;
  late final String? _accountAtMount;
  late final Object? _sessionAtMount;
  bool _sessionInvalidated = false;

  @override
  void initState() {
    super.initState();
    _active = widget.initialDomain;
    _session = widget.session;
    _accountAtMount = _session?.connectedAccountId;
    _sessionAtMount = _session?.ownAiSessionContext;
    _session?.addListener(_sessionChanged);
    _loadFilters(_active);
    // Deliberately no request: an empty query is not a search.
  }

  @override
  void dispose() {
    _session?.removeListener(_sessionChanged);
    for (final controller in [
      _query,
      _conversation,
      _sender,
      _author,
      _tag,
      _kind,
      _from,
      _to,
    ]) {
      controller.dispose();
    }
    super.dispose();
  }

  bool get _sessionCurrent {
    final session = _session;
    if (!identical(widget.session, session)) return false;
    return session == null ||
        (session.authenticated &&
            !session.locked &&
            _accountAtMount != null &&
            _sessionAtMount != null &&
            session.connectedAccountId == _accountAtMount &&
            session.ownAiSessionContext == _sessionAtMount);
  }

  void _invalidateSession() {
    if (_sessionInvalidated) return;
    _sessionInvalidated = true;
    _generation++;
    _resetStates();
    _filterError = null;
    _actionNotice = null;
    // Remove the field before notifying its controller listeners.
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (mounted) _query.clear();
    });
  }

  void _sessionChanged() {
    // Latch on the notification, even if lock and unlock occur in one frame.
    if (mounted && !_sessionInvalidated && !_sessionCurrent) {
      setState(_invalidateSession);
    }
  }

  bool _canUseSearch() {
    if (!mounted) return false;
    _sessionChanged();
    return !_sessionInvalidated;
  }

  void _resetStates() {
    for (final state in _states.values) {
      state
        ..phase = _Phase.idle
        ..busy = false
        ..query = null
        ..hits = const <SearchHit>[]
        ..hasMore = false
        ..nextCursor = null
        ..legacyRangeLimited = false
        ..duplicateCursor = false;
    }
  }

  /// Drops every in-flight response (generation bump) and stops showing busy.
  void _cancelInFlight() {
    _generation++;
    for (final state in _states.values) {
      if (!state.busy) continue;
      state.busy = false;
      if (state.phase == _Phase.loading) state.phase = _Phase.idle;
    }
  }

  void _saveFilters(SearchDomain domain) {
    if (domain == SearchDomain.all) return;
    final filters = _filters[domain]!;
    filters
      ..conversationId = _conversation.text.trim()
      ..senderId = _sender.text.trim()
      ..authorId = _author.text.trim()
      ..tag = _tag.text.trim()
      ..kind = _kind.text.trim()
      ..from = _from.text.trim()
      ..to = _to.text.trim();
  }

  void _loadFilters(SearchDomain domain) {
    if (domain == SearchDomain.all) return;
    final filters = _filters[domain]!;
    _conversation.text = filters.conversationId;
    _sender.text = filters.senderId;
    _author.text = filters.authorId;
    _tag.text = filters.tag;
    _kind.text = filters.kind;
    _from.text = filters.from;
    _to.text = filters.to;
  }

  /// Editing the query drops any in-flight response immediately, but keeps
  /// completed results and their cursor: continue still uses the submitted
  /// query snapshot, not the text currently being edited.
  void _queryEdited() {
    if (!_canUseSearch()) return;
    _cancelInFlight();
    setState(() {});
  }

  /// A filter edit invalidates every displayed result and cursor.
  void _filterEdited() {
    if (!_canUseSearch()) return;
    _saveFilters(_active);
    _cancelInFlight();
    _resetStates();
    _actionNotice = null;
    _filterError = null;
    setState(() {});
  }

  void _resetFilters() {
    if (!_canUseSearch()) return;
    _filters[_active] = _Filters();
    _loadFilters(_active);
    _cancelInFlight();
    _resetStates();
    _actionNotice = null;
    _filterError = null;
    setState(() {});
  }

  void _selectDomain(SearchDomain next) {
    if (next == _active) return;
    _saveFilters(_active);
    _cancelInFlight();
    _actionNotice = null;
    _filterError = null;
    _active = next;
    _loadFilters(next);
    setState(() {});
  }

  /// Runs one explicit host search and normalises every failure to a typed
  /// outcome. Transport details never reach the UI.
  Future<SearchOutcome> _run(
    SearchRunner search,
    String query, {
    required SearchDomain domain,
    required _Filters filters,
    required int limit,
    required bool paged,
    String? cursor,
  }) async {
    try {
      return await search(
        query,
        limit: limit,
        conversationId: filters.conversationId.isEmpty
            ? null
            : filters.conversationId,
        senderId: filters.senderId.isEmpty ? null : filters.senderId,
        authorId: filters.authorId.isEmpty ? null : filters.authorId,
        tag: filters.tag.isEmpty ? null : filters.tag,
        kind: _kindFor(domain, filters.kind),
        from: _parseDate(filters.from),
        to: _parseDate(filters.to),
        type: domain.wire,
        paged: paged,
        cursor: cursor,
      );
    } on HostRequestException catch (error) {
      return switch (error.failure.code) {
        FailureCode.invalidArgument => const SearchInvalidArgument(),
        FailureCode.unauthenticated ||
        FailureCode.forbidden => const SearchUnauthenticated(),
        _ => const SearchUnavailable(),
      };
    } on FormatException {
      return const SearchMalformed();
    } catch (_) {
      // Transport details never reach the UI; the result is simply unknown.
      return const SearchUnavailable();
    }
  }

  static DateTime? _parseDate(String raw) {
    if (raw.trim().isEmpty) return null;
    final parsed = DateTime.tryParse(raw.trim());
    return parsed?.toUtc();
  }

  static Object? _kindFor(SearchDomain domain, String kind) {
    if (kind.isEmpty) return null;
    return domain == SearchDomain.message ? MessageKind.tryParse(kind) : kind;
  }

  /// Validates the active domain's filter matrix locally. Returns an error
  /// message, or null when the filters are safe to send.
  String? _validateFilters(SearchDomain domain, _Filters filters) {
    String? idError(String value, String label) {
      if (value.isEmpty) return null;
      try {
        validateId(value, kind: 'id');
        return null;
      } on FormatException {
        return '$label格式无效：只允许 1–64 位字母、数字、下划线与连字符。';
      }
    }

    if (domain == SearchDomain.all) return null;
    final conv = idError(filters.conversationId, '会话');
    if (conv != null) return conv;
    final sender = idError(filters.senderId, '发送者');
    if (sender != null) return sender;
    final author = idError(filters.authorId, '作者');
    if (author != null) return author;
    if (filters.from.isNotEmpty) {
      final parsed = DateTime.tryParse(filters.from);
      if (parsed == null || !parsed.isUtc) {
        return '起始时间需为 ISO-8601 UTC 格式，例如 2026-11-01T00:00:00Z。';
      }
    }
    if (filters.to.isNotEmpty) {
      final parsed = DateTime.tryParse(filters.to);
      if (parsed == null || !parsed.isUtc) {
        return '结束时间需为 ISO-8601 UTC 格式，例如 2026-11-30T23:59:59Z。';
      }
    }
    final from = _parseDate(filters.from);
    final to = _parseDate(filters.to);
    if (from != null && to != null && from.isAfter(to)) {
      return '时间范围无效：起始时间不能晚于结束时间。';
    }
    if (domain == SearchDomain.message &&
        filters.kind.isNotEmpty &&
        MessageKind.tryParse(filters.kind) == null) {
      return '消息类型无效，请重新选择。';
    }
    return null;
  }

  Future<void> _submit() async {
    if (!_canUseSearch()) return;
    final search = widget.search;
    final raw = _query.text;
    // Empty/whitespace performs no request at all — not even a local filter.
    if (search == null || raw.trim().isEmpty) return;
    if (_states.values.any((state) => state.busy)) return;
    _saveFilters(_active);
    final filters = _active == SearchDomain.all
        ? _Filters()
        : _filters[_active]!;
    final error = _validateFilters(_active, filters);
    if (error != null) {
      setState(() {
        _filterError = error;
        _filtersOpen = true;
      });
      return;
    }
    final generation = ++_generation;
    _resetStates();
    _actionNotice = null;
    _filterError = null;
    final targets = _active == SearchDomain.all
        ? SearchDomain.searchable
        : <SearchDomain>[_active];
    final limit = _active == SearchDomain.all
        ? math.min(widget.pageSize, _summaryLimit)
        : widget.pageSize;
    setState(() {
      for (final domain in targets) {
        final state = _states[domain]!;
        state
          ..phase = _Phase.loading
          ..busy = true
          ..query = raw
          ..filters = _copyFilters(_filters[domain]!)
          ..hits = const <SearchHit>[]
          ..hasMore = false
          ..nextCursor = null
          ..legacyRangeLimited = false
          ..duplicateCursor = false;
      }
    });
    await Future.wait([
      for (final domain in targets)
        _fetchFirst(
          search: search,
          generation: generation,
          domain: domain,
          query: raw,
          filters: _states[domain]!.filters,
          limit: limit,
        ),
    ]);
  }

  static _Filters _copyFilters(_Filters source) {
    final copy = _Filters();
    copy
      ..conversationId = source.conversationId
      ..senderId = source.senderId
      ..authorId = source.authorId
      ..tag = source.tag
      ..kind = source.kind
      ..from = source.from
      ..to = source.to;
    return copy;
  }

  Future<void> _fetchFirst({
    required SearchRunner search,
    required int generation,
    required SearchDomain domain,
    required String query,
    required _Filters filters,
    required int limit,
  }) async {
    final outcome = await _run(
      search,
      query,
      domain: domain,
      filters: filters,
      limit: limit,
      paged: true,
    );
    if (!_canUseSearch() || generation != _generation) return;
    final state = _states[domain]!;
    switch (outcome) {
      case SearchLoaded(
        :final hits,
        :final hasMore,
        :final nextCursor,
        :final legacyRangeLimited,
        :final domain,
      ):
        if (domain != state.domain) {
          _applyFailure(state, _Phase.malformed);
          break;
        }
        state
          ..busy = false
          ..hits = List<SearchHit>.unmodifiable(hits)
          ..phase = hits.isEmpty ? _Phase.empty : _Phase.ready
          ..legacyRangeLimited = legacyRangeLimited
          ..hasMore = hasMore && nextCursor != null
          ..nextCursor = hasMore ? nextCursor : null
          ..duplicateCursor = false;
      case SearchUnauthenticated():
        _applyFailure(state, _Phase.denied);
      case SearchInvalidArgument():
        _applyFailure(state, _Phase.invalid);
      case SearchUnavailable():
        _applyFailure(state, _Phase.unavailable);
      case SearchMalformed():
        _applyFailure(state, _Phase.malformed);
      case SearchLegacyUnsupported():
        _applyFailure(state, _Phase.legacyUnsupported);
    }
    // The response may arrive in a later frame than the submit/continue tap.
    if (mounted) setState(() {});
  }

  void _applyFailure(_DomainState state, _Phase phase) {
    state
      ..busy = false
      ..phase = phase
      ..hits = const <SearchHit>[]
      ..hasMore = false
      ..nextCursor = null
      ..legacyRangeLimited = false
      ..duplicateCursor = false;
  }

  /// Continues [domain] from its own stored cursor and query snapshot.
  ///
  /// A duplicate cursor (the host returned the same cursor again) stops with an
  /// explicit notice instead of looping. A failed continuation shows the same
  /// classified error as a failed first search, never "no results".
  Future<void> _loadMore(SearchDomain domain) async {
    if (!_canUseSearch()) return;
    final search = widget.search;
    final state = _states[domain]!;
    final cursor = state.nextCursor;
    final query = state.query;
    if (search == null ||
        state.busy ||
        !state.hasMore ||
        cursor == null ||
        query == null) {
      return;
    }
    final generation = _generation;
    setState(() {
      state
        ..busy = true
        ..duplicateCursor = false;
    });
    final outcome = await _run(
      search,
      query,
      domain: domain,
      filters: state.filters,
      limit: widget.pageSize,
      paged: true,
      cursor: cursor,
    );
    if (!_canUseSearch() || generation != _generation) return;
    switch (outcome) {
      case SearchLoaded(
        :final hits,
        :final hasMore,
        :final nextCursor,
        :final domain,
      ):
        if (domain != state.domain) {
          _applyFailure(state, _Phase.malformed);
          break;
        }
        final seen = <String>{for (final hit in state.hits) hit.stableKey};
        final merged = <SearchHit>[...state.hits];
        for (final hit in hits) {
          if (seen.add(hit.stableKey)) merged.add(hit);
        }
        if (hasMore && nextCursor == null) {
          // A truncation without a cursor cannot be continued honestly.
          _applyFailure(state, _Phase.malformed);
          break;
        }
        if (hasMore && nextCursor == cursor) {
          state
            ..busy = false
            ..hits = List<SearchHit>.unmodifiable(merged)
            ..phase = merged.isEmpty ? _Phase.empty : _Phase.ready
            ..hasMore = true
            ..nextCursor = null
            ..duplicateCursor = true;
          break;
        }
        final truncated = hasMore && nextCursor != null;
        state
          ..busy = false
          ..hits = List<SearchHit>.unmodifiable(merged)
          ..phase = merged.isEmpty ? _Phase.empty : _Phase.ready
          ..hasMore = truncated
          ..nextCursor = truncated ? nextCursor : null
          ..duplicateCursor = false;
      case SearchUnauthenticated():
        _applyFailure(state, _Phase.denied);
      case SearchInvalidArgument():
        _applyFailure(state, _Phase.invalid);
      case SearchUnavailable():
        _applyFailure(state, _Phase.unavailable);
      case SearchMalformed():
        _applyFailure(state, _Phase.malformed);
      case SearchLegacyUnsupported():
        _applyFailure(state, _Phase.legacyUnsupported);
    }
    // A continuation completes outside the frame that started it.
    if (mounted) setState(() {});
  }

  Future<void> _activate(SearchHit hit) async {
    if (!_canUseSearch()) return;
    void notice(String message) {
      if (mounted) setState(() => _actionNotice = message);
    }

    Future<void> open(Future<void> Function() action, {String? failure}) async {
      try {
        await action();
        if (widget.closeOnOpen && mounted) {
          final navigator = Navigator.of(context);
          if (navigator.canPop()) navigator.pop();
        }
      } catch (_) {
        // Transport and runtime details never reach the UI.
        notice(failure ?? '打开失败：当前会话不可用或已锁定，请返回后重试。');
      }
    }

    setState(() => _actionNotice = null);
    switch (hit) {
      case ConversationHit(:final conversationId, :final title):
        final openConversation = widget.onOpenConversation;
        if (openConversation == null) {
          notice('当前页面未连接会话打开入口，无法打开「$title」（$conversationId）。');
          return;
        }
        await open(() => openConversation(conversationId));
      case MessageHit(:final conversationId, :final messageId):
        final openHit = widget.onOpenHit;
        if (openHit == null) {
          notice('当前页面未连接定位入口，无法定位消息 $messageId（会话 $conversationId）。');
          return;
        }
        await open(() => openHit(hit));
      case LinkHit(:final url):
        final openHit = widget.onOpenHit;
        if (openHit == null) {
          notice('当前页面未连接定位入口，无法定位来源消息；链接为 $url，可复制后在浏览器打开。');
          return;
        }
        await open(() => openHit(hit));
      case FileHit(:final conversationId, :final name):
        // R3/A3: a file hit can reliably reach its source conversation only
        // (the hit carries attachmentId + conversationId, not a refId or
        // messageId). Open that conversation; stay on Search with an honest
        // notice when it is no longer available.
        final openConversation = widget.onOpenConversation;
        if (openConversation == null) {
          notice('当前页面未连接会话打开入口，无法打开文件「$name」的来源会话（$conversationId）。');
          return;
        }
        await open(
          () => openConversation(conversationId),
          failure: '无法打开文件「$name」的来源会话（会话可能已不可见、已退出或当前离线）；未打开文件。',
        );
      case FavoriteHit(:final id, :final title):
        if (!hit.hasSourceMessage) {
          notice('该收藏「$title」没有可定位的原消息（收藏 $id），暂无法打开原会话。');
          return;
        }
        final openHit = widget.onOpenHit;
        if (openHit == null) {
          notice('当前页面未连接定位入口，无法打开收藏「$title」的原消息。');
          return;
        }
        await open(() => openHit(hit));
      case MomentHit(:final momentId, :final authorName):
        notice('当前版本暂无动态定位入口，未打开动态 $momentId（作者 $authorName）。');
    }
  }

  Future<void> _copyLink(String url) async {
    await Clipboard.setData(ClipboardData(text: url));
    if (!mounted) return;
    setState(() => _actionNotice = '链接已复制，可在浏览器中打开：$url');
    ScaffoldMessenger.maybeOf(context)
        ?.showSnackBar(const SnackBar(content: Text('链接已复制，可在浏览器中打开')));
  }

  bool get _anyBusy => _states.values.any((state) => state.busy);

  bool get _activeBusy =>
      _active == SearchDomain.all ? _anyBusy : _states[_active]!.busy;

  List<Widget> _domainTabs(BuildContext context) {
    final JyPalette palette = JyPalette.of(context);
    return <Widget>[
      Wrap(
        key: const Key('search-domain-tabs'),
        spacing: JySpace.sm,
        runSpacing: JySpace.sm,
        children: [
          for (final domain in [SearchDomain.all, ...SearchDomain.searchable])
            ChoiceChip(
              key: Key(
                'search-domain-${domain.wire.isEmpty ? 'all' : domain.wire}',
              ),
              label: Text(domain.label),
              selected: _active == domain,
              onSelected: (_) => _selectDomain(domain),
              showCheckmark: false,
              selectedColor: palette.signal.withValues(alpha: 0.14),
              side: BorderSide(
                color: _active == domain ? palette.signal : palette.hairline,
              ),
              labelStyle: Theme.of(context).textTheme.labelLarge?.copyWith(
                color: _active == domain ? palette.signal : palette.text2,
              ),
            ),
        ],
      ),
    ];
  }

  Widget _filterField(
    String key,
    String label,
    TextEditingController controller, {
    String? hint,
  }) => TextField(
    key: Key(key),
    controller: controller,
    decoration: InputDecoration(labelText: label, hintText: hint),
    onChanged: (_) => _filterEdited(),
  );

  Widget _kindDropdown({
    required List<(String, String)> options,
    required String value,
  }) => InputDecorator(
    decoration: const InputDecoration(labelText: '类型'),
    child: DropdownButtonHideUnderline(
      child: DropdownButton<String>(
        key: const Key('search-filter-kind'),
        isExpanded: true,
        value: value.isEmpty ? null : value,
        hint: const Text('全部类型'),
        items: [
          for (final (wire, label) in options)
            DropdownMenuItem<String>(value: wire, child: Text(label)),
        ],
        onChanged: (next) {
          _kind.text = next ?? '';
          _filterEdited();
        },
      ),
    ),
  );

  List<Widget> _filterMatrix() {
    final domain = _active;
    final fields = <Widget>[];
    switch (domain) {
      case SearchDomain.all:
        return const <Widget>[];
      case SearchDomain.message:
        fields.addAll([
          _filterField('search-filter-conversationId', '会话 ID', _conversation),
          _filterField('search-filter-senderId', '发送者账号 ID', _sender),
          _kindDropdown(
            options: [
              for (final kind in MessageKind.values)
                (kind.wire, _messageKindLabels[kind] ?? kind.wire),
            ],
            value: _kind.text,
          ),
          _filterField(
            'search-filter-from',
            '起始时间（UTC）',
            _from,
            hint: '2026-11-01T00:00:00Z',
          ),
          _filterField(
            'search-filter-to',
            '结束时间（UTC）',
            _to,
            hint: '2026-11-30T23:59:59Z',
          ),
        ]);
      case SearchDomain.conversation:
        fields.add(
          _kindDropdown(
            options: const [('group', '群聊'), ('direct', '私聊')],
            value: _kind.text,
          ),
        );
      case SearchDomain.file:
        fields.addAll([
          _filterField(
            'search-filter-conversationId',
            '来源会话 ID',
            _conversation,
          ),
          _filterField('search-filter-senderId', '上传者账号 ID', _sender),
          _kindDropdown(
            options: [for (final kind in _fileKinds) (kind, kind)],
            value: _kind.text,
          ),
          _filterField(
            'search-filter-from',
            '起始时间（UTC）',
            _from,
            hint: '2026-11-01T00:00:00Z',
          ),
          _filterField(
            'search-filter-to',
            '结束时间（UTC）',
            _to,
            hint: '2026-11-30T23:59:59Z',
          ),
        ]);
      case SearchDomain.link:
        fields.addAll([
          _filterField('search-filter-conversationId', '会话 ID', _conversation),
          _filterField('search-filter-senderId', '发送者账号 ID', _sender),
          _filterField(
            'search-filter-from',
            '起始时间（UTC）',
            _from,
            hint: '2026-11-01T00:00:00Z',
          ),
          _filterField(
            'search-filter-to',
            '结束时间（UTC）',
            _to,
            hint: '2026-11-30T23:59:59Z',
          ),
        ]);
      case SearchDomain.favorite:
        fields.addAll([
          _kindDropdown(
            options: [for (final kind in _favoriteKinds) (kind, kind)],
            value: _kind.text,
          ),
          _filterField('search-filter-tag', '标签', _tag),
          _filterField(
            'search-filter-from',
            '起始时间（UTC）',
            _from,
            hint: '2026-11-01T00:00:00Z',
          ),
          _filterField(
            'search-filter-to',
            '结束时间（UTC）',
            _to,
            hint: '2026-11-30T23:59:59Z',
          ),
        ]);
      case SearchDomain.moment:
        fields.addAll([
          _filterField('search-filter-authorId', '作者账号 ID', _author),
          _filterField(
            'search-filter-from',
            '起始时间（UTC）',
            _from,
            hint: '2026-11-01T00:00:00Z',
          ),
          _filterField(
            'search-filter-to',
            '结束时间（UTC）',
            _to,
            hint: '2026-11-30T23:59:59Z',
          ),
        ]);
    }
    return fields;
  }

  Widget _filterPanel(BuildContext context) {
    final palette = JyPalette.of(context);
    final text = Theme.of(context).textTheme;
    if (!_filtersOpen) return const SizedBox.shrink();
    return Container(
      key: const Key('search-filters'),
      margin: const EdgeInsetsDirectional.only(top: JySpace.md),
      padding: const EdgeInsets.all(JySpace.md),
      decoration: BoxDecoration(
        color: palette.raised,
        borderRadius: BorderRadius.circular(JyRadius.md),
        border: Border.all(color: palette.hairline),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Row(
            children: [
              Expanded(
                child: Text(
                  '${_active.label}域筛选：修改任一项会清除旧结果与游标',
                  style: text.bodySmall?.copyWith(color: palette.text2),
                ),
              ),
              TextButton(
                key: const Key('search-filters-reset'),
                onPressed: _resetFilters,
                child: const Text('清除筛选'),
              ),
            ],
          ),
          const SizedBox(height: JySpace.sm),
          for (final field in _filterMatrix()) ...[
            field,
            const SizedBox(height: JySpace.md),
          ],
          if (_filterError != null)
            Padding(
              padding: const EdgeInsetsDirectional.only(top: JySpace.xs),
              child: Text(
                _filterError!,
                key: const Key('search-filter-invalid'),
                style: text.bodySmall?.copyWith(color: palette.danger),
              ),
            ),
        ],
      ),
    );
  }

  List<Widget> _summary(BuildContext context) {
    final palette = JyPalette.of(context);
    final text = Theme.of(context).textTheme;
    final anyStarted = _states.values.any(
      (state) => state.phase != _Phase.idle,
    );
    if (!anyStarted) {
      return <Widget>[
        Text(
          '尚未搜索：输入关键词后点击“搜索”。打开本页不会自动发起请求。',
          key: const Key('search-idle'),
          style: text.bodyMedium?.copyWith(color: palette.text2),
        ),
      ];
    }
    return <Widget>[
      Text(
        '按域分组摘要：每个域各自查询首个小页，互不替代；某域出错不代表其他域无结果。'
        '进入某域可设置筛选并继续查找。',
        key: const Key('search-summary'),
        style: text.bodySmall?.copyWith(color: palette.text2),
      ),
      const SizedBox(height: JySpace.md),
      for (final domain in SearchDomain.searchable) ...[
        _summaryRow(context, _states[domain]!),
        const SizedBox(height: JySpace.sm),
      ],
    ];
  }

  Widget _summaryRow(BuildContext context, _DomainState state) {
    final palette = JyPalette.of(context);
    final text = Theme.of(context).textTheme;
    final String detail;
    final Color tone;
    switch (state.phase) {
      case _Phase.idle:
        detail = '未查询';
        tone = palette.text3;
      case _Phase.loading:
        detail = '检索中…';
        tone = palette.text2;
      case _Phase.ready:
        final more = state.hasMore ? '，已截断，可进入该域继续查找' : '';
        detail = '命中 ${state.hits.length} 条$more';
        tone = palette.text1;
      case _Phase.empty:
        detail = state.legacyRangeLimited
            ? '本次搜索范围有限，未返回命中（不代表不存在）'
            : '暂无命中（仅本次返回范围，不代表全部历史）';
        tone = palette.text2;
      case _Phase.denied:
        detail = '未登录或无权限，结果未知（未知≠无结果）';
        tone = palette.danger;
      case _Phase.invalid:
        detail = '搜索参数不合法';
        tone = palette.danger;
      case _Phase.unavailable:
        detail = '宿主暂不可用，结果未知（未知≠无结果）';
        tone = palette.danger;
      case _Phase.malformed:
        detail = '宿主响应不符合约定，结果已丢弃';
        tone = palette.danger;
      case _Phase.legacyUnsupported:
        detail = '旧宿主不支持该搜索域';
        tone = palette.danger;
    }
    return Container(
      key: Key('search-summary-${state.domain.wire}'),
      padding: const EdgeInsets.symmetric(
        horizontal: JySpace.md,
        vertical: JySpace.sm,
      ),
      decoration: BoxDecoration(
        color: palette.raised,
        borderRadius: BorderRadius.circular(JyRadius.md),
        border: Border.all(color: palette.hairline),
      ),
      child: LayoutBuilder(
        builder: (BuildContext context, BoxConstraints constraints) {
          final Widget summary = Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Text(
                state.domain.label,
                style: text.titleSmall?.copyWith(color: palette.text1),
              ),
              const SizedBox(height: 2),
              Text(detail, style: text.bodySmall?.copyWith(color: tone)),
            ],
          );
          final Widget open = TextButton(
            key: Key('search-summary-open-${state.domain.wire}'),
            onPressed: () => _selectDomain(state.domain),
            child: const Text('进入该域继续查找'),
          );
          // Large text on a phone must not crush the honest status line
          // against a full-width button: the pair stays on one row while it
          // fits and stacks otherwise, with both controls always reachable.
          return Wrap(
            spacing: JySpace.sm,
            runSpacing: JySpace.xs,
            alignment: WrapAlignment.spaceBetween,
            children: [
              ConstrainedBox(
                constraints: BoxConstraints(
                  maxWidth: constraints.hasBoundedWidth
                      ? constraints.maxWidth
                      : double.infinity,
                ),
                child: summary,
              ),
              open,
            ],
          );
        },
      ),
    );
  }

  Widget _statusPanel(_Phase phase) {
    return switch (phase) {
      _Phase.denied => const StatusPanel(
        key: Key('search-denied'),
        icon: Icons.lock_outline,
        title:
            '未登录或无权限：宿主拒绝了本次搜索。这不代表没有匹配，'
            '也不代表任何消息不存在。',
        tone: StatusTone.error,
      ),
      _Phase.invalid => const StatusPanel(
        key: Key('search-invalid'),
        icon: Icons.rule_rounded,
        title: '搜索关键词或参数不合法，请修改后重试；本次未发出有效搜索请求。',
        tone: StatusTone.error,
      ),
      _Phase.unavailable => const StatusPanel(
        key: Key('search-unavailable'),
        icon: Icons.cloud_off_outlined,
        title: '宿主暂不可用或请求失败，结果未知（未知≠无结果）。不会自动重试，请稍后手动重新搜索。',
        tone: StatusTone.error,
      ),
      _Phase.malformed => const StatusPanel(
        key: Key('search-malformed'),
        icon: Icons.error_outline,
        title: '宿主响应不符合约定格式，本次结果已整体丢弃，未显示任何命中。',
        tone: StatusTone.error,
      ),
      _Phase.legacyUnsupported => StatusPanel(
        key: const Key('search-legacy-unsupported'),
        icon: Icons.history_toggle_off,
        title: '旧宿主不支持该搜索域（${_active.label}）。这不代表没有结果；请升级宿主或改用消息搜索。',
        tone: StatusTone.error,
      ),
      _ => const SizedBox.shrink(),
    };
  }

  /// What sits under the query for one domain: idle, spinner, a status panel
  /// or the hits plus their truncation/duplicate controls.
  List<Widget> _domainResults(BuildContext context, _DomainState state) {
    final palette = JyPalette.of(context);
    final text = Theme.of(context).textTheme;
    final domain = state.domain;
    switch (state.phase) {
      case _Phase.idle:
        return <Widget>[
          Text(
            '尚未搜索：输入关键词后点击“搜索”。打开本页不会自动发起请求。',
            key: const Key('search-idle'),
            style: text.bodyMedium?.copyWith(color: palette.text2),
          ),
        ];
      case _Phase.loading:
        return const <Widget>[
          Padding(
            padding: EdgeInsets.symmetric(vertical: JySpace.x3),
            child: Center(child: JyBusyIndicator(label: '正在搜索')),
          ),
        ];
      case _Phase.denied:
      case _Phase.invalid:
      case _Phase.unavailable:
      case _Phase.malformed:
      case _Phase.legacyUnsupported:
        return <Widget>[_statusPanel(state.phase)];
      case _Phase.empty:
        return <Widget>[
          if (state.legacyRangeLimited)
            const Padding(
              padding: EdgeInsetsDirectional.only(bottom: JySpace.md),
              child: JyBanner(
                key: Key('search-range-limited'),
                message: '本次搜索范围有限：旧宿主只返回了有限结果，可能还有未覆盖的历史。',
                kind: JyBannerKind.info,
              ),
            ),
          if (state.duplicateCursor)
            const StatusPanel(
              key: Key('search-partial-empty'),
              icon: Icons.sync_problem,
              title:
                  '已查部分记录，暂未找到；宿主游标重复，无法继续。'
                  '这不是完整的无结果结论，请稍后重新搜索。',
            )
          else
            StatusPanel(
              key: const Key('search-empty'),
              icon: Icons.search_off,
              title:
                  '没有命中：“${state.query ?? ''}”。这只表示宿主本次没有返回命中，'
                  '不代表该词在全部历史中不存在（扫描有界，盲索引可能未覆盖）。',
            ),
          if (state.hasMore) ..._truncated(context, state),
          if (state.duplicateCursor) ..._duplicate(context),
        ];
      case _Phase.ready:
        return <Widget>[
          Column(
            key: const Key('search-results'),
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: <Widget>[
              if (state.legacyRangeLimited)
                const Padding(
                  padding: EdgeInsetsDirectional.only(bottom: JySpace.md),
                  child: JyBanner(
                    key: Key('search-range-limited'),
                    message: '本次搜索范围有限：旧宿主只返回了有限结果，可能还有未覆盖的历史。',
                    kind: JyBannerKind.info,
                  ),
                ),
              Text(
                '命中 ${state.hits.length} 条（宿主返回顺序，未排序、未评分；'
                '条数受上限约束，不代表全部匹配）',
                style: text.bodySmall?.copyWith(
                  color: palette.text2,
                  fontFeatures: JyTypography.tabularFigures,
                ),
              ),
              if (domain != SearchDomain.message)
                Padding(
                  padding: const EdgeInsetsDirectional.only(top: JySpace.xs),
                  child: Text(
                    '${domain.label}域 · 结果顺序由宿主决定',
                    style: text.bodySmall?.copyWith(color: palette.text3),
                  ),
                ),
              for (final (int index, SearchHit hit)
                  in state.hits.indexed) ...<Widget>[
                if (index > 0)
                  Padding(
                    padding: const EdgeInsetsDirectional.only(top: JySpace.sm),
                    child: Divider(
                      height: 1,
                      thickness: 1,
                      color: palette.hairline,
                    ),
                  ),
                Padding(
                  padding: const EdgeInsetsDirectional.only(top: JySpace.md),
                  child: _HitCard(
                    key: Key('search-hit-${hit.stableKey}'),
                    hit: hit,
                    onActivate: () => _activate(hit),
                    onCopyLink: hit is LinkHit
                        ? () => _copyLink(hit.url)
                        : null,
                  ),
                ),
              ],
              if (state.hasMore) ..._truncated(context, state),
              if (state.duplicateCursor) ..._duplicate(context),
            ],
          ),
        ];
    }
  }

  /// The honest truncation notice and the only continuation control.
  ///
  /// Shown whenever the host stopped early ([_DomainState.hasMore]), including
  /// when the current page returned no hits: in that case the result is
  /// partial, not a proof that nothing matches.
  List<Widget> _truncated(BuildContext context, _DomainState state) {
    final palette = JyPalette.of(context);
    final text = Theme.of(context).textTheme;
    return <Widget>[
      Padding(
        padding: const EdgeInsetsDirectional.only(top: JySpace.lg),
        child: Column(
          key: const Key('search-truncated'),
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: <Widget>[
            Row(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: <Widget>[
                Icon(Icons.info_outline, size: 16, color: palette.text3),
                const SizedBox(width: JySpace.sm),
                Expanded(
                  child: Text(
                    '宿主尚未检索完全部历史：当前仅显示部分结果，可能还有更多匹配。',
                    key: const Key('search-truncated-hint'),
                    style: text.bodyMedium?.copyWith(color: palette.text2),
                  ),
                ),
              ],
            ),
            const SizedBox(height: JySpace.md),
            OutlinedButton.icon(
              key: const Key('search-continue'),
              onPressed: state.busy || state.nextCursor == null
                  ? null
                  : () => _loadMore(state.domain),
              icon: const Icon(Icons.expand_more),
              label: Text(state.busy ? '搜索中…' : '继续搜索'),
            ),
          ],
        ),
      ),
    ];
  }

  List<Widget> _duplicate(BuildContext context) => const <Widget>[
    Padding(
      padding: EdgeInsetsDirectional.only(top: JySpace.md),
      child: JyBanner(
        key: Key('search-cursor-duplicate'),
        message:
            '宿主返回了与本次请求相同的游标，继续查找已停止以避免重复拉取。'
            '当前结果仍为部分结果，不代表没有更多匹配；请稍后重新搜索。',
        kind: JyBannerKind.error,
      ),
    ),
  ];

  @override
  Widget build(BuildContext context) {
    if (!_sessionCurrent) _invalidateSession();
    final EdgeInsets safe = MediaQuery.paddingOf(context);
    return Scaffold(
      appBar: AppBar(title: const Text('全局搜索')),
      body: LayoutBuilder(
        builder: (BuildContext context, BoxConstraints constraints) {
          final double side = _pageInset(constraints.maxWidth);
          return ListView(
            padding: EdgeInsets.fromLTRB(
              side + safe.left,
              JySpace.lg,
              side + safe.right,
              JySpace.x3 + safe.bottom,
            ),
            children: <Widget>[
              const _Note(
                '全局搜索由宿主执行：当前实现对可读会话做有界解密扫描，'
                '并优先使用加密盲索引候选。这里不是客户端全文索引，不排序、不评分，'
                '也不保证覆盖全部历史或返回全部匹配。',
                textKey: Key('search-mechanism-note'),
              ),
              const SizedBox(height: JySpace.lg),
              if (widget.search == null)
                const JyBanner(
                  key: Key('search-unbound'),
                  message: '请先登录并解锁后使用：全局搜索需要已认证且在线的宿主连接。',
                  kind: JyBannerKind.info,
                )
              else if (_sessionInvalidated)
                const JyBanner(
                  key: Key('search-invalidated'),
                  message: '登录或锁定状态已变化。旧搜索已清除，请返回后重新打开搜索。',
                  kind: JyBannerKind.error,
                )
              else ...<Widget>[
                ..._domainTabs(context),
                const SizedBox(height: JySpace.md),
                _QueryRow(
                  field: TextField(
                    key: const Key('search-query'),
                    controller: _query,
                    textInputAction: TextInputAction.search,
                    decoration: const InputDecoration(
                      labelText: '搜索关键词（1–200 字符，留空不搜索）',
                      prefixIcon: Icon(Icons.search),
                    ),
                    onChanged: (_) => _queryEdited(),
                    onSubmitted: (_) => _submit(),
                  ),
                  button: FilledButton(
                    key: const Key('search-submit'),
                    onPressed: _activeBusy ? null : _submit,
                    child: Text(_activeBusy ? '搜索中…' : '搜索'),
                  ),
                ),
                if (_active != SearchDomain.all) ...<Widget>[
                  Align(
                    alignment: AlignmentDirectional.centerStart,
                    child: TextButton.icon(
                      key: const Key('search-filters-toggle'),
                      onPressed: () =>
                          setState(() => _filtersOpen = !_filtersOpen),
                      icon: Icon(
                        _filtersOpen
                            ? Icons.filter_alt
                            : Icons.filter_alt_outlined,
                      ),
                      label: Text(
                        _filtersOpen ? '收起筛选' : '筛选（${_active.label}）',
                      ),
                    ),
                  ),
                  _filterPanel(context),
                ] else
                  Padding(
                    padding: const EdgeInsetsDirectional.only(top: JySpace.sm),
                    child: Text(
                      '「全部」按域查询首个小页；进入某域后可设置筛选并继续查找。',
                      style: Theme.of(context).textTheme.bodySmall
                          ?.copyWith(color: JyPalette.of(context).text3),
                    ),
                  ),
                if (_actionNotice != null)
                  Padding(
                    padding: const EdgeInsetsDirectional.only(top: JySpace.md),
                    child: JyBanner(
                      key: const Key('search-action-notice'),
                      message: _actionNotice!,
                      kind: JyBannerKind.info,
                    ),
                  ),
                const SizedBox(height: JySpace.lg),
                if (_active == SearchDomain.all)
                  ..._summary(context)
                else
                  ..._domainResults(context, _states[_active]!),
              ],
            ],
          );
        },
      ),
    );
  }
}

/// One hit as the host returned it, with honest per-domain fields and an
/// explicit activation. Long text folds behind a separate chevron; tapping the
/// row itself invokes [onActivate], which may show an unavailable notice.
class _HitCard extends StatefulWidget {
  const _HitCard({
    super.key,
    required this.hit,
    required this.onActivate,
    this.onCopyLink,
  });

  final SearchHit hit;
  final VoidCallback onActivate;
  final VoidCallback? onCopyLink;

  @override
  State<_HitCard> createState() => _HitCardState();
}

class _HitCardState extends State<_HitCard> {
  bool _expanded = false;

  static const int _foldedLines = 3;

  @override
  void didUpdateWidget(_HitCard oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (!identical(oldWidget.hit, widget.hit)) _expanded = false;
  }

  static String _modeLabel(SearchHitMode mode) => switch (mode) {
    SearchHitMode.blind => '盲索引候选',
    SearchHitMode.scan => '有界扫描',
    SearchHitMode.name => '名称/元数据匹配',
  };

  static String _messageSnippet(MessageHit hit) {
    final text = hit.text;
    if (text == null) return '无文本正文（该消息不含 text 字段）';
    final collapsed = text.replaceAll(RegExp(r'\s+'), ' ').trim();
    if (collapsed.isEmpty) return '无文本正文（正文为空）';
    return collapsed.length <= 160
        ? collapsed
        : '${collapsed.substring(0, 160)}…';
  }

  static String _fold(String value, [int max = 240]) {
    final collapsed = value.replaceAll(RegExp(r'\s+'), ' ').trim();
    if (collapsed.isEmpty) return '（空）';
    return collapsed.length <= max
        ? collapsed
        : '${collapsed.substring(0, max)}…';
  }

  static String _size(int bytes) {
    if (bytes < 1024) return '$bytes B';
    if (bytes < 1024 * 1024) return '${(bytes / 1024).toStringAsFixed(1)} KB';
    return '${(bytes / (1024 * 1024)).toStringAsFixed(1)} MB';
  }

  (String, List<String>, String?, String?) _content() {
    final hit = widget.hit;
    return switch (hit) {
      MessageHit() => (
        _messageSnippet(hit),
        [
          '会话：${hit.conversationId}',
          '发送者：${hit.senderId}',
          '类型：${hit.kind.wire}',
          '序号：${hit.seq}',
          '时间：${hit.sentAt.toIso8601String()}',
          '命中方式：${_modeLabel(hit.mode)}',
        ],
        null,
        '定位原消息',
      ),
      ConversationHit() => (
        hit.title,
        ['会话：${hit.conversationId}', '类型：${hit.kind.label}', '打开会话'],
        null,
        '打开会话',
      ),
      FileHit() => (
        hit.name.isEmpty ? '（附件无显示名）' : hit.name,
        [
          '来源会话：${hit.conversationId}',
          '附件：${hit.attachmentId}',
          '类型：${hit.kind}',
          'MIME：${hit.mime}',
          '大小：${_size(hit.size)}',
          '时间：${hit.createdAt.toIso8601String()}',
          '命中方式：${_modeLabel(hit.mode)}',
        ],
        hit.snippet.trim().isEmpty
            ? '仅按文件名/元数据命中（宿主未返回正文摘要）'
            : _fold(hit.snippet),
        '打开来源会话',
      ),
      LinkHit() => (
        hit.url,
        [
          '域名：${hit.domain}',
          '会话：${hit.conversationId}',
          '消息：${hit.messageId}',
          '序号：${hit.seq}',
          '发送者：${hit.senderId}',
          '时间：${hit.sentAt.toIso8601String()}',
          '命中方式：${_modeLabel(hit.mode)}',
        ],
        hit.snippet.trim().isEmpty ? null : _fold(hit.snippet),
        '定位来源消息',
      ),
      FavoriteHit() => (
        hit.title,
        [
          '收藏：${hit.id}',
          '类型：${hit.kind}',
          if (hit.tags != null && hit.tags!.isNotEmpty)
            '标签：${hit.tags!.join('、')}',
          if (hit.note != null && hit.note!.isNotEmpty) '备注：${hit.note}',
          if (hit.hasSourceMessage)
            '原消息：${hit.conversationId} / ${hit.messageId}'
          else
            '原消息：未关联或不可见',
          '时间：${hit.createdAt.toIso8601String()}',
          '命中方式：${_modeLabel(hit.mode)}',
        ],
        hit.content.trim().isEmpty ? null : _fold(hit.content),
        hit.hasSourceMessage ? '打开原会话' : '查看收藏',
      ),
      MomentHit() => (
        hit.text.trim().isEmpty ? '（动态无正文）' : _fold(hit.text),
        [
          '作者：${hit.authorName}（${hit.authorId}）',
          '动态：${hit.momentId}',
          if (hit.topics.isNotEmpty) '话题：${hit.topics.join('、')}',
          '时间：${hit.createdAt.toIso8601String()}',
          '命中方式：${_modeLabel(hit.mode)}',
        ],
        null,
        '查看动态',
      ),
    };
  }

  static bool _folds(
    BuildContext context,
    String snippet,
    TextStyle? style,
    double width,
  ) {
    final TextPainter painter = TextPainter(
      text: TextSpan(
        text: snippet,
        style: DefaultTextStyle.of(context).style.merge(style),
      ),
      maxLines: _foldedLines,
      textDirection: Directionality.of(context),
      textScaler: MediaQuery.textScalerOf(context),
    )..layout(maxWidth: width);
    final bool folds = painter.didExceedMaxLines;
    painter.dispose();
    return folds;
  }

  @override
  Widget build(BuildContext context) {
    final SearchHit hit = widget.hit;
    final JyPalette palette = JyPalette.of(context);
    final TextTheme text = Theme.of(context).textTheme;
    final bool reduced = JyMotion.reducedOf(context);
    final (String headline, List<String> meta, String? detail, String? action) =
        _content();
    final TextStyle? headlineStyle = text.bodyLarge?.copyWith(
      color: palette.text1,
      fontWeight: FontWeight.w600,
    );
    final TextStyle? detailStyle = text.bodyMedium?.copyWith(
      color: palette.text2,
    );
    final TextStyle? metaStyle = text.bodySmall?.copyWith(
      color: palette.text3,
      fontFeatures: JyTypography.tabularFigures,
    );
    final String foldTarget = detail ?? headline;
    final bool isHeadline = detail == null;
    return LayoutBuilder(
      builder: (BuildContext context, BoxConstraints constraints) {
        final bool folds = _folds(
          context,
          foldTarget,
          isHeadline ? headlineStyle : detailStyle,
          math.max(0.0, constraints.maxWidth),
        );
        final Widget content = Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: <Widget>[
            InkWell(
              onTap: widget.onActivate,
              borderRadius: BorderRadius.circular(JyRadius.sm),
              child: Padding(
                padding: const EdgeInsets.symmetric(vertical: JySpace.xs),
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: <Widget>[
                    if (detail == null)
                      AnimatedSize(
                        duration: reduced
                            ? Duration.zero
                            : JyDurations.standard,
                        curve: JyCurves.enter,
                        alignment: AlignmentDirectional.topStart,
                        child: Text(
                          headline,
                          style: headlineStyle,
                          maxLines: _expanded ? null : _foldedLines,
                          overflow: _expanded ? null : TextOverflow.ellipsis,
                        ),
                      )
                    else
                      Text(headline, style: headlineStyle),
                    if (detail != null) ...<Widget>[
                      const SizedBox(height: JySpace.xs),
                      AnimatedSize(
                        duration: reduced
                            ? Duration.zero
                            : JyDurations.standard,
                        curve: JyCurves.enter,
                        alignment: AlignmentDirectional.topStart,
                        child: Text(
                          detail,
                          style: detailStyle,
                          maxLines: _expanded ? null : _foldedLines,
                          overflow: _expanded ? null : TextOverflow.ellipsis,
                        ),
                      ),
                    ],
                    const SizedBox(height: JySpace.sm),
                    Wrap(
                      spacing: JySpace.lg,
                      runSpacing: JySpace.xs,
                      children: [
                        for (final item in meta) Text(item, style: metaStyle),
                      ],
                    ),
                  ],
                ),
              ),
            ),
            Row(
              children: [
                // Locating and copying share the leading edge and wrap instead
                // of overflowing; the fold chevron keeps the trailing edge.
                Expanded(
                  child: Wrap(
                    runSpacing: JySpace.xs,
                    children: [
                      if (action != null)
                        TextButton.icon(
                          key: Key('search-act-${hit.stableKey}'),
                          onPressed: widget.onActivate,
                          icon: const Icon(Icons.open_in_new, size: 16),
                          label: Text(action),
                        ),
                      if (widget.onCopyLink != null)
                        TextButton.icon(
                          key: Key('search-link-copy-${hit.stableKey}'),
                          onPressed: widget.onCopyLink,
                          icon: const Icon(Icons.copy_rounded, size: 16),
                          label: const Text('复制链接'),
                        ),
                    ],
                  ),
                ),
                if (folds)
                  TextButton.icon(
                    key: Key('search-hit-expand-${hit.stableKey}'),
                    onPressed: () => setState(() => _expanded = !_expanded),
                    icon: Icon(
                      _expanded ? Icons.expand_less : Icons.expand_more,
                      size: 16,
                    ),
                    label: Text(_expanded ? '收起' : '展开'),
                  ),
              ],
            ),
          ],
        );
        return content;
      },
    );
  }
}

/// Widest the content column gets; wider windows centre it.
const double _maxContentWidth = 720;

/// Page side padding: 16 on narrow layouts, 24 from 720 up, and on wide
/// windows enough to keep the content column [_maxContentWidth] wide.
double _pageInset(double width) {
  if (width < _maxContentWidth) {
    return JySpace.pageNarrow;
  }
  return math.max(JySpace.pageWide, (width - _maxContentWidth) / 2);
}

/// The query and its button: side by side from [_sideBySide] wide, the
/// button under the field below that.
class _QueryRow extends StatelessWidget {
  const _QueryRow({required this.field, required this.button});

  final Widget field;
  final Widget button;

  static const double _sideBySide = 520;

  @override
  Widget build(BuildContext context) {
    return LayoutBuilder(
      builder: (BuildContext context, BoxConstraints constraints) {
        if (constraints.maxWidth >= _sideBySide) {
          return Row(
            crossAxisAlignment: CrossAxisAlignment.end,
            children: <Widget>[
              Expanded(child: field),
              const SizedBox(width: JySpace.md),
              button,
            ],
          );
        }
        return Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: <Widget>[
            field,
            const SizedBox(height: JySpace.md),
            button,
          ],
        );
      },
    );
  }
}

/// What the page does and does not do: one open caption line, no box.
/// [textKey] goes on the Text itself, where the tests read it.
class _Note extends StatelessWidget {
  const _Note(this.message, {this.textKey});

  final String message;
  final Key? textKey;

  @override
  Widget build(BuildContext context) {
    final JyPalette palette = JyPalette.of(context);
    final TextTheme text = Theme.of(context).textTheme;
    return Row(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: <Widget>[
        Icon(Icons.info_outline, size: 16, color: palette.text3),
        const SizedBox(width: JySpace.sm),
        Expanded(
          child: Text(
            message,
            key: textKey,
            style: text.bodySmall?.copyWith(color: palette.text3),
          ),
        ),
      ],
    );
  }
}
