/// R3/A3 普通文件下载卡：真实进度、取消、重试、保存到本机、系统分享。
///
/// 「我的附件」列表行与聊天 `file` 气泡共用同一个组件；下载复用 A2
/// [ContentDownloader]（3 并发、分段校验、取消、暂存清理），保存/分享前
/// 重新核验来源版本并只把已校验暂存文件交给平台通道。
library;

import 'dart:io';

import 'package:material_ui/material_ui.dart';

import '../../attachments/content_downloader.dart';
import '../../attachments/content_ref_view.dart';
import '../../net/content_download_api.dart';
import '../../ui/ui.dart';
import 'content_ref_file_actions.dart';

/// 一条文件引用的下载/保存/分享卡。
///
/// 测试 key：`<keyPrefix>-card`、`-download`、`-cancel`、`-retry`、`-progress`、
/// `-save`、`-share`、`-downloaded`、`-notice`。
class ContentRefDownloadCard extends StatefulWidget {
  const ContentRefDownloadCard({
    super.key,
    required this.view,
    required this.keyPrefix,
    required this.downloader,
    this.verify,
    this.save,
    this.share,
    this.onUnavailable,
    this.showSourceLabel = true,
  });

  final ContentRefView view;
  final String keyPrefix;

  /// 当前会话的下载器；null 时诚实显示不可下载（未登录/锁定/离线）。
  final ContentDownloader? downloader;
  final ContentRefFileVerifier? verify;
  final ContentRefFileSaver? save;
  final ContentRefFileSharer? share;

  /// 宿主已回收字节或撤权时回调：列表页据此清掉引用缓存并重新核对。
  final VoidCallback? onUnavailable;
  final bool showSourceLabel;

  @override
  State<ContentRefDownloadCard> createState() => _ContentRefDownloadCardState();
}

enum _CardPhase { idle, downloading, ready, failed }

class _ContentRefDownloadCardState extends State<ContentRefDownloadCard> {
  _CardPhase _phase = _CardPhase.idle;
  ContentDownloadTask? _task;
  File? _file;
  int _received = 0;
  int _total = 0;
  String? _message;
  int _run = 0;
  bool _saving = false;
  bool _sharing = false;

  bool get _working => _saving || _sharing;

  @override
  void didUpdateWidget(ContentRefDownloadCard oldWidget) {
    super.didUpdateWidget(oldWidget);
    // A different reference (or its revision) never reuses another file's state.
    if (oldWidget.view.refId != widget.view.refId ||
        oldWidget.view.revision != widget.view.revision) {
      _task?.cancel();
      _run++;
      _task = null;
      _file = null;
      _phase = _CardPhase.idle;
      _received = 0;
      _total = 0;
      _message = null;
      _saving = false;
      _sharing = false;
    }
  }

  @override
  void dispose() {
    _run++;
    _task?.cancel();
    super.dispose();
  }

  void _startDownload() {
    final downloader = widget.downloader;
    if (downloader == null) {
      setState(() {
        _phase = _CardPhase.failed;
        _message = '当前会话不可下载：请先登录、解锁并保持在线';
      });
      return;
    }
    final run = ++_run;
    setState(() {
      _phase = _CardPhase.downloading;
      _received = 0;
      _total = widget.view.size ?? 0;
      _message = null;
      _file = null;
    });
    late final ContentDownloadTask task;
    task = downloader.start(
      widget.view.refId,
      onProgress: (int received, int total) {
        if (!mounted || run != _run || !identical(_task, task)) return;
        setState(() {
          _received = received;
          _total = total;
        });
      },
    );
    _task = task;
    task.future.then<void>(
      (File file) {
        if (!mounted || run != _run) return;
        setState(() {
          _task = null;
          _file = file;
          _phase = _CardPhase.ready;
          if (_total > 0) _received = _total;
          _message = null;
        });
      },
      onError: (Object error) {
        if (!mounted || run != _run) return;
        final failure = error is ContentDownloadException
            ? error.failure
            : null;
        setState(() {
          _task = null;
          _received = 0;
          if (failure == ContentDownloadFailure.cancelled) {
            _phase = _CardPhase.idle;
            _message = '已取消下载，暂存已清理';
            return;
          }
          _phase = _CardPhase.failed;
          _message = switch (failure) {
            ContentDownloadFailure.revoked => '附件已不可用（来源已撤销或已清理），无法下载',
            ContentDownloadFailure.versionChanged => '内容已更新，请重新下载',
            ContentDownloadFailure.digestMismatch => '文件校验失败，暂存已丢弃，请重试',
            ContentDownloadFailure.invalid => '下载响应无效，暂存已丢弃，请重试',
            ContentDownloadFailure.tooLarge => '文件超过可下载大小上限',
            ContentDownloadFailure.network => '当前网络不可用，请稍后重试',
            _ => '下载失败，请重试',
          };
        });
        if (failure == ContentDownloadFailure.revoked) {
          widget.onUnavailable?.call();
        }
      },
    );
  }

