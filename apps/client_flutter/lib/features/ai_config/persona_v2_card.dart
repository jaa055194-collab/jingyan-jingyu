import 'dart:convert';

import 'package:jingyu_core/jingyu_core.dart';
import 'package:material_ui/material_ui.dart';

import '../../ui/ui.dart';
import 'ai_config_problem_line.dart';
import 'persona_card_v2.dart';
typedef _SampleControllers = ({TextEditingController user, TextEditingController ai});

/// 人格卡 v2 展示与编辑卡。
///
/// - 展示 `voice.samples`、`voice.habits`、`voice.avoid`、`life.routine/hobbies/
///   places/small_things`、`proactive` 与 `reply` 默认值。
/// - 导入 v2 JSON（也接受旧版 `PRIVATE_AI_PERSONA_1` 卡）；旧卡不会被改写。
/// - 表单为主、JSON 兜底：可随时查看/粘贴完整 JSON。
/// - [save] 为空时只做本地校验并生成 JSON，不声称已保存到宿主。
class PersonaV2Card extends StatefulWidget {
  const PersonaV2Card({
    super.key,
    this.initialJson,
    this.load,
    this.save,
    this.aiLabel = '',
  });

  /// 直接给一份人格卡 JSON（测试或预览用），优先于 [load]。
  final String? initialJson;

  /// 从宿主读取人格卡 JSON；返回 null 表示不可读。
  final Future<String?> Function()? load;

  /// 保存完整人格卡 JSON；为空时只做本地校验。
  final Future<void> Function(String json)? save;

  final String aiLabel;

  @override
  State<PersonaV2Card> createState() => _PersonaV2CardState();
}

class _PersonaV2CardState extends State<PersonaV2Card> {
  final _habits = TextEditingController();
  final _avoid = TextEditingController();
  final _routine = TextEditingController();
  final _hobbies = TextEditingController();
  final _places = TextEditingController();
  final _smallThings = TextEditingController();
  final _remember = TextEditingController();
  final _jsonInput = TextEditingController();
  final _samples = <_SampleControllers>[];

  PersonaCardV2Document? _document;
  bool _v2Enabled = false;
  bool _loading = false;
  bool _busy = false;
  bool _confirmSave = false;
  bool _showImport = false;
  bool _showJson = false;
  String? _notice;
  String? _error;
  int _closeness = 3;
  ReplyPolicy _policy = ReplyPolicy.judge;
  bool _force = true;

  @override
  void initState() {
    super.initState();
    final initial = widget.initialJson;
    if (initial != null) {
      _parseInto(initial, fromHost: false);
    } else if (widget.load != null) {
      _loadFromHost();
    }
  }

  @override
  void dispose() {
    for (final field in [
      _habits,
      _avoid,
      _routine,
      _hobbies,
      _places,
      _smallThings,
      _remember,
      _jsonInput,
    ]) {
      field.dispose();
    }
    _disposeSamples();
    super.dispose();
  }

  void _disposeSamples() {
    for (final sample in _samples) {
      sample.user.dispose();
      sample.ai.dispose();
    }
    _samples.clear();
  }

  Future<void> _loadFromHost() async {
    final load = widget.load;
    if (load == null || _loading) return;
    setState(() {
      _loading = true;
      _error = null;
      _notice = null;
    });
    try {
      final raw = await load();
      if (!mounted) return;
      if (raw == null) {
        setState(() {
          _loading = false;
          _error = '宿主未返回人格卡，或当前 AI 尚未初始化人格。';
        });
        return;
      }
      _parseInto(raw, fromHost: true);
    } catch (_) {
      if (!mounted) return;
      setState(() {
        _loading = false;
        _error = '人格卡读取失败或响应无法验证；不会自动重试。';
      });
    }
  }

  void _parseInto(String raw, {required bool fromHost}) {
    final PersonaCardV2Document document;
    try {
      // Host reads use the host's own layer rules; imports stay import-grade.
      document = fromHost
          ? PersonaCardV2Document.parseHostText(raw)
          : PersonaCardV2Document.parseText(raw);
    } on FormatException catch (error) {
      setState(() {
        _loading = false;
        _error = error.message;
      });
      return;
    }
    _applyDocument(document, fromHost: fromHost);
  }

