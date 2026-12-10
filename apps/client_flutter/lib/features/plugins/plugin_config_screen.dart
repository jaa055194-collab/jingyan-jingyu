import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:material_ui/material_ui.dart';
import 'package:jingyu_plugin_runtime/jingyu_plugin_runtime.dart';

import '../../platform/native_platform.dart';
import '../../ui/ui.dart';
import 'plugin_controller.dart';
import 'work_mode_skills.dart';

typedef PluginSkillFile = ({String path, String name, List<int> bytes});
typedef PluginSkillFilePicker = Future<PluginSkillFile?> Function();

const Object _omit = Object();

/// Schema-driven bundle configuration. Saving always goes through the manager's
/// validation boundary; the form never writes directly to the state store.
///
/// v3（规格 6.3）：schema 决定控件——小范围整数用步进器（含准确输入）、有限
/// 连续数值用滑块、少量枚举用分段选择、较多枚举用下拉、布尔用开关、文本用
/// 输入框、标签集合用 chip 输入；每项写清当前值/范围/默认值，恢复默认只是
/// 修改本地输入。没有真实预览能力，所以统一标注「保存后生效」；保存成功与
/// 失败都在当前页反馈，未保存离开时先确认，不静默丢弃。
class PluginConfigScreen extends StatefulWidget {
  const PluginConfigScreen({
    super.key,
    required this.controller,
    required this.bundleId,
    this.skillFilePicker,
  });

  final PluginController controller;
  final String bundleId;
  final PluginSkillFilePicker? skillFilePicker;

  @override
  State<PluginConfigScreen> createState() => _PluginConfigScreenState();
}

class _PluginConfigScreenState extends State<PluginConfigScreen> {
  PluginConfigSchema? _schema;
  final _controllers = <String, TextEditingController>{};
  final _values = <String, Object?>{};
  final _selections = <String, Set<String>>{};
  bool _saving = false;
  bool _importing = false;
  bool _saved = false;
  bool _dirty = false;
  String? _error;

  @override
  void initState() {
    super.initState();
    try {
      _schema = widget.controller.configSchemaFor(widget.bundleId);
      final schema = _schema;
      if (schema == null) return;
      final persisted = widget.controller.configFor(widget.bundleId);
      for (final field in schema.fields) {
        final value = persisted.containsKey(field.key)
            ? persisted[field.key]
            : schema.defaults[field.key];
        if (field.type == PluginConfigValueType.boolean) {
          _values[field.key] = value == true;
        } else if (field.type == PluginConfigValueType.string &&
            field.enumValues != null) {
          _values[field.key] = value;
        } else if (field.type == PluginConfigValueType.array &&
            field.items?.enumValues != null) {
          _selections[field.key] = <String>{
            if (value is List)
              for (final item in value)
                if (item is String) item,
          };
        } else {
          _controllers[field.key] = TextEditingController(
            text: value == null
                ? ''
                : field.type == PluginConfigValueType.array && value is List
                ? value.join('\n')
                : field.type == PluginConfigValueType.object
                ? jsonEncode(value)
                : value.toString(),
          );
        }
      }
    } on Object catch (error) {
      _error = '配置 schema 无法读取：$error';
    }
  }

  @override
  void dispose() {
    for (final controller in _controllers.values) {
      controller.dispose();
    }
    super.dispose();
  }

  void _changed() {
    setState(() {
      _dirty = true;
      _saved = false;
    });
  }

  Future<void> _save() async {
    final schema = _schema;
    if (schema == null ||
        _saving ||
        _importing ||
        !widget.controller.canWrite) {
      return;
    }
    setState(() {
      _saving = true;
      _saved = false;
      _error = null;
    });
    try {
      final config = <String, Object?>{};
      for (final field in schema.fields) {
        final value = _readField(field);
        if (!identical(value, _omit)) config[field.key] = value;
      }
      final outcome = await widget.controller.setConfig(
        widget.bundleId,
        config,
      );
      if (!mounted) return;
      if (!outcome.ok) {
        setState(() {
          _saving = false;
          _error = outcome.issue?.message ?? '配置保存失败';
        });
        return;
      }
      setState(() {
        _saving = false;
        _saved = true;
        _dirty = false;
      });
    } on FormatException catch (error) {
      if (!mounted) return;
      setState(() {
        _saving = false;
        _error = error.message;
      });
    }
  }

