/// R3/A3 「我的附件」：当前账号有权读取的全部来源引用。
///
/// 生产入口：设置 → 我的附件（使用真实 [ClientRuntime] 连接、A2 下载器与 Android
/// 保存/分享通道）。列表支持来源/会话筛选、keyset 续页、隐藏（撤销恢复）、
/// 单引用撤销（确认 + expectedRevision；409 重新读取）、缩略图/图片预览、语音
/// 读取预览、普通文件下载卡（真实进度/取消/重试/保存/分享）与消息来源跳转。
library;

import 'dart:io';
import 'dart:typed_data';

import 'package:material_ui/material_ui.dart';

import '../../app/runtime.dart';
import '../../app/status_panel.dart';
import '../../attachments/content_ref_media.dart';
import '../../attachments/content_ref_thumbnail_cache.dart';
import '../../attachments/content_ref_view.dart';
import '../../net/host_connection.dart';
import '../../net/my_attachments_api.dart';
import '../../ui/ui.dart';
import 'content_ref_download_card.dart';
import 'content_ref_file_actions.dart';
import 'my_attachments_controller.dart';

const double _maxContentWidth = 840;

double _pageInset(double width) {
  if (width < _maxContentWidth) return JySpace.pageNarrow;
  final side = (width - _maxContentWidth) / 2;
  return side < JySpace.pageWide ? JySpace.pageWide : side;
}

/// 「我的附件」页面。
///
/// 测试可注入预构建 [controller]；生产传入 [runtime] 时页面自行按真实连接、
/// 缩略图缓存、下载器、保存/分享通道与 M4 定位装配，并在连接/账号变化时重建。
class MyAttachmentsScreen extends StatefulWidget {
  const MyAttachmentsScreen({super.key, this.controller, this.runtime});

  final MyAttachmentsController? controller;
  final ClientRuntime? runtime;

  @override
  State<MyAttachmentsScreen> createState() => _MyAttachmentsScreenState();
}

class _MyAttachmentsScreenState extends State<MyAttachmentsScreen> {
  late MyAttachmentsController _controller;
  final TextEditingController _conversation = TextEditingController();
  ClientRuntime? _runtime;
  HostConnection? _connection;
  ContentRefThumbnailCache? _ownedThumbnails;
  bool _ownsController = false;

  @override
  void initState() {
    super.initState();
    final injected = widget.controller;
    if (injected != null) {
      _controller = injected;
      _controller.start();
      return;
    }
    _runtime = widget.runtime;
    _buildRuntimeController();
    _runtime?.addListener(_onRuntimeChanged);
    _controller.start();
  }

  void _buildRuntimeController() {
    final runtime = _runtime;
    _ownedThumbnails?.dispose();
    _ownedThumbnails = null;
    _connection = runtime?.connection;
    _accountId = runtime?.connectedAccountId;
    if (runtime == null) {
      _ownsController = true;
      _controller = MyAttachmentsController(
        deps: MyAttachmentsControllerDeps(
          readAccess: () => ContentRefAccess.unbound,
        ),
      );
      return;
    }
    final connection = runtime.connection;
    final accountId = runtime.connectedAccountId;
    final usable = connection != null && accountId != null;
    final api = usable ? MyAttachmentsApi(connection) : null;
    ContentRefThumbnailCache? thumbnails;
    if (usable) {
      thumbnails = createContentRefThumbnailCache(
        connection: connection,
        accountId: accountId,
      );
      _ownedThumbnails = thumbnails;
    }
    _ownsController = true;

    ContentRefAccess access() {
      if (!runtime.authenticated || runtime.connectedAccountId != accountId) {
        return ContentRefAccess.signedOut;
      }
      if (runtime.locked) return ContentRefAccess.locked;
      final current = runtime.connection;
      if (current == null) return ContentRefAccess.unbound;
      if (!runtime.online) return ContentRefAccess.offline;
      return ContentRefAccess.ready;
    }

    _controller = MyAttachmentsController(
      deps: MyAttachmentsControllerDeps(
        readAccess: access,
        loadPage: api == null
            ? null
            : ({
                required int limit,
                String? cursor,
                ContentRefSourceKind? sourceKind,
                String? conversationId,
              }) => api.list(
                limit: limit,
                cursor: cursor,
                sourceKind: sourceKind,
                conversationId: conversationId,
              ),
        hide: api == null
            ? null
            : (String refId, {required bool hidden}) async {
                await api.setHidden(refId, hidden: hidden);
              },
        revoke: api == null
            ? null
            : (String refId, {required int expectedRevision}) =>
                  api.revoke(refId, expectedRevision: expectedRevision),
        openSource: usable
            ? (ContentRefView view) async {
                final result = await runtime.openContentRefMessageSource(
                  conversationId: view.scopeId,
                  messageId: view.sourceId,
                );
                if (!result.opened) return ContentRefOpenOutcome.unavailable;
                return result.located
                    ? ContentRefOpenOutcome.located
                    : ContentRefOpenOutcome.openedOnly;
              }
            : null,
        thumbnails: thumbnails,
        downloader: () => runtime.contentDownloader,
        // 保存/分享前复查当前来源权限与版本：重新读取 /content-refs/{refId}，
        // 比对暂存文件名中的版本/摘要与文件长度；锁定/换号/离线一律拒绝或延后。
        verify: (ContentRefView view, File staged) async {
          final current = runtime.connection;
          if (current == null ||
              runtime.locked ||
              !runtime.authenticated ||
              runtime.connectedAccountId != accountId) {
            return ContentRefFileCheck.revoked;
          }
          if (!runtime.online) return ContentRefFileCheck.offline;
          return contentRefFileVerifier(current)(view, staged);
        },
        save: usable ? contentRefFileSaver(runtime.native) : null,
        share: usable ? contentRefFileSharer(runtime.native) : null,
        readImage: usable
            ? (ContentRefView view) =>
                  readContentRefPreviewBytes(connection, view)
            : null,
        readAudio: usable
            ? (ContentRefView view) => readContentRefAudio(connection, view)
            : null,
      ),
    );
  }

