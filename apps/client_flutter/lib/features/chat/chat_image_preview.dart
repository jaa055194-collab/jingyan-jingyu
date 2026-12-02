import 'dart:async';

import 'package:material_ui/material_ui.dart';

import '../../app/shell_view_model.dart';
import '../../net/attachment_api.dart';
import '../../ui/jy_palette.dart';
import '../../ui/jy_tokens.dart';

/// Bounded decode box for inline thumbnails (logical px target).
const int chatImageThumbnailDecodeSize = 480;

/// What the current chat session allows for an inline image.
enum ChatImageAccess {
  /// Authenticated, online, unlocked and idle: the row may read its bytes.
  ready,

  /// Signed in, but the app is locked.
  locked,

  /// No authenticated host session.
  signedOut,

  /// Authenticated, but the host connection is offline.
  offline,

  /// A host write is in flight; wait for it to finish before reading.
  busy,
}

/// One row's image read state.
enum ChatImagePhase { idle, loading, ready, unavailable }

/// Immutable snapshot of one message image read.
class ChatImageEntry {
  const ChatImageEntry({this.phase = ChatImagePhase.idle, this.image});

  final ChatImagePhase phase;
  final MessageImage? image;
}

/// A per-session, bounded cache for inline chat images.
///
/// Rows request their own id once; rebuilds and scrolling reuse the cached
/// bytes. A hit never starts another host read, and scrolling back to a row
/// whose bytes were evicted only re-reads once. [syncSession] drops everything
/// when the account, conversation or lock state changes, so plaintext bytes
/// never survive a session boundary. The store never reads outside the
/// authenticated, unlocked, online session and never retries automatically.
class ChatImageStore extends ChangeNotifier {
  ChatImageStore({required this.readModel});

  /// Reads the model the pane is bound to right now; the pane can be handed a
  /// new model, and every read re-checks the live session.
  final ShellViewModel Function() readModel;

  /// Bound on cached message images (bytes and decoded providers).
  static const int maxEntries = 10;

  /// Bound on cached encoded bytes (the thumbnails decode to a smaller size).
  static const int maxBytes = 16 * 1024 * 1024;

  final Map<String, ChatImageEntry> _entries = <String, ChatImageEntry>{};
  final List<String> _order = <String>[];
  _ChatImageSession? _session;
  int _bytes = 0;
  int _generation = 0;
  bool _disposed = false;

  /// The current read state for [messageId]; idle when nothing is cached.
  ChatImageEntry entryFor(String messageId) =>
      _entries[messageId] ?? const ChatImageEntry();

  /// Drops the cache when the account, conversation or lock state changes.
  ///
  /// Called from a build, so it never notifies synchronously; the rows rebuild
  /// from that same build and a scheduled notification lets standalone
  /// listeners settle afterwards.
  void syncSession() {
    final ShellViewModel model = readModel();
    final _ChatImageSession key = _sessionOf(model);
    if (key == _session) return;
    _session = key;
    _generation++;
    _clear();
    scheduleMicrotask(() {
      if (!_disposed) notifyListeners();
    });
  }

  /// Drops the cache because the pane was handed a different model.
  void reset() {
    _generation++;
    _session = null;
    _clear();
  }

  /// Starts one host read for [messageId] when the session allows it.
  ///
  /// A ready, loading or unavailable entry is never replaced implicitly: a
  /// failed read stays visible until the user asks to retry.
  void load(String messageId) {
    final ShellViewModel model = readModel();
    final _ChatImageSession session = _sessionOf(model);
    _session ??= session;
    if (!_canStart(model)) return;
    final ChatImageEntry? existing = _entries[messageId];
    if (existing != null && existing.phase != ChatImagePhase.unavailable) {
      return;
    }
    final int generation = _generation;
    _remember(messageId, const ChatImageEntry(phase: ChatImagePhase.loading));
    notifyListeners();
    unawaited(_read(model, messageId, session, generation));
  }

  /// Explicit user retry: forget the failed entry and read it once more.
  void retry(String messageId) {
    if (!_canStart(readModel())) return;
    _forget(messageId);
    load(messageId);
  }