  Object? _readField(PluginConfigField field) {
    final path = '/${field.key}';
    if (field.type == PluginConfigValueType.boolean) {
      return _values[field.key];
    }
    if (field.type == PluginConfigValueType.string &&
        field.enumValues != null) {
      final value = _values[field.key];
      if (value == null && !field.required) return _omit;
      return value;
    }
    if (field.type == PluginConfigValueType.array) {
      if (field.items?.enumValues != null) {
        return _selections[field.key]!.toList()..sort();
      }
      return _controllers[field.key]!.text
          .split('\n')
          .map((item) => item.trim())
          .where((item) => item.isNotEmpty)
          .toList();
    }
    final text = _controllers[field.key]!.text;
    if (text.trim().isEmpty &&
        !field.required &&
        (field.type == PluginConfigValueType.integer ||
            field.type == PluginConfigValueType.number ||
            field.type == PluginConfigValueType.object)) {
      return _omit;
    }
    if (field.type == PluginConfigValueType.integer) {
      return int.tryParse(text.trim()) ??
          (throw FormatException('$path: 请输入整数'));
    }
    if (field.type == PluginConfigValueType.number) {
      return num.tryParse(text.trim()) ??
          (throw FormatException('$path: 请输入数字'));
    }
    if (field.type == PluginConfigValueType.object) {
      final decoded = jsonDecode(text);
      if (decoded is! Map<String, Object?>) {
        throw FormatException('$path: 请输入 JSON 对象');
      }
      return decoded;
    }
    return text;
  }

  // ---- 编辑辅助 -------------------------------------------------------------

  Future<void> _importSkill(String fieldKey) async {
    if (_saving || _importing) return;
    setState(() {
      _importing = true;
      _error = null;
      _saved = false;
    });
    try {
      final picker = widget.skillFilePicker ?? _pickSkillFile;
      final selected = await picker();
      if (selected == null || !mounted) return;
      final content = decodeWorkModeSkill(selected.name, selected.bytes);
      final controller = _controllers[fieldKey];
      if (controller == null) throw const FormatException('技能配置字段不存在。');
      controller.text = content;
      _changed();
    } on FormatException catch (error) {
      if (mounted) setState(() => _error = error.message);
    } on Object {
      if (mounted) setState(() => _error = '技能文件读取失败，请重试。');
    } finally {
      if (mounted) setState(() => _importing = false);
    }
  }

  static Future<PluginSkillFile?> _pickSkillFile() async {
    final picked = await NativePlatform().pickAttachment('file');
    if (picked == null) return null;
    final file = File(picked.path);
    try {
      final size = await file.length();
      if (size < 1 || size > maxWorkModePromptBytes) {
        throw const FormatException('技能文件必须为 1 至 32768 字节。');
      }
      return (
        path: picked.path,
        name: picked.name,
        bytes: await file.readAsBytes(),
      );
    } finally {
      if (picked.temporary) {
        try {
          await file.delete();
        } on Object {
          // A stale picker cache copy is not allowed to fail an otherwise valid import.
        }
      }
    }
  }

  void _adjustInteger(PluginConfigField field, int delta) {
    if (_saving) return;
    final controller = _controllers[field.key]!;
    final current = int.tryParse(controller.text.trim());
    if (current == null) return;
    var next = current + delta;
    final min = field.minimum?.toInt();
    final max = field.maximum?.toInt();
    if (min != null && next < min) next = min;
    if (max != null && next > max) next = max;
    if (next == current) return;
    controller.text = '$next';
    _changed();
  }