  void _applyDocument(PersonaCardV2Document document, {required bool fromHost}) {
    _disposeSamples();
    final v2 = document.v2;
    setState(() {
      _document = document;
      _v2Enabled = v2 != null;
      _loading = false;
      _error = null;
      _notice = fromHost
          ? '已读取人格卡：${document.summary}'
          : '已导入：${document.summary}';
      _confirmSave = false;
      _showImport = false;
      if (v2 != null) {
        final voice = v2.voice;
        final life = v2.life;
        final proactive = v2.proactive;
        for (final sample in voice?.samples ?? const <PersonaVoiceSample>[]) {
          _samples.add((
            user: TextEditingController(text: sample.user),
            ai: TextEditingController(text: sample.ai),
          ));
        }
        _habits.text = (voice?.habits ?? const <String>[]).join('\n');
        _avoid.text = (voice?.avoid ?? const <String>[]).join('\n');
        _routine.text = life?.routine ?? '';
        _hobbies.text = (life?.hobbies ?? const <PersonaHobby>[])
            .map((hobby) => '${hobby.name}=${hobby.unit}')
            .join('\n');
        _places.text = (life?.places ?? const <String>[]).join('\n');
        _smallThings.text = (life?.smallThings ?? const <String>[]).join('\n');
        _remember.text = (proactive?.rememberWhen ?? const <String>[]).join(
          '\n',
        );
        _closeness = proactive?.closeness ?? 3;
        _policy = v2.reply.policy;
        _force = v2.reply.forceAfterSkips;
      } else {
        _habits.clear();
        _avoid.clear();
        _routine.clear();
        _hobbies.clear();
        _places.clear();
        _smallThings.clear();
        _remember.clear();
        _closeness = 3;
        _policy = ReplyPolicy.judge;
        _force = true;
      }
    });
  }

  void _enableV2() {
    setState(() {
      _v2Enabled = true;
      _notice = '已启用 v2 编辑；示例对话需 5–20 段后才能保存 v2。';
      _error = null;
    });
  }

  void _addSample() {
    if (_samples.length >= personaV2SampleMax) return;
    setState(() {
      _samples.add((
        user: TextEditingController(),
        ai: TextEditingController(),
      ));
      _confirmSave = false;
      _notice = null;
    });
  }

  void _removeSample(int index) {
    if (index < 0 || index >= _samples.length) return;
    final sample = _samples.removeAt(index);
    sample.user.dispose();
    sample.ai.dispose();
    setState(() {
      _confirmSave = false;
      _notice = null;
    });
  }

  static List<String> _lines(TextEditingController controller) => [
    for (final line in controller.text.split('\n'))
      if (line.trim().isNotEmpty) line.trim(),
  ];

  static List<PersonaHobby>? _hobbiesFrom(TextEditingController controller) {
    final result = <PersonaHobby>[];
    for (final line in _lines(controller)) {
      final index = line.indexOf('=');
      if (index <= 0 || index == line.length - 1) return null;
      result.add(
        PersonaHobby.fromJson({
          'name': line.substring(0, index).trim(),
          'unit': line.substring(index + 1).trim(),
        }),
      );
    }
    return result;
  }

