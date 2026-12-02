import 'dart:convert';

import 'package:material_ui/material_ui.dart';
import 'package:jingyu_plugin_runtime/jingyu_plugin_runtime.dart';

import '../../ui/ui.dart';
import 'plugin_controller.dart';

const Object _omit = Object();

/// Schema-driven bundle configuration. Saving always goes through the manager's
/// validation boundary; the form never writes directly to the state store.
class PluginConfigScreen extends StatefulWidget {
  const PluginConfigScreen({
    super.key,
    required this.controller,
    required this.bundleId,
  });

  final PluginController controller;
  final String bundleId;

  @override
  State<PluginConfigScreen> createState() => _PluginConfigScreenState();
}

class _PluginConfigScreenState extends State<PluginConfigScreen> {
  PluginConfigSchema? _schema;
  final _controllers = <String, TextEditingController>{};
  final _values = <String, Object?>{};
  final _selections = <String, Set<String>>{};
  bool _saving = false;
  bool _saved = false;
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
    if (_saved) setState(() => _saved = false);
  }

  Future<void> _save() async {
    final schema = _schema;
    if (schema == null || _saving || !widget.controller.canWrite) return;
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

  @override
  Widget build(BuildContext context) {
    final bundle = widget.controller.installedBundle(widget.bundleId);
    final schema = _schema;
    return Scaffold(
      appBar: AppBar(title: const Text('插件配置')),
      body: bundle == null
          ? const Center(child: Text('插件已卸载，无法编辑配置。'))
          : schema == null
          ? const Center(child: Text('此插件没有可编辑的配置 schema。'))
          : ListView(
              key: const Key('plugin-config-list'),
              padding: const EdgeInsets.all(JySpace.lg),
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
                const SizedBox(height: JySpace.lg),
                JySlab(
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.stretch,
                    mainAxisSize: MainAxisSize.min,
                    children: [
                      for (final field in schema.fields) ...[
                        _field(field),
                        if (field != schema.fields.last)
                          const SizedBox(height: JySpace.lg),
                      ],
                    ],
                  ),
                ),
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
                FilledButton.icon(
                  key: const Key('plugin-config-save'),
                  onPressed: _saving || !widget.controller.canWrite
                      ? null
                      : _save,
                  icon: _saving
                      ? const SizedBox(
                          width: 18,
                          height: 18,
                          child: CircularProgressIndicator(strokeWidth: 2),
                        )
                      : const Icon(Icons.save_outlined),
                  label: Text(_saving ? '正在保存' : '保存配置'),
                ),
              ],
            ),
    );
  }

  Widget _field(PluginConfigField field) {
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
      return DropdownButtonFormField<String>(
        key: Key('plugin-config-${field.key}'),
        initialValue: _values[field.key] as String?,
        decoration: InputDecoration(
          labelText: label,
          helperText: field.description,
        ),
        items: [
          for (final value in field.enumValues!.whereType<String>())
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
          Text(label, style: Theme.of(context).textTheme.labelLarge),
          if (field.description != null) Text(field.description!),
          const SizedBox(height: JySpace.sm),
          Wrap(
            spacing: JySpace.sm,
            runSpacing: JySpace.sm,
            children: [
              for (final value in field.items!.enumValues!.whereType<String>())
                ChoiceChip(
                  key: Key('plugin-config-${field.key}-$value'),
                  label: Text(_enumLabel(value)),
                  selected: selected.contains(value),
                  onSelected: _saving
                      ? null
                      : (checked) {
                          setState(() {
                            if (checked) {
                              selected.add(value);
                            } else {
                              selected.remove(value);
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
    final keyboard = switch (field.type) {
      PluginConfigValueType.integer => TextInputType.number,
      PluginConfigValueType.number => const TextInputType.numberWithOptions(
        decimal: true,
        signed: true,
      ),
      _ => TextInputType.text,
    };
    return TextFormField(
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
                ? '每行一项，空行会被忽略。'
                : field.type == PluginConfigValueType.object
                ? '输入 JSON 对象。'
                : null),
        errorText: _error?.contains('/${field.key}') == true ? _error : null,
      ),
      onChanged: (_) => _changed(),
    );
  }
}

String _enumLabel(String value) => switch (value) {
  'quiet' => '安静',
  'loud' => '响亮',
  _ => value,
};
