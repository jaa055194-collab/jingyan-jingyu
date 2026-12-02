/// CR-04 情绪天气「聊天头部常驻卡片」的客户端呈现。
///
/// 只在本人与自己 AI 的 canonical 1:1 私聊里、且当前会话提供了可用
/// [MoodApi] 时挂载；所有天气/来源/日键/时间都来自宿主回执，本地不推断聊天
/// 情绪、不生成天气。读取失败不自动重试；设置面板里的开关只写入宿主设置，
/// 推断与关怀的触发链在宿主侧（当前未实现），面板里如实说明。
library;

import 'package:material_ui/material_ui.dart';
import 'package:jingyu_core/jingyu_core.dart';

import '../../net/host_connection.dart';
import '../../net/mood_api.dart';
import '../../ui/ui.dart';

/// Compact fixed strip under the chat header (never scrolls with messages).
class ChatMoodStrip extends StatefulWidget {
  const ChatMoodStrip({
    super.key,
    required this.api,
    required this.aiAccountId,
    required this.aiDisplayName,
    required this.utcOffsetMinutes,
    required this.sessionActive,
    required this.sessionChanges,
  });

  /// Live client resolved by the runtime for this exact session; the caller
  /// only mounts the strip when it is non-null.
  final MoodApi api;
  final String aiAccountId;

  /// Own-AI display name, or the honest fallback `TA`.
  final String aiDisplayName;

  /// Device UTC offset submitted explicitly on every read/write (host may not
  /// infer the day boundary from the server clock).
  final int utcOffsetMinutes;

  /// Re-checked before applying any async result and before any write.
  final bool Function() sessionActive;

  /// Session-change notifier; the sheet is dismissed when the session ends.
  final Listenable? sessionChanges;

  @override
  State<ChatMoodStrip> createState() => _ChatMoodStripState();
}

class _ChatMoodStripState extends State<ChatMoodStrip> {
  MoodToday? _today;
  bool _loading = false;
  bool _failed = false;
  bool _reloadRequested = false;
  int _requestToken = 0;

  @override
  void initState() {
    super.initState();
    _load();
  }

  Future<void> _load() async {
    if (!widget.sessionActive()) return;
    if (_loading) {
      _reloadRequested = true;
      return;
    }
    final token = ++_requestToken;
    setState(() {
      _loading = true;
      _failed = false;
    });
    try {
      final today = await widget.api.today(
        aiAccountId: widget.aiAccountId,
        utcOffsetMinutes: widget.utcOffsetMinutes,
      );
      if (!mounted || token != _requestToken || !widget.sessionActive()) {
        return;
      }
      setState(() {
        _today = today;
        _loading = false;
      });
    } catch (_) {
      // A read failure is shown as-is; nothing is retried automatically and no
      // previous weather is kept on screen as if it were current.
      if (!mounted || token != _requestToken || !widget.sessionActive()) {
        return;
      }
      setState(() {
        _today = null;
        _failed = true;
        _loading = false;
      });
    }
    if (_reloadRequested && mounted) {
      _reloadRequested = false;
      await _load();
    }
  }

  Future<void> _openSheet() async {
    final today = _today;
    if (today == null || _failed || _loading || !widget.sessionActive()) {
      return;
    }
    var hostChanged = false;
    await showChatMoodSheet(
      context: context,
      api: widget.api,
      aiAccountId: widget.aiAccountId,
      initialToday: today,
      sessionActive: widget.sessionActive,
      sessionChanges: widget.sessionChanges,
      onHostChanged: () => hostChanged = true,
    );
    if (!mounted || !hostChanged) return;
    // Re-read the host authority after an explicit write; no polling, no retry.
    await _load();
  }

