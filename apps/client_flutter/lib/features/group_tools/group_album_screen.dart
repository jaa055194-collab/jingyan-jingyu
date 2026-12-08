import 'dart:async';
import 'dart:io';
import 'dart:typed_data';

import 'package:jingyu_core/jingyu_core.dart';
import 'package:jingyu_protocol/jingyu_protocol.dart';
import 'package:material_ui/material_ui.dart';

import '../../app/runtime.dart';
import '../../app/shell_view_model.dart';
import '../../app/status_panel.dart';
import '../../attachments/attachment_content.dart';
import '../../net/attachment_send_flow.dart';
import '../../net/attachment_upload_api.dart';
import '../../net/group_media_api.dart';
import '../../net/host_connection.dart';
import '../../platform/native_platform.dart';
import '../../ui/ui.dart';

/// 读取当前群的相册条目（宿主投影）。
typedef GroupAlbumLoader = Future<List<GroupAlbumItem>> Function();

/// 读取一张相册图片的有界字节。
typedef GroupAlbumImageReader = Future<Uint8List> Function(String itemId);

/// 选择并上传一张图片，成功后登记到群相册；用户取消返回 null。
typedef GroupAlbumAdder = Future<GroupAlbumItem?> Function({
  required String caption,
});

/// 删除一条相册条目（上传者或群主）。
typedef GroupAlbumDeleter = Future<void> Function(String itemId);

enum _AlbumFailure {
  denied,
  offline,
  rateLimited,
  budgetExhausted,
  internal,
  malformed,
}

/// 群相册（FR-24 / FR-29）。网格只渲染宿主返回的条目与字节。
///
/// * 上传 = 平台选择器 → 既有分片上传（kind=image）→ `POST album`；只有宿主
///   回执后才插入网格。
/// * 删除 = 上传者或群主，宿主确认后移除；失败保留条目并如实提示。
/// * 离线/无权/响应无效/空态是分开的诚实状态；锁屏或连接变化后不再发布
///   任何已解密内容。
class GroupAlbumScreen extends StatefulWidget {
  const GroupAlbumScreen({
    super.key,
    required this.conversationId,
    this.myAccountId,
    this.canModerate = false,
    this.loadItems,
    this.readImage,
    this.addImage,
    this.deleteItem,
    this.sessionContext,
    this.sessionChanges,
  });

  final String conversationId;

  /// 当前登录账号；只有上传者本人（或群主）看到删除入口。
  final String? myAccountId;

  /// 当前账号是否为群主（可删除任何条目）。
  final bool canModerate;

  /// 宿主相册读取；null 表示当前没有可用连接，页面显示诚实的未连接态。
  final GroupAlbumLoader? loadItems;
  final GroupAlbumImageReader? readImage;
  final GroupAlbumAdder? addImage;
  final GroupAlbumDeleter? deleteItem;

  /// 打开时的会话身份；变化后清空已加载内容（同账号解锁后旧回执也不再
  /// 生效）。与 `MomentsScreen` 的会话契约一致。
  final Object? Function()? sessionContext;
  final Listenable? sessionChanges;

  @override
  State<GroupAlbumScreen> createState() => _GroupAlbumScreenState();
}

class _GroupAlbumScreenState extends State<GroupAlbumScreen> {
  List<GroupAlbumItem>? _items;
  bool _loading = false;
  _AlbumFailure? _failure;
  String? _notice;
  bool _adding = false;
  final Set<String> _deleting = <String>{};

  late final Object? _openingContext;
  late final Listenable? _sessionChanges;
  bool _sessionInvalid = false;
  bool _sessionMatchedOnInit = true;

  bool get _sessionMatches =>
      !_sessionInvalid &&
      (widget.sessionContext == null
          ? _sessionChanges == null
          : _sessionMatchedOnInit &&
                widget.sessionContext!() == _openingContext);

  bool get _canLoad =>
      widget.loadItems != null && _sessionMatches && !_loading;

  bool get _canAdd =>
      widget.addImage != null && _sessionMatches && !_adding && !_loading;

  bool _canDelete(GroupAlbumItem item) =>
      widget.deleteItem != null &&
      _sessionMatches &&
      !_deleting.contains(item.id) &&
      ((widget.myAccountId != null && item.uploaderId == widget.myAccountId) ||
          widget.canModerate);

