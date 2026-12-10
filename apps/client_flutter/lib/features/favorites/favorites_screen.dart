import 'dart:async';

import 'package:material_ui/material_ui.dart';

import '../../app/runtime.dart';
import '../../app/shell_view_model.dart';
import '../../app/status_panel.dart';
import '../../net/favorites_api.dart';
import '../../net/host_connection.dart';
import '../../ui/ui.dart';

/// The current account's host favorites with create, tags/note edit and delete.
/// Every write goes to the host and the list is re-read afterwards; nothing is
/// patched into the visible list locally.
class FavoritesScreen extends StatefulWidget {
  const FavoritesScreen._(this._scope);

  static bool canOpen(ShellViewModel model) =>
      model is ClientRuntime &&
      model.connection != null &&
      model.authenticated &&
      !model.locked &&
      model.connectedAccountId != null &&
      model.ownAiSessionContext != null;

  static void open(BuildContext context, ShellViewModel model) {
    if (!context.mounted ||
        ModalRoute.of(context)?.isCurrent != true ||
        model is! ClientRuntime ||
        !canOpen(model)) {
      return;
    }
    final scope = _FavoritesScope(
      model,
      model.connection!,
      model.connectedAccountId!,
      model.ownAiSessionContext!,
    );
    unawaited(Navigator.of(context).push<void>(_FavoritesRoute(scope)));
  }

  final _FavoritesScope _scope;

  @override
  State<FavoritesScreen> createState() => _FavoritesScreenState();
}

/// Start listening at the tap (not the first frame of the pushed route). A
/// transient lock/switch still makes that route unusable after it ends.
class _FavoritesScope extends ChangeNotifier {
  _FavoritesScope(this._model, this.connection, this._account, this._epoch) {
    _model.addListener(_onSessionChanged);
  }

  final ClientRuntime _model;
  final HostConnection connection;
  final String _account;
  final Object _epoch;
  final cancellation = HostReadCancellation();
  bool _invalidated = false;

  bool get current =>
      !_invalidated &&
      _model.authenticated &&
      !_model.locked &&
      _model.connectedAccountId == _account &&
      _model.ownAiSessionContext == _epoch &&
      identical(_model.connection, connection);

  void _onSessionChanged() {
    if (!current) invalidate();
  }

  void invalidate() {
    if (_invalidated) return;
    _invalidated = true;
    cancellation.cancel();
    notifyListeners();
  }

  @override
  void dispose() {
    _model.removeListener(_onSessionChanged);
    cancellation.cancel();
    super.dispose();
  }
}

class _FavoritesRoute extends MaterialPageRoute<void> {
  _FavoritesRoute(this._scope)
    : super(
        allowSnapshotting: false,
        builder: (_) => FavoritesScreen._(_scope),
      );

  final _FavoritesScope _scope;

  @override
  void didChangeNext(Route<dynamic>? nextRoute) {
    super.didChangeNext(nextRoute);
    if (nextRoute != null) {
      guardObserverCallback('favorites route didChangeNext', _scope.invalidate);
    }
  }

  @override
  void didComplete(void result) {
    guardObserverCallback('favorites route didComplete', _scope.invalidate);
    super.didComplete(null);
  }

  @override
  void dispose() {
    guardObserverCallback('favorites route dispose', _scope.dispose);
    super.dispose();
  }
}

List<String> _splitTags(String raw) => [
  for (final part in raw.split(RegExp(r'[,，]')))
    if (part.trim().isNotEmpty) part.trim(),
];

class _FavoritesScreenState extends State<FavoritesScreen> {
  FavoritesOutcome? _outcome;
  bool _submitted = false;

  // Inline forms only: pushing a dialog route would cover this route and
  // invalidate its session scope.
  bool _showCreate = false;
  FavoriteCreateKind _createKind = FavoriteCreateKind.text;
  final _createTitle = TextEditingController();
  final _createContent = TextEditingController();
  final _createTags = TextEditingController();
  final _createNote = TextEditingController();
  String? _editingId;
  final _editTags = TextEditingController();
  final _editNote = TextEditingController();
  String? _confirmDeleteId;

  _FavoritesScope get _scope => widget._scope;
  bool get _current =>
      mounted && _scope.current && ModalRoute.of(context)?.isCurrent == true;

  @override
  void initState() {
    super.initState();
    _scope.addListener(_clear);
  }

  @override
  void dispose() {
    _scope.removeListener(_clear);
    for (final controller in [
      _createTitle,
      _createContent,
      _createTags,
      _createNote,
      _editTags,
      _editNote,
    ]) {
      controller.dispose();
    }
    super.dispose();
  }

  void _clear() => setState(() => _outcome = null);

