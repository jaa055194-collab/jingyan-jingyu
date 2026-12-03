import 'dart:async';

import 'package:jingyu_core/jingyu_core.dart';
import 'package:material_ui/material_ui.dart';

import '../../app/status_panel.dart';
import '../../net/host_connection.dart';
import '../../net/notification_api.dart';
import '../../ui/ui.dart';

/// The host-confirmed outcome for one inbox row. Only a completed host write
/// ever produces one; an unknown result never fabricates a label.
class _RowOutcome {
  const _RowOutcome.accepted() : label = '已接受', failure = null;
  const _RowOutcome.denied() : label = '已拒绝', failure = null;
  const _RowOutcome.failed(this.failure) : label = null;

  final String? label;
  final String? failure;
}

/// Inbox surface backed by the host notifications route when a loader is
/// injected. Without a loader (no host connection) it keeps the honest gap
/// state instead of fabricating invitations.
///
/// Pending friend-request rows can be explicitly accepted or denied **only**
/// when the matching [acceptFriend]/[denyFriend] callback and a live
/// [actionContext] are wired. Every action first asks for an explicit
/// confirmation, then performs exactly one host write through the injected
/// callback (the existing `FriendsApi` transport, never a second one). Only the
/// acted-on row is updated, and only from a host-confirmed result: a success
/// shows 已接受/已拒绝, a failure shows an honest per-row failure with no
/// automatic retry. If the session/lock/account epoch changes while the
/// confirmation is open or the write is in flight, both the pending
/// confirmation and the late result are discarded — the screen never claims a
/// stale success. All other notification kinds stay read-only.
///
/// v3 layout (spec 5.4): the first invitation that still needs a decision is the
/// only focal proposal (who, why, impact, the two actions); the rest stay in an
/// open grouped list; settled rows move to history instead of taking the focus.
class InboxScreen extends StatefulWidget {
  const InboxScreen({
    super.key,
    this.loadNotifications,
    this.acceptFriend,
    this.denyFriend,
    this.actionContext,
    this.actionChanges,
  });

  final Future<List<NotificationItem>> Function()? loadNotifications;

  /// Injected host write for an explicit accept. Reuse `FriendsApi`.
  final Future<void> Function(String accountId)? acceptFriend;

  /// Injected host write for an explicit deny. Reuse `FriendsApi`.
  final Future<void> Function(String accountId)? denyFriend;

  /// Runtime-issued epoch for the authenticated, unlocked account. A null value
  /// means no action may be offered at all; a changed value means any pending
  /// confirmation or in-flight result is stale.
  final Object? Function()? actionContext;

  /// Notifies when the epoch may have changed (lock, logout, account switch).
  final Listenable? actionChanges;

  @override
  State<InboxScreen> createState() => _InboxScreenState();
}

class _InboxScreenState extends State<InboxScreen> {
  /// Content column cap on wide layouts; the list stays one readable column.
  static const double _contentMaxWidth = 760;

  List<NotificationItem>? _items;
  bool _loading = false;
  String? _message;
  final _outcomes = <String, _RowOutcome>{};
  String? _busyRefId;
  bool get _refreshBlocked => _loading || _busyRefId != null;

  /// The one proposal that still needs a decision: the first pending friend
  /// request that may actually be acted on. Everything else is list/history.
  NotificationItem? get _decision {
    final items = _items;
    if (items == null) return null;
    for (final item in items) {
      if (_actionable(item)) return item;
    }
    return null;
  }

  @override
  void initState() {
    super.initState();
    _load();
  }

  Future<void> _load() async {
    final load = widget.loadNotifications;
    if (!mounted || load == null || _refreshBlocked) return;
    setState(() {
      _loading = true;
      _message = null;
      _outcomes.clear();
    });
    try {
      final items = await load();
      if (!mounted) return;
      setState(() {
        _items = items;
        _loading = false;
      });
    } catch (error) {
      if (!mounted) return;
      final denied =
          error is HostRequestException &&
          (error.failure.code == FailureCode.forbidden ||
              error.failure.code == FailureCode.unauthenticated);
      setState(() {
        _items = null;
        _loading = false;
        _message = denied ? '未认证或无权限读取通知；不会自动重试' : '通知读取失败或结果未知；不会自动重试';
      });
    }
  }