  @override
  void initState() {
    super.initState();
    _openingContext = widget.sessionContext?.call();
    _sessionMatchedOnInit =
        widget.sessionContext == null || _openingContext != null;
    _sessionChanges = widget.sessionChanges;
    _sessionChanges?.addListener(_onSessionChanged);
    unawaited(_load());
  }

  @override
  void didUpdateWidget(GroupAlbumScreen oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (!identical(oldWidget.sessionChanges, widget.sessionChanges) ||
        !_sessionMatches) {
      _invalidateSession();
    }
  }

  @override
  void dispose() {
    _sessionChanges?.removeListener(_onSessionChanged);
    super.dispose();
  }

  void _onSessionChanged() {
    if (mounted && !_sessionMatches) _invalidateSession();
  }

  void _invalidateSession() {
    if (_sessionInvalid) return;
    setState(() {
      _sessionInvalid = true;
      _items = null;
      _loading = false;
      _failure = null;
      _notice = null;
      _adding = false;
      _deleting.clear();
    });
  }

  _AlbumFailure _classify(Object error) {
    if (error is! HostRequestException) return _AlbumFailure.malformed;
    return switch (error.failure.code) {
      FailureCode.unauthenticated ||
      FailureCode.forbidden ||
      FailureCode.notFound => _AlbumFailure.denied,
      FailureCode.unavailable ||
      FailureCode.modelUnavailable => _AlbumFailure.offline,
      FailureCode.rateLimited => _AlbumFailure.rateLimited,
      FailureCode.budgetExhausted => _AlbumFailure.budgetExhausted,
      FailureCode.internal => _AlbumFailure.internal,
      _ => _AlbumFailure.malformed,
    };
  }

  Future<void> _load() async {
    final loader = widget.loadItems;
    if (loader == null || !_sessionMatches || _loading) return;
    setState(() {
      _loading = true;
      _failure = null;
    });
    try {
      final items = await loader();
      if (!mounted || !_sessionMatches) return;
      setState(() {
        _items = items;
        _loading = false;
      });
    } on HostRequestException catch (error) {
      if (!mounted || !_sessionMatches) return;
      setState(() {
        _loading = false;
        _failure = _classify(error);
      });
    } catch (_) {
      if (!mounted || !_sessionMatches) return;
      setState(() {
        _loading = false;
        _failure = _AlbumFailure.malformed;
      });
    }
  }

  Future<void> _add() async {
    final adder = widget.addImage;
    if (adder == null || !_canAdd) return;
    final added = await showJyDialog<GroupAlbumItem>(
      context: context,
      barrierDismissible: false,
      builder: (_) => _AlbumAddDialog(
        adder: adder,
        sessionIsCurrent: () => _sessionMatches,
      ),
    );
    if (added == null || !mounted || !_sessionMatches) return;
    setState(() {
      _items = <GroupAlbumItem>[added, ...?_items];
      _notice = '图片已添加到群相册';
    });
  }

  Future<void> _delete(GroupAlbumItem item) async {
    final deleter = widget.deleteItem;
    if (deleter == null || !_canDelete(item)) return;
    final confirmed = await showJyDialog<bool>(
      context: context,
      builder: (dialogContext) => AlertDialog(
        title: const Text('删除这张图片？'),
        content: const Text('将从群相册移除该图片并删除宿主上的附件，此操作不可撤销。'),
        actions: <Widget>[
          TextButton(
            key: const Key('album-delete-cancel'),
            onPressed: () => Navigator.of(dialogContext).pop(false),
            child: const Text('取消'),
          ),
          FilledButton(
            key: const Key('album-delete-confirm'),
            onPressed: () => Navigator.of(dialogContext).pop(true),
            child: const Text('删除'),
          ),
        ],
      ),
    );
    if (confirmed != true || !mounted || !_sessionMatches) return;
    setState(() => _deleting.add(item.id));
    try {
      await deleter(item.id);
      if (!mounted || !_sessionMatches) return;
      setState(() {
        _items = <GroupAlbumItem>[
          ...?_items?.where((row) => row.id != item.id),
        ];
        _notice = '已从群相册移除';
      });
    } on HostRequestException catch (error) {
      if (!mounted || !_sessionMatches) return;
      setState(() => _notice = _writeFailureMessage(error));
    } catch (_) {
      if (!mounted || !_sessionMatches) return;
      setState(() => _notice = '删除失败：宿主响应无效');
    } finally {
      if (mounted) setState(() => _deleting.remove(item.id));
    }
  }