  Future<void> _load() async {
    if (!_current || _submitted) return;
    setState(() => _submitted = true);
    final outcome = await FavoritesApi(_scope.connection)
        .readFavorites(cancellation: _scope.cancellation);
    if (!_current) return;
    setState(() => _outcome = outcome);
  }

  /// Re-read after an accepted write. The host stays the authority.
  Future<void> _reload() async {
    if (!_current) return;
    final outcome = await FavoritesApi(_scope.connection)
        .readFavorites(cancellation: _scope.cancellation);
    if (!_current) return;
    setState(() => _outcome = outcome);
  }

  String? _writeMessage(FavoriteSaveOutcome outcome) => switch (outcome) {
    FavoriteSaveOutcome.saved => null,
    FavoriteSaveOutcome.rejected => '宿主拒绝了这个操作。',
    FavoriteSaveOutcome.unknown => '结果未确认，请重新读取收藏核对。',
    FavoriteSaveOutcome.cancelled => '页面已失效，操作未发出。',
  };

  Future<bool> _afterWrite(FavoriteSaveOutcome outcome) async {
    final message = _writeMessage(outcome);
    if (message != null) {
      if (mounted) {
        ScaffoldMessenger.of(
          context,
        ).showSnackBar(SnackBar(content: Text(message)));
      }
      return false;
    }
    await _reload();
    return true;
  }

  Future<void> _submitCreate() async {
    if (!_current) return;
    final tags = _splitTags(_createTags.text);
    final outcome = await FavoritesApi(_scope.connection).create(
      kind: _createKind,
      title: _createTitle.text.trim().isEmpty ? null : _createTitle.text.trim(),
      content: _createContent.text,
      tags: tags.isEmpty ? null : tags,
      note: _createNote.text.trim().isEmpty ? null : _createNote.text.trim(),
    );
    if (!_current) return;
    if (await _afterWrite(outcome)) {
      setState(() {
        _showCreate = false;
        _createKind = FavoriteCreateKind.text;
        _createTitle.clear();
        _createContent.clear();
        _createTags.clear();
        _createNote.clear();
      });
    }
  }

  Future<void> _submitEdit(FavoriteSummary item) async {
    if (!_current) return;
    final tags = _splitTags(_editTags.text);
    final outcome = await FavoritesApi(_scope.connection).updateMeta(
      favoriteId: item.id,
      tags: tags.isEmpty ? null : tags,
      note: _editNote.text.trim().isEmpty ? null : _editNote.text.trim(),
    );
    if (!_current) return;
    if (await _afterWrite(outcome)) {
      setState(() => _editingId = null);
    }
  }

  Future<void> _confirmDelete(FavoriteSummary item) async {
    if (!_current) return;
    final outcome = await FavoritesApi(_scope.connection)
        .remove(favoriteId: item.id);
    if (!_current) return;
    if (await _afterWrite(outcome)) {
      setState(() => _confirmDeleteId = null);
    }
  }

  void _startEdit(FavoriteSummary item) {
    if (!_current) return;
    _editTags.text = item.tags.join(', ');
    _editNote.text = item.note ?? '';
    setState(() {
      _editingId = item.id;
      _confirmDeleteId = null;
    });
  }

  @override
  Widget build(BuildContext context) => Scaffold(
    appBar: AppBar(title: const Text('我的收藏')),
    body: SafeArea(
      child: Center(
        child: ConstrainedBox(
          constraints: const BoxConstraints(maxWidth: 720),
          child: _list(),
        ),
      ),
    ),
  );