  /// Only a pending friend request with a valid account id, a wired callback
  /// and a live session epoch may be acted on. Anything else stays read-only.
  bool _actionable(NotificationItem item) {
    if (item.kind != 'friendRequest' || item.status != 'pending') return false;
    if (_outcomes.containsKey(item.refId)) return false;
    if (widget.acceptFriend == null && widget.denyFriend == null) return false;
    if (widget.actionContext?.call() == null) return false;
    try {
      AccountId.parse(item.refId);
    } on FormatException {
      return false;
    }
    return true;
  }

  static String _failureCopy(Object error) {
    if (error is HostRequestException &&
        (error.failure.code == FailureCode.forbidden ||
            error.failure.code == FailureCode.unauthenticated)) {
      return '未认证或无权限处理邀请；不会自动重试';
    }
    if (error is FormatException) return '邀请处理响应无效；不会自动重试';
    return '邀请处理失败或结果未知；不会自动重试';
  }

  /// Ask for an explicit confirmation. Returns true only for a deliberate
  /// confirmation made against the same session epoch; a lock, logout or
  /// account change while the dialog is open closes it without a write.
  Future<bool> _confirm(
    NotificationItem item,
    Object token, {
    required bool accept,
  }) async {
    final changes = widget.actionChanges;
    final navigator = Navigator.of(context, rootNavigator: true);
    var invalidated = false;
    late final JyDialogRoute<bool> route;

    void finish(bool confirmed) {
      if (route.isCurrent && !invalidated) navigator.pop(confirmed);
    }

    route = JyDialogRoute<bool>(
      context: context,
      themes: InheritedTheme.capture(from: context, to: navigator.context),
      barrierColor:
          DialogTheme.of(context).barrierColor ??
          Theme.of(context).dialogTheme.barrierColor ??
          Colors.black54,
      builder: (_) => AlertDialog(
        key: const Key('inbox-confirm-dialog'),
        title: Text(accept ? '接受好友邀请？' : '拒绝好友邀请？'),
        content: Text(
          accept
              ? '将接受来自 ${item.refId} 的好友邀请。这会修改好友关系，需要宿主确认。'
              : '将拒绝来自 ${item.refId} 的好友邀请。这会修改好友关系，需要宿主确认。',
        ),
        actions: [
          TextButton(
            key: const Key('inbox-confirm-cancel'),
            onPressed: () => finish(false),
            child: const Text('取消'),
          ),
          FilledButton(
            key: const Key('inbox-confirm-ok'),
            onPressed: () => finish(true),
            child: Text(accept ? '确认接受' : '确认拒绝'),
          ),
        ],
      ),
    );

    void onChanged() {
      if (invalidated || (mounted && widget.actionContext?.call() == token)) {
        return;
      }
      invalidated = true;
      // A different route may be on top, or this notification may arrive
      // during a Navigator operation. Remove only this confirmation once.
      scheduleMicrotask(() {
        if (navigator.mounted && route.isActive) {
          navigator.removeRoute(route, false);
        }
      });
    }

    changes?.addListener(onChanged);
    try {
      final confirmed = await navigator.push(route);
      return !invalidated && confirmed == true && mounted;
    } finally {
      changes?.removeListener(onChanged);
    }
  }

  Future<void> _respond(NotificationItem item, {required bool accept}) async {
    final action = accept ? widget.acceptFriend : widget.denyFriend;
    final token = widget.actionContext?.call();
    if (action == null || token == null || _refreshBlocked) return;
    if (!_actionable(item)) return;

    if (!await _confirm(item, token, accept: accept)) return;
    if (!mounted || widget.actionContext?.call() != token) return;
    if (_refreshBlocked || !_actionable(item)) return;
    if (_items?.contains(item) != true) return;

    setState(() => _busyRefId = item.refId);
    var outcome = accept
        ? const _RowOutcome.accepted()
        : const _RowOutcome.denied();
    try {
      await action(item.refId);
    } catch (error) {
      outcome = _RowOutcome.failed(_failureCopy(error));
    }
    if (!mounted) return;
    final current = widget.actionContext?.call() == token;
    setState(() {
      _busyRefId = null;
      if (current) _outcomes[item.refId] = outcome;
    });
  }

  double get _pagePad => MediaQuery.sizeOf(context).width < 720
      ? JySpace.pageNarrow
      : JySpace.pageWide;

