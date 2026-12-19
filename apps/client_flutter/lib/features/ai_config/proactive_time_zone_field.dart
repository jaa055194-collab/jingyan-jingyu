import 'package:flutter/services.dart';
import 'package:material_ui/material_ui.dart';

import '../../net/time_zone_fields.dart';
import '../../net/time_zones_api.dart';
import '../../ui/ui.dart';
import 'proactive_plan_status.dart' show proactiveSignedOffset;

/// 内置常用 IANA 时区（宿主列表不可用时的候选；设备时区只作建议，不作权威）。
const List<String> kCommonTimeZoneIds = [
  'UTC',
  'Asia/Shanghai',
  'Asia/Tokyo',
  'Asia/Singapore',
  'Asia/Kolkata',
  'Asia/Dubai',
  'Europe/London',
  'Europe/Berlin',
  'Europe/Moscow',
  'America/New_York',
  'America/Chicago',
  'America/Los_Angeles',
  'America/Sao_Paulo',
  'Australia/Sydney',
  'Australia/Lord_Howe',
  'Pacific/Auckland',
];

/// IANA 时区选择器：常用时区一键选择 + 手动输入 + 宿主时区列表（按需读取）。
///
/// 不做 tzdb 解析：选中的时区名原样提交给宿主，夏令时与偏移由宿主解析。
class ProactiveTimeZoneField extends StatefulWidget {
  const ProactiveTimeZoneField({
    super.key,
    required this.keyPrefix,
    required this.controller,
    required this.editable,
    required this.onChanged,
    this.savedZoneId,
    this.zonesApi,
  });

  final String keyPrefix;
  final TextEditingController controller;
  final bool editable;

  /// 文本变化或选中候选后回调（父级据此重算草稿）。
  final VoidCallback onChanged;

  /// 宿主当前保存的 IANA 时区；不在内置列表里时也列为候选。
  final String? savedZoneId;

  /// 宿主时区列表的只读客户端；按需读取，失败时回退到内置列表 + 手动输入。
  final TimeZonesApi? zonesApi;

  @override
  State<ProactiveTimeZoneField> createState() => _ProactiveTimeZoneFieldState();
}

class _ProactiveTimeZoneFieldState extends State<ProactiveTimeZoneField> {
  TimeZoneCatalog? _catalog;
  bool _loading = false;
  String? _catalogProblem;

  List<String> get _options {
    final saved = widget.savedZoneId;
    return [
      for (final id in kCommonTimeZoneIds) id,
      if (saved != null && !kCommonTimeZoneIds.contains(saved)) saved,
    ];
  }

  String? get _error {
    final text = widget.controller.text.trim();
    if (text.isEmpty) return null;
    return isValidIanaTimeZoneId(text)
        ? null
        : '请输入合法 IANA 时区名，例如 Asia/Shanghai';
  }

  void _pick(String id) {
    widget.controller.text = id;
    widget.onChanged();
  }

  Future<void> _openCatalog() async {
    if (_loading) return;
    setState(() {
      _loading = true;
      _catalogProblem = null;
    });
    var catalog = _catalog;
    catalog ??= await widget.zonesApi?.list();
    if (!mounted) return;
    setState(() {
      _loading = false;
      _catalog = catalog;
      _catalogProblem = catalog == null
          ? '宿主未提供时区列表；请手动输入 IANA 时区名或使用上方常用时区。'
          : null;
    });
    if (catalog == null) return;
    final picked = await showDialog<String>(
      context: context,
      builder: (_) => _TimeZoneCatalogDialog(
        catalog: catalog!,
        keyPrefix: widget.keyPrefix,
      ),
    );
    if (picked != null && mounted) _pick(picked);
  }