  /// 校验当前表单并生成 v2 对象；失败时返回中文原因。
  (PersonaCardV2?, String?) _buildV2() {
    if (!_v2Enabled) return (null, null);
    if (_samples.length < personaV2SampleMin ||
        _samples.length > personaV2SampleMax) {
      return (null, '示例对话需 5–20 段，当前 ${_samples.length} 段。');
    }
    final samples = <Map<String, Object?>>[];
    for (final (index, sample) in _samples.indexed) {
      final user = sample.user.text.trim();
      final ai = sample.ai.text.trim();
      if (user.isEmpty || ai.isEmpty) {
        return (null, '第 ${index + 1} 段示例对话的用户句和她的话都不能为空。');
      }
      if (user.length > personaV2MaxValueChars ||
          ai.length > personaV2MaxValueChars) {
        return (null, '第 ${index + 1} 段示例对话超过 2000 字。');
      }
      samples.add({'user': user, 'ai': ai});
    }
    final hobbies = _hobbiesFrom(_hobbies);
    if (hobbies == null) {
      return (null, '爱好每行需为「名称=单位」，例如 养多肉=株。');
    }
    try {
      final voice = PersonaVoiceV2.fromJson({
        'samples': samples,
        'habits': _lines(_habits),
        'avoid': _lines(_avoid),
      });
      final life = PersonaLifeV2.fromJson({
        'routine': _routine.text.trim(),
        'hobbies': [for (final hobby in hobbies) hobby.toJson()],
        'places': _lines(_places),
        'small_things': _lines(_smallThings),
      });
      final proactive = PersonaProactiveV2.fromJson({
        'closeness': _closeness,
        'remember_when': _lines(_remember),
      });
      return (
        PersonaCardV2(
          voice: voice,
          life: life,
          proactive: proactive,
          reply: PersonaReplyV2(
            policy: _policy,
            forceAfterSkips: _force,
          ),
        ),
        null,
      );
    } on FormatException catch (error) {
      return (null, error.message);
    }
  }

  /// Rebuilds the document with a new v2 block, keeping whatever legacy layers
  /// were read (including host layers that only pass host-grade validation).
  PersonaCardV2Document _withV2(PersonaCardV2? v2) => PersonaCardV2Document(
    legacy: _document?.legacy,
    hostLayers: _document?.hostLayers,
    v2: v2,
  );

  String? _currentJson() {
    final (v2, problem) = _buildV2();
    if (problem != null) return null;
    return _withV2(v2).toJsonText();
  }

  void _openJson() {
    final json = _currentJson();
    if (json == null) return;
    _jsonInput.text = json;
    setState(() {
      _showJson = true;
      _showImport = false;
      _error = null;
    });
  }

  void _openImport() {
    _jsonInput.clear();
    setState(() {
      _showImport = true;
      _showJson = false;
      _error = null;
    });
  }

  void _applyImport() {
    final raw = _jsonInput.text;
    if (raw.trim().isEmpty) {
      setState(() => _error = '请先粘贴人格卡 JSON。');
      return;
    }
    final PersonaCardV2Document document;
    try {
      document = PersonaCardV2Document.parseText(raw);
    } on FormatException catch (error) {
      setState(() => _error = '导入失败：${error.message}');
      return;
    }
    _applyDocument(document, fromHost: false);
  }

  Future<void> _save() async {
    if (_busy || !_v2Enabled) return;
    final (v2, problem) = _buildV2();
    if (problem != null) {
      setState(() {
        _error = problem;
        _confirmSave = false;
      });
      return;
    }
    final document = _withV2(v2);
    final json = document.toJsonText();
    // The host enforces its 64 KiB bound on the compact JSON it stores, so the
    // client pre-check must measure the same bytes (not the pretty preview).
    if (utf8.encode(jsonEncode(document.toJson())).length > personaV2MaxBytes) {
      setState(() {
        _error = '整张人格卡超过 64 KiB，无法保存。';
        _confirmSave = false;
      });
      return;
    }
    final save = widget.save;
    if (save == null) {
      _jsonInput.text = json;
      setState(() {
        _showJson = true;
        _notice = '宿主保存接口未接入：已生成完整 JSON，可复制后在宿主支持后保存。';
        _confirmSave = false;
        _error = null;
      });
      return;
    }
    setState(() {
      _busy = true;
      _confirmSave = false;
      _error = null;
      _notice = null;
    });
    try {
      await save(json);
      if (!mounted) return;
      setState(() {
        _busy = false;
        _document = document;
        _notice = '人格卡 v2 已提交保存。';
      });
    } catch (_) {
      if (!mounted) return;
      setState(() {
        _busy = false;
        _error = '保存结果未知或失败；不会自动重试。请重新读取确认。';
      });
    }
  }