  void _onRuntimeChanged() {
    final runtime = _runtime;
    if (runtime == null || !_ownsController) return;
    if (runtime.connection != _connection ||
        runtime.connectedAccountId != _accountId) {
      // Connection/account swap: rebuild against the new session (old
      // controller and its thumbnail cache are dropped; no metadata survives).
      final old = _controller;
      final oldThumbnails = _ownedThumbnails;
      _ownedThumbnails = null;
      _accountId = runtime.connectedAccountId;
      _buildRuntimeController();
      old.dispose();
      oldThumbnails?.dispose();
      if (mounted) setState(() {});
      _controller.start();
      return;
    }
    _controller.refreshAccess();
  }

  String? _accountId;

  @override
  void didUpdateWidget(MyAttachmentsScreen oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.controller != widget.controller ||
        oldWidget.runtime != widget.runtime) {
      _runtime?.removeListener(_onRuntimeChanged);
      if (_ownsController) {
        _controller.dispose();
        _ownedThumbnails?.dispose();
        _ownedThumbnails = null;
        _ownsController = false;
      }
      _runtime = widget.runtime;
      final injected = widget.controller;
      if (injected != null) {
        _controller = injected;
        _controller.start();
      } else {
        _accountId = _runtime?.connectedAccountId;
        _buildRuntimeController();
        _runtime?.addListener(_onRuntimeChanged);
        _controller.start();
      }
    }
  }

  @override
  void dispose() {
    _runtime?.removeListener(_onRuntimeChanged);
    _conversation.dispose();
    if (_ownsController) {
      _controller.dispose();
      _ownedThumbnails?.dispose();
    }
    super.dispose();
  }

  Future<void> _openSource(ContentRefView view) async {
    final outcome = await _controller.openSource(view);
    if (!mounted) return;
    if (outcome == ContentRefOpenOutcome.unavailable) {
      _controller.showNotice(
        '暂时无法打开来源会话（可能已退出该会话、会话已删除、当前离线或已锁定）。',
        error: true,
      );
      return;
    }
    // The shell already selected the conversation (and started M4 locate when
    // possible); leave this route so the chat is actually visible.
    final navigator = Navigator.of(context);
    if (navigator.canPop()) navigator.pop();
  }

  void _openImagePreview(ContentRefView view) {
    Navigator.of(context).push(
      MaterialPageRoute<void>(
        builder: (_) => _ContentRefImagePreviewScreen(
          view: view,
          read: _controller.readImagePreview,
        ),
      ),
    );
  }

  void _openAudioPreview(ContentRefView view) {
    Navigator.of(context).push(
      MaterialPageRoute<void>(
        builder: (_) => _ContentRefAudioPreviewScreen(
          view: view,
          read: _controller.readAudioPreview,
          onOpenSource: () async {
            Navigator.of(context).pop();
            await _openSource(view);
          },
        ),
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    final controller = _controller;
    return ListenableBuilder(
      listenable: controller,
      builder: (BuildContext context, Widget? _) => Scaffold(
        appBar: AppBar(
          title: const Text('我的附件'),
          actions: <Widget>[
            IconButton(
              key: const Key('my-attachments-refresh'),
              tooltip: '刷新',
              icon: const Icon(Icons.refresh),
              onPressed:
                  controller.access == ContentRefAccess.ready &&
                      !controller.loading
                  ? () => controller.load()
                  : null,
            ),
          ],
        ),
        body: SafeArea(
          child: LayoutBuilder(
            builder: (BuildContext context, BoxConstraints constraints) {
              final double side = _pageInset(constraints.maxWidth);
              return ListView(
                key: const Key('my-attachments-list'),
                padding: EdgeInsets.fromLTRB(
                  side,
                  JySpace.lg,
                  side,
                  JySpace.x3,
                ),
                children: <Widget>[
                  _Note(
                    '这里列出当前账号有权读取的全部来源引用（含他人上传）：消息、群文件、'
                    '群相册、动态、生成图与 Agent 产物。隐藏只影响你的列表；'
                    '撤销只作用于这一条来源引用。',
                  ),
                  const SizedBox(height: JySpace.lg),
                  ..._body(context, controller),
                ],
              );
            },
          ),
        ),
      ),
    );
  }

  List<Widget> _body(BuildContext context, MyAttachmentsController controller) {
    switch (controller.access) {
      case ContentRefAccess.locked:
        return <Widget>[
          StatusPanel(
            key: const Key('my-attachments-locked'),
            icon: Icons.lock_outline,
            title: '应用已锁定',
            detail: '解锁后查看你的附件；锁定期间不保留列表或缩略图。',
          ),
        ];
      case ContentRefAccess.signedOut:
        return <Widget>[
          StatusPanel(
            key: const Key('my-attachments-signed-out'),
            icon: Icons.person_outline,
            title: '登录后查看我的附件',
            detail: '需要已认证的宿主连接；未登录时不读取、不显示任何附件元数据。',
          ),
        ];
      case ContentRefAccess.unbound:
        return <Widget>[
          StatusPanel(
            key: const Key('my-attachments-unbound'),
            icon: Icons.cloud_off_outlined,
            title: '未连接宿主',
            detail: '请先登录并解锁后使用「我的附件」；当前没有可用的宿主连接。',
          ),
        ];
      case ContentRefAccess.offline:
        return <Widget>[
          StatusPanel(
            key: const Key('my-attachments-offline'),
            icon: Icons.wifi_off_outlined,
            title: '当前离线',
            detail: '联网后再读取「我的附件」；离线时不显示未确认的列表。',
            tone: StatusTone.offline,
            action: TextButton(
              key: const Key('my-attachments-retry'),
              onPressed: controller.load,
              child: const Text('重试'),
            ),
          ),
        ];
      case ContentRefAccess.ready:
        break;
    }
    return <Widget>[
      _Filters(controller: controller, conversation: _conversation),
      if (controller.conversationError != null)
        Padding(
          padding: const EdgeInsets.only(top: JySpace.xs),
          child: Text(
            controller.conversationError!,
            key: const Key('my-attachments-conversation-error'),
            style: Theme.of(context).textTheme.bodySmall
                ?.copyWith(color: JyPalette.of(context).danger),
          ),
        ),
      const SizedBox(height: JySpace.md),
      if (controller.notice != null && !controller.noticeAtLoadMore)
        _NoticeBanner(controller: controller),
      if (controller.loading)
        const Padding(
          padding: EdgeInsets.symmetric(vertical: JySpace.x3),
          child: Center(
            child: JyBusyIndicator(
              key: Key('my-attachments-loading'),
              label: '正在读取我的附件',
            ),
          ),
        )
      else if (controller.failure != MyAttachmentsFailure.none &&
          controller.items.isEmpty)
        StatusPanel(
          key: const Key('my-attachments-error'),
          icon: Icons.error_outline,
          title: controller.errorMessage ?? '读取失败',
          detail: '不会自动重试，也不显示未确认的内容；请手动重试。',
          tone: StatusTone.error,
          action: FilledButton.tonal(
            key: const Key('my-attachments-retry'),
            onPressed: controller.load,
            child: const Text('重试'),
          ),
        )
      else if (controller.loadedOnce && controller.items.isEmpty)
        StatusPanel(
          key: const Key('my-attachments-empty'),
          icon: Icons.inbox_outlined,
          title: controller.hasActiveFilters ? '没有符合筛选条件的附件' : '还没有可显示的附件',
          detail: controller.hasActiveFilters
              ? '可以清除筛选查看全部；隐藏项与已撤销的引用不会出现。'
              : '当前账号可见的来源引用为空，或都已被你隐藏。',
          action: controller.hasActiveFilters
              ? TextButton(
                  key: const Key('my-attachments-clear-filters'),
                  onPressed: () {
                    _conversation.clear();
                    controller.clearFilters();
                  },
                  child: const Text('清除筛选'),
                )
              : null,
        )
      else ...<Widget>[
        for (final (int index, ContentRefView view)
            in controller.items.indexed) ...<Widget>[
          if (index > 0)
            Divider(
              height: 1,
              thickness: 1,
              color: JyPalette.of(context).hairline,
            ),
          _AttachmentRow(
            controller: controller,
            view: view,
            onPreviewImage: () => _openImagePreview(view),
            onPreviewAudio: () => _openAudioPreview(view),
            onOpenSource: () => _openSource(view),
          ),
        ],
        if (controller.notice != null && controller.noticeAtLoadMore)
          Padding(
            padding: const EdgeInsets.only(top: JySpace.sm),
            child: _NoticeBanner(controller: controller),
          ),
        if (controller.hasMore) ...<Widget>[
          const SizedBox(height: JySpace.sm),
          Center(
            child: TextButton(
              key: const Key('my-attachments-load-more'),
              onPressed: controller.loadingMore ? null : controller.loadMore,
              child: Text(controller.loadingMore ? '加载中…' : '加载更多'),
            ),
          ),
        ],
      ],
    ];
  }
}

class _Note extends StatelessWidget {
  const _Note(this.message);

  final String message;

  @override
  Widget build(BuildContext context) {
    final JyPalette palette = JyPalette.of(context);
    return Row(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: <Widget>[
        Icon(Icons.info_outline, size: 16, color: palette.text3),
        const SizedBox(width: JySpace.sm),
        Expanded(
          child: Text(
            message,
            style: Theme.of(context).textTheme.bodySmall
                ?.copyWith(color: palette.text3),
          ),
        ),
      ],
    );
  }
}

class _Filters extends StatelessWidget {
  const _Filters({required this.controller, required this.conversation});

  final MyAttachmentsController controller;
  final TextEditingController conversation;

  static String _wire(ContentRefSourceKind? kind) => kind?.wire ?? 'all';

  @override
  Widget build(BuildContext context) {
    final TextTheme text = Theme.of(context).textTheme;
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: <Widget>[
        Text('来源筛选', style: text.labelMedium),
        const SizedBox(height: JySpace.xs),
        Wrap(
          spacing: JySpace.xs,
          runSpacing: JySpace.xs,
          children: <Widget>[
            for (final kind in <ContentRefSourceKind?>[
              null,
              ...ContentRefSourceKind.values,
            ])
              ChoiceChip(
                key: Key('my-attachments-filter-${_wire(kind)}'),
                label: Text(kind == null ? '全部' : _filterLabel(kind)),
                selected: controller.sourceKind == kind,
                onSelected: (_) => controller.setSourceKind(kind),
              ),
          ],
        ),
        const SizedBox(height: JySpace.sm),
        Row(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: <Widget>[
            Expanded(
              child: TextField(
                key: const Key('my-attachments-conversation'),
                controller: conversation,
                textInputAction: TextInputAction.search,
                decoration: const InputDecoration(
                  isDense: true,
                  labelText: '会话筛选（可选，输入会话 ID）',
                  prefixIcon: Icon(Icons.filter_list),
                ),
                onSubmitted: controller.applyConversationFilter,
              ),
            ),
            const SizedBox(width: JySpace.sm),
            FilledButton.tonal(
              key: const Key('my-attachments-conversation-apply'),
              onPressed: () =>
                  controller.applyConversationFilter(conversation.text),
              child: const Text('应用'),
            ),
            if (controller.conversationId != null)
              TextButton(
                key: const Key('my-attachments-conversation-clear'),
                onPressed: () {
                  conversation.clear();
                  controller.clearConversationFilter();
                },
                child: const Text('清除'),
              ),
          ],
        ),
      ],
    );
  }

  static String _filterLabel(ContentRefSourceKind kind) => switch (kind) {
    ContentRefSourceKind.message => '聊天消息',
    ContentRefSourceKind.groupFile => '群文件',
    ContentRefSourceKind.groupAlbum => '群相册',
    ContentRefSourceKind.moment => '动态',
    ContentRefSourceKind.generatedImage => '生成图',
    ContentRefSourceKind.agentArtifact => 'Agent 产物',
  };
}

