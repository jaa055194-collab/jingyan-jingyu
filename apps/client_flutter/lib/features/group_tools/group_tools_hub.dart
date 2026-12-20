library;

import 'dart:async';

import 'package:material_ui/material_ui.dart';

import '../../app/runtime.dart';
import '../../app/shell_view_model.dart';
import '../../net/group_ai_api.dart';
import '../../net/group_api.dart';
import '../../net/group_collab_api.dart';
import '../../ui/ui.dart';
import 'group_ai_settings_screen.dart';
import 'group_album_screen.dart' show openGroupAlbum;
import 'group_calendar_screen.dart' show openGroupCalendar;
import 'group_chains_screen.dart';
import 'group_files_screen.dart' show openGroupFiles;
import 'group_polls_screen.dart';
import 'group_settings_screen.dart';
import 'group_todos_screen.dart';

/// 群工具入口（阶段六 FR-24：投票 / 接龙 / 待办 / 相册 / 文件 / 日历）。
enum GroupToolKind { polls, chains, todos, album, files, calendar }

/// 群工具底部面板：标题 + 六个入口。
///
/// 入口 Key 固定为 `group-tools-polls/chains/todos/album/files/calendar`；
/// 不可用时（未连接宿主/离线/锁屏/未登录）如实显示原因，入口全部禁用且不
/// 发起任何请求或本地伪造数据。
class GroupToolsHubSheet extends StatelessWidget {
  const GroupToolsHubSheet({
    super.key,
    required this.conversationId,
    required this.onOpen,
    this.onOpenGroupAi,
    this.onOpenGroupSettings,
    this.groupAiEditable = false,
    this.unavailableMessage,
  });

  final String conversationId;
  final ValueChanged<GroupToolKind> onOpen;

  /// 打开「群 AI 配置」页；null 表示未接线，入口禁用但不隐藏。
  final VoidCallback? onOpenGroupAi;

  /// 打开「群设置」（成员、群主转让、公告与退群）；null 时入口禁用。
  final VoidCallback? onOpenGroupSettings;

  /// 当前账号是否群主；只影响入口副标题，编辑权限仍由页面和宿主复核。
  final bool groupAiEditable;

  /// 非 null 时面板整体不可用；原文展示，不做任何网络请求。
  final String? unavailableMessage;

  static const List<
    ({
      GroupToolKind kind,
      String key,
      String title,
      String detail,
      IconData icon,
    })
  >
  entries = [
    (
      kind: GroupToolKind.polls,
      key: 'group-tools-polls',
      title: '群投票',
      detail: '发起选择，查看实时票数',
      icon: Icons.poll_outlined,
    ),
    (
      kind: GroupToolKind.chains,
      key: 'group-tools-chains',
      title: '群接龙',
      detail: '按序号报名或更新我的条目',
      icon: Icons.format_list_numbered_rounded,
    ),
    (
      kind: GroupToolKind.todos,
      key: 'group-tools-todos',
      title: '群待办',
      detail: '分配任务、勾选完成',
      icon: Icons.checklist_rounded,
    ),
    (
      kind: GroupToolKind.album,
      key: 'group-tools-album',
      title: '群相册',
      detail: '群内共享的图片',
      icon: Icons.photo_library_outlined,
    ),
    (
      kind: GroupToolKind.files,
      key: 'group-tools-files',
      title: '群文件',
      detail: '群内共享的文件',
      icon: Icons.folder_open_outlined,
    ),
    (
      kind: GroupToolKind.calendar,
      key: 'group-tools-calendar',
      title: '群日历',
      detail: '群内约定的时间',
      icon: Icons.calendar_month_outlined,
    ),
  ];

  bool get _available => unavailableMessage == null;