  Future<void> _read(
    ShellViewModel model,
    String messageId,
    _ChatImageSession session,
    int generation,
  ) async {
    MessageImage? image;
    try {
      image = await model.openImageAttachment(messageId);
    } catch (_) {
      image = null;
    }
    if (_disposed || generation != _generation) return;
    final ShellViewModel current = readModel();
    if (!identical(current, model) ||
        _sessionOf(current) != session ||
        !current.authenticated ||
        current.locked) {
      return;
    }
    if (image == null && !current.online) {
      // Going offline mid-read is not an error the user can retry; show the
      // honest offline state and read again when the connection returns.
      _forget(messageId);
      notifyListeners();
      return;
    }
    _remember(
      messageId,
      ChatImageEntry(
        phase: image == null
            ? ChatImagePhase.unavailable
            : ChatImagePhase.ready,
        image: image,
      ),
    );
    notifyListeners();
  }

  bool _canStart(ShellViewModel model) =>
      model.authenticated &&
      !model.locked &&
      model.online &&
      !model.busy &&
      model.selectedConversationId != null;

  _ChatImageSession _sessionOf(ShellViewModel model) => _ChatImageSession(
    account: model.connectedAccountId,
    conversation: model.selectedConversationId,
    authenticated: model.authenticated,
    locked: model.locked,
  );

  void _remember(String messageId, ChatImageEntry entry) {
    final ChatImageEntry? old = _entries[messageId];
    if (old?.image != null) {
      _bytes -= old!.image!.bytes.length;
    }
    _entries[messageId] = entry;
    if (entry.image != null) {
      _bytes += entry.image!.bytes.length;
    }
    _order
      ..remove(messageId)
      ..add(messageId);
    _trim();
  }

  void _forget(String messageId) {
    final ChatImageEntry? old = _entries.remove(messageId);
    _order.remove(messageId);
    final MessageImage? image = old?.image;
    if (image != null) {
      _bytes -= image.bytes.length;
      _evictDecoded(image);
    }
  }

  void _trim() {
    while (_entries.length > maxEntries || _bytes > maxBytes) {
      final String? victim = _nextVictim();
      if (victim == null) return;
      _forget(victim);
    }
  }

  /// Evict the oldest settled entry first; in-flight entries are only dropped
  /// when every cached entry is still loading (a scroll storm), and their late
  /// completion is ignored because the entry is gone.
  String? _nextVictim() {
    for (final String messageId in _order) {
      if (_entries[messageId]?.phase != ChatImagePhase.loading) {
        return messageId;
      }
    }
    return _order.isEmpty ? null : _order.first;
  }

  void _clear() {
    for (final ChatImageEntry entry in _entries.values) {
      final MessageImage? image = entry.image;
      if (image != null) {
        _evictDecoded(image);
      }
    }
    _entries.clear();
    _order.clear();
    _bytes = 0;
  }

  void _evictDecoded(MessageImage image) {
    final MemoryImage memory = MemoryImage(image.bytes);
    ResizeImage(
      memory,
      width: chatImageThumbnailDecodeSize,
      height: chatImageThumbnailDecodeSize,
      policy: ResizeImagePolicy.fit,
    ).evict();
    memory.evict();
  }

  @override
  void dispose() {
    _disposed = true;
    _generation++;
    _clear();
    super.dispose();
  }
}

class _ChatImageSession {
  const _ChatImageSession({
    required this.account,
    required this.conversation,
    required this.authenticated,
    required this.locked,
  });

  final String? account;
  final String? conversation;
  final bool authenticated;
  final bool locked;

  @override
  bool operator ==(Object other) =>
      other is _ChatImageSession &&
      other.account == account &&
      other.conversation == conversation &&
      other.authenticated == authenticated &&
      other.locked == locked;

  @override
  int get hashCode => Object.hash(account, conversation, authenticated, locked);
}

/// One inline image message thumbnail.
///
/// The row reads real bytes once, shows a stable placeholder while the read is
/// in flight, an honest error with a manual retry when it is refused, and a
/// locked/signed-out/offline notice when the session cannot read it at all.
/// Tapping a loaded thumbnail hands the already-read bytes to [onOpen]; no
/// second host read happens.
class ChatImagePreview extends StatefulWidget {
  const ChatImagePreview({
    super.key,
    required this.store,
    required this.messageId,
    required this.name,
    required this.access,
    required this.onOpen,
  });

  final ChatImageStore store;
  final String messageId;
  final String? name;
  final ChatImageAccess access;
  final ValueChanged<MessageImage> onOpen;