  @override
  Widget build(BuildContext context) {
    final palette = JyPalette.of(context);
    final theme = Theme.of(context);
    final today = _today;
    final bool tappable = !_failed && !_loading && today != null;

    final (IconData icon, Color iconColor) = _failed
        ? (Icons.error_outline, palette.danger)
        : _loading || today == null
        ? (Icons.cloud_outlined, palette.text3)
        : today.enabled
        ? (Icons.wb_sunny_outlined, palette.ember)
        : (Icons.cloud_off_outlined, palette.text3);

    final Widget label;
    if (_failed) {
      label = Text(
        '天气读取失败；不会自动重试。',
        key: const Key('chat-mood-error'),
        maxLines: 1,
        overflow: TextOverflow.ellipsis,
        style: theme.textTheme.bodySmall?.copyWith(color: palette.text2),
      );
    } else if (_loading || today == null) {
      label = Text(
        '正在读取今日天气…',
        key: const Key('chat-mood-loading'),
        maxLines: 1,
        overflow: TextOverflow.ellipsis,
        style: theme.textTheme.bodySmall?.copyWith(color: palette.text2),
      );
    } else if (!today.enabled) {
      label = Text(
        '情绪天气已关闭 · 开启',
        key: const Key('chat-mood-disabled'),
        maxLines: 1,
        overflow: TextOverflow.ellipsis,
        style: theme.textTheme.bodyMedium?.copyWith(color: palette.text1),
      );
    } else {
      label = Text(
        '你：${_label(today.owner)} · ${widget.aiDisplayName}：${_label(today.ai)}',
        key: const Key('chat-mood-summary'),
        maxLines: 1,
        overflow: TextOverflow.ellipsis,
        style: theme.textTheme.bodyMedium?.copyWith(color: palette.text1),
      );
    }

    return Padding(
      padding: const EdgeInsetsDirectional.fromSTEB(
        JySpace.lg,
        JySpace.sm,
        JySpace.lg,
        0,
      ),
      child: JySlab(
        key: const Key('chat-mood-strip'),
        tone: JyTone.raised,
        padding: const EdgeInsetsDirectional.fromSTEB(
          JySpace.md,
          JySpace.xs,
          JySpace.sm,
          JySpace.xs,
        ),
        onTap: tappable ? _openSheet : null,
        child: Row(
          children: [
            ExcludeSemantics(child: Icon(icon, size: 18, color: iconColor)),
            const SizedBox(width: JySpace.sm),
            Expanded(
              child: Semantics(liveRegion: _loading || _failed, child: label),
            ),
            if (_failed)
              TextButton(
                key: const Key('chat-mood-retry'),
                onPressed: _load,
                child: const Text('重试'),
              )
            else if (tappable)
              ExcludeSemantics(
                child: Icon(
                  Icons.chevron_right_rounded,
                  size: 18,
                  color: palette.text3,
                ),
              ),
          ],
        ),
      ),
    );
  }

  static String _label(MoodEntry? entry) =>
      entry == null ? '未记录' : entry.weatherLabel;
}

/// Explicit bottom sheet for hand-picking the owner's weather and for the three
/// host settings. No inference runs here: toggles only persist host settings.
Future<void> showChatMoodSheet({
  required BuildContext context,
  required MoodApi api,
  required String aiAccountId,
  required MoodToday initialToday,
  required bool Function() sessionActive,
  required Listenable? sessionChanges,
  required VoidCallback onHostChanged,
}) => showJySheet<void>(
  context: context,
  isScrollControlled: true,
  builder: (_) => JySessionDismiss(
    active: sessionActive,
    changes: sessionChanges,
    child: _ChatMoodSheet(
      api: api,
      aiAccountId: aiAccountId,
      initialToday: initialToday,
      sessionActive: sessionActive,
      onHostChanged: onHostChanged,
    ),
  ),
);

class _ChatMoodSheet extends StatefulWidget {
  const _ChatMoodSheet({
    required this.api,
    required this.aiAccountId,
    required this.initialToday,
    required this.sessionActive,
    required this.onHostChanged,
  });

  final MoodApi api;
  final String aiAccountId;
  final MoodToday initialToday;
  final bool Function() sessionActive;
  final VoidCallback onHostChanged;

  @override
  State<_ChatMoodSheet> createState() => _ChatMoodSheetState();
}

class _ChatMoodSheetState extends State<_ChatMoodSheet> {
  MoodSettings? _settings;
  MoodEntry? _ownerWeather;
  bool _loadingSettings = false;
  bool _settingsFailed = false;
  bool _saving = false;
  String? _notice;

  @override
  void initState() {
    super.initState();
    _ownerWeather = widget.initialToday.owner;
    _loadSettings();
  }