  void _resetField(PluginConfigField field) {
    if (_saving) return;
    final schema = _schema;
    final value = schema?.defaults[field.key];
    if (field.type == PluginConfigValueType.boolean) {
      _values[field.key] = value == true;
    } else if (field.type == PluginConfigValueType.string &&
        field.enumValues != null) {
      _values[field.key] = value;
    } else if (field.type == PluginConfigValueType.array &&
        field.items?.enumValues != null) {
      _selections[field.key] = <String>{
        if (value is List)
          for (final item in value)
            if (item is String) item,
      };
    } else {
      _controllers[field.key]!.text = value == null
          ? ''
          : field.type == PluginConfigValueType.array && value is List
          ? value.join('\n')
          : field.type == PluginConfigValueType.object
          ? jsonEncode(value)
          : value.toString();
    }
    _changed();
  }

  List<String> _arrayItems(PluginConfigField field) => _controllers[field.key]!
      .text
      .split('\n')
      .map((item) => item.trim())
      .where((item) => item.isNotEmpty)
      .toList();

  void _removeArrayItem(PluginConfigField field, int index) {
    if (_saving) return;
    final items = _arrayItems(field);
    if (index < 0 || index >= items.length) return;
    items.removeAt(index);
    _controllers[field.key]!.text = items.join('\n');
    _changed();
  }

  // ---- 构建 -----------------------------------------------------------------