class _NoticeBanner extends StatelessWidget {
  const _NoticeBanner({required this.controller});

  final MyAttachmentsController controller;

  @override
  Widget build(BuildContext context) {
    final JyPalette palette = JyPalette.of(context);
    final TextTheme text = Theme.of(context).textTheme;
    final undo = controller.undo;
    final notice = controller.notice;
    final error = controller.noticeIsError;
    return Container(
      key: const Key('my-attachments-notice'),
      margin: const EdgeInsets.only(bottom: JySpace.md),
      padding: const EdgeInsets.fromLTRB(
        JySpace.md,
        JySpace.sm,
        JySpace.xs,
        JySpace.sm,
      ),
      decoration: BoxDecoration(
        color: error ? palette.dangerSoft : palette.raised,
        borderRadius: BorderRadius.circular(JyRadius.md),
        border: Border.all(color: error ? palette.danger : palette.hairline),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: <Widget>[
          Row(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: <Widget>[
              Icon(
                error ? Icons.error_outline : Icons.info_outline,
                size: 18,
                color: error ? palette.danger : palette.text2,
              ),
              const SizedBox(width: JySpace.sm),
              Expanded(
                child: Semantics(
                  container: true,
                  liveRegion: true,
                  child: Text(
                    notice ?? '',
                    key: const Key('my-attachments-notice-text'),
                    style: text.bodySmall?.copyWith(
                      color: error ? palette.text1 : palette.text2,
                    ),
                  ),
                ),
              ),
              IconButton(
                key: const Key('my-attachments-dismiss-notice'),
                tooltip: '关闭提示',
                visualDensity: VisualDensity.compact,
                icon: const Icon(Icons.close, size: 18),
                onPressed: controller.dismissNotice,
              ),
            ],
          ),
          if (undo != null)
            Padding(
              padding: const EdgeInsets.only(top: JySpace.xs),
              child: Row(
                key: const Key('my-attachments-undo-banner'),
                children: <Widget>[
                  Expanded(
                    child: Text(
                      '已隐藏：${undo.view.title}',
                      style: text.bodySmall?.copyWith(color: palette.text2),
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                    ),
                  ),
                  TextButton(
                    key: const Key('my-attachments-undo'),
                    onPressed: controller.undoing ? null : controller.undoHide,
                    child: Text(controller.undoing ? '恢复中…' : '撤销隐藏'),
                  ),
                ],
              ),
            ),
        ],
      ),
    );
  }
}

