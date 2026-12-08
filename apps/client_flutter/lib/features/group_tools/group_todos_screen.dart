library;

import 'dart:async';

import 'package:material_ui/material_ui.dart';

import '../../app/status_panel.dart';
import '../../net/group_collab_api.dart';
import '../../ui/ui.dart';
import 'group_open_list.dart';

/// 宿主返回的待办列表读取；`status` 取 `open`/`done`/`all`。
typedef TodoListLoader = Future<List<GroupTodo>> Function({required String status});

/// 新建待办：标题、备注、指派成员与截止都由宿主复核。
typedef TodoCreator =
    Future<GroupTodo> Function({
      required String title,
      String? note,
      String? assigneeAccountId,
      DateTime? dueAt,
    });

/// 任何成员都可勾选完成/重开；回执为宿主权威待办。
typedef TodoStatusWriter =
    Future<GroupTodo> Function(String todoId, {required bool done});

/// 仅创建者或群主可编辑标题/备注/指派/截止；回执为宿主权威待办。
typedef TodoEditor =
    Future<GroupTodo> Function(
      String todoId, {
      required String title,
      String? note,
      String? assigneeAccountId,
      DateTime? dueAt,
    });

/// 删除待办（仅创建者或群主，宿主判定）。
typedef TodoDeleter = Future<void> Function(String todoId);

enum _TodoFailure { denied, unavailable, malformed }

/// 群待办页：open/done 过滤 + 创建 + 勾选完成/重开 + creator 编辑/删除。
///
/// 完成状态、指派合法性与删除权限都由宿主判定；页面不本地记完成、不在失败
/// 后回滚显示，也不把指派成员当作已验证。
class GroupTodosScreen extends StatefulWidget {
  const GroupTodosScreen({
    super.key,
    required this.conversationId,
    this.listTodos,
    this.createTodo,
    this.setTodoStatus,
    this.updateTodo,
    this.deleteTodo,
    this.currentAccountId,
    this.sessionCurrent,
    this.sessionChanges,
    this.now,
  });

  final String conversationId;
  final TodoListLoader? listTodos;
  final TodoCreator? createTodo;
  final TodoStatusWriter? setTodoStatus;
  final TodoEditor? updateTodo;
  final TodoDeleter? deleteTodo;
  final String? currentAccountId;
  final bool Function()? sessionCurrent;
  final Listenable? sessionChanges;
  final DateTime Function()? now;

  @override
  State<GroupTodosScreen> createState() => _GroupTodosScreenState();
}

class _GroupTodosScreenState extends State<GroupTodosScreen> {
  List<GroupTodo> _todos = const [];
  bool _loaded = false;
  bool _reading = false;
  bool _sessionLost = false;
  _TodoFailure? _failure;
  String _filter = 'open';
  bool _writeBusy = false;
  String? _writeError;

  bool get _current => mounted && !_sessionLost && _sessionGuard;

  bool get _sessionGuard => widget.sessionCurrent?.call() ?? true;