  @override
  Widget build(BuildContext context) {
    final bundle = widget.controller.installedBundle(widget.bundleId);
    final schema = _schema;
    return PopScope(
      canPop: !_dirty,
      onPopInvokedWithResult: (didPop, result) {
        if (!didPop) unawaited(_confirmLeave());
      },
      child: Scaffold(
        appBar: AppBar(title: const Text('插件配置')),
        body: bundle == null
            ? const Center(child: Text('插件已卸载，无法编辑配置。'))
            : schema == null
            ? const Center(child: Text('此插件没有可编辑的配置 schema。'))
            : SingleChildScrollView(
                key: const Key('plugin-config-list'),
                padding: const EdgeInsets.all(JySpace.lg),
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.stretch,
                  children: [
                    Text(
                      bundle.name,
                      style: Theme.of(context).textTheme.titleLarge,
                    ),
                    const SizedBox(height: JySpace.xs),
                    Text(
                      '表单由插件声明生成；保存时再次按 schema 校验。',
                      style: Theme.of(context).textTheme.bodySmall,
                    ),
                    const SizedBox(height: JySpace.xs),
                    Text(
                      '本页没有实时预览能力：所有修改在保存后生效；未保存离开会先确认。',
                      style: Theme.of(context).textTheme.bodySmall
                          ?.copyWith(color: JyPalette.of(context).text3),
                    ),
                    const SizedBox(height: JySpace.lg),
                    for (final field in schema.fields) ...[
                      _field(field),
                      Divider(
                        height: 1,
                        thickness: 1,
                        color: JyPalette.of(context).hairline,
                      ),
                    ],
                    if (_error != null)
                      Padding(
                        padding: const EdgeInsets.only(top: JySpace.lg),
                        child: JyBanner(
                          key: const Key('plugin-config-error'),
                          message: _error!,
                        ),
                      ),
                    if (_saved)
                      const Padding(
                        padding: EdgeInsets.only(top: JySpace.lg),
                        child: JyBanner(
                          key: Key('plugin-config-saved'),
                          kind: JyBannerKind.success,
                          message: '配置已保存',
                        ),
                      ),
                    const SizedBox(height: JySpace.lg),
                  ],
                ),
              ),
        // 主行动固定在底部：长表单/大字号下保存始终可见，不必先滚到底。
        bottomNavigationBar: bundle == null || schema == null
            ? null
            : Container(
                decoration: BoxDecoration(
                  border: Border(
                    top: BorderSide(color: JyPalette.of(context).hairline),
                  ),
                ),
                padding: const EdgeInsets.all(JySpace.lg),
                child: SafeArea(
                  top: false,
                  child: FilledButton.icon(
                    key: const Key('plugin-config-save'),
                    onPressed:
                        _saving || _importing || !widget.controller.canWrite
                        ? null
                        : _save,
                    icon: _saving
                        ? const SizedBox(
                            width: 18,
                            height: 18,
                            child: FittedBox(
                              child: JyBusyIndicator(label: '正在保存插件配置'),
                            ),
                          )
                        : const Icon(Icons.save_outlined),
                    label: Text(_saving ? '正在保存' : '保存配置'),
                  ),
                ),
              ),
      ),
    );
  }

  Future<void> _confirmLeave() async {
    final discard = await showDialog<bool>(
      context: context,
      builder: (dialogContext) => AlertDialog(
        key: const Key('plugin-config-leave-confirm'),
        title: const Text('放弃未保存的配置？'),
        content: const Text('当前有未保存的修改，离开会丢失这些修改。'),
        actions: [
          TextButton(
            key: const Key('plugin-config-leave-stay'),
            onPressed: () => Navigator.of(dialogContext).pop(false),
            child: const Text('继续编辑'),
          ),
          FilledButton(
            key: const Key('plugin-config-leave-discard'),
            onPressed: () => Navigator.of(dialogContext).pop(true),
            child: const Text('放弃修改离开'),
          ),
        ],
      ),
    );
    if (discard != true || !mounted) return;
    setState(() => _dirty = false);
    Navigator.of(context).pop();
  }

  // ---- 单个字段 -------------------------------------------------------------

  Widget _field(PluginConfigField field) {
    return Padding(
      padding: const EdgeInsets.symmetric(vertical: JySpace.lg),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          _control(field),
          if (widget.bundleId == workModesBundleId &&
              (field.key == 'workPrompt' || field.key == 'developmentPrompt'))
            Padding(
              padding: const EdgeInsets.only(top: JySpace.xs),
              child: Align(
                alignment: Alignment.centerLeft,
                child: OutlinedButton.icon(
                  key: Key(
                    field.key == 'workPrompt'
                        ? 'plugin-config-import-work'
                        : 'plugin-config-import-development',
                  ),
                  onPressed: _saving || _importing
                      ? null
                      : () => _importSkill(field.key),
                  icon: const Icon(Icons.upload_file_outlined, size: 18),
                  label: Text(
                    field.key == 'workPrompt'
                        ? '导入工作 SKILL.md'
                        : '导入开发 SKILL.md',
                  ),
                ),
              ),
            ),
          _fieldFooter(field),
        ],
      ),
    );
  }

  Widget _control(PluginConfigField field) {
    final label = field.required ? '${field.title}（必填）' : field.title;
    if (field.type == PluginConfigValueType.boolean) {
      return SwitchListTile(
        key: Key('plugin-config-${field.key}'),
        contentPadding: EdgeInsets.zero,
        title: Text(label),
        subtitle: field.description == null ? null : Text(field.description!),
        value: _values[field.key] == true,
        onChanged: _saving
            ? null
            : (value) {
                setState(() => _values[field.key] = value);
                _changed();
              },
      );
    }
    if (field.type == PluginConfigValueType.string &&
        field.enumValues != null) {
      final values = field.enumValues!.whereType<String>().toList();
      if (values.length <= 3) {
        return Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Text(label, style: Theme.of(context).textTheme.titleSmall),
            if (field.description != null)
              Text(
                field.description!,
                style: Theme.of(context).textTheme.bodySmall
                    ?.copyWith(color: JyPalette.of(context).text2),
              ),
            const SizedBox(height: JySpace.sm),
            Wrap(
              spacing: JySpace.sm,
              runSpacing: JySpace.sm,
              children: [
                for (final value in values)
                  _ChoicePill(
                    key: Key('plugin-config-${field.key}-$value'),
                    label: _enumLabel(value),
                    selected: _values[field.key] == value,
                    onTap: _saving
                        ? null
                        : () {
                            setState(() => _values[field.key] = value);
                            _changed();
                          },
                  ),
              ],
            ),
          ],
        );
      }
      return DropdownButtonFormField<String>(
        key: Key('plugin-config-${field.key}'),
        initialValue: _values[field.key] as String?,
        decoration: InputDecoration(
          labelText: label,
          helperText: field.description,
        ),
        items: [
          for (final value in values)
            DropdownMenuItem(value: value, child: Text(_enumLabel(value))),
        ],
        onChanged: _saving
            ? null
            : (value) {
                setState(() => _values[field.key] = value);
                _changed();
              },
      );
    }
    if (field.type == PluginConfigValueType.array &&
        field.items?.enumValues != null) {
      final selected = _selections[field.key]!;
      return Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Text(label, style: Theme.of(context).textTheme.titleSmall),
          if (field.description != null) Text(field.description!),
          const SizedBox(height: JySpace.sm),
          Wrap(
            spacing: JySpace.sm,
            runSpacing: JySpace.sm,
            children: [
              for (final value in field.items!.enumValues!.whereType<String>())
                _ChoicePill(
                  key: Key('plugin-config-${field.key}-$value'),
                  label: _enumLabel(value),
                  selected: selected.contains(value),
                  onTap: _saving
                      ? null
                      : () {
                          setState(() {
                            if (selected.contains(value)) {
                              selected.remove(value);
                            } else {
                              selected.add(value);
                            }
                          });
                          _changed();
                        },
                ),
            ],
          ),
        ],
      );
    }
    if (field.type == PluginConfigValueType.number &&
        field.minimum != null &&
        field.maximum != null) {
      final controller = _controllers[field.key]!;
      final min = field.minimum!.toDouble();
      final max = field.maximum!.toDouble();
      final parsed = double.tryParse(controller.text.trim());
      final value = (parsed ?? min).clamp(min, max).toDouble();
      return Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Row(
            children: [
              Expanded(
                child: Text(
                  label,
                  style: Theme.of(context).textTheme.titleSmall,
                ),
              ),
              Text(
                controller.text.trim().isEmpty ? '$value' : controller.text,
                style: Theme.of(context).textTheme.labelLarge
                    ?.copyWith(fontFeatures: JyTypography.tabularFigures),
              ),
            ],
          ),
          Slider(
            key: Key('plugin-config-${field.key}-slider'),
            value: value,
            min: min,
            max: max,
            label: value.toString(),
            onChanged: _saving
                ? null
                : (next) {
                    controller.text = next.toStringAsFixed(2);
                    _changed();
                  },
          ),
        ],
      );
    }
    final keyboard = switch (field.type) {
      PluginConfigValueType.integer => TextInputType.number,
      PluginConfigValueType.number => const TextInputType.numberWithOptions(
        decimal: true,
        signed: true,
      ),
      _ => TextInputType.text,
    };
    final smallInteger =
        field.type == PluginConfigValueType.integer &&
        field.minimum != null &&
        field.maximum != null &&
        (field.maximum! - field.minimum!) <= 24;
    final textField = TextFormField(
      key: Key('plugin-config-${field.key}'),
      controller: _controllers[field.key],
      enabled: !_saving,
      keyboardType: keyboard,
      maxLines: field.type == PluginConfigValueType.object ? 5 : null,
      minLines: field.type == PluginConfigValueType.array ? 3 : null,
      decoration: InputDecoration(
        labelText: label,
        helperText:
            field.description ??
            (field.type == PluginConfigValueType.array
                ? '每行一项，空行会被忽略；下方可删除单项。'
                : field.type == PluginConfigValueType.object
                ? '输入 JSON 对象。'
                : null),
        errorText: _error?.contains('/${field.key}') == true ? _error : null,
      ),
      onChanged: (_) => _changed(),
    );
    if (smallInteger) {
      final current = int.tryParse(_controllers[field.key]!.text.trim());
      return Row(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Expanded(child: textField),
          _StepButton(
            key: Key('plugin-config-${field.key}-minus'),
            icon: Icons.remove,
            tooltip: '减少${field.title}',
            onPressed:
                _saving ||
                    current == null ||
                    (current <= field.minimum!.toInt())
                ? null
                : () => _adjustInteger(field, -1),
            onRepeat: () => _adjustInteger(field, -1),
          ),
          _StepButton(
            key: Key('plugin-config-${field.key}-plus'),
            icon: Icons.add,
            tooltip: '增加${field.title}',
            onPressed:
                _saving ||
                    current == null ||
                    (current >= field.maximum!.toInt())
                ? null
                : () => _adjustInteger(field, 1),
            onRepeat: () => _adjustInteger(field, 1),
          ),
        ],
      );
    }
    if (field.type == PluginConfigValueType.array) {
      final items = _arrayItems(field);
      final seen = <String>{};
      final duplicates = <String>{};
      for (final item in items) {
        if (!seen.add(item)) duplicates.add(item);
      }
      return Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          textField,
          if (items.isNotEmpty)
            Padding(
              padding: const EdgeInsets.only(top: JySpace.sm),
              child: Wrap(
                spacing: JySpace.sm,
                runSpacing: JySpace.sm,
                children: [
                  for (var index = 0; index < items.length; index++)
                    _TagPill(
                      key: Key('plugin-config-${field.key}-chip-$index'),
                      label: items[index],
                      onDeleted: _saving
                          ? null
                          : () => _removeArrayItem(field, index),
                    ),
                ],
              ),
            ),
          if (duplicates.isNotEmpty)
            Padding(
              padding: const EdgeInsets.only(top: JySpace.xs),
              child: Text(
                '有重复项：${duplicates.join('、')}；可删除多余项后再保存。',
                style: Theme.of(context).textTheme.bodySmall
                    ?.copyWith(color: JyPalette.of(context).warning),
              ),
            ),
        ],
      );
    }
    return textField;
  }

  /// 当前值/范围/默认与生效时机；恢复默认只改本地输入，不触发保存。
  Widget _fieldFooter(PluginConfigField field) {
    final text = Theme.of(context).textTheme;
    final palette = JyPalette.of(context);
    final schema = _schema;
    final parts = <String>[];
    if (field.minimum != null || field.maximum != null) {
      parts.add('范围：${field.minimum ?? '不限'}–${field.maximum ?? '不限'}');
    }
    if (field.minLength != null || field.maxLength != null) {
      parts.add('长度：${field.minLength ?? 0}–${field.maxLength ?? '不限'}');
    }
    if (field.minItems != null || field.maxItems != null) {
      parts.add('项数：${field.minItems ?? 0}–${field.maxItems ?? '不限'}');
    }
    if (schema != null && schema.defaults.containsKey(field.key)) {
      parts.add('默认：${_defaultLabel(field)}');
    }
    parts.add('保存后生效');
    return Padding(
      padding: const EdgeInsets.only(top: JySpace.xs),
      child: Row(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Expanded(
            child: Text(
              parts.join(' · '),
              style: text.bodySmall?.copyWith(color: palette.text3),
            ),
          ),
          if (schema != null && schema.defaults.containsKey(field.key))
            TextButton(
              key: Key('plugin-config-${field.key}-reset'),
              onPressed: _saving ? null : () => _resetField(field),
              child: const Text('恢复默认'),
            ),
        ],
      ),
    );
  }

  String _defaultLabel(PluginConfigField field) {
    final value = _schema?.defaults[field.key];
    if (value == null) return '空';
    if (field.type == PluginConfigValueType.array && value is List) {
      return value.isEmpty ? '空' : value.join('、');
    }
    if (field.type == PluginConfigValueType.object) return jsonEncode(value);
    if (value is String && field.enumValues != null) return _enumLabel(value);
    return value.toString();
  }
}

