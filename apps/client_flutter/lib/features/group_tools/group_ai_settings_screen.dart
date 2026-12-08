library;

import 'dart:async';

import 'package:material_ui/material_ui.dart';

import '../../app/status_panel.dart';
import '../../net/group_ai_api.dart';
import '../../ui/ui.dart';

/// Read callback bound to one explicit group. The page never builds routes or
/// credentials itself, matching the other group-tool screens.
typedef GroupAiSettingsLoader = Future<GroupAiReadResult> Function();

/// Save callback. [baseline] is the host snapshot shown to the user; null means
/// the group has no stored settings and this is a first configuration.
typedef GroupAiSettingsSaver = Future<GroupAiSaveResult> Function({
  required GroupAiSettings? baseline,
  required GroupAiSettingsDraft draft,
});

/// Group-owner editor for the host's shared group AI policy.
///
/// The host enforces ownership on PUT; the page additionally makes read-only
/// sessions explicit instead of presenting controls that would only fail.
/// Every displayed value comes from the host readback. The settings PUT has no
/// revision field in the host contract, so a conflict is reported when the
/// host rejects with `conflict` or the API's preflight finds a newer snapshot;
/// the UI then asks for a fresh read instead of retrying the overwrite.
class GroupAiSettingsScreen extends StatefulWidget {
  const GroupAiSettingsScreen({
    super.key,
    required this.conversationId,
    required this.canEdit,
    this.loadSettings,
    this.saveSettings,
    this.readMuted,
    this.setMuted,
    this.sessionCurrent,
    this.sessionChanges,
  });

  final String conversationId;

  /// Whether the current account is the group owner. Host remains authoritative.
  final bool canEdit;

  final GroupAiSettingsLoader? loadSettings;
  final GroupAiSettingsSaver? saveSettings;

  /// Reads the host's explicit mute state for one AI account id.
  final Future<bool> Function(String accountId)? readMuted;

  /// Sets the host's mute state for one AI account id.
  final Future<GroupAiMutationResult> Function(
    String accountId, {
    required bool muted,
  })?
  setMuted;

  /// Re-checked after every await so a stale session cannot publish a result.
  final bool Function()? sessionCurrent;

  /// Session changes (lock/logout/switch) hide the form immediately.
  final Listenable? sessionChanges;

  @override
  State<GroupAiSettingsScreen> createState() => _GroupAiSettingsScreenState();
}

class _GroupAiSettingsScreenState extends State<GroupAiSettingsScreen> {
  final _form = GlobalKey<FormState>();
  final _dailyCap = TextEditingController();
  final _maxPerRound = TextEditingController();
  final _interjectionGap = TextEditingController();
  final _muteAi = TextEditingController();

  GroupAiSettings? _settings;
  bool _autonomous = false;
  bool _hosting = false;
  int _minIntervalSeconds = 30;
  bool _muteBusy = false;
  String? _muteNotice;
  bool _muteError = false;

  bool _loading = false;
  bool _loaded = false;
  bool _firstConfig = false;
  bool _saving = false;
  bool _saved = false;
  bool _conflict = false;
  bool _saveUnconfirmed = false;
  bool _sessionLost = false;
  GroupAiProblem? _readProblem;
  GroupAiProblem? _saveProblem;

  bool get _sessionGuard => widget.sessionCurrent?.call() ?? true;
  bool get _current => mounted && !_sessionLost && _sessionGuard;
  bool get _canEditFields =>
      widget.canEdit && !_loading && !_saving && !_conflict && _settingsVisible;
  bool get _settingsVisible => _settings != null || _firstConfig;
  bool get _canSave =>
      widget.canEdit &&
      !_loading &&
      !_saving &&
      !_conflict &&
      _settingsVisible &&
      widget.saveSettings != null;

