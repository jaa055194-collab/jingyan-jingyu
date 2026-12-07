/// Standalone AC-12 per-(AI, friend) generated-image authorization sheet.
///
/// This is not a global `to_friends` switch. Every row represents exactly one
/// AI/friend pair and only the AI→friend canonical one-to-one private chat.
library;

import 'package:material_ui/material_ui.dart';

import '../../app/status_panel.dart';
import '../../net/friends_api.dart';
import '../../net/image_generation_api.dart';
import '../../ui/ui.dart';

const _scopeExplanation = '允许这个 AI 向这位好友一对一私聊发送生成图';

/// Opens the explicit grant-management sheet and starts both reads after open.
///
/// [isCurrent] is rechecked before every request and before applying every
/// asynchronous result. A stale response is discarded, never displayed, and
/// never replayed. The caller owns navigation/session invalidation; this sheet
/// owns its local busy, error and confirmation states.
Future<void> showImageFriendGrantsSheet(
  BuildContext context, {
  required ImageGenerationApi imageGeneration,
  required FriendsApi friends,
  required String aiProfileId,
  bool Function()? isCurrent,
  void Function(String friendAccountId)? onGenerateForFriend,
}) => showJySheet<void>(
  context: context,
  isScrollControlled: true,
  builder: (_) => _ImageFriendGrantsSheet(
    imageGeneration: imageGeneration,
    friends: friends,
    aiProfileId: aiProfileId,
    isCurrent: isCurrent ?? () => true,
    onGenerateForFriend: onGenerateForFriend,
  ),
);

class _FriendGrantRow {
  const _FriendGrantRow({
    required this.accountId,
    required this.displayName,
    required this.active,
    required this.orphan,
  });

  final String accountId;
  final String displayName;
  final bool active;
  final bool orphan;
}

class _ImageFriendGrantsSheet extends StatefulWidget {
  const _ImageFriendGrantsSheet({
    required this.imageGeneration,
    required this.friends,
    required this.aiProfileId,
    required this.isCurrent,
    this.onGenerateForFriend,
  });

  final ImageGenerationApi imageGeneration;
  final FriendsApi friends;
  final String aiProfileId;
  final bool Function() isCurrent;
  final void Function(String friendAccountId)? onGenerateForFriend;

  @override
  State<_ImageFriendGrantsSheet> createState() =>
      _ImageFriendGrantsSheetState();
}

class _ImageFriendGrantsSheetState extends State<_ImageFriendGrantsSheet> {
  List<FriendContact>? _friends;
  List<ImageGenerationFriendGrant>? _grants;
  bool _loading = false;
  bool _loadFailed = false;
  bool _mutationFailed = false;
  String? _busyFriendId;
  String? _notice;

  bool get _current => mounted && widget.isCurrent();

  bool get _canMutate =>
      _current &&
      !_loading &&
      _busyFriendId == null &&
      _friends != null &&
      _grants != null;

  @override
  void initState() {
    super.initState();
    _load();
  }

  Future<void> _load() async {
    if (!_current || _loading) return;
    setState(() {
      _loading = true;
      _loadFailed = false;
      _mutationFailed = false;
      _notice = null;
    });
    try {
      // Both reads are caused by this explicit open/retry, never by polling.
      final results = await Future.wait<Object?>([
        widget.friends.list(),
        widget.imageGeneration.listFriendGrants(widget.aiProfileId),
      ]);
      if (!mounted) return;
      if (!_current) {
        setState(() {
          _loading = false;
          _friends = null;
          _grants = null;
        });
        return;
      }
      setState(() {
        _friends = results[0] as List<FriendContact>;
        _grants = results[1] as List<ImageGenerationFriendGrant>;
        _loading = false;
      });
    } catch (_) {
      if (!mounted) return;
      setState(() {
        _loading = false;
        _loadFailed = true;
        _friends = null;
        _grants = null;
      });
    }
  }