  Widget _list() {
    final outcome = _outcome;
    final favorites = outcome is FavoritesLoaded
        ? outcome.favorites
        : <FavoriteSummary>[];
    return ListView.builder(
      padding: const EdgeInsets.fromLTRB(
        JySpace.lg,
        JySpace.md,
        JySpace.lg,
        JySpace.x5,
      ),
      itemCount: favorites.length + 1,
      itemBuilder: (context, index) => index == 0
          ? _header(context, outcome, favorites)
          : Column(
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                if (index > 1)
                  Divider(
                    height: 1,
                    thickness: 1,
                    color: JyPalette.of(context).hairline,
                  ),
                JyEntrance(
                  index: index - 1,
                  child: _FavoriteTile(
                    favorites[index - 1],
                    actions: _actionsFor(favorites[index - 1]),
                  ),
                ),
              ],
            ),
    );
  }

  Widget _actionsFor(FavoriteSummary item) {
    if (_editingId == item.id) {
      return Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          TextField(
            key: const Key('favorite-edit-tags'),
            controller: _editTags,
            decoration: const InputDecoration(labelText: '标签（逗号分隔，留空清除）'),
          ),
          TextField(
            key: const Key('favorite-edit-note'),
            controller: _editNote,
            minLines: 2,
            maxLines: 6,
            decoration: const InputDecoration(labelText: '备注（留空清除）'),
          ),
          Row(
            mainAxisAlignment: MainAxisAlignment.end,
            children: [
              TextButton(
                key: const Key('favorite-edit-cancel'),
                onPressed: () => setState(() => _editingId = null),
                child: const Text('取消'),
              ),
              const SizedBox(width: JySpace.sm),
              FilledButton(
                key: const Key('favorite-edit-submit'),
                onPressed: () => _submitEdit(item),
                child: const Text('保存'),
              ),
            ],
          ),
        ],
      );
    }
    if (_confirmDeleteId == item.id) {
      return Row(
        mainAxisAlignment: MainAxisAlignment.end,
        children: [
          const Expanded(
            child: Text('删除后无法恢复；宿主删除成功后本列表会重新读取。'),
          ),
          TextButton(
            key: const Key('favorite-delete-cancel'),
            onPressed: () => setState(() => _confirmDeleteId = null),
            child: const Text('取消'),
          ),
          const SizedBox(width: JySpace.sm),
          FilledButton(
            key: const Key('favorite-delete-confirm'),
            onPressed: () => _confirmDelete(item),
            child: const Text('确认删除'),
          ),
        ],
      );
    }
    return Row(
      mainAxisAlignment: MainAxisAlignment.end,
      children: [
        TextButton(
          key: Key('edit-favorite-${item.id}'),
          onPressed: () => _startEdit(item),
          child: const Text('编辑标签备注'),
        ),
        const SizedBox(width: JySpace.sm),
        TextButton(
          key: Key('delete-favorite-${item.id}'),
          onPressed: () => setState(() {
            _confirmDeleteId = item.id;
            _editingId = null;
          }),
          child: const Text('删除'),
        ),
      ],
    );
  }

  Widget _createForm() => Column(
    crossAxisAlignment: CrossAxisAlignment.stretch,
    children: [
      Wrap(
        spacing: JySpace.sm,
        children: [
          for (final kind in FavoriteCreateKind.values)
            ChoiceChip(
              key: Key('favorite-kind-${kind.name}'),
              label: Text(
                switch (kind) {
                  FavoriteCreateKind.text => '文本',
                  FavoriteCreateKind.link => '链接',
                  FavoriteCreateKind.file => '文件',
                },
              ),
              selected: _createKind == kind,
              onSelected: (_) => setState(() => _createKind = kind),
            ),
        ],
      ),
      TextField(
        key: const Key('favorite-title'),
        controller: _createTitle,
        decoration: const InputDecoration(labelText: '标题（可选）'),
      ),
      TextField(
        key: const Key('favorite-content'),
        controller: _createContent,
        minLines: 2,
        maxLines: 6,
        decoration: const InputDecoration(labelText: '内容'),
      ),
      TextField(
        key: const Key('favorite-tags'),
        controller: _createTags,
        decoration: const InputDecoration(labelText: '标签（逗号分隔，可选）'),
      ),
      TextField(
        key: const Key('favorite-note'),
        controller: _createNote,
        decoration: const InputDecoration(labelText: '备注（可选）'),
      ),
      Row(
        mainAxisAlignment: MainAxisAlignment.end,
        children: [
          TextButton(
            key: const Key('favorite-cancel'),
            onPressed: () => setState(() => _showCreate = false),
            child: const Text('取消'),
          ),
          const SizedBox(width: JySpace.sm),
          FilledButton(
            key: const Key('favorite-submit'),
            onPressed: _submitCreate,
            child: const Text('保存'),
          ),
        ],
      ),
    ],
  );

  Widget _header(
    BuildContext context,
    FavoritesOutcome? outcome,
    List<FavoriteSummary> favorites,
  ) {
    final palette = JyPalette.of(context);
    final Widget state;
    if (!_current) {
      state = _status(
        context,
        'favorites-invalidated',
        '已离开此页面或当前会话已变化。请返回后重新打开收藏。',
        Icons.lock_outline_rounded,
      );
    } else if (!_submitted) {
      state = Align(
        key: const ValueKey('favorites-not-loaded'),
        alignment: AlignmentDirectional.centerStart,
        child: FilledButton.icon(
          key: const Key('load-favorites'),
          onPressed: _load,
          icon: const Icon(Icons.bookmark_outline),
          label: const Text('读取收藏'),
        ),
      );
    } else if (outcome == null) {
      state = const Padding(
        key: ValueKey('favorites-loading'),
        padding: EdgeInsets.symmetric(vertical: JySpace.md),
        child: JyBusyIndicator(label: '正在读取收藏', linear: true),
      );
    } else if (outcome is FavoritesDenied) {
      state = _status(
        context,
        'favorites-denied',
        '宿主拒绝读取收藏。请确认登录后重新打开。',
        Icons.lock_outline_rounded,
      );
    } else if (outcome is FavoritesUnavailable) {
      state = _status(
        context,
        'favorites-unavailable',
        '暂时无法读取收藏。请检查连接后重新打开。',
        Icons.cloud_off_rounded,
      );
    } else if (outcome is FavoritesMalformed) {
      state = _status(
        context,
        'favorites-malformed',
        '收藏响应无效或过大，未显示任何条目。',
        Icons.error_outline_rounded,
      );
    } else if (favorites.isEmpty) {
      state = _status(
        context,
        'favorites-empty',
        '宿主没有返回当前可见的收藏。',
        Icons.bookmark_border_rounded,
      );
    } else {
      state = const SizedBox.shrink(key: ValueKey('favorites-loaded'));
    }
    return Padding(
      padding: const EdgeInsets.only(bottom: JySpace.md),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        mainAxisSize: MainAxisSize.min,
        children: [
          Text(
            '显示宿主返回的当前可见收藏；可新建、编辑标签备注或删除，不会打开消息、链接或文件。',
            style: Theme.of(context).textTheme.bodySmall
                ?.copyWith(color: palette.text3),
          ),
          const SizedBox(height: JySpace.md),
          if (_current && _showCreate) _createForm(),
          if (_current && !_showCreate)
            Align(
              alignment: AlignmentDirectional.centerStart,
              child: FilledButton.icon(
                key: const Key('new-favorite'),
                onPressed: () => setState(() => _showCreate = true),
                icon: const Icon(Icons.add),
                label: const Text('新建收藏'),
              ),
            ),
          if (_current) const SizedBox(height: JySpace.md),
          JySwitcher(child: state),
        ],
      ),
    );
  }

  Widget _status(
    BuildContext context,
    String key,
    String message,
    IconData icon,
  ) => Semantics(
    liveRegion: true,
    child: StatusPanel(key: Key(key), icon: icon, title: message),
  );
}