  @override
  Widget build(BuildContext context) {
    final palette = JyPalette.of(context);
    if (widget.loadNotifications == null) {
      return Center(
        child: SingleChildScrollView(
          padding: EdgeInsets.all(_pagePad),
          child: StatusPanel(
            tone: StatusTone.offline,
            icon: Icons.link_off_rounded,
            title: '当前未连接宿主，无法读取收件箱。',
            titleKey: const Key('inbox-gap'),
            detail: '连接后可查看待处理的好友邀请。',
            detailKey: const Key('inbox-after-wiring'),
          ),
        ),
      );
    }
    return Center(
      child: ConstrainedBox(
        constraints: const BoxConstraints(maxWidth: _contentMaxWidth),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            Padding(
              padding: EdgeInsetsDirectional.fromSTEB(
                _pagePad,
                JySpace.sm,
                _pagePad,
                0,
              ),
              child: Align(
                alignment: AlignmentDirectional.centerEnd,
                child: JyPressable(
                  borderRadius: BorderRadius.circular(JyRadius.md),
                  child: TextButton.icon(
                    key: const Key('inbox-refresh'),
                    onPressed: _refreshBlocked ? null : _load,
                    icon: Icon(
                      Icons.refresh_rounded,
                      color: _refreshBlocked ? palette.text3 : null,
                    ),
                    label: Text(_message == null ? '刷新收件箱' : '重试读取'),
                  ),
                ),
              ),
            ),
            Expanded(child: _connectedBody()),
          ],
        ),
      ),
    );
  }

  Widget _connectedBody() {
    final Widget child;
    if (_loading) {
      child = Semantics(
        key: const ValueKey('inbox-loading'),
        liveRegion: true,
        child: Center(
          child: Padding(
            padding: EdgeInsets.all(_pagePad),
            child: const JyBusyIndicator(label: '正在读取收件箱…'),
          ),
        ),
      );
    } else if (_message != null) {
      child = Padding(
        key: const ValueKey('inbox-error'),
        padding: EdgeInsets.all(_pagePad),
        child: Center(
          child: SingleChildScrollView(
            child: StatusPanel(
              tone: StatusTone.error,
              icon: Icons.cloud_off_rounded,
              title: '没能读取收件箱',
              detail: _message,
              detailKey: const Key('inbox-message'),
            ),
          ),
        ),
      );
    } else {
      child = KeyedSubtree(key: const ValueKey('inbox-list'), child: _list());
    }
    return JySwitcher(child: child);
  }

  Map<String, List<NotificationItem>> _grouped(List<NotificationItem> items) {
    final groups = <String, List<NotificationItem>>{};
    for (final item in items) {
      groups.putIfAbsent(item.kind, () => <NotificationItem>[]).add(item);
    }
    return groups;
  }

  String _kindLabel(String kind) => switch (kind) {
    'friendRequest' => '好友邀请',
    _ => '其他通知',
  };

  Widget _sectionTitle(String label, {Key? key}) {
    final palette = JyPalette.of(context);
    return Semantics(
      container: true,
      header: true,
      child: Padding(
        key: key,
        padding: EdgeInsetsDirectional.fromSTEB(
          _pagePad,
          JySpace.xl,
          _pagePad,
          JySpace.xs,
        ),
        child: Text(
          label,
          style: Theme.of(context).textTheme.titleSmall
              ?.copyWith(color: palette.text2),
        ),
      ),
    );
  }

  Widget _hairline(JyPalette palette) =>
      Divider(height: 1, thickness: 1, color: palette.hairline);

  Widget _list() {
    final items = _items ?? const <NotificationItem>[];
    final palette = JyPalette.of(context);
    final children = <Widget>[];
    final decision = _decision;
    final settled = [
      for (final item in items)
        if (_outcomes.containsKey(item.refId)) item,
    ];
    final rest = [
      for (final item in items)
        if (!identical(item, decision) && !_outcomes.containsKey(item.refId))
          item,
    ];
    if (items.isEmpty) {
      children.add(
        const StatusPanel(
          icon: Icons.mark_email_read_outlined,
          title: '暂无新通知。',
          titleKey: Key('inbox-empty'),
        ),
      );
    } else {
      if (decision != null) {
        children.add(
          Padding(
            padding: EdgeInsets.symmetric(horizontal: _pagePad),
            child: _focusCard(decision),
          ),
        );
      }
      if (rest.isNotEmpty) {
        children.add(_sectionTitle(decision == null ? '待处理' : '其余待处理'));
        var first = true;
        _grouped(rest).forEach((kind, group) {
          if (group.length > 1) {
            children.add(
              _sectionTitle('${_kindLabel(kind)} · ${group.length} 条'),
            );
            first = true;
          }
          for (final item in group) {
            if (!first) children.add(_hairline(palette));
            first = false;
            children.add(_restRow(item));
          }
        });
      }
      if (settled.isNotEmpty) {
        children.add(_sectionTitle('已处理'));
        if (decision == null && rest.isEmpty) {
          children.add(
            Padding(
              padding: EdgeInsetsDirectional.fromSTEB(
                _pagePad,
                JySpace.xs,
                _pagePad,
                JySpace.sm,
              ),
              child: Semantics(
                liveRegion: true,
                child: Text(
                  '都处理完了。',
                  key: const Key('inbox-all-done'),
                  style: Theme.of(context).textTheme.bodyMedium
                      ?.copyWith(color: palette.text2),
                ),
              ),
            ),
          );
        }
        for (var index = 0; index < settled.length; index++) {
          if (index > 0) children.add(_hairline(palette));
          children.add(_settledRow(settled[index]));
        }
      }
    }
    children.add(
      Padding(
        padding: EdgeInsetsDirectional.fromSTEB(
          _pagePad,
          JySpace.xl,
          _pagePad,
          JySpace.xl,
        ),
        child: Row(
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
                '仅「待确认」的好友邀请可在此处理：接受/拒绝需要再次确认，结果以宿主返回为准；'
                '其他通知只读。',
                key: const Key('inbox-footer'),
                style: Theme.of(context).textTheme.bodySmall
                    ?.copyWith(color: palette.text3),
              ),
            ),
          ],
        ),
      ),
    );
    return ListView(
      padding: const EdgeInsets.only(top: JySpace.sm, bottom: JySpace.xs),
      children: children,
    );
  }

  Widget _statusChip(
    String label, {
    required Color background,
    required Color foreground,
    IconData? icon,
  }) {
    return Container(
      decoration: ShapeDecoration(color: background, shape: JyShapes.pill),
      padding: const EdgeInsets.symmetric(
        horizontal: JySpace.md,
        vertical: JySpace.xs,
      ),
      child: Row(
        mainAxisSize: MainAxisSize.min,
        children: [
          if (icon != null) ...[
            Icon(icon, size: 16, color: foreground),
            const SizedBox(width: JySpace.xs),
          ],
          Text(
            label,
            style: Theme.of(context).textTheme.labelMedium
                ?.copyWith(color: foreground),
          ),
        ],
      ),
    );
  }

  /// The only focal proposal: who sent it, why it arrived, what accepting
  /// changes and the two explicit actions. It is open (no card) and appears
  /// only while a real decision is still possible.
  Widget _focusCard(NotificationItem item) {
    final palette = JyPalette.of(context);
    final text = Theme.of(context).textTheme;
    final busy = _busyRefId != null;
    final actions = <Widget>[
      if (widget.denyFriend != null)
        JyPressable(
          borderRadius: BorderRadius.circular(JyRadius.md),
          child: TextButton(
            key: Key('inbox-deny-${item.refId}'),
            onPressed: busy ? null : () => _respond(item, accept: false),
            child: const Text('拒绝'),
          ),
        ),
      if (widget.acceptFriend != null)
        JyPressable(
          borderRadius: BorderRadius.circular(JyRadius.md),
          child: TextButton(
            key: Key('inbox-accept-${item.refId}'),
            style: TextButton.styleFrom(
              backgroundColor: palette.signalSoft,
              foregroundColor: palette.onSignalSoft,
            ),
            onPressed: busy ? null : () => _respond(item, accept: true),
            child: const Text('接受'),
          ),
        ),
    ];
    return Column(
      key: Key('notification-${item.refId}'),
      crossAxisAlignment: CrossAxisAlignment.stretch,
      mainAxisSize: MainAxisSize.min,
      children: [
        Row(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            _NotificationAvatar(
              label: item.refId,
              isRequest: item.kind == 'friendRequest',
            ),
            const SizedBox(width: JySpace.md),
            Expanded(
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                mainAxisSize: MainAxisSize.min,
                children: [
                  Text(
                    item.title,
                    style: text.titleMedium?.copyWith(color: palette.text1),
                  ),
                  const SizedBox(height: 2),
                  Text(
                    '来自 ${item.refId}',
                    style: text.bodySmall?.copyWith(color: palette.text2),
                  ),
                ],
              ),
            ),
          ],
        ),
        const SizedBox(height: JySpace.sm),
        Wrap(
          spacing: JySpace.sm,
          runSpacing: JySpace.xs,
          crossAxisAlignment: WrapCrossAlignment.center,
          children: [
            _statusChip(
              '待你决定',
              background: palette.signalSoft,
              foreground: palette.onSignalSoft,
              icon: Icons.pending_actions_rounded,
            ),
            Text(
              '时间：${_timeLabel(item.createdAt)}',
              style: text.bodySmall?.copyWith(
                color: palette.text3,
                fontFeatures: JyTypography.tabularFigures,
              ),
            ),
          ],
        ),
        const SizedBox(height: JySpace.sm),
        Text(
          '对方请求添加你为好友。',
          key: const Key('inbox-focus-why'),
          style: text.bodyMedium?.copyWith(color: palette.text1),
        ),
        Text(
          '接受后你们会成为好友；这会修改好友关系，需要宿主确认。',
          key: const Key('inbox-focus-impact'),
          style: text.bodySmall?.copyWith(color: palette.text2),
        ),
        const SizedBox(height: JySpace.sm),
        OverflowBar(
          alignment: MainAxisAlignment.end,
          spacing: JySpace.sm,
          overflowSpacing: JySpace.sm,
          children: actions,
        ),
      ],
    );
  }

  /// One row of the remaining list. Actionable rows keep their two explicit
  /// buttons; read-only rows say their host status in words.
  Widget _restRow(NotificationItem item) {
    final palette = JyPalette.of(context);
    final text = Theme.of(context).textTheme;
    final actionable = _actionable(item);
    final busy = _busyRefId != null;
    final actions = <Widget>[];
    if (actionable) {
      if (widget.denyFriend != null) {
        actions.add(
          JyPressable(
            borderRadius: BorderRadius.circular(JyRadius.md),
            child: TextButton(
              key: Key('inbox-deny-${item.refId}'),
              onPressed: busy ? null : () => _respond(item, accept: false),
              child: const Text('拒绝'),
            ),
          ),
        );
      }
      if (widget.acceptFriend != null) {
        actions.add(
          JyPressable(
            borderRadius: BorderRadius.circular(JyRadius.md),
            child: TextButton(
              key: Key('inbox-accept-${item.refId}'),
              style: TextButton.styleFrom(
                backgroundColor: palette.signalSoft,
                foregroundColor: palette.onSignalSoft,
              ),
              onPressed: busy ? null : () => _respond(item, accept: true),
              child: const Text('接受'),
            ),
          ),
        );
      }
    }
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      mainAxisSize: MainAxisSize.min,
      children: [
        Padding(
          padding: EdgeInsets.symmetric(horizontal: _pagePad),
          child: ListTile(
            key: Key('notification-${item.refId}'),
            contentPadding: EdgeInsets.zero,
            minTileHeight: JySpace.rowMinHeight,
            leading: _NotificationAvatar(
              label: item.refId,
              isRequest: item.kind == 'friendRequest',
            ),
            title: Text(
              item.title,
              style: text.titleMedium?.copyWith(color: palette.text1),
            ),
            subtitle: Text(
              '来自 ${item.refId} · ${_timeLabel(item.createdAt)}',
              style: text.bodySmall?.copyWith(
                color: palette.text3,
                fontFeatures: JyTypography.tabularFigures,
              ),
            ),
            trailing: actionable
                ? null
                : _statusChip(
                    item.status,
                    background: palette.raised,
                    foreground: palette.text2,
                  ),
          ),
        ),
        if (actions.isNotEmpty)
          Padding(
            padding: EdgeInsetsDirectional.fromSTEB(
              _pagePad + 56,
              JySpace.xs,
              _pagePad,
              JySpace.sm,
            ),
            child: OverflowBar(
              alignment: MainAxisAlignment.end,
              spacing: JySpace.sm,
              overflowSpacing: JySpace.sm,
              children: actions,
            ),
          ),
      ],
    );
  }

  /// A row that already received a host-confirmed outcome. It never offers the
  /// action again and never claims a success the host did not confirm.
  Widget _settledRow(NotificationItem item) {
    final palette = JyPalette.of(context);
    final text = Theme.of(context).textTheme;
    final outcome = _outcomes[item.refId]!;
    final label = outcome.label;
    final Widget result = label == null
        ? _statusChip(
            item.status,
            background: palette.raised,
            foreground: palette.text2,
          )
        : label == '已接受'
        ? _statusChip(
            label,
            background: palette.success.withValues(alpha: 0.16),
            foreground: palette.success,
            icon: Icons.check_rounded,
          )
        : _statusChip(
            label,
            background: palette.raised,
            foreground: palette.text2,
            icon: Icons.close_rounded,
          );
    return Padding(
      padding: EdgeInsets.symmetric(horizontal: _pagePad),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        mainAxisSize: MainAxisSize.min,
        children: [
          ListTile(
            key: Key('notification-${item.refId}'),
            contentPadding: EdgeInsets.zero,
            minTileHeight: JySpace.rowMinHeight,
            leading: _NotificationAvatar(
              label: item.refId,
              isRequest: item.kind == 'friendRequest',
              muted: true,
            ),
            title: Text(
              item.title,
              style: text.titleMedium?.copyWith(color: palette.text2),
            ),
            subtitle: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              mainAxisSize: MainAxisSize.min,
              children: [
                Text(
                  '来自 ${item.refId} · ${_timeLabel(item.createdAt)}',
                  style: text.bodySmall?.copyWith(
                    color: palette.text3,
                    fontFeatures: JyTypography.tabularFigures,
                  ),
                ),
                if (outcome.failure != null)
                  Semantics(
                    liveRegion: true,
                    child: Text(
                      outcome.failure!,
                      key: Key('inbox-action-failure-${item.refId}'),
                      style: text.bodySmall?.copyWith(color: palette.danger),
                    ),
                  ),
              ],
            ),
          ),
          Padding(
            padding: const EdgeInsets.only(bottom: JySpace.sm),
            child: Align(
              alignment: AlignmentDirectional.centerEnd,
              child: result,
            ),
          ),
        ],
      ),
    );
  }
}