  Future<void> _openFullScreen(GroupAlbumItem item) async {
    final reader = widget.readImage;
    if (reader == null) return;
    final bytes = await _readBytes(reader, item.id);
    if (bytes == null || !mounted || !_sessionMatches) return;
    await showJyDialog<void>(
      context: context,
      builder: (dialogContext) => Dialog(
        key: const Key('album-fullscreen'),
        // A photo viewer is not a text dialog: opt out of the theme's shared
        // width cap and the default insets so the image fills the viewport.
        insetPadding: EdgeInsets.zero,
        constraints: const BoxConstraints.expand(),
        clipBehavior: Clip.antiAlias,
        child: Stack(
          fit: StackFit.expand,
          children: <Widget>[
            InteractiveViewer(
              maxScale: 4,
              minScale: 1,
              child: Image.memory(
                bytes,
                fit: BoxFit.contain,
                gaplessPlayback: true,
                errorBuilder: (_, _, _) => const Padding(
                  padding: EdgeInsets.all(JySpace.xxl),
                  child: Text('图片不可显示'),
                ),
              ),
            ),
            PositionedDirectional(
              top: JySpace.sm,
              end: JySpace.sm,
              child: IconButton(
                key: const Key('album-fullscreen-close'),
                tooltip: '关闭',
                onPressed: () => Navigator.of(dialogContext).pop(),
                icon: const Icon(Icons.close_rounded),
              ),
            ),
          ],
        ),
      ),
    );
  }