/// Telegram 式选择胶囊：当前选择用文字 + 勾选图标表达，不只靠颜色。
/// 自绘而不是 Chip，保证与全站排版/触控（≥48dp）一致。
class _ChoicePill extends StatelessWidget {
  const _ChoicePill({
    super.key,
    required this.label,
    required this.selected,
    this.onTap,
  });

  final String label;
  final bool selected;
  final VoidCallback? onTap;

  @override
  Widget build(BuildContext context) {
    final palette = JyPalette.of(context);
    final text = Theme.of(context).textTheme;
    return Material(
      color: selected ? palette.signalSoft : palette.raised,
      shape: JyShapes.pill,
      clipBehavior: Clip.antiAlias,
      child: InkWell(
        onTap: onTap,
        customBorder: JyShapes.pill,
        child: Container(
          constraints: const BoxConstraints(minHeight: JySpace.touchTarget),
          padding: const EdgeInsets.symmetric(horizontal: JySpace.md),
          alignment: Alignment.center,
          child: Row(
            mainAxisSize: MainAxisSize.min,
            children: [
              if (selected) ...[
                Icon(
                  Icons.check_rounded,
                  size: 16,
                  color: palette.onSignalSoft,
                ),
                const SizedBox(width: JySpace.xs),
              ],
              Flexible(
                child: Text(
                  label,
                  style: text.labelLarge?.copyWith(
                    color: selected ? palette.onSignalSoft : palette.text2,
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

/// 标签集合的一项：文字 + 删除按钮，重复项在字段下方单独提示。
class _TagPill extends StatelessWidget {
  const _TagPill({super.key, required this.label, this.onDeleted});

  final String label;
  final VoidCallback? onDeleted;

  @override
  Widget build(BuildContext context) {
    final palette = JyPalette.of(context);
    return Material(
      color: palette.raised,
      shape: JyShapes.pill,
      clipBehavior: Clip.antiAlias,
      child: Row(
        mainAxisSize: MainAxisSize.min,
        children: [
          Padding(
            padding: const EdgeInsetsDirectional.only(start: JySpace.md),
            child: Text(
              label,
              style: Theme.of(context).textTheme.labelLarge
                  ?.copyWith(color: palette.text2),
            ),
          ),
          IconButton(
            tooltip: '删除此项',
            onPressed: onDeleted,
            icon: const Icon(Icons.close_rounded, size: 18),
          ),
        ],
      ),
    );
  }
}

/// 点按调整一次，长按连续调整；到边界由上层禁用，松手即停。
class _StepButton extends StatefulWidget {
  const _StepButton({
    super.key,
    required this.icon,
    required this.tooltip,
    required this.onPressed,
    required this.onRepeat,
  });

  final IconData icon;
  final String tooltip;
  final VoidCallback? onPressed;
  final VoidCallback onRepeat;

  @override
  State<_StepButton> createState() => _StepButtonState();
}

class _StepButtonState extends State<_StepButton> {
  Timer? _repeat;

  void _start() {
    _repeat?.cancel();
    _repeat = Timer.periodic(const Duration(milliseconds: 160), (_) {
      widget.onRepeat();
    });
  }

  void _stop() {
    _repeat?.cancel();
    _repeat = null;
  }

  @override
  void dispose() {
    _repeat?.cancel();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final enabled = widget.onPressed != null;
    return GestureDetector(
      onLongPressStart: enabled ? (_) => _start() : null,
      onLongPressEnd: (_) => _stop(),
      onLongPressCancel: _stop,
      child: IconButton(
        tooltip: widget.tooltip,
        onPressed: widget.onPressed,
        icon: Icon(widget.icon),
      ),
    );
  }
}

String _enumLabel(String value) => switch (value) {
  'quiet' => '安静',
  'loud' => '响亮',
  _ => value,
};