  Widget _note(String text, String key, {bool error = false}) => Padding(
    padding: const EdgeInsets.symmetric(vertical: JySpace.xs),
    child: AiConfigNoticeLine(text, textKey: Key(key), problem: error),
  );

  Widget _field(
    String key,
    TextEditingController controller,
    String label, {
    int lines = 1,
    String? helper,
  }) => Padding(
    padding: const EdgeInsets.only(bottom: JySpace.sm),
    child: TextField(
      key: Key(key),
      controller: controller,
      enabled: !_busy,
      minLines: lines,
      maxLines: lines == 1 ? 1 : lines,
      decoration: InputDecoration(labelText: label, helperText: helper),
      onChanged: (_) => setState(() {
        _confirmSave = false;
        _notice = null;
        _error = null;
      }),
    ),
  );

  Widget _jsonPanel() => Padding(
    padding: const EdgeInsets.only(top: JySpace.sm),
    child: Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Text(
          _showImport ? '粘贴人格卡 JSON' : '完整 JSON（只读预览）',
          style: Theme.of(context).textTheme.titleSmall,
        ),
        const SizedBox(height: JySpace.xs),
        TextField(
          key: const Key('persona-v2-json-input'),
          controller: _jsonInput,
          readOnly: !_showImport,
          minLines: 6,
          maxLines: 12,
          decoration: const InputDecoration(
            border: OutlineInputBorder(),
            hintText: '{"v2": {...}} 或旧版 PRIVATE_AI_PERSONA_1',
          ),
        ),
        const SizedBox(height: JySpace.sm),
        Wrap(
          spacing: 8,
          runSpacing: 8,
          children: [
            if (_showImport) ...[
              FilledButton(
                key: const Key('persona-v2-import-apply'),
                onPressed: _busy ? null : _applyImport,
                child: const Text('应用导入'),
              ),
              TextButton(
                key: const Key('persona-v2-import-cancel'),
                onPressed: _busy
                    ? null
                    : () => setState(() => _showImport = false),
                child: const Text('取消'),
              ),
            ] else
              TextButton(
                key: const Key('persona-v2-json-close'),
                onPressed: () => setState(() => _showJson = false),
                child: const Text('关闭 JSON 预览'),
              ),
          ],
        ),
      ],
    ),
  );

  Widget _sampleRow(int index, _SampleControllers sample) => Padding(
    padding: const EdgeInsets.only(bottom: JySpace.sm),
    child: Row(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Expanded(
          child: TextField(
            key: Key('persona-v2-sample-$index-user'),
            controller: sample.user,
            enabled: !_busy,
            minLines: 1,
            maxLines: 3,
            decoration: InputDecoration(labelText: '第 ${index + 1} 段 · 用户'),
            onChanged: (_) => setState(() {}),
          ),
        ),
        const SizedBox(width: JySpace.sm),
        Expanded(
          child: TextField(
            key: Key('persona-v2-sample-$index-ai'),
            controller: sample.ai,
            enabled: !_busy,
            minLines: 1,
            maxLines: 3,
            decoration: InputDecoration(labelText: '第 ${index + 1} 段 · 她'),
            onChanged: (_) => setState(() {}),
          ),
        ),
        IconButton(
          key: Key('persona-v2-sample-$index-remove'),
          tooltip: '删除这一段',
          onPressed: _busy ? null : () => _removeSample(index),
          icon: const Icon(Icons.remove_circle_outline),
        ),
      ],
    ),
  );

  @override
  Widget build(BuildContext context) {
    final document = _document;
    return Padding(
      padding: const EdgeInsets.only(bottom: 16),
      child: JySlab(
        key: const Key('persona-v2-card'),
        padding: const EdgeInsets.all(16),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Text(
              widget.aiLabel.isEmpty ? '人格卡 v2' : '人格卡 v2 · ${widget.aiLabel}',
              style: Theme.of(context).textTheme.titleMedium,
            ),
            const SizedBox(height: 4),
            const Text(
              'v2 在旧版 p0/p1/p2 之外增加示例对话、说话习惯、绝不说的套话、'
              '作息、爱好、常去的地方、随机小事和主动消息性格。旧卡照常导入，不会被改写。',
            ),
            if (_loading)
              const Padding(
                padding: EdgeInsets.symmetric(vertical: JySpace.sm),
                child: JyBusyIndicator(label: '正在读取人格卡', linear: true),
              ),
            if (_busy)
              const Padding(
                padding: EdgeInsets.symmetric(vertical: JySpace.sm),
                child: JyBusyIndicator(label: '正在提交人格卡 v2', linear: true),
              ),
            if (_error case final error?)
              _note(error, 'persona-v2-error', error: true),
            if (_notice case final note?) _note(note, 'persona-v2-notice'),
            Wrap(
              spacing: 8,
              runSpacing: 8,
              children: [
                if (widget.load != null)
                  OutlinedButton.icon(
                    key: const Key('persona-v2-read'),
                    onPressed: _loading || _busy ? null : _loadFromHost,
                    icon: const Icon(Icons.refresh),
                    label: const Text('读取宿主人格卡'),
                  ),
                OutlinedButton.icon(
                  key: const Key('persona-v2-import'),
                  onPressed: _busy ? null : _openImport,
                  icon: const Icon(Icons.content_paste_outlined),
                  label: const Text('导入人格卡 JSON'),
                ),
                OutlinedButton.icon(
                  key: const Key('persona-v2-json'),
                  onPressed: _busy ? null : _openJson,
                  icon: const Icon(Icons.data_object),
                  label: const Text('查看 JSON'),
                ),
              ],
            ),
            if (document != null)
              _note(
                '当前：${document.summary}'
                '${document.hasLegacy && !document.hasV2 ? '（旧版人格卡，无 v2）' : ''}',
                'persona-v2-summary',
              ),
            if (document == null && !_loading)
              const Text('尚未读取或导入人格卡。'),
            if (document != null && !_v2Enabled)
              Padding(
                padding: const EdgeInsets.only(top: JySpace.sm),
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    const Text('这是旧版人格卡（无 v2）。旧卡保持原样；需要 v2 字段时可启用编辑。'),
                    const SizedBox(height: JySpace.sm),
                    OutlinedButton(
                      key: const Key('persona-v2-enable'),
                      onPressed: _busy ? null : _enableV2,
                      child: const Text('启用 v2 编辑'),
                    ),
                  ],
                ),
              ),
            if (_v2Enabled) ...[
              const Divider(height: JySpace.xxl),
              Text('示例对话', style: Theme.of(context).textTheme.titleSmall),
              const SizedBox(height: 4),
              Text('需 5–20 段，当前 ${_samples.length} 段。示例对“像不像人”的影响最大。'),
              const SizedBox(height: JySpace.sm),
              for (final (index, sample) in _samples.indexed)
                _sampleRow(index, sample),
              OutlinedButton.icon(
                key: const Key('persona-v2-sample-add'),
                onPressed: _busy || _samples.length >= personaV2SampleMax
                    ? null
                    : _addSample,
                icon: const Icon(Icons.add),
                label: const Text('添加一段示例对话'),
              ),
              const Divider(height: JySpace.xxl),
              Text('说话习惯与禁区', style: Theme.of(context).textTheme.titleSmall),
              _field(
                'persona-v2-habits',
                _habits,
                '口头禅 / 语气 / 标点 / 长度习惯（每行一条）',
                lines: 3,
              ),
              _field(
                'persona-v2-avoid',
                _avoid,
                '她绝不会说的话（每行一条）',
                lines: 3,
              ),
              const Divider(height: JySpace.xxl),
              Text('她的生活', style: Theme.of(context).textTheme.titleSmall),
              _field(
                'persona-v2-routine',
                _routine,
                '作息骨架（给范围，例如 07:00–08:00 起床）',
                lines: 3,
              ),
              _field(
                'persona-v2-hobbies',
                _hobbies,
                '长线爱好（每行 名称=单位，例如 养多肉=株）',
                lines: 3,
              ),
              _field(
                'persona-v2-places',
                _places,
                '常去的地方（每行一条）',
                lines: 3,
              ),
              _field(
                'persona-v2-small-things',
                _smallThings,
                '随机小事的种子（每行一条）',
                lines: 3,
              ),
              const Divider(height: JySpace.xxl),
              Text('主动消息性格', style: Theme.of(context).textTheme.titleSmall),
              const SizedBox(height: JySpace.sm),
              InputDecorator(
                decoration: const InputDecoration(labelText: '黏人程度（1–5）'),
                child: DropdownButton<int>(
                  key: const Key('persona-v2-closeness'),
                  value: _closeness,
                  isExpanded: true,
                  underline: const SizedBox.shrink(),
                  items: [
                    for (var value = 1; value <= 5; value++)
                      DropdownMenuItem<int>(value: value, child: Text('$value')),
                  ],
                  onChanged: _busy
                      ? null
                      : (value) => setState(() => _closeness = value ?? 3),
                ),
              ),
              const SizedBox(height: JySpace.sm),
              _field(
                'persona-v2-remember',
                _remember,
                '什么时候会想起你（每行一条）',
                lines: 3,
              ),
              const Divider(height: JySpace.xxl),
              Text('默认回不回（人格卡内）', style: Theme.of(context).textTheme.titleSmall),
              const SizedBox(height: JySpace.sm),
              InputDecorator(
                decoration: const InputDecoration(labelText: 'reply.policy'),
                child: DropdownButton<ReplyPolicy>(
                  key: const Key('persona-v2-policy'),
                  value: _policy,
                  isExpanded: true,
                  underline: const SizedBox.shrink(),
                  items: const [
                    DropdownMenuItem(
                      value: ReplyPolicy.judge,
                      child: Text('judge · 她自己判断'),
                    ),
                    DropdownMenuItem(
                      value: ReplyPolicy.always,
                      child: Text('always · 每句都回'),
                    ),
                  ],
                  onChanged: _busy
                      ? null
                      : (value) => setState(
                          () => _policy = value ?? ReplyPolicy.judge,
                        ),
                ),
              ),
              SwitchListTile(
                key: const Key('persona-v2-force'),
                contentPadding: EdgeInsets.zero,
                title: const Text('连续被略过后强制回复'),
                subtitle: const Text('同一个人连续 3 条被略过，下一条强制回复。'),
                value: _force,
                onChanged: _busy
                    ? null
                    : (value) => setState(() => _force = value),
              ),
              const SizedBox(height: JySpace.sm),
              Wrap(
                spacing: 8,
                runSpacing: 8,
                children: [
                  FilledButton(
                    key: const Key('persona-v2-save'),
                    onPressed: _busy ? null : () => setState(() => _confirmSave = true),
                    child: Text(widget.save == null ? '生成并检查 JSON' : '保存人格卡 v2'),
                  ),
                ],
              ),
              if (_confirmSave) ...[
                const SizedBox(height: JySpace.sm),
                Text(
                  widget.save == null
                      ? '当前未接入宿主保存接口。确认生成完整 JSON？'
                      : '确认保存人格卡 v2？旧版三层会原样保留。',
                  key: const Key('persona-v2-confirm-title'),
                  style: Theme.of(context).textTheme.titleSmall,
                ),
                const SizedBox(height: JySpace.sm),
                Wrap(
                  spacing: 8,
                  runSpacing: 8,
                  children: [
                    TextButton(
                      key: const Key('persona-v2-cancel'),
                      onPressed: _busy
                          ? null
                          : () => setState(() => _confirmSave = false),
                      child: const Text('取消'),
                    ),
                    FilledButton(
                      key: const Key('persona-v2-confirm'),
                      onPressed: _busy ? null : _save,
                      child: const Text('确认'),
                    ),
                  ],
                ),
              ],
            ],
            if (_showImport || _showJson) _jsonPanel(),
          ],
        ),
      ),
    );
  }
}