  Future<void> _loadSettings() async {
    if (_loadingSettings) return;
    if (!widget.sessionActive()) return;
    setState(() {
      _loadingSettings = true;
      _settingsFailed = false;
    });
    try {
      final settings = await widget.api.settings(
        aiAccountId: widget.aiAccountId,
      );
      if (!mounted || !widget.sessionActive()) return;
      setState(() {
        _settings = settings;
        _loadingSettings = false;
      });
    } catch (_) {
      if (!mounted || !widget.sessionActive()) return;
      setState(() {
        _settings = null;
        _settingsFailed = true;
        _loadingSettings = false;
      });
    }
  }

  Future<void> _saveWeather(String weather) async {
    final settings = _settings;
    if (_saving || settings == null || !widget.sessionActive()) return;
    setState(() {
      _saving = true;
      _notice = null;
    });
    try {
      if (!settings.enabled) {
        // PUT today conflicts while mood weather is disabled; enable first as
        // part of the same explicit user action, then record the weather.
        final enabled = await widget.api.updateSettings(
          aiAccountId: widget.aiAccountId,
          enabled: true,
        );
        if (!mounted || !widget.sessionActive()) return;
        setState(() => _settings = enabled);
        widget.onHostChanged();
      }
      final entry = await widget.api.setToday(
        aiAccountId: widget.aiAccountId,
        utcOffsetMinutes: _utcOffsetMinutes(),
        weather: weather,
      );
      if (!mounted || !widget.sessionActive()) return;
      setState(() {
        _ownerWeather = entry;
        _notice = '已保存今天你的天气。';
      });
      widget.onHostChanged();
    } catch (error) {
      if (!mounted || !widget.sessionActive()) return;
      setState(() => _notice = _writeFailure(error, savingWeather: true));
    } finally {
      if (mounted) {
        setState(() => _saving = false);
      }
    }
  }

  Future<void> _setSetting({
    bool? enabled,
    bool? allowInferred,
    bool? allowCare,
  }) async {
    if (_saving || _settings == null || !widget.sessionActive()) return;
    setState(() {
      _saving = true;
      _notice = null;
    });
    try {
      final settings = await widget.api.updateSettings(
        aiAccountId: widget.aiAccountId,
        enabled: enabled,
        allowInferred: allowInferred,
        allowCare: allowCare,
      );
      if (!mounted || !widget.sessionActive()) return;
      setState(() {
        _settings = settings;
        _notice = '设置已保存。';
      });
      widget.onHostChanged();
    } catch (error) {
      if (!mounted || !widget.sessionActive()) return;
      setState(() => _notice = _writeFailure(error, savingWeather: false));
    } finally {
      if (mounted) {
        setState(() => _saving = false);
      }
    }
  }

  static int _utcOffsetMinutes() {
    final value = DateTime.now().timeZoneOffset.inMinutes;
    if (value < MoodApi.minUtcOffsetMinutes) {
      return MoodApi.minUtcOffsetMinutes;
    }
    if (value > MoodApi.maxUtcOffsetMinutes) {
      return MoodApi.maxUtcOffsetMinutes;
    }
    return value;
  }