  @override
  void initState() {
    super.initState();
    widget.sessionChanges?.addListener(_onSessionChanged);
    if (widget.listTodos != null && _sessionGuard) {
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (mounted && _sessionGuard) unawaited(_refresh());
      });
    }
  }

  @override
  void dispose() {
    widget.sessionChanges?.removeListener(_onSessionChanged);
    super.dispose();
  }

  void _onSessionChanged() {
    if (_sessionGuard || _sessionLost) return;
    setState(() {
      _sessionLost = true;
      _todos = const [];
      _loaded = false;
      _writeError = null;
    });
  }

  Future<void> _refresh() async {
    final loader = widget.listTodos;
    if (loader == null || _reading || !_current) return;
    final filter = _filter;
    setState(() {
      _reading = true;
      _failure = null;
    });
    try {
      final todos = await loader(status: filter);
      if (!_current || filter != _filter) return;
      setState(() {
        _todos = todos;
        _loaded = true;
        _reading = false;
      });
    } on Object catch (error) {
      if (!_current || filter != _filter) return;
      setState(() {
        _failure = _failureOf(error);
        _loaded = true;
        _reading = false;
      });
    }
  }

  void _setFilter(String filter) {
    if (filter == _filter || !_current) return;
    setState(() {
      _filter = filter;
      _todos = const [];
      _loaded = false;
      _failure = null;
      _writeError = null;
    });
    unawaited(_refresh());
  }

  void _applyTodo(GroupTodo todo) {
    if (!mounted || !_current) return;
    setState(() {
      final matches = todo.status == _filter;
      final index = _todos.indexWhere((item) => item.id == todo.id);
      final next = List<GroupTodo>.of(_todos);
      if (!matches) {
        if (index >= 0) next.removeAt(index);
      } else if (index >= 0) {
        next[index] = todo;
      } else {
        next.insert(0, todo);
      }
      _todos = List.unmodifiable(next);
      _loaded = true;
    });
  }

  void _removeTodo(String todoId) {
    if (!mounted || !_current) return;
    setState(() {
      _todos = List.unmodifiable(_todos.where((todo) => todo.id != todoId));
    });
  }

  Future<void> _openCreate() async {
    final creator = widget.createTodo;
    if (creator == null || !_current) return;
    final todo = await showJyDialog<GroupTodo>(
      context: context,
      barrierDismissible: false,
      builder: (_) => _TodoFormDialog(
        mode: _TodoFormMode.create,
        submit: ({
          required title,
          note,
          assigneeAccountId,
          dueAt,
        }) => creator(
          title: title,
          note: note,
          assigneeAccountId: assigneeAccountId,
          dueAt: dueAt,
        ),
        sessionCurrent: () => _current,
        now: widget.now,
      ),
    );
    if (!mounted || todo == null || !_current) return;
    _applyTodo(todo);
  }

  Future<void> _openEdit(GroupTodo todo) async {
    final editor = widget.updateTodo;
    if (editor == null || !_current) return;
    final updated = await showJyDialog<GroupTodo>(
      context: context,
      barrierDismissible: false,
      builder: (_) => _TodoFormDialog(
        mode: _TodoFormMode.edit,
        initial: todo,
        submit: ({
          required title,
          note,
          assigneeAccountId,
          dueAt,
        }) => editor(
          todo.id,
          title: title,
          note: note,
          assigneeAccountId: assigneeAccountId,
          dueAt: dueAt,
        ),
        sessionCurrent: () => _current,
        now: widget.now,
      ),
    );
    if (!mounted || updated == null || !_current) return;
    _applyTodo(updated);
  }

  Future<void> _toggle(GroupTodo todo) async {
    final writer = widget.setTodoStatus;
    if (writer == null || _writeBusy || !_current) return;
    setState(() {
      _writeBusy = true;
      _writeError = null;
    });
    try {
      final receipt = await writer(todo.id, done: !todo.done);
      if (!_current) return;
      _applyTodo(receipt);
    } on Object catch (error) {
      if (!_current) return;
      setState(() => _writeError = _writeMessage(error));
    } finally {
      if (mounted) setState(() => _writeBusy = false);
    }
  }

  Future<void> _delete(GroupTodo todo) async {
    final remove = widget.deleteTodo;
    if (remove == null || _writeBusy || !_current) return;
    setState(() {
      _writeBusy = true;
      _writeError = null;
    });
    try {
      await remove(todo.id);
      if (!_current) return;
      _removeTodo(todo.id);
    } on Object catch (error) {
      if (!_current) return;
      setState(() => _writeError = _writeMessage(error));
    } finally {
      if (mounted) setState(() => _writeBusy = false);
    }
  }

  String _writeMessage(Object error) {
    final failure = classifyGroupToolFailure(error);
    return switch (failure) {
      GroupToolFailure.conflict => '待办状态已变化，请刷新后重试',
      GroupToolFailure.denied => '宿主拒绝：仅创建者或群主可执行此操作',
      _ => groupToolFailureMessage(failure),
    };
  }

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      appBar: AppBar(
        title: const Text('群待办'),
        actions: [
          IconButton(
            key: const Key('todos-refresh'),
            tooltip: '刷新',
            icon: const Icon(Icons.refresh_rounded),
            onPressed: widget.listTodos == null || _reading || !_current
                ? null
                : _refresh,
          ),
        ],
      ),
      body: SafeArea(
        child: Center(
          child: ConstrainedBox(
            constraints: const BoxConstraints(maxWidth: 720),
            child: _body(context),
          ),
        ),
      ),
    );
  }

  Widget _body(BuildContext context) {
    if (_sessionLost || !_sessionGuard) {
      return _status(
        key: 'todos-session-invalidated',
        icon: Icons.lock_outline_rounded,
        title: '会话已变化，待办内容已隐藏',
        detail: '解锁或重新登录后请重新打开群工具。',
        tone: StatusTone.offline,
      );
    }
    if (widget.listTodos == null) {
      return _status(
        key: 'todos-unbound',
        icon: Icons.checklist_rounded,
        title: '当前未连接宿主',
        detail: '群待办需要连接宿主后使用，本页不会在本地记完成状态。',
        tone: StatusTone.offline,
      );
    }
    if (_reading && !_loaded) {
      return const Center(
        key: ValueKey('todos-loading'),
        child: JyBusyIndicator(label: '正在读取群待办'),
      );
    }
    if (_failure case final _TodoFailure failure) {
      return _status(
        key: 'todos-${failure.name}',
        icon: switch (failure) {
          _TodoFailure.denied => Icons.lock_outline_rounded,
          _TodoFailure.unavailable => Icons.cloud_off_rounded,
          _TodoFailure.malformed => Icons.error_outline_rounded,
        },
        title: switch (failure) {
          _TodoFailure.denied => '宿主拒绝或当前账号无权查看待办',
          _TodoFailure.unavailable => '暂时无法读取群待办',
          _TodoFailure.malformed => '待办响应无效，未显示任何条目',
        },
        detail: switch (failure) {
          _TodoFailure.denied => '请确认登录状态与群成员身份后重试。',
          _TodoFailure.unavailable => '请检查宿主连接后重试，不会自动重试。',
          _TodoFailure.malformed => '宿主响应不符合契约，本页不采用部分数据。',
        },
        tone: failure == _TodoFailure.unavailable
            ? StatusTone.offline
            : StatusTone.error,
        action: FilledButton.tonal(
          key: const Key('todos-retry'),
          onPressed: _reading ? null : _refresh,
          child: const Text('重新读取'),
        ),
      );
    }
    if (!_loaded) {
      return _status(
        key: 'todos-not-loaded',
        icon: Icons.checklist_rounded,
        title: '尚未读取群待办',
        detail: '点击下方按钮从宿主读取当前会话的待办。',
        action: FilledButton(
          key: const Key('todos-load'),
          onPressed: _refresh,
          child: const Text('读取待办'),
        ),
      );
    }
    return Column(
      children: [
        Padding(
          padding: const EdgeInsets.fromLTRB(
            JySpace.lg,
            JySpace.md,
            JySpace.lg,
            JySpace.sm,
          ),
          child: Row(
            children: [
              Expanded(
                child: SegmentedButton<String>(
                  style: const ButtonStyle(
                    visualDensity: VisualDensity.compact,
                  ),
                  segments: const [
                    ButtonSegment<String>(
                      value: 'open',
                      label: Text('进行中', key: Key('todos-filter-open')),
                    ),
                    ButtonSegment<String>(
                      value: 'done',
                      label: Text('已完成', key: Key('todos-filter-done')),
                    ),
                  ],
                  selected: {_filter},
                  onSelectionChanged: _reading
                      ? null
                      : (selection) => _setFilter(selection.first),
                ),
              ),
              const SizedBox(width: JySpace.sm),
              FilledButton.tonalIcon(
                key: const Key('todo-create'),
                onPressed: widget.createTodo == null ? null : _openCreate,
                icon: const Icon(Icons.add, size: 18),
                label: const Text('新建待办'),
              ),
            ],
          ),
        ),
        if (_writeError case final String message)
          Padding(
            padding: const EdgeInsets.fromLTRB(
              JySpace.lg,
              0,
              JySpace.lg,
              JySpace.sm,
            ),
            child: JyBanner(
              key: const Key('todo-write-error'),
              message: message,
              messageKey: const Key('todo-write-error-message'),
              onClose: () => setState(() => _writeError = null),
            ),
          ),
        Expanded(
          child: _todos.isEmpty
              ? _status(
                  key: 'todos-empty',
                  icon: _filter == 'open'
                      ? Icons.task_alt_rounded
                      : Icons.checklist_rounded,
                  title: _filter == 'open' ? '没有进行中的待办' : '没有已完成的待办',
                  detail: _filter == 'open'
                      ? '新建一条待办，指派给群成员一起完成。'
                      : '完成待办后会出现在这里。',
                )
              : ListView.separated(
                  key: const Key('todos-list'),
                  padding: const EdgeInsets.fromLTRB(
                    JySpace.lg,
                    JySpace.sm,
                    JySpace.lg,
                    JySpace.xl,
                  ),
                  itemCount: _todos.length,
                  separatorBuilder: (context, _) =>
                      groupOpenDivider(context),
                  itemBuilder: (context, index) {
                    final todo = _todos[index];
                    final creator =
                        widget.currentAccountId != null &&
                        todo.creatorId == widget.currentAccountId;
                    return _TodoCard(
                      key: ValueKey('todo-${todo.id}'),
                      todo: todo,
                      currentAccountId: widget.currentAccountId,
                      busy: _writeBusy,
                      onToggle: widget.setTodoStatus == null
                          ? null
                          : () => _toggle(todo),
                      onEdit: creator && widget.updateTodo != null
                          ? () => _openEdit(todo)
                          : null,
                      onDelete: creator && widget.deleteTodo != null
                          ? () => _delete(todo)
                          : null,
                    );
                  },
                ),
        ),
      ],
    );
  }

  Widget _status({
    required String key,
    required IconData icon,
    required String title,
    String? detail,
    StatusTone tone = StatusTone.empty,
    Widget? action,
  }) => StatusPanel(
    key: Key(key),
    icon: icon,
    title: title,
    detail: detail,
    tone: tone,
    action: action,
    fill: true,
  );
}