  Future<Uint8List?> _readBytes(
    GroupAlbumImageReader reader,
    String itemId,
  ) async {
    try {
      final bytes = await reader(itemId);
      if (!mounted || !_sessionMatches) return null;
      return bytes;
    } on HostRequestException catch (error) {
      if (!mounted || !_sessionMatches) return null;
      setState(() => _notice = _writeFailureMessage(error));
    } catch (_) {
      if (!mounted || !_sessionMatches) return null;
      setState(() => _notice = '图片读取失败：宿主响应无效');
    }
    return null;
  }

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      appBar: AppBar(
        title: const Text('群相册'),
        actions: <Widget>[
          IconButton(
            key: const Key('album-refresh'),
            tooltip: '刷新',
            onPressed: _canLoad ? _load : null,
            icon: const Icon(Icons.refresh_rounded),
          ),
        ],
      ),
      body: SafeArea(
        child: Center(
          child: ConstrainedBox(
            constraints: const BoxConstraints(maxWidth: 720),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: <Widget>[
                if (_notice case final String message)
                  Padding(
                    padding: const EdgeInsetsDirectional.fromSTEB(
                      JySpace.lg,
                      JySpace.sm,
                      JySpace.lg,
                      0,
                    ),
                    child: JyBanner(
                      key: const Key('album-notice'),
                      message: message,
                      kind: JyBannerKind.info,
                      onClose: () => setState(() => _notice = null),
                    ),
                  ),
                if (_adding)
                  Padding(
                    padding: const EdgeInsets.all(JySpace.lg),
                    child: const JyBusyIndicator(
                      key: Key('album-uploading'),
                      label: '正在上传图片',
                      linear: true,
                    ),
                  ),
                Expanded(child: _content()),
                if (widget.addImage != null && _sessionMatches)
                  Padding(
                    padding: const EdgeInsets.all(JySpace.lg),
                    child: FilledButton.icon(
                      key: const Key('album-add'),
                      onPressed: _canAdd ? _add : null,
                      icon: _adding
                          ? const SizedBox.square(
                              dimension: 18,
                              child: CircularProgressIndicator(strokeWidth: 2),
                            )
                          : const Icon(Icons.add_photo_alternate_outlined),
                      label: Text(_adding ? '正在上传…' : '添加图片'),
                    ),
                  ),
              ],
            ),
          ),
        ),
      ),
    );
  }

  Widget _content() {
    if (!_sessionMatches) {
      return const StatusPanel(
        key: Key('album-session-invalid'),
        icon: Icons.lock_outline_rounded,
        tone: StatusTone.offline,
        title: '会话已变化',
        detail: '已隐藏已加载的群相册内容。请返回后重新打开。',
        fill: true,
      );
    }
    final failure = _failure;
    if (failure != null) {
      return StatusPanel(
        key: Key('album-${failure.name}'),
        icon: switch (failure) {
          _AlbumFailure.denied => Icons.lock_outline_rounded,
          _AlbumFailure.offline => Icons.cloud_off_rounded,
          _AlbumFailure.rateLimited => Icons.schedule_rounded,
          _AlbumFailure.budgetExhausted =>
            Icons.account_balance_wallet_outlined,
          _AlbumFailure.internal => Icons.error_outline_rounded,
          _AlbumFailure.malformed => Icons.report_gmailerrorred_outlined,
        },
        tone: failure == _AlbumFailure.denied
            ? StatusTone.offline
            : StatusTone.error,
        title: switch (failure) {
          _AlbumFailure.denied => '无权查看群相册',
          _AlbumFailure.offline => '宿主暂不可用',
          _AlbumFailure.rateLimited => '请求过于频繁，请稍后重试',
          _AlbumFailure.budgetExhausted => '额度不足',
          _AlbumFailure.internal => '宿主内部错误，请稍后重试',
          _AlbumFailure.malformed => '群相册响应无效',
        },
        detail: switch (failure) {
          _AlbumFailure.denied => '只有本群成员可以查看群相册。',
          _AlbumFailure.offline => '请检查与宿主的连接后重试。',
          _AlbumFailure.rateLimited => '请稍后手动重试，本次未读取到相册条目。',
          _AlbumFailure.budgetExhausted => '请检查账户额度后重试，本次未读取到相册条目。',
          _AlbumFailure.internal => '请稍后手动重试，本次未读取到相册条目。',
          _AlbumFailure.malformed => '宿主返回了无法识别的数据，未展示任何内容。',
        },
        action: _canLoad
            ? TextButton(
                key: const Key('album-retry'),
                onPressed: _load,
                child: const Text('重试'),
              )
            : null,
        fill: true,
      );
    }
    if (widget.loadItems == null) {
      return const StatusPanel(
        key: Key('album-unbound'),
        icon: Icons.link_off_rounded,
        tone: StatusTone.offline,
        title: '当前未连接宿主',
        detail: '群相册需要连接宿主后读取，本机不缓存图片。',
        fill: true,
      );
    }
    final items = _items;
    if (items == null) {
      return const Center(
        child: JyBusyIndicator(label: '正在读取群相册'),
      );
    }
    if (items.isEmpty) {
      return const StatusPanel(
        key: Key('album-empty'),
        icon: Icons.photo_library_outlined,
        title: '群相册还是空的',
        detail: '还没有人添加图片。',
        fill: true,
      );
    }
    return LayoutBuilder(
      builder: (BuildContext context, BoxConstraints constraints) {
        final columns = constraints.maxWidth >= 600 ? 3 : 2;
        return GridView.builder(
          key: const Key('album-grid'),
          padding: const EdgeInsets.all(JySpace.lg),
          gridDelegate: SliverGridDelegateWithFixedCrossAxisCount(
            crossAxisCount: columns,
            crossAxisSpacing: JySpace.sm,
            mainAxisSpacing: JySpace.sm,
            childAspectRatio: 0.78,
          ),
          itemCount: items.length,
          itemBuilder: (BuildContext context, int index) {
            final item = items[index];
            return _AlbumTile(
              key: Key('album-item-${item.id}'),
              item: item,
              canDelete: _canDelete(item),
              deleting: _deleting.contains(item.id),
              loadImage: widget.readImage,
              onOpen: () => _openFullScreen(item),
              onDelete: () => _delete(item),
            );
          },
        );
      },
    );
  }
}

