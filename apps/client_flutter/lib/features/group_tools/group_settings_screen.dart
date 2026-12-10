library;

import 'dart:async';

import 'package:material_ui/material_ui.dart';

import '../../app/status_panel.dart';
import '../../net/group_api.dart';
import '../../ui/ui.dart';

/// Group management entry for members and owners.
///
/// All owner/member distinctions come from the host's membership snapshot. The
/// host still enforces ownership and self-removal/leave rules; dialogs never
/// turn a rejected write into a local success.
class GroupSettingsScreen extends StatefulWidget {
  const GroupSettingsScreen({
    super.key,
    required this.conversationId,
    required this.currentAccountId,
    this.listMembers,
    this.readAnnouncement,
    this.transferOwner,
    this.removeMember,
    this.leaveGroup,
    this.saveAnnouncement,
    this.sessionCurrent,
    this.sessionChanges,
  });

  final String conversationId;
  final String? currentAccountId;
  final Future<List<GroupMember>> Function(String conversationId)? listMembers;
  final Future<String?> Function(String conversationId)? readAnnouncement;
  final Future<void> Function(String conversationId, String newOwner)?
  transferOwner;
  final Future<void> Function(String conversationId, String accountId)?
  removeMember;
  final Future<void> Function(String conversationId)? leaveGroup;
  final Future<void> Function(String conversationId, String? text)?
  saveAnnouncement;

  /// Re-checked after every await so a stale session cannot publish a write.
  final bool Function()? sessionCurrent;
  final Listenable? sessionChanges;

  @override
  State<GroupSettingsScreen> createState() => _GroupSettingsScreenState();
}

class _GroupSettingsScreenState extends State<GroupSettingsScreen> {
  final _announcementController = TextEditingController();
  List<GroupMember>? _members;
  String? _announcement;
  bool _loading = false;
  bool _busy = false;
  bool _loadError = false;
  bool _sessionLost = false;
  String? _notice;
  bool _noticeIsError = false;

  bool get _guard => widget.sessionCurrent?.call() ?? true;
  bool get _current => mounted && !_sessionLost && _guard;
  bool get _isOwner =>
      widget.currentAccountId != null &&
      (_members?.any(
            (member) =>
                member.accountId == widget.currentAccountId &&
                member.isOwner,
          ) ??
          false);