  @override
  void initState() {
    super.initState();
    widget.sessionChanges?.addListener(_onSessionChanged);
    _loading = widget.loadSettings != null && _sessionGuard;
    if (widget.loadSettings != null && _sessionGuard) {
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (mounted && _sessionGuard) unawaited(_read());
      });
    }
  }

  @override
  void dispose() {
    widget.sessionChanges?.removeListener(_onSessionChanged);
    _dailyCap.dispose();
    _maxPerRound.dispose();
    _interjectionGap.dispose();
    _muteAi.dispose();
    super.dispose();
  }

  void _onSessionChanged() {
    if (_sessionGuard || _sessionLost) return;
    setState(() {
      _sessionLost = true;
      _settings = null;
      _loaded = false;
      _firstConfig = false;
      _saved = false;
      _conflict = false;
      _saveUnconfirmed = false;
      _saving = false;
    });
  }

  Future<void> _read() async {
    final loader = widget.loadSettings;
    if (loader == null || _saving || !_current) return;
    setState(() {
      _loading = true;
      _readProblem = null;
      _saved = false;
      _conflict = false;
      _saveUnconfirmed = false;
      _saveProblem = null;
    });
    GroupAiReadResult result;
    try {
      result = await loader();
    } on Object {
      if (!_current) return;
      setState(() {
        _loading = false;
        _loaded = false;
        _readProblem = GroupAiProblem.unavailable;
      });
      return;
    }
    if (!_current) return;
    switch (result) {
      case GroupAiSettingsLoaded(:final settings):
        setState(() {
          _settings = settings;
          _applySettings(settings);
          _loading = false;
          _loaded = true;
          _firstConfig = false;
          _readProblem = null;
          _saved = false;
          _conflict = false;
          _saveUnconfirmed = false;
        });
      case GroupAiReadFailure(:final problem):
        setState(() {
          _loading = false;
          _loaded = false;
          _readProblem = problem;
          _settings = null;
          _firstConfig = false;
        });
    }
  }

  void _applySettings(GroupAiSettings settings) {
    _dailyCap.text = '${settings.dailyCap}';
    _maxPerRound.text = '${settings.maxPerRound}';
    _interjectionGap.text = '${settings.interjectionGapSeconds}';
    _autonomous = settings.autonomousInterjection;
    _hosting = settings.hosting;
    _minIntervalSeconds = settings.minIntervalSeconds;
  }

  void _startFirstConfig() {
    if (!widget.canEdit || !_current) return;
    setState(() {
      _settings = null;
      _firstConfig = true;
      _readProblem = null;
      _dailyCap.text = '';
      _maxPerRound.text = '${GroupAiSettingsDraft.defaults.maxPerRound}';
      _interjectionGap.text =
          '${GroupAiSettingsDraft.defaults.interjectionGapSeconds}';
      _autonomous = GroupAiSettingsDraft.defaults.autonomousInterjection;
      _hosting = GroupAiSettingsDraft.defaults.hosting;
      _minIntervalSeconds = 30;
      _saved = false;
      _conflict = false;
      _saveUnconfirmed = false;
      _saveProblem = null;
    });
  }

  Future<void> _readMuteState() async {
    final reader = widget.readMuted;
    if (reader == null || !_current || _muteBusy) return;
    final accountId = _muteAi.text.trim();
    if (accountId.isEmpty) {
      setState(() {
        _muteNotice = '请先输入 AI 账户 ID。';
        _muteError = true;
      });
      return;
    }
    setState(() {
      _muteBusy = true;
      _muteNotice = null;
      _muteError = false;
    });
    try {
      final muted = await reader(accountId);
      if (!mounted || !_current) return;
      setState(() {
        _muteNotice = muted ? '宿主状态：已静音' : '宿主状态：未静音';
      });
    } catch (_) {
      if (!mounted || !_current) return;
      setState(() {
        _muteNotice = '静音状态未确认；不会在本地猜测。';
        _muteError = true;
      });
    } finally {
      if (mounted) setState(() => _muteBusy = false);
    }
  }

  Future<void> _setMute({required bool muted}) async {
    final writer = widget.setMuted;
    if (writer == null || !_current || _muteBusy) return;
    final accountId = _muteAi.text.trim();
    if (accountId.isEmpty) {
      setState(() {
        _muteNotice = '请先输入 AI 账户 ID。';
        _muteError = true;
      });
      return;
    }
    setState(() {
      _muteBusy = true;
      _muteNotice = null;
      _muteError = false;
    });
    try {
      final result = await writer(accountId, muted: muted);
      if (!mounted || !_current) return;
      switch (result) {
        case GroupAiMutationAccepted():
          setState(() {
            _muteNotice = muted ? '宿主已接受：已静音' : '宿主已接受：取消静音';
          });
        case GroupAiMutationFailure(:final problem):
          setState(() {
            _muteNotice = _muteProblemText(problem);
            _muteError = true;
          });
        case GroupAiMutationUnconfirmed():
          setState(() {
            _muteNotice = '静音写入结果未确认；不会自动重试。';
            _muteError = true;
          });
      }
    } catch (_) {
      if (!mounted || !_current) return;
      setState(() {
        _muteNotice = '静音写入结果未确认；不会自动重试。';
        _muteError = true;
      });
    } finally {
      if (mounted) setState(() => _muteBusy = false);
    }
  }

  String _muteProblemText(GroupAiProblem problem) => switch (problem) {
    GroupAiProblem.invalidArgument => '宿主拒绝：AI 账户 ID 或参数无效。',
    GroupAiProblem.denied => '宿主拒绝：仅群主可修改静音。',
    GroupAiProblem.notFound => '未找到该 AI 成员。',
    GroupAiProblem.conflict => '静音状态已变化，请重新读取。',
    GroupAiProblem.malformed => '宿主返回的静音状态无法识别，未写入。',
    GroupAiProblem.unknown => '静音操作结果未知，不会自动重试。',
    GroupAiProblem.unavailable => '宿主暂不可用，未确认静音状态。',
  };

  Future<void> _save() async {
    final saver = widget.saveSettings;
    if (!_canSave || saver == null || !_current) return;
    if (_form.currentState?.validate() != true) return;
    final dailyCap = int.tryParse(_dailyCap.text.trim());
    final maxPerRound = int.tryParse(_maxPerRound.text.trim());
    final gap = int.tryParse(_interjectionGap.text.trim());
    if (dailyCap == null || maxPerRound == null || gap == null) return;
    final draft = GroupAiSettingsDraft(
      dailyCap: dailyCap,
      maxPerRound: maxPerRound,
      // The host links hosting on to autonomous interjection; send the value
      // the host will store so the request records the user's intent.
      autonomousInterjection: _hosting ? true : _autonomous,
      interjectionGapSeconds: gap,
      hosting: _hosting,
    );
    final baseline = _settings;
    setState(() {
      _saving = true;
      _saved = false;
      _conflict = false;
      _saveUnconfirmed = false;
      _saveProblem = null;
    });
    GroupAiSaveResult result;
    try {
      result = await saver(baseline: baseline, draft: draft);
    } on Object {
      if (!_current) return;
      setState(() {
        _saving = false;
        _saved = false;
        _saveUnconfirmed = true;
      });
      return;
    }
    if (!_current) return;
    switch (result) {
      case GroupAiSettingsSaved(:final settings):
        setState(() {
          _saving = false;
          _settings = settings;
          _applySettings(settings);
          _loaded = true;
          _firstConfig = false;
          _readProblem = null;
          _saved = true;
          _conflict = false;
          _saveUnconfirmed = false;
          _saveProblem = null;
        });
      case GroupAiSaveFailure(:final problem):
        setState(() {
          _saving = false;
          _saved = false;
          if (problem == GroupAiProblem.conflict) {
            _conflict = true;
          } else {
            _saveProblem = problem;
          }
        });
      case GroupAiSaveUnconfirmed(:final problem):
        setState(() {
          _saving = false;
          _saved = false;
          _saveUnconfirmed = true;
          _saveProblem = problem;
        });
    }
  }

  String? _integer(
    String? value, {
    required int min,
    required int max,
    required String label,
  }) {
    final text = (value ?? '').trim();
    final parsed = int.tryParse(text);
    if (parsed == null) return '$label必须是整数';
    if (parsed < min) {
      return min == 0 ? '$label不能为负数' : '$label至少为 $min';
    }
    if (parsed > max) return '$label超出宿主可接受范围';
    return null;
  }

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      appBar: AppBar(
        title: const Text('群 AI 配置'),
        actions: [
          IconButton(
            key: const Key('group-ai-refresh'),
            tooltip: '重新读取',
            icon: const Icon(Icons.refresh_rounded),
            onPressed:
                widget.loadSettings == null || _loading || _saving || !_current
                ? null
                : _read,
          ),
        ],
      ),
      body: SafeArea(
        child: Align(
          alignment: Alignment.topCenter,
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
        key: 'group-ai-session-invalidated',
        icon: Icons.lock_outline_rounded,
        title: '会话已变化，群 AI 配置已隐藏',
        detail: '解锁或重新登录后请重新打开群设置。',
        tone: StatusTone.offline,
      );
    }
    if (widget.loadSettings == null) {
      return _status(
        key: 'group-ai-unbound',
        icon: Icons.cloud_off_rounded,
        title: '当前未连接宿主',
        detail: '群 AI 配置需要连接宿主后读取，本页不会在本地伪造配置。',
        tone: StatusTone.offline,
      );
    }
    if (_loading && !_loaded && !_settingsVisible) {
      return const Center(
        key: Key('group-ai-loading'),
        child: JyBusyIndicator(label: '正在读取群 AI 配置'),
      );
    }
    if (_readProblem case final GroupAiProblem problem when !_settingsVisible) {
      return _readFailure(context, problem);
    }
    if (!_settingsVisible) {
      return _status(
        key: 'group-ai-not-loaded',
        icon: Icons.tune_rounded,
        title: '尚未读取群 AI 配置',
        detail: '从宿主读取当前群共享的发言限额与插话设置。',
        action: FilledButton(
          key: const Key('group-ai-load'),
          onPressed: _loading ? null : _read,
          child: const Text('读取配置'),
        ),
      );
    }
    return _formView(context);
  }

  Widget _readFailure(BuildContext context, GroupAiProblem problem) {
    final (
      IconData icon,
      String title,
      String detail,
      StatusTone tone,
    ) = switch (problem) {
      GroupAiProblem.invalidArgument => (
        Icons.error_outline_rounded,
        '群 AI 配置参数无效',
        '群标识或配置参数不符合宿主约定，请重新打开群设置。',
        StatusTone.error,
      ),
      GroupAiProblem.denied => (
        Icons.lock_outline_rounded,
        '当前账号无权读取群 AI 配置',
        '请确认登录状态与群成员身份后重试。',
        StatusTone.error,
      ),
      GroupAiProblem.notFound => (
        Icons.tune_rounded,
        '未读取到群 AI 配置',
        widget.canEdit
            ? '该群可能尚未配置群 AI。群主可以直接填写并保存首次配置。'
            : '该群可能尚未配置群 AI，或当前账号无权查看。',
        StatusTone.empty,
      ),
      GroupAiProblem.conflict => (
        Icons.sync_problem_rounded,
        '群 AI 配置状态冲突',
        '请重新读取后再修改。',
        StatusTone.error,
      ),
      GroupAiProblem.malformed => (
        Icons.error_outline_rounded,
        '群 AI 配置响应无效',
        '宿主响应不符合契约，本页不采用任何部分数据。',
        StatusTone.error,
      ),
      GroupAiProblem.unavailable || GroupAiProblem.unknown => (
        Icons.cloud_off_rounded,
        '暂时无法读取群 AI 配置',
        '请检查宿主连接后重试，不会自动重试。',
        StatusTone.offline,
      ),
    };
    final actions = <Widget>[
      OutlinedButton(
        key: const Key('group-ai-retry'),
        onPressed: _loading ? null : _read,
        child: const Text('重新读取'),
      ),
      if (widget.canEdit && problem == GroupAiProblem.notFound)
        FilledButton(
          key: const Key('group-ai-first-config'),
          onPressed: _loading ? null : _startFirstConfig,
          child: const Text('填写首次配置'),
        ),
    ];
    return _status(
      key: 'group-ai-read-failure',
      icon: icon,
      title: title,
      detail: detail,
      tone: tone,
      action: Wrap(
        spacing: JySpace.sm,
        runSpacing: JySpace.sm,
        children: actions,
      ),
    );
  }

  Widget _formView(BuildContext context) {
    final palette = JyPalette.of(context);
    final text = Theme.of(context).textTheme;
    return Form(
      key: _form,
      child: SingleChildScrollView(
        padding: const EdgeInsetsDirectional.fromSTEB(
          JySpace.lg,
          JySpace.md,
          JySpace.lg,
          JySpace.xxl,
        ),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            if (!widget.canEdit)
              JyBanner(
                key: const Key('group-ai-readonly'),
                kind: JyBannerKind.info,
                message: '仅群主可修改群 AI 配置；当前为只读。',
                messageKey: const Key('group-ai-readonly-message'),
              ),
            if (_firstConfig)
              JyBanner(
                key: const Key('group-ai-unconfigured'),
                kind: JyBannerKind.info,
                message: '宿主尚未保存该群的 AI 配置；每日上限为必填，其他字段使用宿主默认值。',
                messageKey: const Key('group-ai-unconfigured-message'),
              ),
            if (_conflict)
              _bannerWithAction(
                key: const Key('group-ai-conflict'),
                message: '群 AI 配置已在其他设备更新，当前修改不能保存。',
                actionKey: const Key('group-ai-conflict-reload'),
                actionLabel: '重新读取',
                onPressed: _saving ? null : _read,
              ),
            if (_saved)
              JyBanner(
                key: const Key('group-ai-save-success'),
                kind: JyBannerKind.success,
                message: '已保存；当前显示宿主回读后的配置。',
                messageKey: const Key('group-ai-save-success-message'),
              ),
            if (_saveUnconfirmed)
              _bannerWithAction(
                key: const Key('group-ai-save-unconfirmed'),
                message: '保存请求已发送，但无法确认宿主当前配置；请重新读取。',
                actionKey: const Key('group-ai-save-reload'),
                actionLabel: '重新读取',
                onPressed: _saving ? null : _read,
              )
            else if (_saveProblem case final GroupAiProblem problem)
              JyBanner(
                key: const Key('group-ai-save-error'),
                kind: JyBannerKind.error,
                message: _saveErrorMessage(problem),
                messageKey: const Key('group-ai-save-error-message'),
              ),
            if (!widget.canEdit ||
                _firstConfig ||
                _conflict ||
                _saved ||
                _saveUnconfirmed ||
                _saveProblem != null)
              const SizedBox(height: JySpace.md),
            TextFormField(
              key: const Key('group-ai-daily-cap'),
              controller: _dailyCap,
              enabled: _canEditFields,
              keyboardType: TextInputType.number,
              decoration: const InputDecoration(
                labelText: '每日上限',
                helperText: '全群每天最多允许 AI 发言的条数；0 表示关闭。',
                helperMaxLines: 2,
                errorMaxLines: 2,
              ),
              validator: (value) => _integer(
                value,
                min: 0,
                max: 9223372036854775807,
                label: '每日上限',
              ),
            ),
            const SizedBox(height: JySpace.md),
            TextFormField(
              key: const Key('group-ai-max-per-round'),
              controller: _maxPerRound,
              enabled: _canEditFields,
              keyboardType: TextInputType.number,
              decoration: const InputDecoration(
                labelText: '每轮每个 AI 最多次数',
                helperText: '同一轮对话中，单个 AI 最多发言次数，至少为 1。',
                helperMaxLines: 2,
                errorMaxLines: 2,
              ),
              validator: (value) => _integer(
                value,
                min: 1,
                max: 9223372036854775807,
                label: '每轮次数',
              ),
            ),
            const SizedBox(height: JySpace.md),
            TextFormField(
              key: const Key('group-ai-interjection-gap'),
              controller: _interjectionGap,
              enabled: _canEditFields,
              keyboardType: TextInputType.number,
              decoration: const InputDecoration(
                labelText: '自主插话间隔（秒）',
                helperText: '两次未被提及的自主发言之间至少间隔多少秒；默认 600 秒。',
                helperMaxLines: 2,
                errorMaxLines: 2,
              ),
              validator: (value) => _integer(
                value,
                min: 0,
                max: groupAiMaxDurationSeconds,
                label: '自主插话间隔',
              ),
            ),
            const SizedBox(height: JySpace.md),
            JyGroup(
              children: [
                SwitchListTile(
                  key: const Key('group-ai-hosting'),
                  contentPadding: const EdgeInsets.symmetric(
                    horizontal: JySpace.lg,
                  ),
                  title: const Text('主持模式'),
                  subtitle: const Text('开启后宿主会自动开启自主插话；关闭时两者一起关闭。'),
                  value: _hosting,
                  onChanged: _canEditFields
                      ? (value) => setState(() {
                          _hosting = value;
                          _autonomous = value;
                        })
                      : null,
                ),
                SwitchListTile(
                  key: const Key('group-ai-autonomous'),
                  contentPadding: const EdgeInsets.symmetric(
                    horizontal: JySpace.lg,
                  ),
                  title: const Text('自主插话'),
                  subtitle: Text(
                    _hosting ? '主持模式开启时由宿主强制开启。' : '开启后，未被提及的 AI 也可能按宿主策略发言。',
                  ),
                  value: _hosting ? true : _autonomous,
                  onChanged: _canEditFields && !_hosting
                      ? (value) => setState(() => _autonomous = value)
                      : null,
                ),
              ],
            ),
            const SizedBox(height: JySpace.md),
            Text(
              key: const Key('group-ai-min-interval'),
              '群共享基础间隔：$_minIntervalSeconds 秒（只读）',
              style: text.bodySmall?.copyWith(color: palette.text3),
            ),
            const SizedBox(height: JySpace.sm),
            Text(
              '群共享配置由群主保存；每个 AI 的单独间隔由该 AI 的主人配置。'
              '${widget.readMuted == null ? '静音与单独间隔的当前状态暂不可读取，本页不展示。' : '静音可按 AI 账户 ID 读取/设置；本页没有成员目录，不会猜测账户 ID。'}',
              style: text.bodySmall?.copyWith(color: palette.text3),
            ),
            if (widget.readMuted != null && widget.setMuted != null) ...[
              const SizedBox(height: JySpace.lg),
              Semantics(
                header: true,
                child: Text(
                  'AI 静音',
                  style: text.titleSmall?.copyWith(color: palette.text1),
                ),
              ),
              const SizedBox(height: JySpace.xs),
              TextField(
                key: const Key('group-ai-mute-account-id'),
                controller: _muteAi,
                enabled: _canEditFields && !_muteBusy,
                decoration: const InputDecoration(
                  labelText: 'AI 账户 ID',
                  helperText: '仅设置该已知账户的群内静音；不会枚举群成员。',
                  errorMaxLines: 2,
                ),
              ),
              const SizedBox(height: JySpace.sm),
              Wrap(
                spacing: JySpace.sm,
                runSpacing: JySpace.xs,
                children: [
                  OutlinedButton(
                    key: const Key('group-ai-mute-read'),
                    onPressed: _canEditFields && !_muteBusy
                        ? _readMuteState
                        : null,
                    child: const Text('读取静音状态'),
                  ),
                  OutlinedButton(
                    key: const Key('group-ai-mute-set'),
                    onPressed: _canEditFields && !_muteBusy
                        ? () => _setMute(muted: true)
                        : null,
                    child: const Text('设为静音'),
                  ),
                  OutlinedButton(
                    key: const Key('group-ai-mute-clear'),
                    onPressed: _canEditFields && !_muteBusy
                        ? () => _setMute(muted: false)
                        : null,
                    child: const Text('取消静音'),
                  ),
                  if (_muteBusy)
                    const SizedBox.square(
                      dimension: 20,
                      child: CircularProgressIndicator(strokeWidth: 2),
                    ),
                ],
              ),
              if (_muteNotice != null)
                Padding(
                  padding: const EdgeInsets.only(top: JySpace.sm),
                  child: Text(
                    _muteNotice!,
                    key: const Key('group-ai-mute-status'),
                    style: text.bodySmall?.copyWith(
                      color: _muteError ? palette.danger : palette.text2,
                    ),
                  ),
                ),
            ],
            if (widget.canEdit)
              Padding(
                padding: const EdgeInsets.only(top: JySpace.xl),
                child: FilledButton.icon(
                  key: const Key('group-ai-save'),
                  onPressed: _canSave ? _save : null,
                  icon: _saving
                      ? const SizedBox.square(
                          dimension: 16,
                          child: CircularProgressIndicator(strokeWidth: 2),
                        )
                      : const Icon(Icons.save_outlined),
                  label: Text(_saving ? '保存中…' : '保存配置'),
                ),
              ),
          ],
        ),
      ),
    );
  }

  Widget _bannerWithAction({
    required Key key,
    required String message,
    required Key actionKey,
    required String actionLabel,
    required VoidCallback? onPressed,
  }) => Column(
    key: key,
    crossAxisAlignment: CrossAxisAlignment.start,
    children: [
      JyBanner(kind: JyBannerKind.error, message: message),
      TextButton(
        key: actionKey,
        onPressed: onPressed,
        child: Text(actionLabel),
      ),
    ],
  );

  String _saveErrorMessage(GroupAiProblem problem) => switch (problem) {
    GroupAiProblem.invalidArgument => '宿主拒绝：群 AI 配置参数无效，请检查输入。',
    GroupAiProblem.denied => '宿主拒绝：仅群主可修改群 AI 配置。',
    GroupAiProblem.notFound => '群 AI 配置不存在或当前不可见，请重新读取。',
    GroupAiProblem.conflict => '群 AI 配置已在其他设备更新，请重新读取。',
    GroupAiProblem.unavailable => '宿主暂不可用，配置未确认保存；请稍后重新读取。',
    GroupAiProblem.malformed || GroupAiProblem.unknown => '保存结果无法确认，请重新读取后再试。',
  };

  Widget _status({
    required String key,
    required IconData icon,
    required String title,
    required String detail,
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
    titleKey: Key('$key-title'),
    detailKey: Key('$key-detail'),
  );
}
