import 'package:material_ui/material_ui.dart';

import '../../app/status_panel.dart';
import '../../net/local_model_api.dart';
import '../../ui/ui.dart';
import '../ai_config/ai_config_problem_line.dart';

/// 本机小模型设置页：当前后端、模型名、脱敏端点、安装/更换/卸载与切换绑定。
///
/// 切换只改绑定，不改人格或代码。客户端不内置推理运行时、不下载权重：用户需
/// 先在本机 127.0.0.1 运行 OpenAI 兼容服务（如 Ollama / llama.cpp）。
class LocalModelSettingsScreen extends StatefulWidget {
  const LocalModelSettingsScreen({
    super.key,
    required this.api,
    this.title = '本机小模型设置',
  });

  final LocalModelApi? api;
  final String title;

  @override
  State<LocalModelSettingsScreen> createState() =>
      _LocalModelSettingsScreenState();
}

class _LocalModelSettingsScreenState extends State<LocalModelSettingsScreen> {
  final _port = TextEditingController();
  final _model = TextEditingController();
  final _displayName = TextEditingController();

  LocalModelStatus? _status;
  bool _loading = true;
  bool _busy = false;
  LocalModelProblem? _readProblem;
  LocalModelProblem? _problem;
  String? _notice;
  bool _wantLocal = false;
  bool _confirmSwitch = false;
  bool _confirmSetup = false;
  bool _confirmUninstall = false;

  /// Direction of the last attempted backend switch; a conflict means
  /// different things for "to local" and "back to flash".
  LocalModelBackend? _switchAttempt;

  @override
  void initState() {
    super.initState();
    _load();
  }

  @override
  void dispose() {
    _port.dispose();
    _model.dispose();
    _displayName.dispose();
    super.dispose();
  }

  Future<void> _load() async {
    final api = widget.api;
    if (api == null || _busy) return;
    setState(() {
      _loading = true;
      _readProblem = null;
      _problem = null;
      _notice = null;
      _switchAttempt = null;
    });
    final result = await api.readStatus();
    if (!mounted) return;
    setState(() {
      _loading = false;
      if (result is LocalModelLoaded) {
        _remember(result.status);
      } else {
        _readProblem = result is LocalModelUnavailable
            ? result.problem
            : LocalModelProblem.unavailable;
      }
    });
  }

  void _remember(LocalModelStatus status) {
    _status = status;
    _wantLocal = status.backend == LocalModelBackend.local;
    final port = _portOf(status);
    if (port != null) _port.text = '$port';
    _model.text = status.model ?? _model.text;
    _displayName.text = status.displayName ?? _displayName.text;
    _readProblem = null;
    _problem = null;
    _switchAttempt = null;
  }

  int? _portOf(LocalModelStatus status) {
    final raw = status.endpointMasked;
    if (raw == null) return null;
    final match = RegExp(r':(\d{1,5})(?:/|$)').firstMatch(raw);
    return match == null ? null : int.tryParse(match[1]!);
  }

  Future<void> _run(
    Future<LocalModelResult> Function() action, {
    required String success,
  }) async {
    if (_busy || widget.api == null) return;
    setState(() {
      _busy = true;
      _problem = null;
      _notice = null;
      _confirmSwitch = false;
      _confirmSetup = false;
      _confirmUninstall = false;
    });
    final result = await action();
    if (!mounted) return;
    setState(() {
      _busy = false;
      if (result is LocalModelWritten) {
        _remember(result.status);
        _notice = success;
      } else {
        _problem = result is LocalModelUnavailable
            ? result.problem
            : LocalModelProblem.unknown;
      }
    });
  }

  int? get _portValue => int.tryParse(_port.text.trim());

  bool get _setupValid {
    final port = _portValue;
    return port != null &&
        port >= 1 &&
        port <= 65535 &&
        _model.text.trim().isNotEmpty &&
        _model.text.trim().length <= 256 &&
        _displayName.text.trim().isNotEmpty &&
        _displayName.text.trim().length <= 128;
  }

  Future<void> _setup() async {
    final port = _portValue;
    if (!_setupValid || port == null) return;
    _switchAttempt = null;
    await _run(
      () => widget.api!.setup(
        endpointPort: port,
        model: _model.text.trim(),
        displayName: _displayName.text.trim(),
      ),
      success: '本机模型已登记；当前绑定未变，可再切换后端。',
    );
  }