  @override
  Widget build(BuildContext context) {
    final palette = JyPalette.of(context);
    final text = Theme.of(context).textTheme;
    return SafeArea(
      child: SingleChildScrollView(
        padding: const EdgeInsets.fromLTRB(
          JySpace.lg,
          0,
          JySpace.lg,
          JySpace.xl,
        ),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          mainAxisSize: MainAxisSize.min,
          children: [
            Padding(
              padding: const EdgeInsets.symmetric(vertical: JySpace.sm),
              child: Row(
                children: [
                  Expanded(
                    child: Text(
                      '群工具',
                      key: const Key('group-tools-title'),
                      style: text.titleLarge?.copyWith(color: palette.text1),
                    ),
                  ),
                  if (conversationId.isNotEmpty)
                    ExcludeSemantics(
                      child: Text(
                        '当前会话',
                        style: text.labelSmall?.copyWith(color: palette.text3),
                      ),
                    ),
                ],
              ),
            ),
            if (unavailableMessage case final String message)
              Padding(
                padding: const EdgeInsets.only(bottom: JySpace.md),
                child: JyBanner(
                  key: const Key('group-tools-unavailable'),
                  kind: JyBannerKind.info,
                  message: message,
                  messageKey: const Key('group-tools-unavailable-message'),
                ),
              ),
            for (final entry in entries)
              Padding(
                padding: const EdgeInsets.only(bottom: JySpace.sm),
                child: ListTile(
                  key: Key(entry.key),
                  enabled: _available,
                  onTap: _available ? () => onOpen(entry.kind) : null,
                  shape: JyShapes.rounded(JyRadius.lg),
                  leading: JyIconTile(
                    icon: entry.icon,
                    color: _available ? palette.signal : palette.text3,
                  ),
                  title: Text(
                    entry.title,
                    style: text.titleSmall?.copyWith(
                      color: _available ? palette.text1 : palette.text3,
                    ),
                  ),
                  subtitle: Text(
                    entry.detail,
                    style: text.bodySmall?.copyWith(
                      color: _available ? palette.text2 : palette.text3,
                    ),
                  ),
                  trailing: _available
                      ? ExcludeSemantics(
                          child: Icon(
                            Icons.chevron_right_rounded,
                            color: palette.text3,
                          ),
                        )
                      : null,
                ),
              ),
            const JySectionHeader(
              key: Key('group-settings-title'),
              title: '群设置',
            ),
            ListTile(
              key: const Key('group-settings-manage'),
              enabled: _available && onOpenGroupSettings != null,
              onTap: _available ? onOpenGroupSettings : null,
              shape: JyShapes.rounded(JyRadius.lg),
              leading: JyIconTile(
                icon: Icons.groups_rounded,
                color: _available && onOpenGroupSettings != null
                    ? palette.signal
                    : palette.text3,
              ),
              title: Text(
                '群管理',
                style: text.titleSmall?.copyWith(
                  color: _available && onOpenGroupSettings != null
                      ? palette.text1
                      : palette.text3,
                ),
              ),
              subtitle: Text(
                '成员、群主转让、公告与退群',
                style: text.bodySmall?.copyWith(
                  color: _available && onOpenGroupSettings != null
                      ? palette.text2
                      : palette.text3,
                ),
              ),
              trailing: _available && onOpenGroupSettings != null
                  ? ExcludeSemantics(
                      child: Icon(
                        Icons.chevron_right_rounded,
                        color: palette.text3,
                      ),
                    )
                  : null,
            ),
            ListTile(
              key: const Key('group-settings-ai'),
              enabled: _available && onOpenGroupAi != null,
              onTap: _available ? onOpenGroupAi : null,
              shape: JyShapes.rounded(JyRadius.lg),
              leading: JyIconTile(
                icon: Icons.smart_toy_outlined,
                color: _available && onOpenGroupAi != null
                    ? palette.signal
                    : palette.text3,
              ),
              title: Text(
                '群 AI 配置',
                style: text.titleSmall?.copyWith(
                  color: _available && onOpenGroupAi != null
                      ? palette.text1
                      : palette.text3,
                ),
              ),
              subtitle: Text(
                groupAiEditable ? '群主设置每日上限、插话与主持' : '仅群主可修改，成员可查看',
                style: text.bodySmall?.copyWith(
                  color: _available && onOpenGroupAi != null
                      ? palette.text2
                      : palette.text3,
                ),
              ),
              trailing: _available && onOpenGroupAi != null
                  ? ExcludeSemantics(
                      child: Icon(
                        Icons.chevron_right_rounded,
                        color: palette.text3,
                      ),
                    )
                  : null,
            ),
          ],
        ),
      ),
    );
  }
}