  List<_FriendGrantRow> _rows() {
    final friends = _friends ?? const <FriendContact>[];
    final grants = _grants ?? const <ImageGenerationFriendGrant>[];
    final active = <String, ImageGenerationFriendGrant>{
      for (final grant in grants)
        if (grant.active) grant.friendAccountId: grant,
    };
    final acceptedIds = <String>{};
    final rows = <_FriendGrantRow>[
      for (final friend in friends)
        if (friend.state == FriendState.friends)
          () {
            acceptedIds.add(friend.accountId);
            return _FriendGrantRow(
              accountId: friend.accountId,
              displayName: friend.displayName,
              active: active.containsKey(friend.accountId),
              orphan: false,
            );
          }(),
    ];
    // A grant can outlive the current friendship row. Keep it visible solely so
    // the owner can revoke it; never present it as a new grant candidate.
    for (final grant in active.values) {
      if (!acceptedIds.contains(grant.friendAccountId)) {
        rows.add(
          _FriendGrantRow(
            accountId: grant.friendAccountId,
            displayName: grant.friendAccountId,
            active: true,
            orphan: true,
          ),
        );
      }
    }
    return rows;
  }

  Future<void> _confirm(_FriendGrantRow row, bool grant) async {
    if (!_canMutate || row.active == grant) return;
    final confirmed = await showJyDialog<bool>(
      context: context,
      builder: (dialogContext) => AlertDialog(
        key: const Key('image-friend-grants-confirm'),
        title: Text(grant ? '允许发送生成图？' : '撤销生成图发送权限？'),
        content: Text(
          grant
              ? '好友：${row.displayName}\n\n$_scopeExplanation。此授权不适用于群聊、朋友圈或其他好友。'
              : '撤销后，这个 AI 不能再向 ${row.displayName} 一对一私聊发送生成图；既有消息不受影响。',
        ),
        actions: [
          TextButton(
            key: const Key('image-friend-grants-confirm-cancel'),
            onPressed: () => Navigator.of(dialogContext).pop(false),
            child: const Text('取消'),
          ),
          FilledButton(
            key: const Key('image-friend-grants-confirm-accept'),
            onPressed: () => Navigator.of(dialogContext).pop(true),
            child: Text(grant ? '允许发送' : '撤销授权'),
          ),
        ],
      ),
    );
    if (confirmed == true && mounted && _current) {
      await _mutate(row, grant);
    }
  }

  Future<void> _mutate(_FriendGrantRow row, bool grant) async {
    if (!_canMutate || row.active == grant) return;
    setState(() {
      _busyFriendId = row.accountId;
      _mutationFailed = false;
      _notice = null;
    });
    try {
      final updated = grant
          ? await widget.imageGeneration.grantFriend(
              widget.aiProfileId,
              row.accountId,
            )
          : await widget.imageGeneration.revokeFriendGrant(
              widget.aiProfileId,
              row.accountId,
            );
      if (!mounted || !_current) return;
      final next = <ImageGenerationFriendGrant>[
        for (final current in _grants ?? const <ImageGenerationFriendGrant>[])
          if (current.friendAccountId != row.accountId) current,
        updated,
      ];
      setState(() {
        _grants = next;
        _notice = grant ? '已保存此好友的一对一生成图发送授权。' : '已撤销此好友的一对一生成图发送授权。';
      });
    } catch (_) {
      if (!mounted || !_current) return;
      setState(() => _mutationFailed = true);
    } finally {
      if (mounted) setState(() => _busyFriendId = null);
    }
  }