class _TodoCard extends StatelessWidget {
  const _TodoCard({
    super.key,
    required this.todo,
    required this.currentAccountId,
    required this.busy,
    this.onToggle,
    this.onEdit,
    this.onDelete,
  });

  final GroupTodo todo;
  final String? currentAccountId;
  final bool busy;
  final VoidCallback? onToggle;
  final VoidCallback? onEdit;
  final VoidCallback? onDelete;

  @override
  Widget build(BuildContext context) {
    final palette = JyPalette.of(context);
    final text = Theme.of(context).textTheme;
    final assignee = todo.assigneeAccountId;
    return GroupOpenRow(
      child: Row(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Checkbox(
            key: Key('todo-toggle-${todo.id}'),
            value: todo.done,
            onChanged: busy || onToggle == null ? null : (_) => onToggle!(),
          ),
          const SizedBox(width: JySpace.sm),
          Expanded(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              mainAxisSize: MainAxisSize.min,
              children: [
                Text(
                  todo.title,
                  style: text.titleMedium?.copyWith(
                    color: todo.done ? palette.text3 : palette.text1,
                    decoration: todo.done ? TextDecoration.lineThrough : null,
                  ),
                ),
                if (todo.note case final String note
                    when note.trim().isNotEmpty) ...[
                  const SizedBox(height: JySpace.xs),
                  Text(
                    note,
                    maxLines: 3,
                    overflow: TextOverflow.ellipsis,
                    style: text.bodySmall?.copyWith(color: palette.text2),
                  ),
                ],
                const SizedBox(height: JySpace.xs),
                Wrap(
                  spacing: JySpace.md,
                  runSpacing: JySpace.xs,
                  children: [
                    if (assignee != null)
                      Text(
                        assignee == currentAccountId ? '指派给我' : '指派给 $assignee',
                        style: text.labelSmall?.copyWith(
                          color: palette.text3,
                        ),
                      ),
                    if (todo.dueAt case final DateTime dueAt)
                      Text(
                        '截止 ${_formatUtc(dueAt)} UTC',
                        style: text.labelSmall?.copyWith(
                          color: palette.text3,
                          fontFeatures: JyTypography.tabularFigures,
                        ),
                      ),
                    if (todo.done && todo.completedBy != null)
                      Text(
                        '由 ${todo.completedBy} 完成',
                        style: text.labelSmall?.copyWith(
                          color: palette.text3,
                        ),
                      ),
                  ],
                ),
              ],
            ),
          ),
          if (onEdit != null)
            IconButton(
              key: Key('todo-edit-${todo.id}'),
              tooltip: '编辑待办',
              icon: const Icon(Icons.edit_outlined),
              onPressed: busy ? null : onEdit,
            ),
          if (onDelete != null)
            IconButton(
              key: Key('todo-delete-${todo.id}'),
              tooltip: '删除待办',
              icon: const Icon(Icons.delete_outline_rounded),
              onPressed: busy ? null : onDelete,
            ),
        ],
      ),
    );
  }
}