  static String _writeFailure(Object error, {required bool savingWeather}) {
    if (error is HostRequestException) {
      return switch (error.failure.code) {
        FailureCode.conflict =>
          savingWeather ? '情绪天气已关闭，先在下面开启再保存。' : '设置暂时不能修改。',
        FailureCode.unauthenticated ||
        FailureCode.forbidden => '没有权限保存；请重新登录后再试。',
        _ => savingWeather ? '今日天气保存失败；不会自动重试。' : '设置保存失败；不会自动重试。',
      };
    }
    return savingWeather ? '今日天气保存失败；不会自动重试。' : '设置保存失败；不会自动重试。';
  }

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final palette = JyPalette.of(context);
    final settings = _settings;
    final saving = _saving;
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
            key: const Key('chat-mood-sheet'),
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              Row(
                children: [
                  Expanded(
                    child: Semantics(
                      header: true,
                      child: Text('情绪天气', style: theme.textTheme.titleLarge),
                    ),
                  ),
                  TextButton(
                    key: const Key('mood-sheet-close'),
                    onPressed: saving
                        ? null
                        : () => Navigator.of(context).maybePop(),
                    child: const Text('关闭'),
                  ),
                ],
              ),
              Text(
                '只在你与自己 AI 的私聊里显示；今日天气由你手选。',
                style: theme.textTheme.bodySmall?.copyWith(
                  color: palette.text2,
                ),
              ),
              const SizedBox(height: JySpace.lg),
              Text(
                '今天你的天气',
                key: const Key('mood-weather-title'),
                style: theme.textTheme.titleSmall?.copyWith(
                  color: palette.text2,
                ),
              ),
              const SizedBox(height: JySpace.sm),
              if (_loadingSettings)
                Text(
                  '正在读取设置…',
                  style: theme.textTheme.bodySmall?.copyWith(
                    color: palette.text2,
                  ),
                )
              else if (_settingsFailed)
                Row(
                  children: [
                    Expanded(
                      child: Text(
                        '设置读取失败；不会自动重试。',
                        style: theme.textTheme.bodySmall?.copyWith(
                          color: palette.danger,
                        ),
                      ),
                    ),
                    TextButton(
                      key: const Key('mood-settings-retry'),
                      onPressed: _loadSettings,
                      child: const Text('重试'),
                    ),
                  ],
                )
              else ...[
                Wrap(
                  spacing: JySpace.sm,
                  runSpacing: JySpace.sm,
                  children: [
                    for (final kind in MoodApi.weatherKinds)
                      ChoiceChip(
                        key: Key('mood-weather-$kind'),
                        label: Text(MoodApi.weatherLabels[kind]!),
                        selected: _ownerWeather?.weather == kind,
                        onSelected: saving ? null : (_) => _saveWeather(kind),
                      ),
                  ],
                ),
                const SizedBox(height: JySpace.md),
                if (_ownerWeather != null)
                  Text(
                    '已记录今天：${_ownerWeather!.weatherLabel}',
                    key: const Key('mood-weather-current'),
                    style: theme.textTheme.bodySmall?.copyWith(
                      color: palette.text2,
                    ),
                  ),
                const SizedBox(height: JySpace.md),
                SwitchListTile(
                  key: const Key('mood-enabled'),
                  contentPadding: EdgeInsets.zero,
                  title: const Text('启用'),
                  subtitle: const Text('关闭后不再展示或记录双方今日天气。'),
                  value: settings!.enabled,
                  onChanged: saving
                      ? null
                      : (value) => _setSetting(enabled: value),
                ),
                SwitchListTile(
                  key: const Key('mood-allow-inferred'),
                  contentPadding: EdgeInsets.zero,
                  title: const Text('允许推断'),
                  subtitle: const Text('仅保存宿主设置；本端不分析聊天记录。'),
                  value: settings.allowInferred,
                  onChanged: saving
                      ? null
                      : (value) => _setSetting(allowInferred: value),
                ),
                SwitchListTile(
                  key: const Key('mood-allow-care'),
                  contentPadding: EdgeInsets.zero,
                  title: const Text('允许关怀'),
                  subtitle: const Text('仅保存宿主设置；本端不会自动发起关怀。'),
                  value: settings.allowCare,
                  onChanged: saving
                      ? null
                      : (value) => _setSetting(allowCare: value),
                ),
                const SizedBox(height: JySpace.sm),
                Text(
                  '这三个开关只保存宿主设置。聊天情绪推断与 AI 关怀的触发、文案和发送都在宿主侧负责，当前尚未实现；本端不推断、不生成、不自动关怀。',
                  key: const Key('mood-sheet-note'),
                  style: theme.textTheme.bodySmall?.copyWith(
                    color: palette.text3,
                  ),
                ),
              ],
              if (saving)
                Padding(
                  padding: const EdgeInsets.only(top: JySpace.sm),
                  child: Text(
                    '正在保存…',
                    style: theme.textTheme.bodySmall?.copyWith(
                      color: palette.text2,
                    ),
                  ),
                ),
              if (_notice != null)
                Padding(
                  padding: const EdgeInsets.only(top: JySpace.sm),
                  child: Semantics(
                    liveRegion: true,
                    child: Text(
                      _notice!,
                      key: const Key('mood-sheet-notice'),
                      style: theme.textTheme.bodySmall?.copyWith(
                        color: palette.text2,
                      ),
                    ),
                  ),
                ),
            ],
          ),
        ),
      ),
    );
  }
}