  void _cancelDownload() {
    _run++;
    _task?.cancel();
    setState(() {
      _task = null;
      _phase = _CardPhase.idle;
      _received = 0;
      _message = '已取消下载，暂存已清理';
    });
  }

  Future<void> _runFileAction({required bool share}) async {
    final file = _file;
    if (file == null || _working) return;
    setState(() {
      _saving = !share;
      _sharing = share;
      _message = null;
    });
    ContentRefFileCheck check;
    try {
      check =
          await widget.verify?.call(widget.view, file) ??
          ContentRefFileCheck.ok;
    } catch (_) {
      check = ContentRefFileCheck.offline;
    }
    if (!mounted) return;
    if (check != ContentRefFileCheck.ok) {
      if (check == ContentRefFileCheck.offline) {
        setState(() {
          _saving = false;
          _sharing = false;
          _message = '当前离线或宿主暂不可用；已校验的暂存仍保留，联网后可再保存/分享';
        });
        return;
      }
      // Stale or revoked staging is never handed to the user: delete it and
      // require a fresh download (which re-verifies against the host).
      try {
        if (await file.exists()) await file.delete();
      } catch (_) {
        // Best effort; the downloader cleans unrelated staging on retry.
      }
      if (!mounted) return;
      setState(() {
        _saving = false;
        _sharing = false;
        _file = null;
        _received = 0;
        _phase = _CardPhase.failed;
        _message = check == ContentRefFileCheck.revoked
            ? '附件已不可用（来源已撤销或已清理），暂存已清理'
            : '来源内容已更新，旧暂存已清理，请重新下载';
      });
      if (check == ContentRefFileCheck.revoked) {
        widget.onUnavailable?.call();
      }
      return;
    }
    ContentRefFileActionResult result;
    try {
      result = share
          ? await widget.share?.call(widget.view, file) ??
                ContentRefFileActionResult.failed('分享不可用')
          : await widget.save?.call(
                  widget.view,
                  file,
                  verifyAfterPicker: widget.verify == null
                      ? null
                      : () => widget.verify!(widget.view, file),
                ) ??
                ContentRefFileActionResult.failed('保存不可用');
    } catch (_) {
      result = ContentRefFileActionResult.failed(
        share ? '分享失败，请重试' : '保存失败，请重试',
      );
    }
    if (!mounted) return;
    setState(() {
      _saving = false;
      _sharing = false;
      // Failed/cancelled save or share keeps the verified staging available
      // for another attempt; only a real success/cancel is reported.
      _message = result.message;
    });
    if (result.sourceUnavailable) {
      widget.onUnavailable?.call();
    }
  }