  @override
  void initState() {
    super.initState();
    widget.sessionChanges?.addListener(_sessionChanged);
    if (widget.listMembers != null && widget.readAnnouncement != null) {
      _loading = true;
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (_current) unawaited(_load());
      });
    }
  }

  @override
  void dispose() {
    widget.sessionChanges?.removeListener(_sessionChanged);
    _announcementController.dispose();
    super.dispose();
  }

  void _sessionChanged() {
    if (_sessionLost || _guard) return;
    setState(() {
      _sessionLost = true;
      _members = null;
      _announcement = null;
      _loading = false;
      _busy = false;
      _notice = null;
    });
  }

  Future<void> _load() async {
    final membersLoader = widget.listMembers;
    final announcementLoader = widget.readAnnouncement;
    if (membersLoader == null || announcementLoader == null || !_current) return;
    setState(() {
      _loading = true;
      _loadError = false;
      _notice = null;
    });
    try {
      final rows = await Future.wait([
        membersLoader(widget.conversationId),
        announcementLoader(widget.conversationId),
      ]);
      if (!_current) return;
      setState(() {
        _members = rows[0] as List<GroupMember>;
        _announcement = rows[1] as String?;
        _loading = false;
        _loadError = false;
      });
    } catch (_) {
      if (!_current) return;
      setState(() {
        _members = null;
        _announcement = null;
        _loading = false;
        _loadError = true;
      });
    }
  }

  Future<bool> _confirm(String title, String detail) async {
    final decision = await showDialog<bool>(
      context: context,
      builder: (context) => AlertDialog(
        title: Text(title),
        content: Text(detail),
        actions: [
          TextButton(
            key: const Key('group-settings-dialog-cancel'),
            onPressed: () => Navigator.of(context).pop(false),
            child: const Text('取消'),
          ),
          FilledButton(
            key: const Key('group-settings-dialog-confirm'),
            onPressed: () => Navigator.of(context).pop(true),
            child: const Text('确认'),
          ),
        ],
      ),
    );
    return decision == true;
  }

  Future<void> _transfer(GroupMember member) async {
    final action = widget.transferOwner;
    if (member.isOwner || action == null || !_isOwner || _busy || !_current) {
      return;
    }
    final confirmed = await _confirm(
      '确认转让群主',
      '确认将群主转让给 ${member.accountId}？该成员必须已是群成员。',
    );
    if (confirmed) {
      await _mutate(
        () => action(widget.conversationId, member.accountId),
        '已转让群主给 ${member.accountId}',
      );
    }
  }

  Future<void> _remove(GroupMember member) async {
    final action = widget.removeMember;
    if (member.isOwner || action == null || !_isOwner || _busy || !_current) {
      return;
    }
    final confirmed = await _confirm(
      '确认移除成员',
      '确认移除 ${member.accountId}？该操作只能移除当前群成员，不能用于自己。',
    );
    if (confirmed) {
      await _mutate(
        () => action(widget.conversationId, member.accountId),
        '已移除 ${member.accountId}',
      );
    }
  }

  Future<void> _leave() async {
    final action = widget.leaveGroup;
    if (action == null || _busy || !_current) return;
    final confirmed = await _confirm(
      '确认退出群聊',
      _isOwner
          ? '你是当前群主；宿主仍会拒绝直接退群，请先转让群主。确认继续尝试吗？'
          : '退出后将不能再读取该群消息。确认退出吗？',
    );
    if (!confirmed) return;
    setState(() {
      _busy = true;
      _notice = null;
    });
    try {
      await action(widget.conversationId);
      if (!mounted || !_current) return;
      await Navigator.maybePop(context, true);
    } catch (_) {
      if (!_current) return;
      setState(() {
        _notice = _isOwner ? '宿主拒绝退群：请先转让群主。' : '退群结果未确认，请稍后重试。';
        _noticeIsError = true;
      });
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  Future<void> _mutate(Future<void> Function() action, String success) async {
    setState(() {
      _busy = true;
      _notice = null;
      _noticeIsError = false;
    });
    try {
      await action();
      if (!_current) return;
      setState(() {
        _notice = success;
        _noticeIsError = false;
      });
      await _load();
    } catch (_) {
      if (!_current) return;
      setState(() {
        _notice = '操作失败或未确认，请重新读取群设置后再试。';
        _noticeIsError = true;
      });
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  Future<void> _editAnnouncement() async {
    final action = widget.saveAnnouncement;
    if (action == null || !_isOwner || _busy || !_current) return;
    _announcementController.text = _announcement ?? '';
    final decision = await showDialog<bool>(
      context: context,
      builder: (context) => AlertDialog(
        title: const Text('编辑群公告'),
        content: SingleChildScrollView(
          child: TextField(
            key: const Key('group-settings-announcement-input'),
            controller: _announcementController,
            autofocus: true,
            maxLines: 5,
            maxLength: 2000,
            decoration: const InputDecoration(hintText: '输入公告内容，留空可清空'),
          ),
        ),
        actions: [
          TextButton(
            key: const Key('group-settings-dialog-cancel'),
            onPressed: () => Navigator.of(context).pop(false),
            child: const Text('取消'),
          ),
          FilledButton(
            key: const Key('group-settings-dialog-confirm'),
            onPressed: () => Navigator.of(context).pop(true),
            child: const Text('保存'),
          ),
        ],
      ),
    );
    if (decision != true) return;
    final text = _announcementController.text.trim();
    await _mutate(
      () => action(
        widget.conversationId,
        text.isEmpty ? null : text,
      ),
      text.isEmpty ? '已清空公告' : '公告已保存',
    );
  }

  @override
  Widget build(BuildContext context) {
    final palette = JyPalette.of(context);
    final text = Theme.of(context).textTheme;
    return Scaffold(
      key: const Key('group-settings-screen'),
      appBar: AppBar(
        title: const Text('群设置'),
        actions: [
          IconButton(
            key: const Key('group-settings-reload'),
            tooltip: '重新读取',
            icon: const Icon(Icons.refresh_rounded),
            onPressed: _loading || _busy || !_current ? null : _load,
          ),
        ],
      ),
      body: SafeArea(
        child: Align(
          alignment: Alignment.topCenter,
          child: ConstrainedBox(
            constraints: const BoxConstraints(maxWidth: 720),
            child: _body(context, palette, text),
          ),
        ),
      ),
    );
  }

  Widget _body(BuildContext context, JyPalette palette, TextTheme text) {
    if (!_current) {
      return StatusPanel(
        key: const Key('group-settings-session-invalid'),
        icon: Icons.lock_outline_rounded,
        title: '会话已变化，群设置已隐藏',
        detail: '解锁或重新登录后再打开群设置。',
        tone: StatusTone.offline,
        fill: true,
      );
    }
    if (widget.listMembers == null || widget.readAnnouncement == null) {
      return StatusPanel(
        key: const Key('group-settings-unbound'),
        icon: Icons.cloud_off_rounded,
        title: '当前未连接宿主',
        detail: '群成员与公告只在在线且由当前账号可见时读取；不会本地伪造。',
        tone: StatusTone.offline,
        fill: true,
      );
    }
    if (_loading && _members == null) {
      return const Center(
        key: Key('group-settings-loading'),
        child: JyBusyIndicator(label: '正在读取群设置'),
      );
    }
    if (_loadError) {
      return StatusPanel(
        key: const Key('group-settings-error'),
        icon: Icons.cloud_off_rounded,
        title: '成员列表读取失败，请重试',
        detail: '不显示本地猜测的成员或公告；可以重新读取。',
        tone: StatusTone.offline,
        fill: true,
        action: OutlinedButton(
          key: const Key('group-settings-retry'),
          onPressed: _loading ? null : _load,
          child: const Text('重新读取'),
        ),
      );
    }
    final members = _members ?? const <GroupMember>[];
    return ListView(
      padding: const EdgeInsets.fromLTRB(
        JySpace.lg,
        JySpace.md,
        JySpace.lg,
        JySpace.xxl,
      ),
      children: [
        if (!_isOwner)
          JyBanner(
            key: const Key('group-settings-member-only'),
            kind: JyBannerKind.info,
            message: '仅群主可修改公告、转让群主或移除成员；你可以退群。',
            messageKey: const Key('group-settings-member-only-message'),
          ),
        if (_notice case final String notice)
          Padding(
            padding: const EdgeInsets.only(bottom: JySpace.sm),
            child: Text(
              notice,
              key: const Key('group-settings-notice'),
              style: text.bodySmall?.copyWith(
                color: _noticeIsError ? palette.danger : palette.success,
              ),
            ),
          ),
        Row(
          children: [
            Expanded(
              child: Semantics(
                header: true,
                child: Text(
                  '群公告',
                  style: text.titleMedium?.copyWith(color: palette.text1),
                ),
              ),
            ),
            if (_isOwner && widget.saveAnnouncement != null)
              TextButton(
                key: const Key('group-settings-announcement-edit'),
                onPressed: _busy ? null : _editAnnouncement,
                child: const Text('编辑公告'),
              ),
          ],
        ),
        const SizedBox(height: JySpace.xs),
        Text(
          _announcement == null || _announcement!.isEmpty
              ? '暂无公告'
              : _announcement!,
          key: const Key('group-settings-announcement'),
        ),
        const SizedBox(height: JySpace.lg),
        Semantics(
          header: true,
          child: Text('群成员', style: text.titleMedium?.copyWith(color: palette.text1)),
        ),
        const SizedBox(height: JySpace.xs),
        for (final member in members)
          ListTile(
            key: Key('group-member-${member.accountId}'),
            contentPadding: EdgeInsets.zero,
            title: Text(member.accountId),
            subtitle: Text(member.isOwner ? '群主' : '成员'),
            trailing: _isOwner && !member.isOwner
                ? Wrap(
                    spacing: JySpace.xs,
                    children: [
                      TextButton(
                        key: Key('group-transfer-${member.accountId}'),
                        onPressed: _busy ? null : () => _transfer(member),
                        child: const Text('转让群主'),
                      ),
                      if (member.accountId != widget.currentAccountId)
                        TextButton(
                          key: Key('group-remove-${member.accountId}'),
                          onPressed: _busy ? null : () => _remove(member),
                          child: const Text('移除'),
                        ),
                    ],
                  )
                : null,
          ),
        const SizedBox(height: JySpace.md),
        if (_isOwner)
          Padding(
            padding: const EdgeInsets.only(bottom: JySpace.xs),
            child: Text(
              '群主需先转让群主，再退群。',
              key: const Key('group-settings-leave-note'),
              style: text.bodySmall?.copyWith(color: palette.text3),
            ),
          ),
        OutlinedButton.icon(
          key: const Key('group-settings-leave'),
          onPressed: _busy ? null : _leave,
          icon: const Icon(Icons.logout_rounded),
          label: const Text('退出群聊'),
        ),
      ],
    );
  }
}