String _formatUtc(DateTime value) =>
    value.toUtc().toIso8601String().substring(0, 16).replaceFirst('T', ' ');

_TodoFailure _failureOf(Object error) => switch (classifyGroupToolFailure(
  error,
)) {
  GroupToolFailure.denied => _TodoFailure.denied,
  GroupToolFailure.malformed => _TodoFailure.malformed,
  _ => _TodoFailure.unavailable,
};

// ---------------------------------------------------------------------------
// 新建 / 编辑表单
// ---------------------------------------------------------------------------

enum _TodoFormMode { create, edit }

class _TodoFormDialog extends StatefulWidget {
  const _TodoFormDialog({
    required this.mode,
    required this.submit,
    required this.sessionCurrent,
    this.initial,
    this.now,
  });

  final _TodoFormMode mode;
  final GroupTodo? initial;
  final TodoCreator submit;
  final bool Function() sessionCurrent;
  final DateTime Function()? now;

  @override
  State<_TodoFormDialog> createState() => _TodoFormDialogState();
}

class _TodoFormDialogState extends State<_TodoFormDialog> {
  late final TextEditingController _title;
  late final TextEditingController _note;
  late final TextEditingController _assignee;
  DateTime? _dueAt;
  bool _busy = false;
  String? _error;

  bool get _current => mounted && widget.sessionCurrent();