/// 打开群工具面板。这是聊天页「群工具」入口唯一需要的调用：
///
/// ```dart
/// IconButton(
///   key: const Key('open-group-tools'),
///   tooltip: '群工具',
///   onPressed: () => openGroupTools(context, model, conversationId),
///   icon: const Icon(Icons.widgets_outlined),
/// )
/// ```
///
/// 仅在 `model` 是 [ClientRuntime] 且已认证、在线、未锁屏、连接就绪时可用；
/// 其它情况显示诚实不可用面板。可用时把 [GroupPollApi]/[GroupChainApi]/
/// [GroupTodoApi] 的读写函数作为回调注入三个页面（页面不依赖 ClientRuntime），
/// 并传入会话守卫：每次 await 后复核连接是否仍是同一个且未锁屏。
Future<void> openGroupTools(
  BuildContext context,
  ShellViewModel model,
  String conversationId,
) async {
  if (!context.mounted) return;
  final runtime = model is ClientRuntime ? model : null;
  final reason = _unavailableReason(runtime);
  final connection = runtime?.connection;
  final account = runtime?.connectedAccountId;
  final available = reason == null && runtime != null && connection != null;
  final groupAiEditable =
      runtime != null &&
      account != null &&
      runtime.conversations.any(
        (conversation) =>
            conversation.id == conversationId &&
            conversation.kind == 'group' &&
            conversation.ownerAccountId == account,
      );
  final groupAiApi = available ? GroupAiApi(connection) : null;
  final groupApi = available ? GroupApi(connection) : null;

  bool stillCurrent() =>
      runtime != null &&
      identical(runtime.connection, connection) &&
      !runtime.locked &&
      runtime.authenticated &&
      runtime.connectedAccountId == account;

  Future<void> push(Widget page) async {
    if (!stillCurrent()) return;
    await Navigator.of(context)
        .push<void>(MaterialPageRoute<void>(builder: (_) => page));
  }

  await showJySheet<void>(
    context: context,
    isScrollControlled: true,
    builder: (sheetContext) => GroupToolsHubSheet(
      conversationId: conversationId,
      unavailableMessage: reason,
      groupAiEditable: groupAiEditable,
      onOpenGroupAi: groupAiApi == null
          ? null
          : () {
              Navigator.of(sheetContext).pop();
              final api = groupAiApi;
              unawaited(
                push(
                  GroupAiSettingsScreen(
                    conversationId: conversationId,
                    canEdit: groupAiEditable,
                    loadSettings: () => api.readSettings(conversationId),
                    // R3/M4: host status (success counters, effective interval,
                    // mute state, permission-gated cost). An old host without
                    // the route answers 404 and the page says 宿主不支持.
                    loadStats: () => api.readStats(conversationId),
                    saveSettings: ({required baseline, required draft}) =>
                        api.saveSettings(
                          conversationId,
                          baseline: baseline,
                          draft: draft,
                        ),
                    readMuted: (accountId) =>
                        api.readMuted(conversationId, accountId),
                    setMuted: (accountId, {required muted}) =>
                        api.setMuted(conversationId, accountId, muted: muted),
                    sessionCurrent: stillCurrent,
                    sessionChanges: runtime,
                  ),
                ),
              );
            },
      onOpenGroupSettings: groupApi == null
          ? null
          : () {
              Navigator.of(sheetContext).pop();
              unawaited(
                push(
                  GroupSettingsScreen(
                    conversationId: conversationId,
                    currentAccountId: account,
                    listMembers: groupApi.listMembers,
                    readAnnouncement: groupApi.readAnnouncement,
                    transferOwner: groupApi.transferOwner,
                    removeMember: groupApi.removeMember,
                    leaveGroup: groupApi.leaveGroup,
                    saveAnnouncement: groupApi.setAnnouncement,
                    sessionCurrent: stillCurrent,
                    sessionChanges: runtime,
                  ),
                ),
              );
            },
      onOpen: (kind) {
        Navigator.of(sheetContext).pop();
        if (!available) return;
        switch (kind) {
          case GroupToolKind.polls:
            final api = GroupPollApi(connection);
            unawaited(
              push(
                GroupPollsScreen(
                  conversationId: conversationId,
                  listPolls: () => api.list(conversationId),
                  readPoll: (pollId) => api.read(conversationId, pollId),
                  createPoll:
                      ({
                        required question,
                        required options,
                        required multiSelect,
                        required anonymous,
                        closesAt,
                      }) => api.create(
                        conversationId,
                        question: question,
                        options: options,
                        multiSelect: multiSelect,
                        anonymous: anonymous,
                        closesAt: closesAt,
                      ),
                  vote: (pollId, choice) =>
                      api.vote(conversationId, pollId, choice),
                  retractVote: (pollId) =>
                      api.retractVote(conversationId, pollId),
                  closePoll: (pollId) => api.close(conversationId, pollId),
                  currentAccountId: account,
                  sessionCurrent: stillCurrent,
                  sessionChanges: runtime,
                ),
              ),
            );
          case GroupToolKind.chains:
            final api = GroupChainApi(connection);
            unawaited(
              push(
                GroupChainsScreen(
                  conversationId: conversationId,
                  listChains: () => api.list(conversationId),
                  readChain: (chainId) => api.read(conversationId, chainId),
                  createChain: ({required title, note, closesAt}) => api.create(
                    conversationId,
                    title: title,
                    note: note,
                    closesAt: closesAt,
                  ),
                  writeEntry: (chainId, text) =>
                      api.writeEntry(conversationId, chainId, text),
                  deleteEntry: (chainId) =>
                      api.deleteEntry(conversationId, chainId),
                  closeChain: (chainId) => api.close(conversationId, chainId),
                  deleteChain: (chainId) => api.delete(conversationId, chainId),
                  currentAccountId: account,
                  sessionCurrent: stillCurrent,
                  sessionChanges: runtime,
                ),
              ),
            );
          case GroupToolKind.todos:
            final api = GroupTodoApi(connection);
            unawaited(
              push(
                GroupTodosScreen(
                  conversationId: conversationId,
                  listTodos: ({required status}) =>
                      api.list(conversationId, status: status),
                  createTodo:
                      ({required title, note, assigneeAccountId, dueAt}) =>
                          api.create(
                            conversationId,
                            title: title,
                            note: note,
                            assigneeAccountId: assigneeAccountId,
                            dueAt: dueAt,
                          ),
                  setTodoStatus: (todoId, {required done}) =>
                      api.setStatus(conversationId, todoId, done: done),
                  updateTodo:
                      (
                        todoId, {
                        required title,
                        note,
                        assigneeAccountId,
                        dueAt,
                      }) => api.edit(
                        conversationId,
                        todoId,
                        title: title,
                        note: note,
                        assigneeAccountId: assigneeAccountId,
                        dueAt: dueAt,
                      ),
                  deleteTodo: (todoId) => api.delete(conversationId, todoId),
                  currentAccountId: account,
                  sessionCurrent: stillCurrent,
                  sessionChanges: runtime,
                ),
              ),
            );
          case GroupToolKind.album:
            unawaited(openGroupAlbum(context, model, conversationId));
          case GroupToolKind.files:
            unawaited(openGroupFiles(context, model, conversationId));
          case GroupToolKind.calendar:
            unawaited(openGroupCalendar(context, model, conversationId));
        }
      },
    ),
  );
}

/// 返回 null 表示可用；否则是给用户看的中文原因。
String? _unavailableReason(ClientRuntime? runtime) {
  if (runtime == null) return '群工具需要连接宿主账户后使用。';
  if (runtime.locked) return '应用已锁定，解锁后才能使用群工具。';
  if (!runtime.authenticated) return '请先登录宿主账户。';
  if (!runtime.online) return '宿主未连接，群工具需要在线使用。';
  if (runtime.connection == null) return '会话尚未就绪，请稍后重试。';
  return null;
}