class _AlbumTile extends StatelessWidget {
  const _AlbumTile({
    super.key,
    required this.item,
    required this.canDelete,
    required this.deleting,
    required this.loadImage,
    required this.onOpen,
    required this.onDelete,
  });

  final GroupAlbumItem item;
  final bool canDelete;
  final bool deleting;
  final GroupAlbumImageReader? loadImage;
  final VoidCallback onOpen;
  final VoidCallback onDelete;

  @override
  Widget build(BuildContext context) {
    final JyPalette palette = JyPalette.of(context);
    final reader = loadImage;
    return JySlab(
      padding: EdgeInsets.zero,
      tone: JyTone.raised,
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: <Widget>[
          Expanded(
            child: Semantics(
              button: true,
              label: item.caption ?? '群相册图片',
              child: InkWell(
                onTap: onOpen,
                child: ClipRSuperellipse(
                  borderRadius: const BorderRadius.vertical(
                    top: Radius.circular(JyRadius.lg),
                  ),
                  child: reader == null
                      ? const _AlbumThumbPlaceholder()
                      : _AlbumThumbnail(
                          load: () => reader(item.id),
                          semanticLabel: item.caption ?? '群相册图片',
                        ),
                ),
              ),
            ),
          ),
          Padding(
            padding: const EdgeInsetsDirectional.fromSTEB(
              JySpace.sm,
              JySpace.xs,
              JySpace.xs,
              JySpace.xs,
            ),
            child: Row(
              children: <Widget>[
                Expanded(
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    mainAxisSize: MainAxisSize.min,
                    children: <Widget>[
                      Text(
                        item.caption ?? '无说明',
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: Theme.of(context).textTheme.bodySmall?.copyWith(
                          color: item.caption == null
                              ? palette.text3
                              : palette.text1,
                        ),
                      ),
                      Text(
                        '${_formatBytes(item.size)} · ${_formatTime(item.createdAt)}',
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: Theme.of(
                          context,
                        ).textTheme.labelSmall?.copyWith(color: palette.text3),
                      ),
                    ],
                  ),
                ),
                if (canDelete)
                  IconButton(
                    key: Key('album-delete-${item.id}'),
                    tooltip: '删除图片',
                    onPressed: deleting ? null : onDelete,
                    icon: deleting
                        ? const SizedBox.square(
                            dimension: 18,
                            child: CircularProgressIndicator(strokeWidth: 2),
                          )
                        : Icon(
                            Icons.delete_outline_rounded,
                            color: palette.danger,
                          ),
                  ),
              ],
            ),
          ),
        ],
      ),
    );
  }
}

class _AlbumThumbnail extends StatefulWidget {
  const _AlbumThumbnail({required this.load, required this.semanticLabel});

  final Future<Uint8List> Function() load;
  final String semanticLabel;

  @override
  State<_AlbumThumbnail> createState() => _AlbumThumbnailState();
}

class _AlbumThumbnailState extends State<_AlbumThumbnail> {
  Future<Uint8List>? _future;

  @override
  void initState() {
    super.initState();
    _future = widget.load();
  }

  @override
  Widget build(BuildContext context) {
    return FutureBuilder<Uint8List>(
      future: _future,
      builder: (BuildContext context, AsyncSnapshot<Uint8List> snapshot) {
        if (snapshot.hasError) return const _AlbumThumbPlaceholder();
        final bytes = snapshot.data;
        if (bytes == null) return const _AlbumThumbPlaceholder();
        return Image.memory(
          bytes,
          fit: BoxFit.cover,
          gaplessPlayback: true,
          semanticLabel: widget.semanticLabel,
          errorBuilder: (_, _, _) => const _AlbumThumbPlaceholder(),
        );
      },
    );
  }
}

class _AlbumThumbPlaceholder extends StatelessWidget {
  const _AlbumThumbPlaceholder();

  @override
  Widget build(BuildContext context) {
    final palette = JyPalette.of(context);
    return ColoredBox(
      color: palette.raised,
      child: Center(
        child: Icon(Icons.image_not_supported_outlined, color: palette.text3),
      ),
    );
  }
}

/// 添加图片的说明输入。只有宿主回执成功后才带条目关闭；失败保留输入。
class _AlbumAddDialog extends StatefulWidget {
  const _AlbumAddDialog({required this.adder, required this.sessionIsCurrent});