/// One honest ISO timestamp as the short local label the rows show; an
/// unparseable value stays exactly as the host sent it.
String _timeLabel(String raw) {
  final at = DateTime.tryParse(raw);
  if (at == null) return raw;
  final local = at.toLocal();
  String two(int value) => value.toString().padLeft(2, '0');
  return '${local.year}-${two(local.month)}-${two(local.day)} '
      '${two(local.hour)}:${two(local.minute)}';
}

/// A plain circular avatar for one notification row, like a chat list row:
/// the account's initial for a friend request, a bell for a read-only notice.
/// It is decorative; the row text says who and what.
class _NotificationAvatar extends StatelessWidget {
  const _NotificationAvatar({
    required this.label,
    required this.isRequest,
    this.muted = false,
  });

  final String label;
  final bool isRequest;
  final bool muted;

  @override
  Widget build(BuildContext context) {
    final palette = JyPalette.of(context);
    final String name = label.trim();
    final Color background = muted ? palette.raised : palette.signalSoft;
    final Color ink = muted ? palette.text2 : palette.onSignalSoft;
    final Widget face = isRequest && name.isNotEmpty
        ? Text(
            name.characters.first.toUpperCase(),
            textScaler: TextScaler.noScaling,
            style: TextStyle(
              color: ink,
              fontSize: 16,
              fontWeight: FontWeight.w600,
              height: 1,
            ),
          )
        : Icon(
            isRequest
                ? Icons.person_add_alt_rounded
                : Icons.notifications_none_rounded,
            size: 20,
            color: ink,
          );
    return ExcludeSemantics(
      child: SizedBox.square(
        dimension: 40,
        child: DecoratedBox(
          decoration: ShapeDecoration(
            color: background,
            shape: const CircleBorder(),
          ),
          child: Center(child: face),
        ),
      ),
    );
  }
}