  @override
  Widget build(BuildContext context) {
    final selected = widget.controller.text.trim();
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        TextField(
          key: Key('${widget.keyPrefix}-timezone'),
          controller: widget.controller,
          enabled: widget.editable,
          keyboardType: TextInputType.text,
          autocorrect: false,
          enableSuggestions: false,
          inputFormatters: [LengthLimitingTextInputFormatter(64)],
          decoration: InputDecoration(
            labelText: '时区（IANA，可选）',
            hintText: 'Asia/Shanghai',
            errorText: _error,
          ),
          onChanged: (_) => widget.onChanged(),
        ),
        const SizedBox(height: 4),
        Text(
          '选择或输入 IANA 时区名；夏令时由宿主解析。留空则沿用显式偏移'
          '（固定偏移，不会随夏令时变化）。设备当前偏移仅作建议：'
          'UTC${proactiveSignedOffset(DateTime.now().timeZoneOffset.inMinutes)}。',
        ),
        const SizedBox(height: 8),
        Wrap(
          spacing: 8,
          runSpacing: 8,
          children: [
            for (final id in _options)
              ChoiceChip(
                key: Key('${widget.keyPrefix}-zone-chip-$id'),
                label: Text(id),
                selected: selected == id,
                onSelected: widget.editable ? (_) => _pick(id) : null,
              ),
          ],
        ),
        const SizedBox(height: 4),
        Align(
          alignment: AlignmentDirectional.centerStart,
          child: TextButton.icon(
            key: Key('${widget.keyPrefix}-zone-catalog'),
            onPressed: widget.editable && !_loading ? _openCatalog : null,
            icon: const Icon(Icons.public),
            label: Text(
              _loading
                  ? '正在读取宿主时区列表…'
                  : _catalog == null
                  ? '从宿主时区列表选择'
                  : '从宿主时区列表选择（共 ${_catalog!.ids.length} 个，tzdb ${_catalog!.dataVersion}）',
            ),
          ),
        ),
        if (_catalogProblem != null)
          Padding(
            padding: const EdgeInsets.symmetric(vertical: JySpace.xs),
            child: Text(
              _catalogProblem!,
              key: Key('${widget.keyPrefix}-zone-catalog-problem'),
            ),
          ),
      ],
    );
  }
}

/// 从宿主目录里按关键字筛选时区；只做字符串筛选，不解析 tzdb。
class _TimeZoneCatalogDialog extends StatefulWidget {
  const _TimeZoneCatalogDialog({required this.catalog, required this.keyPrefix});

  final TimeZoneCatalog catalog;
  final String keyPrefix;

  @override
  State<_TimeZoneCatalogDialog> createState() => _TimeZoneCatalogDialogState();
}

class _TimeZoneCatalogDialogState extends State<_TimeZoneCatalogDialog> {
  String _query = '';

  @override
  Widget build(BuildContext context) {
    final query = _query.trim().toLowerCase();
    final ids = [
      for (final id in widget.catalog.ids)
        if (query.isEmpty || id.toLowerCase().contains(query)) id,
    ];
    return AlertDialog(
      key: Key('${widget.keyPrefix}-zone-dialog'),
      title: const Text('选择时区'),
      content: SizedBox(
        width: 360,
        height: 420,
        child: Column(
          children: [
            TextField(
              key: Key('${widget.keyPrefix}-zone-filter'),
              autofocus: true,
              autocorrect: false,
              enableSuggestions: false,
              decoration: const InputDecoration(
                labelText: '筛选',
                hintText: '例如 New_York',
              ),
              onChanged: (value) => setState(() => _query = value),
            ),
            const SizedBox(height: 8),
            Expanded(
              child: ids.isEmpty
                  ? const Text('没有匹配的时区。')
                  : ListView.builder(
                      itemCount: ids.length,
                      itemBuilder: (context, index) => ListTile(
                        key: Key('${widget.keyPrefix}-zone-option-${ids[index]}'),
                        title: Text(ids[index]),
                        onTap: () => Navigator.of(context).pop(ids[index]),
                      ),
                    ),
            ),
          ],
        ),
      ),
      actions: [
        TextButton(
          onPressed: () => Navigator.of(context).pop(),
          child: const Text('取消'),
        ),
      ],
    );
  }
}