class _FavoriteTile extends StatefulWidget {
  const _FavoriteTile(this.item, {required this.actions});

  final FavoriteSummary item;
  final Widget actions;

  @override
  State<_FavoriteTile> createState() => _FavoriteTileState();
}

class _FavoriteTileState extends State<_FavoriteTile> {
  bool _expanded = false;

  static (IconData, String) _kind(FavoriteKind kind) => switch (kind) {
    FavoriteKind.message => (Icons.chat_bubble_outline, '消息收藏'),
    FavoriteKind.text => (Icons.notes, '文本收藏'),
    FavoriteKind.link => (Icons.link, '链接收藏'),
    FavoriteKind.file => (Icons.insert_drive_file_outlined, '文件收藏'),
  };

  @override
  Widget build(BuildContext context) {
    final item = widget.item;
    final palette = JyPalette.of(context);
    final text = Theme.of(context).textTheme;
    final (icon, label) = _kind(item.kind);
    final time = item.createdAt
        .toIso8601String()
        .substring(0, 16)
        .replaceFirst('T', ' ');
    final preview = switch (item.kind) {
      FavoriteKind.message || FavoriteKind.text => item.preview,
      _ => null,
    };
    final expandable = preview != null;
    final body = Padding(
      padding: const EdgeInsets.symmetric(vertical: JySpace.lg),
      child: Row(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          JyIconTile(icon: icon, color: palette.signal),
          const SizedBox(width: JySpace.md),
          Expanded(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              mainAxisSize: MainAxisSize.min,
              children: [
                Text(
                  item.title ?? label,
                  maxLines: 2,
                  overflow: TextOverflow.ellipsis,
                  style: text.titleMedium?.copyWith(color: palette.text1),
                ),
                const SizedBox(height: JySpace.xs),
                Text(
                  item.title == null ? '$time UTC' : '$label · $time UTC',
                  style: text.bodySmall?.copyWith(
                    color: palette.text3,
                    fontFeatures: JyTypography.tabularFigures,
                  ),
                ),
                if (preview != null) ...[
                  const SizedBox(height: JySpace.sm),
                  AnimatedSize(
                    duration: JyMotion.of(context, JyDurations.standard),
                    curve: JyCurves.enter,
                    alignment: AlignmentDirectional.topStart,
                    child: Text(
                      preview,
                      maxLines: _expanded ? null : 3,
                      overflow: _expanded
                          ? TextOverflow.visible
                          : TextOverflow.ellipsis,
                      style: text.bodyMedium?.copyWith(color: palette.text2),
                    ),
                  ),
                ],
              ],
            ),
          ),
          if (expandable) ...[
            const SizedBox(width: JySpace.sm),
            JyChevron(expanded: _expanded),
          ],
        ],
      ),
    );
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        if (expandable)
          JyPressable(
            borderRadius: BorderRadius.circular(JyRadius.md),
            onTap: () => setState(() => _expanded = !_expanded),
            child: body,
          )
        else
          body,
        widget.actions,
      ],
    );
  }
}