class _AttachmentRow extends StatelessWidget {
  const _AttachmentRow({
    required this.controller,
    required this.view,
    required this.onPreviewImage,
    required this.onPreviewAudio,
    required this.onOpenSource,
  });

  final MyAttachmentsController controller;
  final ContentRefView view;
  final VoidCallback onPreviewImage;
  final VoidCallback onPreviewAudio;
  final VoidCallback onOpenSource;

  @override
  Widget build(BuildContext context) {
    final cache = controller.thumbnails;
    if (cache == null) return _row(context);
    return ListenableBuilder(
      listenable: cache,
      builder: (BuildContext context, Widget? _) => _row(context),
    );
  }

  Widget _row(BuildContext context) {
    final JyPalette palette = JyPalette.of(context);
    final TextTheme text = Theme.of(context).textTheme;
    final String refId = view.refId;
    final cache = controller.thumbnails;
    final busy = controller.isBusy(refId);
    final imagePreview = view.canPreviewImage;
    final entry = cache?.entryFor(view);
    return Padding(
      key: Key('my-attachment-$refId'),
      padding: const EdgeInsets.symmetric(vertical: JySpace.md),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: <Widget>[
          Row(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: <Widget>[
              if (imagePreview && cache != null)
                _ContentRefThumbnail(
                  view: view,
                  cache: cache,
                  onPreview: onPreviewImage,
                )
              else
                JyIconTile(icon: _rowIcon(view)),
              const SizedBox(width: JySpace.md),
              Expanded(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: <Widget>[
                    Text(
                      view.title,
                      key: Key('my-attachment-$refId-title'),
                      style: text.titleSmall,
                      maxLines: 2,
                      overflow: TextOverflow.ellipsis,
                    ),
                    const SizedBox(height: 2),
                    Text(
                      view.summary,
                      key: Key('my-attachment-$refId-summary'),
                      style: text.bodySmall?.copyWith(
                        color: palette.text3,
                        fontFeatures: JyTypography.tabularFigures,
                      ),
                    ),
                    const SizedBox(height: 2),
                    Text(
                      _availability(entry),
                      key: Key('my-attachment-$refId-availability'),
                      style: text.bodySmall?.copyWith(color: palette.text2),
                    ),
                    Wrap(
                      crossAxisAlignment: WrapCrossAlignment.center,
                      children: <Widget>[
                        if (imagePreview)
                          TextButton(
                            key: Key('my-attachment-$refId-preview-image'),
                            onPressed: onPreviewImage,
                            child: const Text('预览'),
                          ),
                        if (view.canPreviewAudio)
                          TextButton(
                            key: Key('my-attachment-$refId-preview-audio'),
                            onPressed: onPreviewAudio,
                            child: const Text('语音预览'),
                          ),
                        if (view.sourceKind == ContentRefSourceKind.message)
                          TextButton(
                            key: Key('my-attachment-$refId-source'),
                            onPressed: onOpenSource,
                            child: const Text('查看来源'),
                          ),
                        TextButton(
                          key: Key('my-attachment-$refId-hide'),
                          onPressed: busy ? null : () => controller.hide(view),
                          child: const Text('隐藏'),
                        ),
                        TextButton(
                          key: Key('my-attachment-$refId-revoke'),
                          style: TextButton.styleFrom(
                            foregroundColor: palette.danger,
                          ),
                          onPressed: busy
                              ? null
                              : () => _confirmRevoke(context),
                          child: const Text('撤销'),
                        ),
                      ],
                    ),
                  ],
                ),
              ),
            ],
          ),
          if (view.isDownloadableFile)
            Padding(
              padding: const EdgeInsets.only(top: JySpace.sm),
              child: ContentRefDownloadCard(
                view: view,
                keyPrefix: 'file-$refId',
                downloader: controller.downloader,
                verify: controller.verify,
                save: controller.save,
                share: controller.share,
                onUnavailable: () => controller.handleUnavailable(view),
              ),
            ),
        ],
      ),
    );
  }

  String _availability(ContentRefThumbnailEntry? entry) {
    final preview = view.previewKind;
    if (view.isDownloadableFile) {
      return '普通文件：下载并校验后保存到本机或系统分享；保存/分享前会重新核对来源版本。';
    }
    switch (preview) {
      case ContentRefPreviewKind.messageImage:
      case ContentRefPreviewKind.groupAlbumImage:
      case ContentRefPreviewKind.momentImage:
      case ContentRefPreviewKind.generatedImage:
        if (entry != null && entry.isFailed) {
          return switch (entry.failure) {
            ContentRefThumbnailFailure.oversizedInput =>
              '图片超过 8 MiB，不生成缩略图；可点「预览」或在来源中查看。',
            ContentRefThumbnailFailure.denied =>
              '媒体不可用或无权查看（来源可能已撤销）；可点「预览」重试。',
            ContentRefThumbnailFailure.offline => '当前离线，缩略图暂不可用；联网后重试。',
            ContentRefThumbnailFailure.oversizedImage =>
              '图片解码像素超过缩略图预算；可点「预览」或在来源中查看。',
            _ => '缩略图无法生成（${entry.message}）；可点「预览」重试。',
          };
        }
        return '点击缩略图或「预览」查看原图（缩略图上限 480px / 8 MiB）。';
      case ContentRefPreviewKind.messageAudio:
        return '语音：通过现有消息语音路由读取预览；本页不另起播放器。';
      case ContentRefPreviewKind.file:
        return '普通文件：下载并校验后保存到本机或系统分享。';
      case ContentRefPreviewKind.unsupported:
        return '该来源暂不支持预览；可回到来源处查看。';
    }
  }

  Future<void> _confirmRevoke(BuildContext context) async {
    final confirmed = await showDialog<bool>(
      context: context,
      builder: (BuildContext dialogContext) => AlertDialog(
        key: const Key('my-attachment-revoke-dialog'),
        title: const Text('撤销这条附件引用？'),
        content: Text(
          '${_revokeConsequence(view)}\n\n'
          '只作用于这一条来源引用（${view.refId}）；其他合法引用、文件字节与配额'
          '不在此处删除。此操作不可在本页撤销。',
        ),
        actions: <Widget>[
          TextButton(
            key: const Key('my-attachment-revoke-cancel'),
            onPressed: () => Navigator.of(dialogContext).pop(false),
            child: const Text('取消'),
          ),
          FilledButton(
            key: const Key('my-attachment-revoke-confirm'),
            onPressed: () => Navigator.of(dialogContext).pop(true),
            child: const Text('确认撤销'),
          ),
        ],
      ),
    );
    if (confirmed == true && !controller.isBusy(view.refId)) {
      await controller.revoke(view);
    }
  }

  static String _revokeConsequence(ContentRefView view) =>
      switch (view.sourceKind) {
        ContentRefSourceKind.message => '将撤回来源消息（需为发送者、24 小时内且仍可发言）。',
        ContentRefSourceKind.groupFile => '将删除来源群文件条目（需为上传者或群主）。',
        ContentRefSourceKind.groupAlbum => '将删除来源群相册条目（需为上传者或群主）。',
        ContentRefSourceKind.moment => '将删除来源动态（仅作者）。',
        ContentRefSourceKind.generatedImage => '将撤销该生成图引用（仅所有者）；不会删除其他引用。',
        ContentRefSourceKind.agentArtifact =>
          '将删除你的 Agent 产物库条目（仅所有者）；附件字节保留给其他合法引用。',
      };
}

