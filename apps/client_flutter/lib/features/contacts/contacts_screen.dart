import 'dart:async';

import 'package:jingyu_core/jingyu_core.dart';
import 'package:material_ui/material_ui.dart';

import '../../net/friends_api.dart';
import '../../net/host_connection.dart';
import '../../app/shell_view_model.dart' show DirectChatOpenException;
import '../../app/status_panel.dart';
import '../../ui/ui.dart';

/// Contacts surface.
///
/// When a [loadFriends] loader is injected it GETs the host friend list and
/// renders it, reporting loading/empty/denied/unknown honestly. Without a
/// loader the screen keeps the original honest empty state instead of
/// fabricating contacts. A read-only per-account lookup ([lookupState]) remains
/// available. Incoming pending invitations can be explicitly accepted/denied
/// only when [acceptFriend]/[denyFriend] are wired; every action is
/// user-triggered, refreshes the list afterwards and reports failures honestly.
/// Outgoing requests require a known account ID and a separate confirmation.
///
/// v3 layout (spec 5.2): one focal contact, an open list of the others, and the
/// matching action for the focal contact's real relation state. Account IDs and
/// troubleshooting live in the focal details, not in the default reading order.
class ContactsScreen extends StatefulWidget {
  const ContactsScreen({
    super.key,
    this.lookupState,
    this.loadFriends,
    this.acceptFriend,
    this.denyFriend,
    this.requestFriend,
    this.requestContext,
    this.requestChanges,
    this.navigationGeneration,
    this.openDirectChat,
  });

  final Future<FriendState> Function(String accountId)? lookupState;
  final Future<List<FriendContact>> Function()? loadFriends;
  final Future<void> Function(String accountId)? acceptFriend;
  final Future<void> Function(String accountId)? denyFriend;
  final Future<void> Function(String accountId)? requestFriend;

  /// Opens (or creates) the host's direct conversation with a friend and
  /// returns its conversation id, or null when the attempt went stale. Only
  /// wired for an authenticated, unlocked, online session; when absent the
  /// private-chat entries stay disabled and the page explains why.
  final Future<String?> Function(String accountId)? openDirectChat;

  /// Live signed-in identity and session/lock scope (null when unavailable).
  final ({String accountId, Object session})? Function()? requestContext;

  /// Notifies on either session or navigation changes.
  final Listenable? requestChanges;
  final int Function()? navigationGeneration;

  @override
  State<ContactsScreen> createState() => _ContactsScreenState();
}

class _ContactsScreenState extends State<ContactsScreen> {
  /// Content column cap on wide layouts; the page keeps one readable column.
  static const double _contentMaxWidth = 720;

  final _account = TextEditingController();
  final _requestAccount = TextEditingController();
  final _search = TextEditingController();
  final _scroll = ScrollController();
  bool _searchOpen = false;
  bool _requestActive = false;
  bool _requestSending = false;
  String? _requestIdError;
  ({String text, Object scope, bool ok})? _requestResult;
  String? _result;
  bool _busy = false;
  List<FriendContact>? _friends;
  bool _loadingFriends = false;
  String? _friendsMessage;

  /// Whether [_friendsMessage] reports a failed invitation action rather
  /// than a failed read. It only picks the panel title.
  bool _friendsActionFailed = false;
  String? _friendActionBusy;

  /// The contact whose direct chat is currently being opened. While set, every
  /// private-chat entry is disabled so one tap issues exactly one request.
  String? _directBusy;

  /// The honest failure of the last direct-chat open attempt; cleared by the
  /// next attempt. Null after a success (the shell navigates to the chat).
  String? _directMessage;

  /// The contact the user explicitly picked. Null means the page follows the
  /// default focus order: first incoming request, then the first friend.
  String? _selectedAccountId;

  /// Whether the focal contact's details (account ID, source) are open.
  bool _detailsOpen = false;

  @override
  void initState() {
    super.initState();
    _loadFriends();
  }

  @override
  void dispose() {
    _account.dispose();
    _requestAccount.dispose();
    _search.dispose();
    _scroll.dispose();
    super.dispose();
  }

  Future<void> _loadFriends() async {
    final load = widget.loadFriends;
    if (load == null) return;
    setState(() {
      _loadingFriends = true;
      _friendsMessage = null;
    });
    try {
      final contacts = await load();
      if (!mounted) return;
      setState(() {
        _friends = contacts;
        _friendsMessage = null;
        _loadingFriends = false;
      });
    } catch (error) {
      if (!mounted) return;
      final denied =
          error is HostRequestException &&
          (error.failure.code == FailureCode.forbidden ||
              error.failure.code == FailureCode.unauthenticated);
      setState(() {
        _friends = null;
        _friendsActionFailed = false;
        _friendsMessage = denied
            ? '未认证或无权限读取好友列表；不会自动重试'
            : '好友列表读取失败或结果未知；不会自动重试';
        _loadingFriends = false;
      });
    }
  }

  static String _label(FriendState state) => switch (state) {
    FriendState.none => '未添加',
    FriendState.outgoingPending => '已发出请求，待对方确认',
    FriendState.incomingPending => '对方请求添加你',
    FriendState.friends => '好友',
    FriendState.blocked => '已拉黑/被拉黑',
  };