  bool get _editing => widget.mode == _TodoFormMode.edit;

  @override
  void initState() {
    super.initState();
    final initial = widget.initial;
    _title = TextEditingController(text: initial?.title ?? '');
    _note = TextEditingController(text: initial?.note ?? '');
    _assignee = TextEditingController(
      text: initial?.assigneeAccountId ?? '',
    );
    _dueAt = initial?.dueAt;
  }

  @override
  void dispose() {
    _title.dispose();
    _note.dispose();
    _assignee.dispose();
    super.dispose();
  }

  Future<void> _pickDue() async {
    final now = (widget.now?.call() ?? DateTime.now()).toLocal();
    final date = await showDatePicker(
      context: context,
      initialDate: now.add(const Duration(days: 1)),
      firstDate: DateTime(now.year, now.month, now.day),
      lastDate: now.add(const Duration(days: 365)),
      helpText: '选择截止日期',
    );
    if (!mounted || date == null) return;
    final time = await showTimePicker(
      context: context,
      initialTime: const TimeOfDay(hour: 20, minute: 0),
      helpText: '选择截止时间',
    );
    if (!mounted) return;
    setState(
      () => _dueAt = DateTime(
        date.year,
        date.month,
        date.day,
        time?.hour ?? 20,
        time?.minute ?? 0,
      ).toUtc(),
    );
  }