IconData _rowIcon(ContentRefView view) => switch (view.kind) {
  'image' => Icons.image_outlined,
  'audio' => Icons.mic_none_outlined,
  'video' => Icons.videocam_outlined,
  'file' => Icons.insert_drive_file_outlined,
  _ => Icons.attach_file_outlined,
};

/// 缩略图：72×72 方框；读取走共享缓存（480 档、LRU、并发 2）。
class _ContentRefThumbnail extends StatefulWidget {
  const _ContentRefThumbnail({
    required this.view,
    required this.cache,
    required this.onPreview,
  });

  final ContentRefView view;
  final ContentRefThumbnailCache cache;
  final VoidCallback onPreview;

  @override
  State<_ContentRefThumbnail> createState() => _ContentRefThumbnailState();
}

class _ContentRefThumbnailState extends State<_ContentRefThumbnail> {
  bool _scheduled = false;

  @override
  void initState() {
    super.initState();
    _schedule();
  }

  @override
  void didUpdateWidget(_ContentRefThumbnail oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.view.refId != widget.view.refId ||
        oldWidget.view.revision != widget.view.revision ||
        oldWidget.cache != widget.cache) {
      _schedule();
    }
  }

  void _schedule() {
    if (_scheduled) return;
    _scheduled = true;
    WidgetsBinding.instance.addPostFrameCallback((_) {
      _scheduled = false;
      if (!mounted) return;
      final entry = widget.cache.entryFor(widget.view);
      if (entry.phase == ContentRefThumbnailPhase.idle) {
        widget.cache.load(widget.view).ignore();
      }
    });
  }

  @override
  Widget build(BuildContext context) {
    final cache = widget.cache;
    return ListenableBuilder(
      listenable: cache,
      builder: (BuildContext context, Widget? _) {
        final entry = cache.entryFor(widget.view);
        if (entry.phase == ContentRefThumbnailPhase.idle) _schedule();
        return _tile(context, entry);
      },
    );
  }

  Widget _tile(BuildContext context, ContentRefThumbnailEntry entry) {
    final JyPalette palette = JyPalette.of(context);
    final String refId = widget.view.refId;
    final Widget body;
    if (entry.isReady) {
      body = _tileContent(
        context,
        Image(
          key: Key('my-attachment-$refId-thumbnail-image'),
          image: ResizeImage(
            MemoryImage(entry.bytes!),
            width: ContentRefThumbnailCache.targetLogicalPx,
            height: ContentRefThumbnailCache.targetLogicalPx,
            policy: ResizeImagePolicy.fit,
          ),
          width: 72,
          height: 72,
          fit: BoxFit.cover,
          gaplessPlayback: true,
          semanticLabel: widget.view.title,
          errorBuilder: (BuildContext context, Object error, StackTrace? _) =>
              Icon(Icons.broken_image_outlined, color: palette.text3),
        ),
        onTap: widget.onPreview,
      );
    } else if (entry.isFailed) {
      body = _tileContent(
        context,
        Column(
          mainAxisSize: MainAxisSize.min,
          children: <Widget>[
            Icon(Icons.broken_image_outlined, size: 20, color: palette.text3),
            const SizedBox(height: 2),
            Text(
              '重试',
              style: Theme.of(context).textTheme.labelSmall
                  ?.copyWith(color: palette.text2),
            ),
          ],
        ),
        onTap: () => widget.cache.retry(widget.view).ignore(),
        retry: true,
      );
    } else {
      body = _tileContent(
        context,
        SizedBox.square(
          dimension: 18,
          child: JyBusyIndicator(label: '正在生成缩略图'),
        ),
        onTap: widget.onPreview,
      );
    }
    return body;
  }

  Widget _tileContent(
    BuildContext context,
    Widget child, {
    required VoidCallback onTap,
    bool retry = false,
  }) {
    final JyPalette palette = JyPalette.of(context);
    return SizedBox(
      width: 72,
      height: 72,
      child: JyShapes.clip(
        radius: JyRadius.sm,
        child: Material(
          color: palette.raised,
          child: InkWell(
            key: Key(
              retry
                  ? 'my-attachment-${widget.view.refId}-thumbnail-retry'
                  : 'my-attachment-${widget.view.refId}-thumbnail',
            ),
            onTap: onTap,
            child: Center(child: child),
          ),
        ),
      ),
    );
  }
}