  @override
  Widget build(BuildContext context) {
    final view = widget.view;
    final JyPalette palette = JyPalette.of(context);
    final TextTheme text = Theme.of(context).textTheme;
    final String prefix = widget.keyPrefix;
    final double? progress = _total > 0
        ? (_received / _total).clamp(0.0, 1.0)
        : null;
    return Container(
      key: Key('$prefix-card'),
      padding: const EdgeInsets.all(JySpace.md),
      decoration: BoxDecoration(
        color: palette.raised,
        borderRadius: BorderRadius.circular(JyRadius.md),
        border: Border.all(color: palette.hairline),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: <Widget>[
          Row(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: <Widget>[
              Icon(
                Icons.insert_drive_file_outlined,
                size: 22,
                color: palette.text2,
              ),
              const SizedBox(width: JySpace.sm),
              Expanded(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: <Widget>[
                    Text(
                      view.title,
                      key: Key('$prefix-name'),
                      style: text.titleSmall,
                      maxLines: 2,
                      overflow: TextOverflow.ellipsis,
                    ),
                    const SizedBox(height: 2),
                    Text(
                      <String>[
                        if (widget.showSourceLabel) view.sourceLabel,
                        '文件',
                        if (view.size != null)
                          ContentRefView.formatBytes(view.size!),
                      ].join(' · '),
                      style: text.bodySmall?.copyWith(color: palette.text3),
                    ),
                  ],
                ),
              ),
              const SizedBox(width: JySpace.sm),
              if (_phase == _CardPhase.idle)
                FilledButton.tonalIcon(
                  key: Key('$prefix-download'),
                  onPressed: _startDownload,
                  icon: const Icon(Icons.download_outlined, size: 18),
                  label: const Text('下载'),
                ),
            ],
          ),
          if (_phase == _CardPhase.idle &&
              widget.downloader == null) ...<Widget>[
            const SizedBox(height: JySpace.xs),
            Text(
              '当前会话不可下载：请先登录、解锁并保持在线。',
              key: Key('$prefix-unavailable'),
              style: text.bodySmall?.copyWith(color: palette.text2),
            ),
          ],
          if (_phase == _CardPhase.downloading) ...<Widget>[
            const SizedBox(height: JySpace.sm),
            JyBusyIndicator(label: '正在下载附件', linear: true, value: progress),
            const SizedBox(height: JySpace.xs),
            Row(
              children: <Widget>[
                Expanded(
                  child: Text(
                    _total > 0
                        ? '正在下载 ${ContentRefView.formatBytes(_received)} / ${ContentRefView.formatBytes(_total)}'
                        : '正在下载 ${ContentRefView.formatBytes(_received)}',
                    key: Key('$prefix-progress'),
                    style: text.bodySmall?.copyWith(
                      color: palette.text2,
                      fontFeatures: JyTypography.tabularFigures,
                    ),
                  ),
                ),
                TextButton(
                  key: Key('$prefix-cancel'),
                  onPressed: _cancelDownload,
                  child: const Text('取消'),
                ),
              ],
            ),
          ],
          if (_phase == _CardPhase.ready) ...<Widget>[
            const SizedBox(height: JySpace.sm),
            Wrap(
              spacing: JySpace.xs,
              runSpacing: JySpace.xs,
              crossAxisAlignment: WrapCrossAlignment.center,
              children: <Widget>[
                Row(
                  mainAxisSize: MainAxisSize.min,
                  children: <Widget>[
                    Icon(
                      Icons.check_circle_outline,
                      size: 18,
                      color: palette.success,
                    ),
                    const SizedBox(width: 4),
                    Semantics(
                      container: true,
                      liveRegion: true,
                      child: Text(
                        '已下载并校验 ${ContentRefView.formatBytes(_received)}',
                        key: Key('$prefix-downloaded'),
                        style: text.bodySmall?.copyWith(color: palette.text2),
                      ),
                    ),
                  ],
                ),
                TextButton.icon(
                  key: Key('$prefix-save'),
                  onPressed: _working
                      ? null
                      : () => _runFileAction(share: false),
                  icon: const Icon(Icons.save_alt_outlined, size: 18),
                  label: Text(_saving ? '保存中…' : '保存到本机'),
                ),
                TextButton.icon(
                  key: Key('$prefix-share'),
                  onPressed: _working
                      ? null
                      : () => _runFileAction(share: true),
                  icon: const Icon(Icons.ios_share_outlined, size: 18),
                  label: Text(_sharing ? '分享中…' : '分享'),
                ),
              ],
            ),
          ],
          if (_phase == _CardPhase.failed) ...<Widget>[
            const SizedBox(height: JySpace.sm),
            Row(
              children: <Widget>[
                Expanded(
                  child: Semantics(
                    container: true,
                    liveRegion: true,
                    child: Text(
                      _message ?? '下载失败，请重试',
                      key: Key('$prefix-failure'),
                      style: text.bodySmall?.copyWith(color: palette.danger),
                    ),
                  ),
                ),
                TextButton(
                  key: Key('$prefix-retry'),
                  onPressed: _downloadOrRetry,
                  child: const Text('重试'),
                ),
              ],
            ),
          ],
          if (_message != null &&
              _phase != _CardPhase.failed &&
              _phase != _CardPhase.downloading) ...<Widget>[
            const SizedBox(height: JySpace.xs),
            Semantics(
              container: true,
              liveRegion: true,
              child: Text(
                _message!,
                key: Key('$prefix-notice'),
                style: text.bodySmall?.copyWith(color: palette.text2),
              ),
            ),
          ],
        ],
      ),
    );
  }

  void _downloadOrRetry() {
    if (widget.downloader == null) {
      setState(() {
        _phase = _CardPhase.failed;
        _message = '当前会话不可下载：请先登录、解锁并保持在线';
      });
      return;
    }
    _startDownload();
  }
}