  /// One honest sentence about what the real relation state means.
  static String _focusContext(FriendState state) => switch (state) {
    FriendState.none => '你们还不是好友。',
    FriendState.outgoingPending => '你已经发出好友请求，等对方确认；这不代表对方已经同意。',
    FriendState.incomingPending => '对方想添加你为好友；接受后你们会成为好友。',
    FriendState.friends => '你们已经是好友，可以在「聊天」里继续联系。',
    FriendState.blocked => '你们目前互相屏蔽，不会收到对方的消息。',
  };

  Future<void> _lookup() async {
    final lookup = widget.lookupState;
    final id = _account.text.trim();
    if (lookup == null || id.isEmpty || _busy) return;
    setState(() {
      _busy = true;
      _result = null;
    });
    try {
      final state = await lookup(id);
      if (!mounted) return;
      setState(() => _result = '关系状态：${_label(state)}');
    } catch (_) {
      // Never surface upstream/response material.
      if (!mounted) return;
      setState(() => _result = '查询失败，请稍后重试；不会自动重试');
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  Future<void> _respondFriend(
    FriendContact contact, {
    required bool accept,
  }) async {
    final action = accept ? widget.acceptFriend : widget.denyFriend;
    if (action == null || _friendActionBusy != null || _requestActive) return;
    setState(() => _friendActionBusy = contact.accountId);
    try {
      await action(contact.accountId);
      if (!mounted) return;
      setState(() {
        _friendActionBusy = null;
        _friendsMessage = null;
        // The decision is settled: hand the focus back to the list context.
        _selectedAccountId = null;
        _detailsOpen = false;
      });
      await _loadFriends();
    } catch (error) {
      if (!mounted) return;
      final denied =
          error is HostRequestException &&
          (error.failure.code == FailureCode.forbidden ||
              error.failure.code == FailureCode.unauthenticated);
      setState(() {
        _friendActionBusy = null;
        _friendsActionFailed = true;
        _friendsMessage = denied
            ? '未认证或无权限处理邀请；不会自动重试'
            : error is FormatException
            ? '好友操作响应无效；不会自动重试'
            : '好友操作失败或结果未知；不会自动重试';
      });
    }
  }

  /// Opens (or creates) the direct chat with [friend] through the shell's
  /// callback. Success navigates away via the shell's own selection logic, so
  /// this only reports the readable failure reasons the runtime produced.
  Future<void> _openDirect(FriendContact friend) async {
    final open = widget.openDirectChat;
    if (open == null || _directBusy != null) return;
    setState(() {
      _directBusy = friend.accountId;
      _directMessage = null;
    });
    String? message;
    try {
      await open(friend.accountId);
    } on DirectChatOpenException catch (error) {
      message = error.message;
    } on HostRequestException catch (error) {
      final denied =
          error.failure.code == FailureCode.forbidden ||
          error.failure.code == FailureCode.unauthenticated;
      message = denied
          ? '未认证或无权限与该好友私聊；不会自动重试'
          : '私聊打开结果未确认；请刷新会话后重试';
    } on FormatException {
      message = '私聊打开响应无效；请刷新会话后重试';
    } catch (_) {
      message = '私聊打开结果未确认；请刷新会话后重试';
    }
    if (!mounted) return;
    setState(() {
      _directBusy = null;
      _directMessage = message;
    });
  }

  /// The trailing private-chat entry for one friend row; non-friends never
  /// carry one because the host refuses a direct conversation with them.
  Widget? _directEntry(BuildContext context, FriendContact friend) {
    if (friend.state != FriendState.friends) return null;
    final busy =
        _directBusy != null || _requestActive || _friendActionBusy != null;
    return IconButton(
      key: Key('contact-open-direct-${friend.accountId}'),
      tooltip: '私聊',
      onPressed: widget.openDirectChat != null && !busy
          ? () => _openDirect(friend)
          : null,
      icon: const Icon(Icons.chat_bubble_outline_rounded),
    );
  }

  Future<void> _reviewRequest() async {
    final send = widget.requestFriend;
    final scope = widget.requestContext?.call();
    final navigationGeneration = widget.navigationGeneration;
    final source = ModalRoute.of(context);
    if (send == null ||
        scope == null ||
        source?.isCurrent != true ||
        _requestActive ||
        _friendActionBusy != null) {
      return;
    }
    final String target;
    try {
      target = AccountId.parse(_requestAccount.text).value;
    } on FormatException {
      setState(() => _requestIdError = '请输入有效账号 ID（1–64 位字母、数字、下划线或连字符）。');
      return;
    }
    if (target == scope.accountId) {
      setState(() => _requestIdError = '不能向当前账号发送好友请求。');
      return;
    }

    FocusScope.of(context).unfocus();
    setState(() {
      _requestActive = true;
      _requestResult = null;
    });
    final changes = widget.requestChanges;
    final navigator = Navigator.of(context, rootNavigator: true);
    var invalidated = false;
    var confirming = true;
    var confirmedInDialog = false;
    final openedAt = navigationGeneration?.call();
    final dialogAt = openedAt == null ? null : openedAt + 1;
    final returnedAt = openedAt == null ? null : openedAt + 2;
    late final JyDialogRoute<bool> dialog;

    bool sameSession() => mounted && widget.requestContext?.call() == scope;
    bool currentSource() =>
        sameSession() &&
        source!.isCurrent &&
        navigationGeneration?.call() == returnedAt;

    void invalidate() {
      if (invalidated) return;
      invalidated = true;
      if (confirming) {
        scheduleMicrotask(() {
          // Remove only this confirmation, not whatever route is above it.
          if (navigator.mounted && dialog.isActive) {
            navigator.removeRoute(dialog, false);
          }
        });
      }
    }

    void onChange() {
      if (!sameSession()) {
        invalidate();
        return;
      }
      final generation = navigationGeneration?.call();
      if (confirming) {
        // Only our confirm button's pop may advance the generation back to
        // the source. A push above this dialog can also increment it once.
        final returning =
            confirmedInDialog && generation == returnedAt && source!.isCurrent;
        if (generation != dialogAt && !returning) invalidate();
      } else if (!currentSource()) {
        invalidate();
      }
    }

    dialog = JyDialogRoute<bool>(
      context: context,
      themes: InheritedTheme.capture(from: context, to: navigator.context),
      barrierColor: DialogTheme.of(context).barrierColor,
      builder: (_) => AlertDialog(
        key: const Key('contacts-request-confirmation'),
        title: const Text('发送好友请求？'),
        scrollable: true,
        content: Text('从 ${scope.accountId} 向 $target 发送好友请求。对方同意后才会成为好友。'),
        actions: [
          TextButton(
            key: const Key('contacts-request-cancel'),
            onPressed: () {
              if (dialog.isCurrent && !invalidated) navigator.pop(false);
            },
            child: const Text('取消'),
          ),
          FilledButton(
            key: const Key('contacts-request-send'),
            onPressed: () {
              if (!dialog.isCurrent || invalidated || confirmedInDialog) return;
              if (!sameSession() ||
                  navigationGeneration?.call() != dialogAt ||
                  _requestAccount.text != target) {
                invalidate();
                return;
              }
              confirmedInDialog = true;
              navigator.pop(true);
            },
            child: const Text('确认发送'),
          ),
        ],
      ),
    );

    changes?.addListener(onChange);
    try {
      final confirmed = await navigator.push(dialog);
      confirming = false;
      if (confirmed != true ||
          !confirmedInDialog ||
          invalidated ||
          !currentSource() ||
          _requestAccount.text != target) {
        return;
      }
      setState(() => _requestSending = true);
      var message = '宿主已确认收到发给 $target 的请求；不代表对方已同意。';
      var ok = true;
      try {
        await send(target);
      } on HostRequestException catch (error) {
        ok = false;
        message = switch (error.failure.code) {
          FailureCode.unauthenticated ||
          FailureCode.forbidden => '未认证或无权限发送好友请求；不会自动重试。',
          FailureCode.invalidArgument ||
          FailureCode.notFound ||
          FailureCode.conflict => '宿主未受理此好友请求；请核对账号 ID 或关系状态。不会自动重试。',
          _ => '好友请求结果未确认；不会自动重试。',
        };
      } catch (_) {
        ok = false;
        message = '好友请求结果未确认；不会自动重试。';
      }
      if (!invalidated && currentSource()) {
        setState(() => _requestResult = (text: message, scope: scope, ok: ok));
      }
    } finally {
      changes?.removeListener(onChange);
      if (mounted) {
        setState(() {
          _requestSending = false;
          _requestActive = false;
        });
      }
    }
  }

  double get _pagePad => MediaQuery.sizeOf(context).width < 720
      ? JySpace.pageNarrow
      : JySpace.pageWide;

  /// The focal contact: the explicit pick while it still exists, else the first
  /// incoming request that still needs a decision. A friend-only list stays a
  /// plain list until the user picks someone; after an accept/deny the focus
  /// returns to the list context instead of jumping to another friend.
  FriendContact? _focusedContact(List<FriendContact> friends) {
    final selected = _selectedAccountId;
    if (selected != null) {
      for (final friend in friends) {
        if (friend.accountId == selected) return friend;
      }
    }
    for (final friend in friends) {
      if (friend.state == FriendState.incomingPending) return friend;
    }
    return null;
  }

  void _select(FriendContact friend) {
    final searching = _searchOpen;
    if (!searching && _selectedAccountId == friend.accountId) return;
    setState(() {
      _selectedAccountId = friend.accountId;
      _detailsOpen = false;
      // Picking a search result returns to the normal page so the focal
      // contact it just selected is visible.
      if (_searchOpen) {
        _searchOpen = false;
        _search.clear();
      }
    });
    // The focal card lives at the top: bring the one finite hand-over into
    // view instead of leaving it above the scroll position.
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!mounted || !_scroll.hasClients) return;
      final reduced = JyMotion.reducedOf(context);
      final duration = reduced ? Duration.zero : JyDurations.standard;
      unawaited(
        _scroll.animateTo(0, duration: duration, curve: JyCurves.enter),
      );
    });
  }

  @override
  Widget build(BuildContext context) {
    final palette = JyPalette.of(context);
    final query = _searchOpen ? _search.text.trim() : '';
    final friends = _friends;
    final hasList =
        widget.loadFriends != null &&
        !_loadingFriends &&
        _friendsMessage == null &&
        friends != null &&
        friends.isNotEmpty;
    final showFocal = hasList && query.isEmpty;
    final focused = showFocal ? _focusedContact(friends) : null;
    return Scaffold(
      body: SafeArea(
        child: SingleChildScrollView(
          key: const Key('contacts-page'),
          controller: _scroll,
          padding: EdgeInsetsDirectional.fromSTEB(
            _pagePad,
            JySpace.lg,
            _pagePad,
            JySpace.x5,
          ),
          child: Center(
            child: ConstrainedBox(
              constraints: const BoxConstraints(maxWidth: _contentMaxWidth),
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.stretch,
                mainAxisSize: MainAxisSize.min,
                children: [
                  // Telegram-like order: the search entry sits above the list,
                  // and the focal contact only takes over while a decision
                  // (an incoming request) or an explicit pick exists.
                  if (hasList) ...[
                    _searchArea(context, palette),
                    const SizedBox(height: JySpace.sm),
                  ],
                  if (focused != null) ...[
                    JyEntrance(
                      index: 0,
                      child: _focalCard(context, palette, focused),
                    ),
                    const SizedBox(height: JySpace.lg),
                  ],
                  if (hasList && widget.openDirectChat == null) ...[
                    _directUnavailableNote(context),
                    const SizedBox(height: JySpace.sm),
                  ],
                  if (_directMessage != null) ...[
                    _resultStrip(
                      context,
                      _directMessage!,
                      false,
                      key: const Key('contact-direct-result'),
                    ),
                    const SizedBox(height: JySpace.md),
                  ],
                  _friendsSection(context),
                  if (widget.requestFriend != null)
                    if (widget.requestContext?.call() case final scope?) ...[
                      _requestForm(context, scope),
                    ],
                  if (widget.lookupState != null) _lookupForm(context),
                  const SizedBox(height: JySpace.xxl),
                  _liveNote(context, palette),
                ],
              ),
            ),
          ),
        ),
      ),
    );
  }

  /// Quiet note in the page's own style: why the private-chat entries are
  /// disabled when the shell did not wire them (offline or unauthenticated).
  Widget _directUnavailableNote(BuildContext context) {
    final palette = JyPalette.of(context);
    return Row(
      key: const ValueKey('contacts-direct-unavailable'),
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Padding(
          padding: const EdgeInsets.only(top: 1),
          child: ExcludeSemantics(
            child: Icon(Icons.link_off_rounded, size: 16, color: palette.text3),
          ),
        ),
        const SizedBox(width: JySpace.sm),
        Expanded(
          child: Text(
            '私聊需要已认证且在线的宿主连接；当前无法发起。',
            style: Theme.of(context).textTheme.bodySmall?.copyWith(
              color: palette.text2,
            ),
          ),
        ),
      ],
    );
  }

  // ---- focal contact -------------------------------------------------------

  /// The page's only focal subject: the selected contact's avatar, name, real
  /// relation and the matching next action. Only the avatar/name block changes
  /// when the selection changes; the transition is one finite 220ms swap and
  /// becomes instant with reduced motion.
  Widget _focalCard(
    BuildContext context,
    JyPalette palette,
    FriendContact friend,
  ) {
    final Widget card = _FocalContact(
      key: ValueKey<String>('contacts-focal-${friend.accountId}'),
      friend: friend,
      title: _contactTitle(friend),
      stateLabel: _label(friend.state),
      contextLine: _focusContext(friend.state),
      detailsOpen: _detailsOpen,
      busy: _friendActionBusy != null || _requestActive,
      canAccept: widget.acceptFriend != null,
      canDeny: widget.denyFriend != null,
      canDirectChat: widget.openDirectChat != null,
      directBusy:
          _directBusy != null || _requestActive || _friendActionBusy != null,
      onOpenDirectChat: () => _openDirect(friend),
      onAccept: () => _respondFriend(friend, accept: true),
      onDeny: () => _respondFriend(friend, accept: false),
      onToggleDetails: () => setState(() => _detailsOpen = !_detailsOpen),
    );
    final reduced = JyMotion.reducedOf(context);
    return AnimatedSwitcher(
      duration: reduced ? Duration.zero : JyDurations.standard,
      reverseDuration: reduced
          ? Duration.zero
          : JyDurations.exit(JyDurations.standard),
      switchInCurve: JyCurves.enter,
      switchOutCurve: JyCurves.exitReverse,
      transitionBuilder: (child, animation) => FadeTransition(
        opacity: animation,
        child: ScaleTransition(
          scale: Tween<double>(begin: 0.985, end: 1).animate(animation),
          child: child,
        ),
      ),
      child: card,
    );
  }

  // ---- list ----------------------------------------------------------------

  Widget _sectionHeader(
    BuildContext context,
    JyPalette palette,
    String title, {
    Key? key,
  }) {
    final text = Theme.of(context).textTheme;
    return Semantics(
      container: true,
      header: true,
      child: Padding(
        key: key,
        padding: const EdgeInsetsDirectional.fromSTEB(
          0,
          JySpace.lg,
          0,
          JySpace.xs,
        ),
        child: Text(
          title,
          style: text.titleSmall?.copyWith(color: palette.text2),
        ),
      ),
    );
  }

  Widget _hairline(JyPalette palette) =>
      Divider(height: 1, thickness: 1, color: palette.hairline);

  Widget _searchArea(BuildContext context, JyPalette palette) {
    final text = Theme.of(context).textTheme;
    if (!_searchOpen) {
      return Align(
        alignment: AlignmentDirectional.centerStart,
        child: JyPressable(
          borderRadius: BorderRadius.circular(JyRadius.md),
          child: TextButton.icon(
            key: const Key('contacts-search-open'),
            onPressed: () => setState(() => _searchOpen = true),
            icon: const Icon(Icons.search_rounded),
            label: const Text('搜索联系人'),
          ),
        ),
      );
    }
    return Row(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Expanded(
          child: TextField(
            key: const Key('contacts-search'),
            controller: _search,
            decoration: InputDecoration(
              labelText: '搜索联系人',
              prefixIcon: const Icon(Icons.search_rounded),
              suffixIcon: _search.text.isEmpty
                  ? null
                  : IconButton(
                      tooltip: '清除搜索',
                      onPressed: () => setState(_search.clear),
                      icon: const Icon(Icons.close_rounded),
                    ),
            ),
            onChanged: (_) => setState(() {}),
          ),
        ),
        const SizedBox(width: JySpace.sm),
        Padding(
          padding: const EdgeInsets.only(top: JySpace.xs),
          child: JyPressable(
            borderRadius: BorderRadius.circular(JyRadius.md),
            child: TextButton(
              onPressed: () => setState(() {
                _searchOpen = false;
                _search.clear();
              }),
              child: Text('取消', style: text.labelLarge),
            ),
          ),
        ),
      ],
    );
  }

  Widget _contactRow(
    BuildContext context,
    JyPalette palette,
    FriendContact friend,
  ) {
    final text = Theme.of(context).textTheme;
    return ListTile(
      key: Key('contacts-friend-${friend.accountId}'),
      minTileHeight: JySpace.rowMinHeight,
      contentPadding: EdgeInsets.zero,
      leading: JyAvatar(label: _contactTitle(friend)),
      title: Text(
        _contactTitle(friend),
        style: text.titleMedium?.copyWith(color: palette.text1),
      ),
      subtitle: Text(
        '${friend.accountId} · ${_label(friend.state)}',
        style: text.bodySmall?.copyWith(color: palette.text2),
      ),
      trailing: _directEntry(context, friend),
      onTap: () => _select(friend),
    );
  }

  /// An incoming request row keeps its explicit accept/deny pair, even when it
  /// is not the focal contact, so processing many requests never needs a detour.
  Widget _requestRow(
    BuildContext context,
    JyPalette palette,
    FriendContact friend,
  ) {
    final text = Theme.of(context).textTheme;
    final busy = _requestActive || _friendActionBusy != null;
    final requestActions = OverflowBar(
      alignment: MainAxisAlignment.end,
      spacing: JySpace.sm,
      overflowSpacing: JySpace.sm,
      children: [
        JyPressable(
          borderRadius: BorderRadius.circular(JyRadius.md),
          child: TextButton(
            key: Key('friend-deny-${friend.accountId}'),
            onPressed: !busy && widget.denyFriend != null
                ? () => _respondFriend(friend, accept: false)
                : null,
            child: const Text('拒绝'),
          ),
        ),
        JyPressable(
          borderRadius: BorderRadius.circular(JyRadius.md),
          child: TextButton(
            key: Key('friend-accept-${friend.accountId}'),
            style: TextButton.styleFrom(
              backgroundColor: palette.signalSoft,
              foregroundColor: palette.onSignalSoft,
            ),
            onPressed: !busy && widget.acceptFriend != null
                ? () => _respondFriend(friend, accept: true)
                : null,
            child: const Text('接受'),
          ),
        ),
      ],
    );
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      mainAxisSize: MainAxisSize.min,
      children: [
        ListTile(
          key: Key('contacts-friend-${friend.accountId}'),
          minTileHeight: JySpace.rowMinHeight,
          contentPadding: EdgeInsets.zero,
          leading: JyAvatar(label: _contactTitle(friend)),
          title: Text(
            _contactTitle(friend),
            style: text.titleMedium?.copyWith(color: palette.text1),
          ),
          subtitle: Text(
            '${friend.accountId} · ${_label(friend.state)}',
            style: text.bodySmall?.copyWith(color: palette.text2),
          ),
          onTap: () => _select(friend),
        ),
        Padding(
          padding: const EdgeInsets.only(bottom: JySpace.xs),
          child: Padding(
            padding: const EdgeInsetsDirectional.only(start: 60),
            child: requestActions,
          ),
        ),
      ],
    );
  }

  Widget _friendsList(BuildContext context) {
    final palette = JyPalette.of(context);
    final friends = _friends!;
    final query = _searchOpen ? _search.text.trim().toLowerCase() : '';
    final focused = query.isEmpty ? _focusedContact(friends) : null;
    final focusId = focused?.accountId;

    bool matches(FriendContact friend) {
      if (query.isEmpty) return true;
      return _contactTitle(friend).toLowerCase().contains(query) ||
          friend.accountId.toLowerCase().contains(query);
    }

    final pending = [
      for (final friend in friends)
        if (friend.state == FriendState.incomingPending &&
            friend.accountId != focusId)
          friend,
    ];
    final mine = [
      for (final friend in friends)
        if (friend.state == FriendState.friends && friend.accountId != focusId)
          friend,
    ];
    final others = [
      for (final friend in friends)
        if (friend.state != FriendState.friends &&
            friend.state != FriendState.incomingPending &&
            friend.accountId != focusId)
          friend,
    ];
    final matched = [
      for (final friend in friends)
        if (matches(friend)) friend,
    ];

    final sections = <Widget>[];
    void addGroup(
      String title,
      List<FriendContact> rows,
      Widget Function(FriendContact) build,
    ) {
      if (rows.isEmpty) return;
      sections.add(_sectionHeader(context, palette, title));
      for (var index = 0; index < rows.length; index++) {
        if (index > 0) sections.add(_hairline(palette));
        sections.add(JyEntrance(index: index + 1, child: build(rows[index])));
      }
    }

    if (query.isNotEmpty) {
      if (matched.isEmpty) {
        sections.add(
          Padding(
            padding: const EdgeInsets.symmetric(vertical: JySpace.xl),
            child: Text(
              '没有匹配的联系人。',
              key: const Key('contacts-search-empty'),
              style: Theme.of(context).textTheme.bodyMedium
                  ?.copyWith(color: palette.text2),
            ),
          ),
        );
      } else {
        sections.add(_sectionHeader(context, palette, '搜索结果'));
        for (var index = 0; index < matched.length; index++) {
          if (index > 0) sections.add(_hairline(palette));
          final friend = matched[index];
          sections.add(
            JyEntrance(
              index: index + 1,
              child: friend.state == FriendState.incomingPending
                  ? _requestRow(context, palette, friend)
                  : _contactRow(context, palette, friend),
            ),
          );
        }
      }
    } else {
      addGroup(
        '好友申请',
        pending,
        (friend) => _requestRow(context, palette, friend),
      );
      addGroup('我的好友', mine, (friend) => _contactRow(context, palette, friend));
      addGroup(
        '其他关系',
        others,
        (friend) => _contactRow(context, palette, friend),
      );
      if (sections.isEmpty) {
        sections.add(_sectionHeader(context, palette, '联系人'));
      }
    }

    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      mainAxisSize: MainAxisSize.min,
      children: [for (final section in sections) section],
    );
  }

  Widget _friendsSection(BuildContext context) {
    final Widget body;
    if (widget.loadFriends == null) {
      body = const StatusPanel(
        key: ValueKey('contacts-offline'),
        tone: StatusTone.offline,
        icon: Icons.link_off_rounded,
        title: '当前未连接宿主，无法读取联系人。',
      );
    } else if (_loadingFriends) {
      body = const Padding(
        key: ValueKey('contacts-loading'),
        padding: EdgeInsets.symmetric(vertical: JySpace.xl),
        child: JyBusyIndicator(label: '正在读取联系人'),
      );
    } else if (_friendsMessage != null) {
      body = StatusPanel(
        key: const ValueKey('contacts-error'),
        tone: StatusTone.error,
        icon: _friendsActionFailed
            ? Icons.person_off_outlined
            : Icons.error_outline_rounded,
        title: _friendsActionFailed ? '没能处理好友申请' : '没能读取联系人',
        detail: _friendsMessage,
        action: TextButton(
          key: const Key('contacts-retry'),
          onPressed: _friendActionBusy == null ? _loadFriends : null,
          child: const Text('重新读取'),
        ),
      );
    } else if (_friends == null) {
      body = const SizedBox.shrink(key: ValueKey('contacts-idle'));
    } else if (_friends!.isEmpty) {
      body = const StatusPanel(
        key: ValueKey('contacts-empty'),
        icon: Icons.group_outlined,
        title: '暂无联系人或待处理的好友邀请。',
      );
    } else {
      body = KeyedSubtree(
        key: const ValueKey('contacts-list'),
        child: _friendsList(context),
      );
    }
    return JySwitcher(child: body);
  }

  // ---- tools ---------------------------------------------------------------

  Widget _section(
    BuildContext context, {
    required String title,
    String? description,
    required List<Widget> children,
  }) {
    final palette = JyPalette.of(context);
    final text = Theme.of(context).textTheme;
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      mainAxisSize: MainAxisSize.min,
      children: [
        const SizedBox(height: JySpace.xxl),
        _hairline(palette),
        const SizedBox(height: JySpace.lg),
        Semantics(
          container: true,
          header: true,
          child: Text(
            title,
            style: text.titleLarge?.copyWith(color: palette.text1),
          ),
        ),
        if (description != null) ...[
          const SizedBox(height: JySpace.xs),
          Text(
            description,
            style: text.bodySmall?.copyWith(color: palette.text2),
          ),
        ],
        const SizedBox(height: JySpace.md),
        ...children,
      ],
    );
  }

  Widget _liveNote(BuildContext context, JyPalette palette) {
    return Row(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Padding(
          padding: const EdgeInsets.only(top: 1),
          child: ExcludeSemantics(
            child: Icon(
              Icons.info_outline_rounded,
              size: 16,
              color: palette.text3,
            ),
          ),
        ),
        const SizedBox(width: JySpace.sm),
        Expanded(
          child: Text(
            widget.requestFriend == null
                ? '数据来自宿主实时读取；仅显式点击「接受/拒绝」处理好友邀请，其余只读。'
                : '数据来自宿主实时读取；可接受或拒绝来信，也可核对账号 ID 后确认发送好友请求。',
            key: const Key('contacts-live-note'),
            style: Theme.of(context).textTheme.bodySmall
                ?.copyWith(color: palette.text3),
          ),
        ),
      ],
    );
  }

  Widget _resultStrip(
    BuildContext context,
    String text,
    bool ok, {
    Key? key = const Key('contacts-request-result'),
  }) {
    final palette = JyPalette.of(context);
    return Semantics(
      liveRegion: true,
      child: Container(
        decoration: ShapeDecoration(
          color: ok ? palette.signalSoft : palette.dangerSoft,
          shape: JyShapes.rounded(JyRadius.md),
        ),
        padding: const EdgeInsets.symmetric(
          horizontal: JySpace.md,
          vertical: JySpace.sm,
        ),
        child: Row(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Icon(
              ok
                  ? Icons.check_circle_outline_rounded
                  : Icons.error_outline_rounded,
              size: 18,
              color: ok ? palette.onSignalSoft : palette.onDangerSoft,
            ),
            const SizedBox(width: JySpace.sm),
            Expanded(
              child: Text(
                text,
                key: key,
                style: Theme.of(context).textTheme.bodySmall?.copyWith(
                  color: ok ? palette.onSignalSoft : palette.onDangerSoft,
                ),
              ),
            ),
          ],
        ),
      ),
    );
  }

  Widget _requestForm(BuildContext context, Object scope) {
    final result = _requestResult;
    final shown = result != null && result.scope == scope ? result : null;
    return _section(
      context,
      title: '发起好友请求',
      description: '输入对方提供的账号 ID。请求需对方同意，不会自动开启聊天。',
      children: [
        TextField(
          key: const Key('contacts-request-account'),
          controller: _requestAccount,
          enabled: !_requestActive,
          autocorrect: false,
          enableSuggestions: false,
          decoration: InputDecoration(
            labelText: '对方的账号 ID',
            errorText: _requestIdError,
          ),
          onChanged: (_) => setState(() {
            _requestIdError = null;
            _requestResult = null;
          }),
        ),
        const SizedBox(height: JySpace.md),
        Align(
          alignment: AlignmentDirectional.centerEnd,
          child: JyPressable(
            borderRadius: BorderRadius.circular(JyRadius.md),
            child: FilledButton(
              key: const Key('contacts-request-review'),
              onPressed: _requestActive || _friendActionBusy != null
                  ? null
                  : _reviewRequest,
              child: Text(_requestSending ? '正在发送…' : '核对好友请求'),
            ),
          ),
        ),
        JySwitcher(
          child: shown == null
              ? const SizedBox.shrink(key: ValueKey('request-result-none'))
              : Padding(
                  key: const ValueKey('request-result-shown'),
                  padding: const EdgeInsets.only(top: JySpace.md),
                  child: _resultStrip(context, shown.text, shown.ok),
                ),
        ),
      ],
    );
  }

  Widget _lookupForm(BuildContext context) {
    final palette = JyPalette.of(context);
    return _section(
      context,
      title: '查询关系',
      description: '按对方提供的账号 ID 查看当前关系；只读，不修改好友关系。',
      children: [
        TextField(
          key: const Key('contacts-account-id'),
          controller: _account,
          decoration: const InputDecoration(labelText: '按账号 ID 查询关系'),
        ),
        const SizedBox(height: JySpace.md),
        Align(
          alignment: AlignmentDirectional.centerEnd,
          child: JyPressable(
            borderRadius: BorderRadius.circular(JyRadius.md),
            child: FilledButton(
              key: const Key('contacts-query'),
              onPressed: _busy ? null : _lookup,
              child: const Text('查询关系'),
            ),
          ),
        ),
        if (_result != null) ...[
          const SizedBox(height: JySpace.sm),
          Semantics(
            liveRegion: true,
            child: Text(
              _result!,
              style: Theme.of(context).textTheme.bodySmall
                  ?.copyWith(color: palette.text2),
            ),
          ),
        ],
      ],
    );
  }

  // Account names may contain controls per the host contract. Only the
  // rendered label changes; the DTO and account ID are kept intact.
  static final _displayControls = RegExp(r'[\x00-\x1f\x7f-\x9f]');

  static String _contactTitle(FriendContact friend) {
    final display = friend.displayName.replaceAll(_displayControls, ' ');
    return display.trim().isEmpty ? friend.accountId : display;
  }
}