  @override
  State<ChatImagePreview> createState() => _ChatImagePreviewState();
}

class _ChatImagePreviewState extends State<ChatImagePreview> {
  static const double _maxWidth = 220;
  static const double _maxHeight = 220;
  static const double _placeholderHeight = 148;

  bool _loadScheduled = false;
  int _decodeAttempt = 0;

  @override
  void initState() {
    super.initState();
    _scheduleLoad();
  }

  @override
  void didUpdateWidget(ChatImagePreview oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.store != widget.store ||
        oldWidget.messageId != widget.messageId ||
        oldWidget.access != widget.access) {
      _scheduleLoad();
    }
  }

  /// Start the read after this frame: a row that is scrolled away before it is
  /// painted never touches the host.
  void _scheduleLoad() {
    if (_loadScheduled) return;
    _loadScheduled = true;
    final String messageId = widget.messageId;
    WidgetsBinding.instance.addPostFrameCallback((_) {
      _loadScheduled = false;
      if (!mounted || widget.messageId != messageId) return;
      if (widget.access != ChatImageAccess.ready) return;
      if (widget.store.entryFor(messageId).phase != ChatImagePhase.idle) {
        return;
      }
      widget.store.load(messageId);
    });
  }

  @override
  Widget build(BuildContext context) {
    return ListenableBuilder(
      listenable: widget.store,
      builder: (BuildContext context, Widget? _) {
        final ChatImageEntry entry = widget.store.entryFor(widget.messageId);
        if (widget.access == ChatImageAccess.ready &&
            entry.phase == ChatImagePhase.idle) {
          _scheduleLoad();
        }
        return KeyedSubtree(
          key: Key('open-image-${widget.messageId}'),
          child: _content(context, entry),
        );
      },
    );
  }

  Widget _content(BuildContext context, ChatImageEntry entry) {
    switch (widget.access) {
      case ChatImageAccess.signedOut:
        return _notice(
          context,
          key: Key('message-image-signed-out-${widget.messageId}'),
          icon: Icons.lock_outline_rounded,
          label: '登录后查看',
        );
      case ChatImageAccess.locked:
        return _notice(
          context,
          key: Key('message-image-locked-${widget.messageId}'),
          icon: Icons.lock_outline_rounded,
          label: '解锁后查看',
        );
      case ChatImageAccess.offline:
        return _notice(
          context,
          key: Key('message-image-offline-${widget.messageId}'),
          icon: Icons.cloud_off_outlined,
          label: '联网后加载',
        );
      case ChatImageAccess.ready:
        final MessageImage? image = entry.image;
        if (entry.phase == ChatImagePhase.ready && image != null) {
          return _thumbnail(context, image);
        }
        if (entry.phase == ChatImagePhase.unavailable) {
          return _error(context);
        }
        return _placeholder(context);
      case ChatImageAccess.busy:
        // While the shell is busy no read is started; show a still notice
        // instead of a spinner that would turn forever.
        return _notice(
          context,
          key: Key('message-image-busy-${widget.messageId}'),
          icon: Icons.hourglass_empty_rounded,
          label: '稍后加载',
        );
    }
  }

  Widget _notice(
    BuildContext context, {
    required Key key,
    required IconData icon,
    required String label,
  }) {
    final JyPalette palette = JyPalette.of(context);
    return SizedBox(
      key: key,
      width: _maxWidth,
      height: 96,
      child: JyShapes.clip(
        radius: JyRadius.md,
        child: ColoredBox(
          color: palette.raised,
          child: Center(
            child: Column(
              mainAxisSize: MainAxisSize.min,
              children: <Widget>[
                Icon(icon, size: 20, color: palette.text3),
                const SizedBox(height: JySpace.xs),
                Text(
                  label,
                  style: Theme.of(context).textTheme.bodySmall
                      ?.copyWith(color: palette.text2),
                ),
              ],
            ),
          ),
        ),
      ),
    );
  }

  Widget _placeholder(BuildContext context) {
    final JyPalette palette = JyPalette.of(context);
    return Semantics(
      container: true,
      label: '正在加载图片',
      child: SizedBox(
        key: Key('message-image-loading-${widget.messageId}'),
        width: _maxWidth,
        height: _placeholderHeight,
        child: JyShapes.clip(
          radius: JyRadius.md,
          child: ColoredBox(
            color: palette.raised,
            child: Center(
              child: SizedBox.square(
                dimension: 20,
                child: CircularProgressIndicator(
                  strokeWidth: 2,
                  color: palette.text3,
                ),
              ),
            ),
          ),
        ),
      ),
    );
  }

  Widget _error(BuildContext context) {
    final JyPalette palette = JyPalette.of(context);
    return SizedBox(
      key: Key('message-image-error-${widget.messageId}'),
      width: _maxWidth,
      height: _placeholderHeight,
      child: JyShapes.clip(
        radius: JyRadius.md,
        child: ColoredBox(
          color: palette.raised,
          child: Center(
            child: Column(
              mainAxisSize: MainAxisSize.min,
              children: <Widget>[
                Icon(
                  Icons.broken_image_outlined,
                  size: 20,
                  color: palette.text3,
                ),
                const SizedBox(height: JySpace.xs),
                Text(
                  '图片暂不可用',
                  style: Theme.of(context).textTheme.bodySmall
                      ?.copyWith(color: palette.text2),
                ),
                TextButton(
                  key: Key('message-image-retry-${widget.messageId}'),
                  onPressed: () => widget.store.retry(widget.messageId),
                  style: TextButton.styleFrom(
                    minimumSize: const Size(64, JySpace.touchTarget),
                    padding: const EdgeInsets.symmetric(horizontal: JySpace.md),
                  ),
                  child: const Text('重试'),
                ),
              ],
            ),
          ),
        ),
      ),
    );
  }

  Widget _thumbnail(BuildContext context, MessageImage image) {
    final JyPalette palette = JyPalette.of(context);
    final ImageProvider provider = ResizeImage(
      MemoryImage(image.bytes),
      width: chatImageThumbnailDecodeSize,
      height: chatImageThumbnailDecodeSize,
      policy: ResizeImagePolicy.fit,
    );
    return ConstrainedBox(
      key: Key('message-image-thumbnail-${widget.messageId}'),
      constraints: const BoxConstraints(
        minWidth: JySpace.touchTarget,
        minHeight: JySpace.touchTarget,
        maxWidth: _maxWidth,
        maxHeight: _maxHeight,
      ),
      child: JyShapes.clip(
        radius: JyRadius.md,
        child: Material(
          color: palette.raised,
          child: InkWell(
            onTap: () => widget.onOpen(image),
            child: Image(
              key: ValueKey<int>(_decodeAttempt),
              image: provider,
              fit: BoxFit.contain,
              gaplessPlayback: true,
              semanticLabel: widget.name ?? '图片',
              // Reserve the same size while the codec decodes so the row and
              // the tap target stay stable between the read and the first
              // painted frame.
              frameBuilder:
                  (
                    BuildContext context,
                    Widget child,
                    int? frame,
                    bool wasSynchronouslyLoaded,
                  ) {
                    if (frame != null) return child;
                    return _decodePlaceholder(context);
                  },
              errorBuilder: (
                BuildContext context,
                Object error,
                StackTrace? stackTrace,
              ) => _decodeError(context),
            ),
          ),
        ),
      ),
    );
  }

  Widget _decodePlaceholder(BuildContext context) {
    final JyPalette palette = JyPalette.of(context);
    return SizedBox(
      width: _maxWidth,
      height: _placeholderHeight,
      child: ColoredBox(
        color: palette.raised,
        child: Center(
          child: Icon(Icons.image_outlined, size: 20, color: palette.text3),
        ),
      ),
    );
  }

  Widget _decodeError(BuildContext context) {
    final JyPalette palette = JyPalette.of(context);
    return SizedBox(
      width: _maxWidth,
      child: Column(
        mainAxisSize: MainAxisSize.min,
        children: <Widget>[
          Icon(Icons.broken_image_outlined, size: 20, color: palette.text3),
          const SizedBox(height: JySpace.xs),
          Text(
            '图片无法显示',
            style: Theme.of(context).textTheme.bodySmall
                ?.copyWith(color: palette.text2),
          ),
          TextButton(
            onPressed: () {
              setState(() => _decodeAttempt++);
              widget.store.retry(widget.messageId);
            },
            style: TextButton.styleFrom(
              minimumSize: const Size(64, JySpace.touchTarget),
            ),
            child: const Text('重试'),
          ),
        ],
      ),
    );
  }
}