/// 图片预览页：按需读取原图（受当前会话门控），失败可重试；不写盘。
class _ContentRefImagePreviewScreen extends StatefulWidget {
  const _ContentRefImagePreviewScreen({required this.view, required this.read});

  final ContentRefView view;
  final Future<Uint8List> Function(ContentRefView view) read;

  @override
  State<_ContentRefImagePreviewScreen> createState() =>
      _ContentRefImagePreviewScreenState();
}

class _ContentRefImagePreviewScreenState
    extends State<_ContentRefImagePreviewScreen> {
  Uint8List? _bytes;
  String? _error;
  bool _loading = true;
  int _attempt = 0;

  @override
  void initState() {
    super.initState();
    _load();
  }

  Future<void> _load() async {
    final attempt = ++_attempt;
    setState(() {
      _loading = true;
      _error = null;
    });
    try {
      final bytes = await widget.read(widget.view);
      if (!mounted || attempt != _attempt) return;
      setState(() {
        _bytes = bytes;
        _loading = false;
      });
    } on ContentRefThumbnailFetchException catch (error) {
      if (!mounted || attempt != _attempt) return;
      setState(() {
        _loading = false;
        _error = error.message;
      });
    } on ContentRefPreviewUnsupported catch (error) {
      if (!mounted || attempt != _attempt) return;
      setState(() {
        _loading = false;
        _error = error.message;
      });
    } catch (_) {
      if (!mounted || attempt != _attempt) return;
      setState(() {
        _loading = false;
        _error = '图片暂不可用';
      });
    }
  }

  @override
  Widget build(BuildContext context) {
    final JyPalette palette = JyPalette.of(context);
    final TextTheme text = Theme.of(context).textTheme;
    final view = widget.view;
    return Scaffold(
      key: const Key('content-ref-preview'),
      appBar: AppBar(title: Text(view.title)),
      body: SafeArea(
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: <Widget>[
            Padding(
              padding: const EdgeInsets.fromLTRB(
                JySpace.lg,
                JySpace.sm,
                JySpace.lg,
                JySpace.sm,
              ),
              child: Text(
                view.summary,
                key: const Key('content-ref-preview-meta'),
                style: text.bodySmall?.copyWith(color: palette.text3),
              ),
            ),
            Expanded(
              child: _loading
                  ? const Center(
                      child: JyBusyIndicator(
                        key: Key('content-ref-preview-loading'),
                        label: '正在读取图片',
                      ),
                    )
                  : _error != null
                  ? StatusPanel(
                      key: const Key('content-ref-preview-error'),
                      icon: Icons.broken_image_outlined,
                      title: _error!,
                      detail: '来源媒体可能已撤销、被移除或当前离线；不会显示缓存中的旧图。',
                      tone: StatusTone.error,
                      action: TextButton(
                        key: const Key('content-ref-preview-retry'),
                        onPressed: _load,
                        child: const Text('重试'),
                      ),
                    )
                  : InteractiveViewer(
                      key: const Key('content-ref-preview-viewer'),
                      maxScale: 4,
                      child: Center(
                        child: Image(
                          key: const Key('content-ref-preview-image'),
                          image: ResizeImage(
                            MemoryImage(_bytes!),
                            width: 1600,
                            height: 1600,
                            policy: ResizeImagePolicy.fit,
                          ),
                          fit: BoxFit.contain,
                          semanticLabel: view.title,
                          errorBuilder:
                              (
                                BuildContext context,
                                Object error,
                                StackTrace? _,
                              ) => Text(
                                '图片无法显示（解码失败）',
                                key: const Key(
                                  'content-ref-preview-decode-error',
                                ),
                                style: text.bodyMedium?.copyWith(
                                  color: palette.text2,
                                ),
                              ),
                        ),
                      ),
                    ),
            ),
          ],
        ),
      ),
    );
  }
}