  Future<void> _submit() async {
    if (_busy || !_current) return;
    final title = _title.text.trim();
    final note = _note.text.trim();
    final assignee = _assignee.text.trim();
    if (title.isEmpty || title.length > 200) {
      setState(() => _error = '标题须为 1–200 个字符');
      return;
    }
    if (note.length > 1000) {
      setState(() => _error = '备注不能超过 1000 个字符');
      return;
    }
    setState(() {
      _busy = true;
      _error = null;
    });
    try {
      final todo = await widget.submit(
        title: title,
        note: note.isEmpty ? null : note,
        assigneeAccountId: assignee.isEmpty ? null : assignee,
        dueAt: _dueAt,
      );
      if (!_current) return;
      if (mounted) Navigator.of(context).pop(todo);
    } on Object catch (error) {
      if (!_current) return;
      setState(() {
        _error = switch (classifyGroupToolFailure(error)) {
          GroupToolFailure.unavailable =>
            '宿主未连接或响应未知，待办可能已保存，请刷新确认',
          GroupToolFailure.rateLimited => '请求过于频繁，请稍后重试',
          GroupToolFailure.budgetExhausted => '额度不足',
          GroupToolFailure.internal => '宿主内部错误，请稍后重试',
          GroupToolFailure.invalid => '宿主拒绝：参数无效或指派成员不是本群成员',
          GroupToolFailure.conflict => '宿主拒绝：待办状态冲突',
          GroupToolFailure.denied => '宿主拒绝：仅创建者或群主可编辑',
          GroupToolFailure.malformed => '宿主响应无效，未采用任何结果',
        };
      });
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  @override
  Widget build(BuildContext context) {
    final palette = JyPalette.of(context);
    final text = Theme.of(context).textTheme;
    return Dialog(
      key: Key(_editing ? 'todo-edit-dialog' : 'todo-create-dialog'),
      insetPadding: const EdgeInsets.all(JySpace.lg),
      child: ConstrainedBox(
        constraints: const BoxConstraints(maxWidth: 560, maxHeight: 640),
        child: SingleChildScrollView(
          padding: const EdgeInsets.all(JySpace.xl),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            mainAxisSize: MainAxisSize.min,
            children: [
              Text(_editing ? '编辑待办' : '新建待办', style: text.titleLarge),
              const SizedBox(height: JySpace.md),
              TextField(
                key: const Key('todo-title'),
                controller: _title,
                maxLength: 200,
                decoration: const InputDecoration(
                  labelText: '标题',
                  hintText: '例如：买水果',
                ),
              ),
              const SizedBox(height: JySpace.sm),
              TextField(
                key: const Key('todo-note'),
                controller: _note,
                maxLength: 1000,
                minLines: 1,
                maxLines: 3,
                decoration: const InputDecoration(
                  labelText: '备注（可选）',
                ),
              ),
              const SizedBox(height: JySpace.sm),
              TextField(
                key: const Key('todo-assignee'),
                controller: _assignee,
                maxLength: 64,
                decoration: const InputDecoration(
                  labelText: '指派成员账号（可选）',
                  helperText: '本阶段没有成员目录接口，只能填写已知账号 ID；由宿主复核是否为本群成员。',
                  helperMaxLines: 3,
                ),
              ),
              Row(
                children: [
                  Expanded(
                    child: Text(
                      _dueAt == null
                          ? '截止时间：不设置'
                          : '截止时间：${_formatUtc(_dueAt!)} UTC',
                      style: text.bodySmall?.copyWith(color: palette.text2),
                    ),
                  ),
                  TextButton(
                    key: const Key('todo-due'),
                    onPressed: _busy ? null : _pickDue,
                    child: const Text('选择截止'),
                  ),
                ],
              ),
              if (_error case final String message) ...[
                const SizedBox(height: JySpace.sm),
                JyBanner(
                  key: const Key('todo-form-error'),
                  message: message,
                  messageKey: const Key('todo-form-error-message'),
                ),
              ],
              const SizedBox(height: JySpace.lg),
              Row(
                mainAxisAlignment: MainAxisAlignment.end,
                children: [
                  TextButton(
                    key: const Key('todo-cancel'),
                    onPressed: _busy
                        ? null
                        : () => Navigator.of(context).pop(),
                    child: const Text('取消'),
                  ),
                  const SizedBox(width: JySpace.sm),
                  FilledButton(
                    key: const Key('todo-submit'),
                    onPressed: _busy ? null : _submit,
                    child: Text(_busy ? '保存中…' : _editing ? '保存修改' : '创建待办'),
                  ),
                ],
              ),
            ],
          ),
        ),
      ),
    );
  }
}