/// The focal contact block: the page's only strong subject. [ListTile] keeps the
/// row semantics and the `contacts-friend-<id>` key that existing tests use.
class _FocalContact extends StatelessWidget {
  const _FocalContact({
    super.key,
    required this.friend,
    required this.title,
    required this.stateLabel,
    required this.contextLine,
    required this.detailsOpen,
    required this.busy,
    required this.canAccept,
    required this.canDeny,
    required this.canDirectChat,
    required this.directBusy,
    required this.onOpenDirectChat,
    required this.onAccept,
    required this.onDeny,
    required this.onToggleDetails,
  });

  final FriendContact friend;
  final String title;
  final String stateLabel;
  final String contextLine;
  final bool detailsOpen;
  final bool busy;
  final bool canAccept;
  final bool canDeny;

  /// Whether the shell wired the private-chat callback (online, authenticated,
  /// unlocked). When false the primary action is visible but disabled.
  final bool canDirectChat;

  /// True while a direct-chat open (or another contact action) is in flight.
  final bool directBusy;
  final VoidCallback onOpenDirectChat;
  final VoidCallback onAccept;
  final VoidCallback onDeny;
  final VoidCallback onToggleDetails;

  bool get _pending => friend.state == FriendState.incomingPending;

  @override
  Widget build(BuildContext context) {
    final palette = JyPalette.of(context);
    final text = Theme.of(context).textTheme;
    final info = Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      mainAxisSize: MainAxisSize.min,
      children: [
        ListTile(
          key: Key('contacts-friend-${friend.accountId}'),
          minTileHeight: 64,
          contentPadding: EdgeInsets.zero,
          leading: JyAvatar(label: title, size: 48),
          title: Text(
            title,
            style: text.titleLarge?.copyWith(color: palette.text1),
          ),
          subtitle: Text(
            stateLabel,
            style: text.bodySmall?.copyWith(color: palette.text2),
          ),
        ),
        Text(
          contextLine,
          key: const Key('contacts-focal-context'),
          style: text.bodySmall?.copyWith(color: palette.text2),
        ),
        JyExpand(
          expanded: detailsOpen,
          child: Padding(
            padding: const EdgeInsets.only(top: JySpace.md),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.stretch,
              mainAxisSize: MainAxisSize.min,
              children: [
                _detailLine(context, '账号 ID', friend.accountId, tabular: true),
                _detailLine(context, '关系状态', stateLabel),
                _detailLine(context, '本页数据', '打开本页时从宿主实时读取，不缓存联系人。'),
              ],
            ),
          ),
        ),
      ],
    );

    final Widget detailsButton = JyPressable(
      borderRadius: BorderRadius.circular(JyRadius.md),
      child: TextButton.icon(
        key: const Key('contacts-focus-details'),
        onPressed: onToggleDetails,
        icon: Icon(
          detailsOpen ? Icons.expand_less_rounded : Icons.expand_more_rounded,
        ),
        label: Text(
          friend.state == FriendState.outgoingPending ? '查看邀请' : '查看详情',
        ),
      ),
    );

    final Widget actions;
    if (_pending) {
      actions = OverflowBar(
        alignment: MainAxisAlignment.end,
        spacing: JySpace.sm,
        overflowSpacing: JySpace.sm,
        children: [
          JyPressable(
            borderRadius: BorderRadius.circular(JyRadius.md),
            child: TextButton(
              key: Key('friend-deny-${friend.accountId}'),
              onPressed: !busy && canDeny ? onDeny : null,
              child: const Text('拒绝'),
            ),
          ),
          JyPressable(
            borderRadius: BorderRadius.circular(JyRadius.md),
            child: TextButton(
              key: Key('friend-accept-${friend.accountId}'),
              style: TextButton.styleFrom(
                backgroundColor: palette.signalSoft,
                foregroundColor: palette.onSignalSoft,
              ),
              onPressed: !busy && canAccept ? onAccept : null,
              child: const Text('接受'),
            ),
          ),
        ],
      );
    } else if (friend.state == FriendState.friends) {
      // The matching next action for a friend: open the direct chat, then
      // the details. The button stays visible but disabled while the page
      // cannot honestly open one (offline or unwired callback).
      actions = OverflowBar(
        alignment: MainAxisAlignment.start,
        spacing: JySpace.sm,
        overflowSpacing: JySpace.sm,
        children: [
          JyPressable(
            borderRadius: BorderRadius.circular(JyRadius.md),
            child: TextButton.icon(
              key: const Key('contact-open-direct'),
              style: canDirectChat && !directBusy
                  ? TextButton.styleFrom(
                      backgroundColor: palette.signalSoft,
                      foregroundColor: palette.onSignalSoft,
                    )
                  : null,
              onPressed: canDirectChat && !directBusy
                  ? onOpenDirectChat
                  : null,
              icon: const Icon(Icons.chat_bubble_outline_rounded),
              label: const Text('私聊'),
            ),
          ),
          detailsButton,
        ],
      );
    } else {
      actions = Align(
        alignment: AlignmentDirectional.centerStart,
        child: detailsButton,
      );
    }

    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      mainAxisSize: MainAxisSize.min,
      children: [
        info,
        const SizedBox(height: JySpace.sm),
        actions,
      ],
    );
  }

  Widget _detailLine(
    BuildContext context,
    String label,
    String value, {
    bool tabular = false,
  }) {
    final palette = JyPalette.of(context);
    final text = Theme.of(context).textTheme;
    return Padding(
      padding: const EdgeInsets.only(bottom: JySpace.xs),
      child: Text.rich(
        TextSpan(
          children: [
            TextSpan(
              text: '$label：',
              style: text.bodySmall?.copyWith(color: palette.text3),
            ),
            TextSpan(
              text: value,
              style: text.bodySmall?.copyWith(
                color: palette.text2,
                fontFeatures: tabular ? JyTypography.tabularFigures : null,
              ),
            ),
          ],
        ),
        style: text.bodySmall?.copyWith(color: palette.text2),
      ),
    );
  }
}