  Future<void> _switch() async {
    _switchAttempt = _wantLocal ? LocalModelBackend.local : LocalModelBackend.flash;
    await _run(
      () => widget.api!.switchBackend(
        _wantLocal ? LocalModelBackend.local : LocalModelBackend.flash,
      ),
      success: _wantLocal ? '已切换到本机模型（只改绑定）。' : '已切换回云端 flash（只改绑定）。',
    );
  }

  Future<void> _uninstall() async {
    _switchAttempt = null;
    await _run(
      widget.api!.uninstall,
      success: '本机模型已卸载；绑定已按宿主回退规则处理。',
    );
  }

  Widget _note(String text, String key, {bool error = false}) => Padding(
    padding: const EdgeInsets.symmetric(vertical: JySpace.xs),
    child: AiConfigNoticeLine(
      text,
      textKey: Key(key),
      problem: error,
    ),
  );

  /// Read failures are split by the API's Problem enum. The local-model
  /// routes are mounted by default, so a 4xx means there is no usable AI
  /// profile yet — not "host may not support this".
  String _readProblemText(LocalModelProblem problem) => switch (problem) {
    LocalModelProblem.refused =>
      '宿主拒绝了读取：没有可用的 AI 档案，或当前账号无权限。请先在「我的 AI」创建/登记 AI 后重试。',
    LocalModelProblem.malformed =>
      '宿主响应无法解析，请确认宿主已升级到与客户端匹配的版本后重试。',
    _ => '暂时无法读取，请检查宿主连接后重试。',
  };

  String _problemText(LocalModelProblem problem) => switch (problem) {
    LocalModelProblem.refused =>
      '宿主拒绝操作：没有可用的 AI 档案、无权限，或填写内容被拒绝。请先在「我的 AI」创建/登记 AI，并检查填写内容后重试。',
    LocalModelProblem.malformed =>
      '宿主响应无法解析，请确认宿主已升级到与客户端匹配的版本后重试。',
    LocalModelProblem.conflict => switch (_switchAttempt) {
      LocalModelBackend.local =>
        '不能切到本机模型：本机模型尚未登记或当前不可用。请先在下方安装/登记本机模型、确认本机服务已启动后重试。',
      LocalModelBackend.flash =>
        '不能切回云端 flash：宿主当前没有可用的回退绑定。请重新读取状态后重试，或先卸载本机模型。',
      _ => '宿主状态冲突；请重新读取后重试。',
    },
    LocalModelProblem.unknown =>
      '提交结果未知，可能已生效。请重新读取；不会自动重试。',
    LocalModelProblem.unavailable =>
      '暂时无法连接宿主，请检查宿主连接后重试。',
  };

