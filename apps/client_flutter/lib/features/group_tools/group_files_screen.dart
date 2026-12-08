import 'dart:async';
import 'dart:convert';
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
import 'group_open_list.dart';

/// 读取当前群的群文件条目（宿主投影）。
typedef GroupFilesLoader = Future<List<GroupFileItem>> Function();

/// 选择并上传一个文件，成功后登记到群文件；用户取消返回 null。
typedef GroupFileAdder = Future<GroupFileItem?> Function();

/// 下载一份文件内容。超限/文本预览/保存结果由实现决定。
typedef GroupFileDownloader = Future<GroupFileDownloadResult> Function(
  GroupFileItem item,
);

/// 删除一条群文件条目（上传者或群主）。
typedef GroupFileDeleter = Future<void> Function(String fileId);

/// 一次下载/预览的结果。界面只展示宿主实际返回的内容。
sealed class GroupFileDownloadResult {
  const GroupFileDownloadResult();
}

/// 已写入应用私有目录。
class GroupFileSaved extends GroupFileDownloadResult {
  const GroupFileSaved({required this.path, required this.bytes});

  final String path;
  final int bytes;
}

/// 文本类文件的只读预览（不写盘）。
class GroupFilePreview extends GroupFileDownloadResult {
  const GroupFilePreview({
    required this.mime,
    required this.text,
    required this.truncated,
  });

  final String mime;
  final String text;
  final bool truncated;
}

/// 超过 8 MiB 上限：宿主不返回字节。
class GroupFileTooLargeResult extends GroupFileDownloadResult {
  const GroupFileTooLargeResult(this.size);

  final int size;
}

enum _FilesFailure {
  denied,
  offline,
  rateLimited,
  budgetExhausted,
  internal,
  malformed,
}

/// 群文件（FR-24）。列表只渲染宿主返回的条目。
///
/// * 上传 = 平台选择器 → 既有分片上传（kind=file）→ `POST files`；只有宿主
///   回执后才插入列表。
/// * 下载/预览 = 有界读取宿主内容；≤8 MiB 时保存到应用私有目录或预览文本，
///   更大文件显示「文件过大，本阶段不支持下载」。
/// * 删除 = 上传者或群主，宿主确认后移除；失败保留条目并如实提示。
class GroupFilesScreen extends StatefulWidget {
  const GroupFilesScreen({
    super.key,
    required this.conversationId,
    this.myAccountId,
    this.canModerate = false,
    this.loadFiles,
    this.addFile,
    this.downloadFile,
    this.deleteFile,
    this.sessionContext,
    this.sessionChanges,
  });

  final String conversationId;
  final String? myAccountId;
  final bool canModerate;
  final GroupFilesLoader? loadFiles;
  final GroupFileAdder? addFile;
  final GroupFileDownloader? downloadFile;
  final GroupFileDeleter? deleteFile;
  final Object? Function()? sessionContext;
  final Listenable? sessionChanges;

  @override
  State<GroupFilesScreen> createState() => _GroupFilesScreenState();
}

class _GroupFilesScreenState extends State<GroupFilesScreen> {
  List<GroupFileItem>? _files;
  bool _loading = false;
  _FilesFailure? _failure;
  String? _notice;
  bool _adding = false;
  final Set<String> _downloading = <String>{};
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
      widget.loadFiles != null && _sessionMatches && !_loading;

  bool get _canAdd =>
      widget.addFile != null && _sessionMatches && !_adding && !_loading;

  bool _canDelete(GroupFileItem item) =>
      widget.deleteFile != null &&
      _sessionMatches &&
      !_deleting.contains(item.id) &&
      ((widget.myAccountId != null && item.uploaderId == widget.myAccountId) ||
          widget.canModerate);