  Widget _row(_FriendGrantRow row) {
    final busy = _busyFriendId == row.accountId;
    return Column(
      key: Key('image-friend-grant-row-${row.accountId}'),
      mainAxisSize: MainAxisSize.min,
      children: [
        SwitchListTile(
          key: Key('image-friend-grant-toggle-${row.accountId}'),
          contentPadding: EdgeInsets.zero,
          title: Text(row.displayName),
          subtitle: Text(
            row.active
                ? '已允许一对一私聊发送生成图\n账号：${row.accountId}'
                : '未允许一对一私聊发送生成图\n账号：${row.accountId}',
          ),
          value: row.active,
          onChanged: _canMutate ? (value) => _confirm(row, value) : null,
        ),
        if (row.active && !row.orphan && widget.onGenerateForFriend != null)
          Align(
            alignment: Alignment.centerLeft,
            child: OutlinedButton.icon(
              key: Key('image-friend-generate-${row.accountId}'),
              onPressed: _canMutate
                  ? () {
                      Navigator.of(context).pop();
                      widget.onGenerateForFriend!(row.accountId);
                    }
                  : null,
              icon: const Icon(Icons.brush_outlined),
              label: const Text('给这位好友画图'),
            ),
          ),
        Align(
          alignment: Alignment.centerLeft,
          child: Text(
            '此账号不在当前好友列表；这里只能撤销既有授权。',
            style: Theme.of(context).textTheme.bodySmall
                ?.copyWith(color: JyPalette.of(context).warning),
          ),
        ),
        if (busy)
          JyBusyIndicator(
            key: Key('image-friend-grant-busy-${row.accountId}'),
            label: '正在保存授权',
            linear: true,
          ),
        const Divider(height: 1),
      ],
    );
  }

  Widget _state() {
    if (!_current) {
      return const StatusPanel(
        key: Key('image-friend-grants-expired'),
        icon: Icons.lock_outline,
        title: '会话已失效',
        detail: '请返回后重新打开生图好友授权。',
        tone: StatusTone.error,
      );
    }
    if (_loading) {
      return const JyBusyIndicator(
        key: Key('image-friend-grants-loading'),
        label: '正在读取好友与授权',
        linear: true,
      );
    }
    if (_loadFailed) {
      return Column(
        children: [
          const JyBanner(
            key: Key('image-friend-grants-error'),
            message: '好友与授权读取失败；不会自动重试。',
          ),
          TextButton(
            key: const Key('image-friend-grants-retry'),
            onPressed: _load,
            child: const Text('重试'),
          ),
        ],
      );
    }
    final rows = _rows();
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        if (rows.isEmpty)
          const StatusPanel(
            key: Key('image-friend-grants-empty'),
            icon: Icons.group_off_outlined,
            title: '暂无可授权的好友',
            detail: '好友申请被双方接受后，才可以在这里授权。',
          )
        else
          for (final row in rows) _row(row),
      ],
    );
  }

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final palette = JyPalette.of(context);
    return SafeArea(
      top: false,
      child: Padding(
        padding: EdgeInsets.only(
          bottom: MediaQuery.viewInsetsOf(context).bottom,
        ),
        child: SingleChildScrollView(
          padding: const EdgeInsetsDirectional.fromSTEB(
            JySpace.lg,
            JySpace.sm,
            JySpace.lg,
            JySpace.lg,
          ),
          child: Column(
            key: const Key('image-friend-grants-sheet'),
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              Row(
                children: [
                  Expanded(
                    child: Semantics(
                      header: true,
                      child: Text('生图好友授权', style: theme.textTheme.titleLarge),
                    ),
                  ),
                  TextButton(
                    key: const Key('image-friend-grants-close'),
                    onPressed: _busyFriendId == null
                        ? () => Navigator.of(context).maybePop()
                        : null,
                    child: const Text('关闭'),
                  ),
                ],
              ),
              Text(
                _scopeExplanation,
                style: theme.textTheme.bodyMedium?.copyWith(
                  color: palette.text1,
                ),
              ),
              const SizedBox(height: JySpace.xs),
              Text(
                '不授权群聊或朋友圈发布，也不改变其他好友的权限。每位好友单独确认。',
                style: theme.textTheme.bodySmall?.copyWith(
                  color: palette.text2,
                ),
              ),
              const SizedBox(height: JySpace.lg),
              _state(),
              if (_mutationFailed)
                const Padding(
                  padding: EdgeInsets.only(top: JySpace.sm),
                  child: JyBanner(
                    key: Key('image-friend-grants-error'),
                    message: '授权操作失败或结果未知；不会自动重试。',
                  ),
                ),
              if (_notice != null)
                Padding(
                  padding: const EdgeInsets.only(top: JySpace.sm),
                  child: JyBanner(
                    key: const Key('image-friend-grants-notice'),
                    kind: JyBannerKind.success,
                    message: _notice!,
                  ),
                ),
            ],
          ),
        ),
      ),
    );
  }
}