  @override
  Widget build(BuildContext context) {
    final api = widget.api;
    if (api == null) {
      return Scaffold(
        appBar: AppBar(title: Text(widget.title)),
        body: const Center(
          child: StatusPanel(
            key: Key('local-model-offline'),
            icon: Icons.cloud_off_outlined,
            title: '未连接宿主',
            detail: '连接宿主后才能读取或修改本机小模型设置。',
          ),
        ),
      );
    }
    final status = _status;
    final readProblem = _readProblem;
    final canRequest = !_busy;
    return Scaffold(
      appBar: AppBar(title: Text(widget.title)),
      body: SingleChildScrollView(
        padding: const EdgeInsets.all(JySpace.lg),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
          const Text(
            '本客户端未内置推理运行时，也不下载权重。请先在本机 127.0.0.1 上运行'
            'OpenAI 兼容服务（如 Ollama、llama.cpp），再在这里登记端口和模型名。',
          ),
          const SizedBox(height: JySpace.sm),
          if (_loading)
            const Padding(
              padding: EdgeInsets.symmetric(vertical: JySpace.xl),
              child: Center(child: JyBusyIndicator(label: '正在读取本机小模型状态')),
            ),
          if (!_loading && readProblem != null)
            _note(
              _readProblemText(readProblem),
              'local-model-unavailable',
              error: true,
            ),
          if (!_loading && readProblem != null)
            Align(
              alignment: AlignmentDirectional.centerStart,
              child: TextButton.icon(
                key: const Key('local-model-retry'),
                onPressed: canRequest ? _load : null,
                icon: const Icon(Icons.refresh),
                label: const Text('重新读取'),
              ),
            ),
          if (_problem case final problem?)
            _note(_problemText(problem), 'local-model-problem', error: true),
          if (_notice case final note?) _note(note, 'local-model-notice'),
          if (status != null) ...[
            const SizedBox(height: JySpace.sm),
            JySlab(
              key: const Key('local-model-status'),
              tone: JyTone.raised,
              padding: const EdgeInsets.all(JySpace.md),
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Text(
                    '当前后端：${status.backend == LocalModelBackend.local ? '本机 local' : '云端 flash'}',
                    key: const Key('local-model-backend'),
                    style: Theme.of(context).textTheme.titleSmall,
                  ),
                  const SizedBox(height: 4),
                  Text(status.installed
                      ? '模型：${status.model} · 显示名：${status.displayName}'
                      : '尚未登记本机模型。'),
                  Text(
                    status.endpointMasked == null
                        ? '端点：未登记'
                        : '端点（宿主脱敏）：${status.endpointMasked}',
                  ),
                  Text(
                    status.lastChangedAt == null
                        ? '最近变更：未记录'
                        : '最近变更：${status.lastChangedAt!.toLocal().toIso8601String()}'
                              '${status.lastChangedBy == null ? '' : ' · ${status.lastChangedBy}'}',
                  ),
                ],
              ),
            ),
            const SizedBox(height: JySpace.md),
            Text('切换后端', style: Theme.of(context).textTheme.titleMedium),
            const SizedBox(height: 4),
            const Text('切换只改绑定，不改人格卡和代码；随时可切回 flash。'),
            SwitchListTile(
              key: const Key('local-model-switch-toggle'),
              contentPadding: EdgeInsets.zero,
              title: const Text('使用本机模型（local）'),
              subtitle: Text(
                status.installed
                    ? '关闭时使用云端 flash。'
                    : '尚未登记本机模型；先安装/登记后才能切换。',
              ),
              value: _wantLocal,
              onChanged: canRequest && status.installed
                  ? (value) => setState(() {
                      _wantLocal = value;
                      _confirmSwitch = false;
                      _notice = null;
                    })
                  : null,
            ),
            Align(
              alignment: AlignmentDirectional.centerStart,
              child: FilledButton(
                key: const Key('local-model-switch'),
                onPressed:
                    canRequest &&
                        status.installed &&
                        _wantLocal != (status.backend == LocalModelBackend.local)
                    ? () => setState(() => _confirmSwitch = true)
                    : null,
                child: Text(
                  _wantLocal ? '切换到本机模型' : '切换到云端 flash',
                ),
              ),
            ),
            if (_confirmSwitch) ...[
              const SizedBox(height: JySpace.sm),
              Text(
                _wantLocal ? '确认切换到本机模型？' : '确认切换回云端 flash？',
                key: const Key('local-model-switch-title'),
                style: Theme.of(context).textTheme.titleSmall,
              ),
              const SizedBox(height: 4),
              const Text('只改变模型绑定，不会修改人格卡或应用代码。'),
              const SizedBox(height: JySpace.sm),
              Wrap(
                spacing: 8,
                runSpacing: 8,
                children: [
                  TextButton(
                    key: const Key('local-model-switch-cancel'),
                    onPressed: _busy
                        ? null
                        : () => setState(() => _confirmSwitch = false),
                    child: const Text('取消'),
                  ),
                  FilledButton(
                    key: const Key('local-model-switch-confirm'),
                    onPressed: _busy ? null : _switch,
                    child: const Text('确认切换'),
                  ),
                ],
              ),
            ],
            const Divider(height: JySpace.xxl),
            Text(
              '安装 / 更换本机模型',
              style: Theme.of(context).textTheme.titleMedium,
            ),
            const SizedBox(height: 4),
            const Text('登记本机服务端口与模型名。更换模型只需重新登记同一端口。'),
            const SizedBox(height: JySpace.sm),
            TextField(
              key: const Key('local-model-port'),
              controller: _port,
              enabled: canRequest,
              keyboardType: TextInputType.number,
              onChanged: (_) => setState(() {
                _confirmSetup = false;
                _notice = null;
                _problem = null;
              }),
              decoration: const InputDecoration(
                labelText: '本机端口（127.0.0.1）',
                hintText: '11434',
                helperText: '只允许 127.0.0.1 上的登记端口；不要填公网地址。',
              ),
            ),
            const SizedBox(height: JySpace.sm),
            TextField(
              key: const Key('local-model-name'),
              controller: _model,
              enabled: canRequest,
              onChanged: (_) => setState(() {
                _confirmSetup = false;
                _notice = null;
                _problem = null;
              }),
              decoration: const InputDecoration(
                labelText: '模型名',
                hintText: 'qwen2.5-0.6b',
              ),
            ),
            const SizedBox(height: JySpace.sm),
            TextField(
              key: const Key('local-model-display-name'),
              controller: _displayName,
              enabled: canRequest,
              onChanged: (_) => setState(() {
                _confirmSetup = false;
                _notice = null;
                _problem = null;
              }),
              decoration: const InputDecoration(labelText: '显示名'),
            ),
            const SizedBox(height: JySpace.sm),
            Align(
              alignment: AlignmentDirectional.centerStart,
              child: FilledButton(
                key: const Key('local-model-setup'),
                onPressed: canRequest && _setupValid
                    ? () => setState(() => _confirmSetup = true)
                    : null,
                child: Text(status.installed ? '更换本机模型' : '安装/登记本机模型'),
              ),
            ),
            if (_confirmSetup) ...[
              const SizedBox(height: JySpace.sm),
              Text(
                '确认登记本机模型？',
                key: const Key('local-model-setup-title'),
                style: Theme.of(context).textTheme.titleSmall,
              ),
              const SizedBox(height: 4),
              Text(
                '端口 ${_port.text.trim()} · 模型 ${_model.text.trim()} · 显示名 ${_displayName.text.trim()}',
              ),
              const SizedBox(height: JySpace.sm),
              Wrap(
                spacing: 8,
                runSpacing: 8,
                children: [
                  TextButton(
                    key: const Key('local-model-setup-cancel'),
                    onPressed: _busy
                        ? null
                        : () => setState(() => _confirmSetup = false),
                    child: const Text('取消'),
                  ),
                  FilledButton(
                    key: const Key('local-model-setup-confirm'),
                    onPressed: _busy ? null : _setup,
                    child: const Text('确认登记'),
                  ),
                ],
              ),
            ],
            if (status.installed) ...[
              const Divider(height: JySpace.xxl),
              Text('卸载本机模型', style: Theme.of(context).textTheme.titleMedium),
              const SizedBox(height: 4),
              const Text('删除本机登记并停止使用；绑定由宿主回退到 flash 或清空，不会留下坏配置。'),
              const SizedBox(height: JySpace.sm),
              Align(
                alignment: AlignmentDirectional.centerStart,
                child: OutlinedButton.icon(
                  key: const Key('local-model-uninstall'),
                  onPressed: canRequest
                      ? () => setState(() => _confirmUninstall = true)
                      : null,
                  icon: const Icon(Icons.delete_outline),
                  label: const Text('卸载本机模型'),
                ),
              ),
              if (_confirmUninstall) ...[
                const SizedBox(height: JySpace.sm),
                Text(
                  '确认卸载本机模型？',
                  key: const Key('local-model-uninstall-title'),
                  style: Theme.of(context).textTheme.titleSmall,
                ),
                const SizedBox(height: 4),
                const Text('卸载后当前绑定会按宿主回退规则处理；此操作不可撤销。'),
                const SizedBox(height: JySpace.sm),
                Wrap(
                  spacing: 8,
                  runSpacing: 8,
                  children: [
                    TextButton(
                      key: const Key('local-model-uninstall-cancel'),
                      onPressed: _busy
                          ? null
                          : () => setState(() => _confirmUninstall = false),
                      child: const Text('取消'),
                    ),
                    FilledButton(
                      key: const Key('local-model-uninstall-confirm'),
                      onPressed: _busy ? null : _uninstall,
                      child: const Text('确认卸载'),
                    ),
                  ],
                ),
              ],
            ],
          ],
          const SizedBox(height: JySpace.xl),
          const Text(
            '说明：本机模型走 OpenAI 兼容接口；宿主只放行 127.0.0.1 上登记过的端口，'
            '其它出站地址仍按安全策略拒绝。',
          ),
          ],
        ),
      ),
    );
  }
}