  final GroupAlbumAdder adder;
  final bool Function() sessionIsCurrent;

  @override
  State<_AlbumAddDialog> createState() => _AlbumAddDialogState();
}

class _AlbumAddDialogState extends State<_AlbumAddDialog> {
  final TextEditingController _caption = TextEditingController();
  bool _busy = false;
  bool _retired = false;
  String? _error;

  bool get _current =>
      mounted &&
      !_retired &&
      widget.sessionIsCurrent() &&
      ModalRoute.of(context)?.isCurrent == true;

  @override
  void dispose() {
    _caption.dispose();
    super.dispose();
  }

  Future<void> _submit() async {
    if (_busy || !_current) return;
    setState(() {
      _busy = true;
      _error = null;
    });
    try {
      final added = await widget.adder(caption: _caption.text.trim());
      if (!_current) return;
      if (added == null) {
        setState(() {
          _busy = false;
          _error = '已取消选择图片';
        });
        return;
      }
      setState(() {
        _busy = false;
        _retired = true;
      });
      if (!mounted) return;
      Navigator.of(context).pop(added);
    } on HostRequestException catch (error) {
      if (!_current) return;
      setState(() {
        _busy = false;
        _error = _writeFailureMessage(error);
      });
    } catch (_) {
      if (!_current) return;
      setState(() {
        _busy = false;
        _error = '上传失败：宿主响应无效';
      });
    }
  }

  @override
  Widget build(BuildContext context) {
    final palette = JyPalette.of(context);
    final bool live = widget.sessionIsCurrent();
    return PopScope(
      canPop: !_busy,
      child: AlertDialog(
        title: const Text('添加图片'),
        content: SingleChildScrollView(
          child: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.start,
            children: <Widget>[
              if (!live)
                Text(
                  '会话已变化，已隐藏输入。请关闭后重新打开群相册。',
                  key: const Key('album-dialog-invalid'),
                  style: Theme.of(
                    context,
                  ).textTheme.bodyMedium?.copyWith(color: palette.danger),
                )
              else
                Text(
                  '选择一张图片上传到本群相册。本阶段说明在登记时填写，之后不能修改。',
                  style: Theme.of(
                    context,
                  ).textTheme.bodyMedium?.copyWith(color: palette.text2),
                ),
              const SizedBox(height: JySpace.lg),
              TextField(
                key: const Key('album-caption'),
                controller: _caption,
                enabled: live && !_busy,
                maxLength: GroupAlbumItem.maxCaptionLength,
                decoration: const InputDecoration(labelText: '说明（可选，最多 500 字）'),
              ),
              if (_error case final String message)
                Padding(
                  padding: const EdgeInsets.only(top: JySpace.sm),
                  child: Text(
                    message,
                    key: const Key('album-caption-error'),
                    style: Theme.of(
                      context,
                    ).textTheme.bodySmall?.copyWith(color: palette.danger),
                  ),
                ),
            ],
          ),
        ),
        actions: <Widget>[
          TextButton(
            key: const Key('album-cancel'),
            onPressed: _busy
                ? null
                : () {
                    setState(() => _retired = true);
                    Navigator.of(context).pop();
                  },
            child: const Text('取消'),
          ),
          FilledButton(
            key: const Key('album-confirm'),
            onPressed: live && !_busy ? _submit : null,
            child: _busy ? const Text('上传中…') : const Text('选择并上传'),
          ),
        ],
      ),
    );
  }
}

String _writeFailureMessage(HostRequestException error) {
  return switch (error.failure.code) {
    FailureCode.unauthenticated => '登录已失效，请返回后重新登录。',
    FailureCode.forbidden => '宿主拒绝了该操作（无权执行）。',
    FailureCode.notFound => '目标不存在或已不可见。',
    FailureCode.conflict => '操作与当前状态冲突，请刷新后重试。',
    FailureCode.rateLimited => '请求过于频繁，请稍后重试。',
    FailureCode.budgetExhausted => '额度不足',
    FailureCode.internal => '宿主内部错误，请稍后重试',
    FailureCode.invalidArgument => '参数无效，请检查输入。',
    _ => '宿主暂不可用，请稍后重试。',
  };
}