  bool _canDownload(GroupFileItem item) =>
      widget.downloadFile != null &&
      _sessionMatches &&
      !_downloading.contains(item.id);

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
  void didUpdateWidget(GroupFilesScreen oldWidget) {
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
      _files = null;
      _loading = false;
      _failure = null;
      _notice = null;
      _adding = false;
      _downloading.clear();
      _deleting.clear();
    });
  }

  _FilesFailure _classify(Object error) {
    if (error is! HostRequestException) return _FilesFailure.malformed;
    return switch (error.failure.code) {
      FailureCode.unauthenticated ||
      FailureCode.forbidden ||
      FailureCode.notFound => _FilesFailure.denied,
      FailureCode.unavailable ||
      FailureCode.modelUnavailable => _FilesFailure.offline,
      FailureCode.rateLimited => _FilesFailure.rateLimited,
      FailureCode.budgetExhausted => _FilesFailure.budgetExhausted,
      FailureCode.internal => _FilesFailure.internal,
      _ => _FilesFailure.malformed,
    };
  }

  Future<void> _load() async {
    final loader = widget.loadFiles;
    if (loader == null || !_sessionMatches || _loading) return;
    setState(() {
      _loading = true;
      _failure = null;
    });
    try {
      final files = await loader();
      if (!mounted || !_sessionMatches) return;
      setState(() {
        _files = files;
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
        _failure = _FilesFailure.malformed;
      });
    }
  }

  Future<void> _add() async {
    final adder = widget.addFile;
    if (adder == null || !_canAdd) return;
    setState(() {
      _adding = true;
      _notice = null;
    });
    try {
      final added = await adder();
      if (!mounted || !_sessionMatches) return;
      setState(() {
        if (added == null) {
          _notice = '已取消选择文件';
        } else {
          _files = <GroupFileItem>[added, ...?_files];
          _notice = '文件已上传到群文件';
        }
      });
    } on HostRequestException catch (error) {
      if (!mounted || !_sessionMatches) return;
      setState(() => _notice = _writeFailureMessage(error));
    } catch (_) {
      if (!mounted || !_sessionMatches) return;
      setState(() => _notice = '上传失败：宿主响应无效');
    } finally {
      if (mounted) setState(() => _adding = false);
    }
  }

  Future<void> _download(GroupFileItem item) async {
    final downloader = widget.downloadFile;
    if (downloader == null || !_canDownload(item)) return;
    if (item.size > GroupFileItem.maxContentBytes) {
      await _showTooLarge(item.size);
      return;
    }
    setState(() => _downloading.add(item.id));
    GroupFileDownloadResult? result;
    HostRequestException? hostFailure;
    int? tooLarge;
    var malformed = false;
    try {
      result = await downloader(item);
    } on GroupFileTooLarge catch (error) {
      tooLarge = error.size;
    } on HostRequestException catch (error) {
      hostFailure = error;
    } catch (_) {
      malformed = true;
    }
    if (!mounted) return;
    // 先结束行内忙碌状态，再展示结果弹层：弹层打开期间不能再有无限动画。
    setState(() => _downloading.remove(item.id));
    if (!_sessionMatches) return;
    if (tooLarge case final int size) {
      await _showTooLarge(size);
      return;
    }
    if (hostFailure case final HostRequestException error) {
      setState(() => _notice = _writeFailureMessage(error));
      return;
    }
    if (malformed || result == null) {
      setState(() => _notice = '下载失败：宿主响应无效');
      return;
    }
    await _showDownloadResult(result);
  }

  Future<void> _showTooLarge(int size) async {
    if (!mounted) return;
    await showJyDialog<void>(
      context: context,
      builder: (dialogContext) => AlertDialog(
        title: const Text('文件过大'),
        content: Text(
          '文件过大（${_formatBytes(size)}），本阶段不支持下载。'
          '上限为 8 MiB；更大的文件仍可在列表中看到元数据。',
          key: const Key('file-too-large'),
        ),
        actions: <Widget>[
          TextButton(
            key: const Key('file-download-close'),
            onPressed: () => Navigator.of(dialogContext).pop(),
            child: const Text('知道了'),
          ),
        ],
      ),
    );
  }

  Future<void> _showDownloadResult(GroupFileDownloadResult result) async {
    if (!mounted) return;
    final Widget content;
    final String title;
    switch (result) {
      case GroupFileSaved(:final path, :final bytes):
        title = '文件已保存';
        content = Text(
          '已保存到应用私有目录：\n$path\n（${_formatBytes(bytes)}）',
          key: const Key('file-saved-path'),
        );
      case GroupFilePreview(:final mime, :final text, :final truncated):
        title = '文件预览';
        content = Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.start,
          children: <Widget>[
            Text('$mime · 文本预览', style: Theme.of(context).textTheme.bodySmall),
            const SizedBox(height: JySpace.sm),
            ConstrainedBox(
              constraints: const BoxConstraints(maxHeight: 320),
              child: SingleChildScrollView(
                child: SelectableText(
                  text,
                  key: const Key('file-preview-text'),
                ),
              ),
            ),
            if (truncated)
              Padding(
                padding: const EdgeInsets.only(top: JySpace.sm),
                child: Text(
                  '预览已截断（仅显示前 4000 个字符）。',
                  style: Theme.of(context).textTheme.bodySmall,
                ),
              ),
          ],
        );
      case GroupFileTooLargeResult(:final size):
        title = '文件过大';
        content = Text(
          '文件过大（${_formatBytes(size)}），本阶段不支持下载。',
          key: const Key('file-too-large'),
        );
    }
    await showJyDialog<void>(
      context: context,
      builder: (dialogContext) => AlertDialog(
        title: Text(title),
        content: content,
        actions: <Widget>[
          TextButton(
            key: const Key('file-download-close'),
            onPressed: () => Navigator.of(dialogContext).pop(),
            child: const Text('知道了'),
          ),
        ],
      ),
    );
  }

  Future<void> _delete(GroupFileItem item) async {
    final deleter = widget.deleteFile;
    if (deleter == null || !_canDelete(item)) return;
    final confirmed = await showJyDialog<bool>(
      context: context,
      builder: (dialogContext) => AlertDialog(
        title: const Text('删除这个文件？'),
        content: const Text('将从群文件移除该条目并删除宿主上的附件，此操作不可撤销。'),
        actions: <Widget>[
          TextButton(
            key: const Key('file-delete-cancel'),
            onPressed: () => Navigator.of(dialogContext).pop(false),
            child: const Text('取消'),
          ),
          FilledButton(
            key: const Key('file-delete-confirm'),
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
        _files = <GroupFileItem>[
          ...?_files?.where((row) => row.id != item.id),
        ];
        _notice = '已从群文件移除';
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

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      appBar: AppBar(
        title: const Text('群文件'),
        actions: <Widget>[
          IconButton(
            key: const Key('file-refresh'),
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
                      key: const Key('file-notice'),
                      message: message,
                      kind: JyBannerKind.info,
                      onClose: () => setState(() => _notice = null),
                    ),
                  ),
                if (_adding)
                  Padding(
                    padding: const EdgeInsets.all(JySpace.lg),
                    child: const JyBusyIndicator(
                      key: Key('file-uploading'),
                      label: '正在上传文件',
                      linear: true,
                    ),
                  ),
                Expanded(child: _content()),
                if (widget.addFile != null && _sessionMatches)
                  Padding(
                    padding: const EdgeInsets.all(JySpace.lg),
                    child: FilledButton.icon(
                      key: const Key('file-add'),
                      onPressed: _canAdd ? _add : null,
                      icon: _adding
                          ? const SizedBox.square(
                              dimension: 18,
                              child: CircularProgressIndicator(strokeWidth: 2),
                            )
                          : const Icon(Icons.upload_file_outlined),
                      label: Text(_adding ? '正在上传…' : '上传文件'),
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
        key: Key('files-session-invalid'),
        icon: Icons.lock_outline_rounded,
        tone: StatusTone.offline,
        title: '会话已变化',
        detail: '已隐藏已加载的群文件内容。请返回后重新打开。',
        fill: true,
      );
    }
    final failure = _failure;
    if (failure != null) {
      return StatusPanel(
        key: Key('files-${failure.name}'),
        icon: switch (failure) {
          _FilesFailure.denied => Icons.lock_outline_rounded,
          _FilesFailure.offline => Icons.cloud_off_rounded,
          _FilesFailure.rateLimited => Icons.schedule_rounded,
          _FilesFailure.budgetExhausted =>
            Icons.account_balance_wallet_outlined,
          _FilesFailure.internal => Icons.error_outline_rounded,
          _FilesFailure.malformed => Icons.report_gmailerrorred_outlined,
        },
        tone: failure == _FilesFailure.denied
            ? StatusTone.offline
            : StatusTone.error,
        title: switch (failure) {
          _FilesFailure.denied => '无权查看群文件',
          _FilesFailure.offline => '宿主暂不可用',
          _FilesFailure.rateLimited => '请求过于频繁，请稍后重试',
          _FilesFailure.budgetExhausted => '额度不足',
          _FilesFailure.internal => '宿主内部错误，请稍后重试',
          _FilesFailure.malformed => '群文件响应无效',
        },
        detail: switch (failure) {
          _FilesFailure.denied => '只有本群成员可以查看群文件。',
          _FilesFailure.offline => '请检查与宿主的连接后重试。',
          _FilesFailure.rateLimited => '请稍后手动重试，本次未读取到文件。',
          _FilesFailure.budgetExhausted => '请检查账户额度后重试，本次未读取到文件。',
          _FilesFailure.internal => '请稍后手动重试，本次未读取到文件。',
          _FilesFailure.malformed => '宿主返回了无法识别的数据，未展示任何内容。',
        },
        action: _canLoad
            ? TextButton(
                key: const Key('files-retry'),
                onPressed: _load,
                child: const Text('重试'),
              )
            : null,
        fill: true,
      );
    }
    if (widget.loadFiles == null) {
      return const StatusPanel(
        key: Key('files-unbound'),
        icon: Icons.link_off_rounded,
        tone: StatusTone.offline,
        title: '当前未连接宿主',
        detail: '群文件需要连接宿主后读取，本机不缓存文件内容。',
        fill: true,
      );
    }
    final files = _files;
    if (files == null) {
      return const Center(child: JyBusyIndicator(label: '正在读取群文件'));
    }
    if (files.isEmpty) {
      return const StatusPanel(
        key: Key('files-empty'),
        icon: Icons.folder_open_outlined,
        title: '群文件还是空的',
        detail: '还没有人上传文件。',
        fill: true,
      );
    }
    return ListView.separated(
      key: const Key('files-list'),
      padding: const EdgeInsets.all(JySpace.lg),
      itemCount: files.length,
      separatorBuilder: (context, _) => groupOpenDivider(context),
      itemBuilder: (BuildContext context, int index) {
        final file = files[index];
        return _FileTile(
          key: Key('file-item-${file.id}'),
          file: file,
          canDelete: _canDelete(file),
          canDownload: _canDownload(file),
          downloading: _downloading.contains(file.id),
          deleting: _deleting.contains(file.id),
          onDownload: () => _download(file),
          onDelete: () => _delete(file),
        );
      },
    );
  }
}

class _FileTile extends StatelessWidget {
  const _FileTile({
    super.key,
    required this.file,
    required this.canDelete,
    required this.canDownload,
    required this.downloading,
    required this.deleting,
    required this.onDownload,
    required this.onDelete,
  });

  final GroupFileItem file;
  final bool canDelete;
  final bool canDownload;
  final bool downloading;
  final bool deleting;
  final VoidCallback onDownload;
  final VoidCallback onDelete;

  @override
  Widget build(BuildContext context) {
    final palette = JyPalette.of(context);
    final TextTheme text = Theme.of(context).textTheme;
    return GroupOpenRow(
      child: Row(
        children: <Widget>[
          const JyIconTile(icon: Icons.insert_drive_file_outlined),
          const SizedBox(width: JySpace.md),
          Expanded(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              mainAxisSize: MainAxisSize.min,
              children: <Widget>[
                Text(
                  file.name,
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: text.bodyMedium?.copyWith(color: palette.text1),
                ),
                const SizedBox(height: JySpace.xs),
                Text(
                  '${_formatBytes(file.size)} · ${file.mime} · '
                  '${file.uploaderId} · ${_formatTime(file.createdAt)}',
                  maxLines: 2,
                  overflow: TextOverflow.ellipsis,
                  style: text.labelSmall?.copyWith(color: palette.text3),
                ),
              ],
            ),
          ),
          IconButton(
            key: Key('file-download-${file.id}'),
            tooltip: file.size > GroupFileItem.maxContentBytes
                ? '文件过大，本阶段不支持下载'
                : '下载/预览',
            onPressed: canDownload ? onDownload : null,
            icon: downloading
                ? const SizedBox.square(
                    dimension: 18,
                    child: CircularProgressIndicator(strokeWidth: 2),
                  )
                : const Icon(Icons.download_outlined),
          ),
          if (canDelete)
            IconButton(
              key: Key('file-delete-${file.id}'),
              tooltip: '删除文件',
              onPressed: deleting ? null : onDelete,
              icon: deleting
                  ? const SizedBox.square(
                      dimension: 18,
                      child: CircularProgressIndicator(strokeWidth: 2),
                    )
                  : Icon(Icons.delete_outline_rounded, color: palette.danger),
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

bool _looksTextual(String mime) =>
    mime.startsWith('text/') ||
    mime == 'application/json' ||
    mime == 'application/xml' ||
    mime == 'application/x-yaml';

/// 从群会话打开群文件。只有已连接、在线、已解锁且账号可用的宿主会话才能
/// 打开；否则显示诚实的不可用说明。
Future<void> openGroupFiles(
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
    await _showUnavailable(context, '群文件', '需要连接宿主并解锁后才能查看群文件。');
    return;
  }
  String? ownerAccountId;
  for (final conversation in runtime.conversations) {
    if (conversation.id == conversationId) {
      ownerAccountId = conversation.ownerAccountId;
      break;
    }
  }
  final api = GroupFilesApi(connection);
  bool sessionCurrent() =>
      runtime.authenticated &&
      !runtime.locked &&
      identical(runtime.connection, connection) &&
      runtime.connectedAccountId == accountId;
  await Navigator.of(context).push<void>(
    MaterialPageRoute<void>(
      builder: (_) => GroupFilesScreen(
        key: ValueKey<Object?>(
          ('group-files', conversationId, accountId, runtime.ownAiSessionContext),
        ),
        conversationId: conversationId,
        myAccountId: accountId,
        canModerate: ownerAccountId == accountId,
        sessionContext: () => sessionCurrent(),
        sessionChanges: runtime,
        loadFiles: () => api.list(conversationId),
        addFile: () async {
          final picked = await NativePlatform().pickAttachment('file');
          if (picked == null) return null;
          try {
            final content = await FileAttachmentContent.load(
              picked.path,
              kind: 'file',
              displayName: picked.name,
              declaredMime: picked.mime,
            );
            final uploaded = await AttachmentSendFlow(
              AttachmentUploadApi(connection),
              abortOnFailure: true,
            ).upload(
              source: content,
              conversationId: conversationId,
              messageKind: MessageKind.file,
              checkActive: () {
                if (!sessionCurrent()) throw const _GroupFilesSessionLost();
              },
            );
            return await api.add(
              conversationId: conversationId,
              attachmentId: uploaded.attachmentId,
              name: FileAttachmentContent.safeDisplayName(picked.name),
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
        downloadFile: (item) async {
          final content = await api.readContent(
            conversationId: conversationId,
            fileId: item.id,
            declaredSize: item.size,
          );
          if (!sessionCurrent()) throw const _GroupFilesSessionLost();
          if (_looksTextual(content.mime)) {
            final decoded = utf8.decode(content.bytes, allowMalformed: true);
            const limit = 4000;
            return GroupFilePreview(
              mime: content.mime,
              text: decoded.length <= limit
                  ? decoded
                  : decoded.substring(0, limit),
              truncated: decoded.length > limit,
            );
          }
          final path = await _writePrivateFile(
            fileName: '${item.id}-${FileAttachmentContent.safeDisplayName(item.name)}',
            bytes: content.bytes,
          );
          return GroupFileSaved(path: path, bytes: content.bytes.length);
        },
        deleteFile: (fileId) =>
            api.delete(conversationId: conversationId, fileId: fileId),
      ),
    ),
  );
}

class _GroupFilesSessionLost implements Exception {
  const _GroupFilesSessionLost();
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
          key: const Key('files-unavailable-close'),
          onPressed: () => Navigator.of(dialogContext).pop(),
          child: const Text('知道了'),
        ),
      ],
    ),
  );
}

/// 把内容写入应用私有目录（`getDataDirectory()/group_files/`），返回完整
/// 路径。平台目录不可用时回退到系统临时目录，仍只在本机。
Future<String> _writePrivateFile({
  required String fileName,
  required Uint8List bytes,
}) async {
  String root;
  try {
    root =
        await NativePlatform().invoke<String>('getDataDirectory') ??
        Directory.systemTemp.path;
  } on Object {
    root = Directory.systemTemp.path;
  }
  final directory = Directory(
    '$root${Platform.pathSeparator}group_files',
  );
  await directory.create(recursive: true);
  final file = File(
    '${directory.path}${Platform.pathSeparator}$fileName',
  );
  await file.writeAsBytes(bytes, flush: true);
  return file.path;
}