/// 语音预览页：通过现有消息语音路由读取并核对字节；播放/转写留在来源消息。
class _ContentRefAudioPreviewScreen extends StatefulWidget {
  const _ContentRefAudioPreviewScreen({
    required this.view,
    required this.read,
    required this.onOpenSource,
  });

  final ContentRefView view;
  final Future<ContentRefAudioPayload> Function(ContentRefView view) read;
  final VoidCallback onOpenSource;

  @override
  State<_ContentRefAudioPreviewScreen> createState() =>
      _ContentRefAudioPreviewScreenState();
}

class _ContentRefAudioPreviewScreenState
    extends State<_ContentRefAudioPreviewScreen> {
  ContentRefAudioPayload? _payload;
  String? _error;
  bool _loading = true;

  @override
  void initState() {
    super.initState();
    _load();
  }

  Future<void> _load() async {
    setState(() {
      _loading = true;
      _error = null;
    });
    try {
      final payload = await widget.read(widget.view);
      if (!mounted) return;
      setState(() {
        _payload = payload;
        _loading = false;
      });
    } on ContentRefThumbnailFetchException catch (error) {
      if (!mounted) return;
      setState(() {
        _loading = false;
        _error = error.message;
      });
    } on ContentRefPreviewUnsupported catch (error) {
      if (!mounted) return;
      setState(() {
        _loading = false;
        _error = error.message;
      });
    } catch (_) {
      if (!mounted) return;
      setState(() {
        _loading = false;
        _error = '语音暂不可用';
      });
    }
  }

  @override
  Widget build(BuildContext context) {
    final JyPalette palette = JyPalette.of(context);
    final TextTheme text = Theme.of(context).textTheme;
    final view = widget.view;
    final payload = _payload;
    return Scaffold(
      key: const Key('content-ref-audio-preview'),
      appBar: AppBar(title: Text(view.title)),
      body: SafeArea(
        child: ListView(
          padding: const EdgeInsets.all(JySpace.lg),
          children: <Widget>[
            Text(
              view.summary,
              style: text.bodySmall?.copyWith(color: palette.text3),
            ),
            const SizedBox(height: JySpace.lg),
            if (_loading)
              const Center(
                child: JyBusyIndicator(
                  key: Key('content-ref-audio-loading'),
                  label: '正在读取语音',
                ),
              )
            else if (_error != null)
              StatusPanel(
                key: const Key('content-ref-audio-error'),
                icon: Icons.mic_off_outlined,
                title: _error!,
                detail: '语音可能已撤销、被移除或当前离线；不会播放缓存中的旧语音。',
                tone: StatusTone.error,
                action: TextButton(
                  key: const Key('content-ref-audio-retry'),
                  onPressed: _load,
                  child: const Text('重试'),
                ),
              )
            else ...<Widget>[
              Container(
                key: const Key('content-ref-audio-read'),
                padding: const EdgeInsets.all(JySpace.md),
                decoration: BoxDecoration(
                  color: palette.raised,
                  borderRadius: BorderRadius.circular(JyRadius.md),
                  border: Border.all(color: palette.hairline),
                ),
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: <Widget>[
                    Text('已通过受权路由读取语音', style: text.titleSmall),
                    const SizedBox(height: JySpace.xs),
                    Text(
                      '格式 ${payload!.mime} · ${ContentRefView.formatBytes(payload.bytes.length)}'
                      '${payload.wavDurationMs != null ? ' · ${(payload.wavDurationMs! / 1000).toStringAsFixed(1)} 秒' : ''}',
                      style: text.bodySmall?.copyWith(color: palette.text2),
                    ),
                    const SizedBox(height: 2),
                    Text(
                      'SHA-256 ${payload.sha256.substring(0, 16)}…',
                      style: text.bodySmall?.copyWith(
                        color: palette.text3,
                        fontFeatures: JyTypography.tabularFigures,
                      ),
                    ),
                  ],
                ),
              ),
              const SizedBox(height: JySpace.md),
              Text(
                '本页只做读取与校验预览，不另起播放器；播放与转写请回到来源消息中的现有语音控件。',
                style: text.bodySmall?.copyWith(color: palette.text3),
              ),
              const SizedBox(height: JySpace.sm),
              Align(
                alignment: Alignment.centerLeft,
                child: FilledButton.tonal(
                  key: const Key('content-ref-audio-open-source'),
                  onPressed: widget.onOpenSource,
                  child: const Text('查看来源消息'),
                ),
              ),
            ],
          ],
        ),
      ),
    );
  }
}