String _formatBytes(int bytes) {
  if (bytes < 1024) return '$bytes B';
  if (bytes < 1024 * 1024) return '${(bytes / 1024).toStringAsFixed(1)} KiB';
  return '${(bytes / (1024 * 1024)).toStringAsFixed(2)} MiB';
}

String _formatTime(DateTime time) {
  final local = time.toLocal();
  String two(int value) => value.toString().padLeft(2, '0');
  return '${local.year}-${two(local.month)}-${two(local.day)} '
      '${two(local.hour)}:${two(local.minute)}';
}

/// 从群会话打开群相册。只有已连接、在线、已解锁且账号可用的宿主会话才能
/// 打开；否则显示诚实的不可用说明，不伪造本地数据。
Future<void> openGroupAlbum(
  BuildContext context,
  ShellViewModel model,
  String conversationId,
) async {
  if (!context.mounted || ModalRoute.of(context)?.isCurrent != true) return;
  final runtime = model is ClientRuntime ? model : null;
  final connection = runtime?.connection;
  final accountId = runtime?.connectedAccountId;
  if (runtime == null ||
      connection == null ||
      accountId == null ||
      !runtime.authenticated ||
      !runtime.online ||
      runtime.locked) {
    await _showUnavailable(context, '群相册', '需要连接宿主并解锁后才能查看群相册。');
    return;
  }
  String? ownerAccountId;
  for (final conversation in runtime.conversations) {
    if (conversation.id == conversationId) {
      ownerAccountId = conversation.ownerAccountId;
      break;
    }
  }
  final api = GroupAlbumApi(connection);
  bool sessionCurrent() =>
      runtime.authenticated &&
      !runtime.locked &&
      identical(runtime.connection, connection) &&
      runtime.connectedAccountId == accountId;
  await Navigator.of(context).push<void>(
    MaterialPageRoute<void>(
      builder: (_) => GroupAlbumScreen(
        key: ValueKey<Object?>(
          ('group-album', conversationId, accountId, runtime.ownAiSessionContext),
        ),
        conversationId: conversationId,
        myAccountId: accountId,
        canModerate: ownerAccountId == accountId,
        sessionContext: () => sessionCurrent(),
        sessionChanges: runtime,
        loadItems: () => api.list(conversationId),
        readImage: (itemId) async {
          final image = await api.readImage(
            conversationId: conversationId,
            itemId: itemId,
          );
          return image.bytes;
        },
        addImage: ({required String caption}) async {
          final picked = await NativePlatform().pickAttachment('image');
          if (picked == null) return null;
          try {
            final content = await FileAttachmentContent.load(
              picked.path,
              kind: 'image',
              displayName: picked.name,
              declaredMime: picked.mime,
            );
            final uploaded = await AttachmentSendFlow(
              AttachmentUploadApi(connection),
              abortOnFailure: true,
            ).upload(
              source: content,
              conversationId: conversationId,
              messageKind: MessageKind.image,
              checkActive: () {
                if (!sessionCurrent()) throw const _GroupAlbumSessionLost();
              },
            );
            return await api.add(
              conversationId: conversationId,
              attachmentId: uploaded.attachmentId,
              caption: caption,
            );
          } finally {
            if (picked.temporary) {
              try {
                await File(picked.path).delete();
              } on FileSystemException {
                // 平台缓存文件清理失败不影响上传结果。
              }
            }
          }
        },
        deleteItem: (itemId) =>
            api.delete(conversationId: conversationId, itemId: itemId),
      ),
    ),
  );
}

class _GroupAlbumSessionLost implements Exception {
  const _GroupAlbumSessionLost();
}

Future<void> _showUnavailable(
  BuildContext context,
  String feature,
  String detail,
) async {
  if (!context.mounted) return;
  await showJyDialog<void>(
    context: context,
    builder: (dialogContext) => AlertDialog(
      title: Text('$feature暂不可用'),
      content: Text(detail),
      actions: <Widget>[
        TextButton(
          key: const Key('album-unavailable-close'),
          onPressed: () => Navigator.of(dialogContext).pop(),
          child: const Text('知道了'),
        ),
      ],
    ),
  );
}
