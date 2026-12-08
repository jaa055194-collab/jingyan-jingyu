import 'package:material_ui/material_ui.dart';

import '../../app/status_panel.dart';
import '../../net/owner_ai_direct_api.dart';
import '../../net/owner_ai_readiness_api.dart';
import '../../ui/ui.dart';

/// One read-only configuration row. These values describe saved host metadata
/// only; none of them means a model/worker is available, a budget is admitted,
/// or a reply is authorized.
class AiConfigEntry {
  const AiConfigEntry(this.title, this.status, this.lines);
  final String title;
  final ConfigurationReadStatus status;
  final List<String> lines;
}

/// Immutable view model so widget tests never need a network or host.
class AiConfigSnapshot {
  const AiConfigSnapshot(this.entries);
  final List<AiConfigEntry> entries;
}

/// Read-only "AI 运行配置体检" panel.
///
/// The panel performs GET-only reads through [OwnerAiReadinessApi]: persona,
/// bindings, budget and the provider metadata referenced by those bindings. It
/// never writes configuration, never configures keys, and never shows anything
/// but the server-masked key mask. When no loader is available or a read fails
/// it reports an honest unknown state without leaking transport details.
class AiConfigPanel extends StatefulWidget {
  const AiConfigPanel({
    super.key,
    this.title = 'AI 运行配置体检',
    this.load,
    this.loadForAccount,
    this.ownedAiAccountIds = const <String>[],
    this.additionalSections = const <Widget>[],
  });
  final String title;
  final Future<AiConfigSnapshot> Function()? load;

  /// 宿主 API 就绪后由入口注入的可选区块（回不回、人格卡 v2 等）。
  /// 默认空，保持本页原有的只读体检行为不变。
  final List<Widget> additionalSections;

  /// Real-data loader for one selected owned AI account. When present the panel
  /// resolves the profile and reads host readiness metadata sequentially.
  final Future<AiConfigSnapshot> Function(String aiAccountId)? loadForAccount;

  /// Owned AI account ids offered in the in-panel selector (read-only).
  final List<String> ownedAiAccountIds;

  /// Resolve the AI profile then read its readiness metadata (GET only).
  ///
  /// `registerOrResolve` is idempotent and grants no consent; the subsequent
  /// readiness reads are sequential and are **not** an atomic snapshot.
  static Future<AiConfigSnapshot> resolveAndLoad(
    OwnerAiDirectApi direct,
    OwnerAiReadinessApi readiness, {
    required String aiAccountId,
    required String expectedOwnerAccountId,
  }) async {
    final identity = await direct.registerOrResolve(
      aiAccountId,
      expectedOwnerAccountId: expectedOwnerAccountId,
    );
    return loadFrom(readiness, identity);
  }

  /// Maps read-only API results to the panel view model. Sequential GETs; the
  /// two reads are not an atomic snapshot and this does not claim they are.
  static Future<AiConfigSnapshot> loadFrom(
    OwnerAiReadinessApi api,
    OwnedAiProfileIdentity identity,
  ) async {
    final persona = await api.readPersona(identity);
    final bindings = await api.readBindings(identity);
    final budget = await api.readBudget(identity);
    final providers = <String>{
      if (bindings.status == ConfigurationReadStatus.configurationPresent)
        for (final binding in bindings.value ?? const []) binding.providerId,
    };
    final providerEntries = <AiConfigEntry>[];
    for (final providerId in providers) {
      final read = await api.readProvider(identity, providerId);
      providerEntries.add(_providerEntry(read));
    }
    return AiConfigSnapshot([
      _personaEntry(persona),
      _bindingsEntry(bindings),
      _budgetEntry(budget),
      if (providers.isEmpty)
        const AiConfigEntry('Provider', ConfigurationReadStatus.unconfigured, [
          '没有可读取的绑定 provider',
        ])
      else
        ...providerEntries,
    ]);
  }

  static AiConfigEntry _personaEntry(ConfigurationRead<OwnerPersonaCard> read) {
    final card = read.value;
    if (read.status != ConfigurationReadStatus.configurationPresent ||
        card == null) {
      return AiConfigEntry('人格', read.status, _lines(read));
    }
    final layers = <String>[
      for (final name in ['p0', 'p1', 'p2'])
        '$name 字段：${(card.layers[name] ?? const {}).keys.join('、')}',
    ];
    return AiConfigEntry('人格', read.status, <String>[
      '档案：${card.aiProfileId} · 版本 ${card.version}',
      card.locked ? '人格已锁定' : '人格未锁定',
      if (card.v2 != null) 'v2 人格卡：已配置（共享模型校验通过）',
      ...layers,
    ]);
  }

  static AiConfigEntry _bindingsEntry(
    ConfigurationRead<List<OwnerModelBinding>> read,
  ) {
    final rows = read.value;
    if (read.status != ConfigurationReadStatus.configurationPresent ||
        rows == null) {
      return AiConfigEntry('绑定', read.status, _lines(read));
    }
    return AiConfigEntry('绑定', read.status, <String>[
      for (final row in rows)
        '${row.capability} → ${row.providerId} · ${row.model}',
    ]);
  }

  static AiConfigEntry _budgetEntry(
    ConfigurationRead<OwnerBudgetConfiguration> read,
  ) {
    final budget = read.value;
    if (read.status != ConfigurationReadStatus.configurationPresent ||
        budget == null) {
      return AiConfigEntry('预算', read.status, _lines(read));
    }
    return AiConfigEntry('预算', read.status, <String>[
      '每日 ${budget.dailyTokens} tokens · 时区偏移 ${budget.offsetMinutes} 分钟',
      '分层上限：${budget.layerLimits.length} 项 · 能力上限：${budget.capabilityLimits.length} 项',
    ]);
  }

  static AiConfigEntry _providerEntry(
    ConfigurationRead<OwnerProviderMetadata> read,
  ) {
    final provider = read.value;
    if (read.status != ConfigurationReadStatus.configurationPresent ||
        provider == null) {
      return AiConfigEntry('Provider', read.status, _lines(read));
    }
    final caps = provider.capabilities.toList()..sort();
    return AiConfigEntry('Provider', read.status, <String>[
      provider.name,
      provider.baseUrl,
      '掩码：${provider.keyMask}（不是密钥）',
      provider.enabled ? '已启用' : '未启用',
      '能力：${caps.join('、')}',
    ]);
  }

  static List<String> _lines<T>(ConfigurationRead<T> read) =>
      switch (read.status) {
        ConfigurationReadStatus.configurationPresent => const ['已配置'],
        ConfigurationReadStatus.unconfigured => const ['未配置'],
        ConfigurationReadStatus.personaMissing => const ['人格尚未初始化'],
        ConfigurationReadStatus.ownershipUnknown => const ['归属未知，请刷新后重试'],
        ConfigurationReadStatus.denied => const ['未认证或无权限'],
        ConfigurationReadStatus.unknown => const ['读取失败或结果未知'],
      };

  @override
  State<AiConfigPanel> createState() => _AiConfigPanelState();
}

enum _AiConfigUnknown { unbound, noOwnedAi, malformed, unavailable }

class _AiConfigPanelState extends State<AiConfigPanel> {
  AiConfigSnapshot? _snapshot;
  bool _loading = true;
  _AiConfigUnknown? _unknown;
  String? _selected;

  @override
  void initState() {
    super.initState();
    final forAccount = widget.loadForAccount;
    if (forAccount != null) {
      if (widget.ownedAiAccountIds.isEmpty) {
        _loading = false;
        _unknown = _AiConfigUnknown.noOwnedAi;
        return;
      }
      _selected = widget.ownedAiAccountIds.first;
    }
    _load();
  }

  void _select(String? accountId) {
    if (accountId == null || accountId == _selected) return;
    setState(() {
      _selected = accountId;
      _snapshot = null;
      _unknown = null;
      _loading = true;
    });
    _load();
  }

  Future<void> _load() async {
    final forAccount = widget.loadForAccount;
    try {
      final AiConfigSnapshot snapshot;
      if (forAccount != null) {
        final id = _selected;
        if (id == null || id.isEmpty) {
          if (!mounted) return;
          setState(() {
            _loading = false;
            _unknown = _AiConfigUnknown.noOwnedAi;
          });
          return;
        }
        if (mounted) {
          setState(() {
            _loading = true;
            _unknown = null;
          });
        }
        snapshot = await forAccount(id);
      } else {
        final load = widget.load;
        if (load == null) {
          if (!mounted) return;
          setState(() {
            _loading = false;
            _unknown = _AiConfigUnknown.unbound;
          });
          return;
        }
        snapshot = await load();
      }
      if (!mounted) return;
      setState(() {
        _snapshot = snapshot;
        _loading = false;
        _unknown = null;
      });
    } catch (error) {
      // Keep an unbound entry, an invalid payload and a transport/server
      // outage distinct; never surface exception details.
      if (!mounted) return;
      setState(() {
        _snapshot = null;
        _loading = false;
        _unknown = error is FormatException
            ? _AiConfigUnknown.malformed
            : _AiConfigUnknown.unavailable;
      });
    }
  }

  static String _statusLabel(ConfigurationReadStatus status) =>
      switch (status) {
        ConfigurationReadStatus.configurationPresent => '已配置',
        ConfigurationReadStatus.unconfigured => '未配置',
        ConfigurationReadStatus.personaMissing => '人格缺失',
        ConfigurationReadStatus.ownershipUnknown => '归属未知',
        ConfigurationReadStatus.denied => '无权限/未认证',
        ConfigurationReadStatus.unknown => '未知',
      };

  @override
  Widget build(BuildContext context) => Scaffold(
    appBar: AppBar(title: Text(widget.title)),
    body: ListView(
      padding: const EdgeInsets.all(JySpace.lg),
      children: [
        Text(
          '只读体检：以下为宿主返回的已保存配置元数据，不等于模型可用、不等于预算获批、不等于已授权回复；本页不写入配置、不配置密钥、不发起模型调用。',
          style: Theme.of(context).textTheme.bodySmall
              ?.copyWith(color: JyPalette.of(context).text2),
        ),
        const SizedBox(height: JySpace.md),
        if (widget.loadForAccount != null &&
            widget.ownedAiAccountIds.isNotEmpty)
          Padding(
            padding: const EdgeInsets.only(bottom: 12),
            child: InputDecorator(
              decoration: const InputDecoration(labelText: '选择自有 AI 档案'),
              child: DropdownButton<String>(
                key: const Key('ai-config-select'),
                value: _selected,
                isExpanded: true,
                underline: const SizedBox.shrink(),
                items: [
                  for (final id in widget.ownedAiAccountIds)
                    DropdownMenuItem<String>(value: id, child: Text(id)),
                ],
                onChanged: _loading ? null : _select,
              ),
            ),
          ),
        if (_loading)
          const Padding(
            padding: EdgeInsets.symmetric(vertical: JySpace.xl),
            child: Center(child: JyBusyIndicator(label: '正在读取配置体检')),
          ),
        if (_unknown != null)
          StatusPanel(
            key: const Key('ai-config-unknown'),
            tone: StatusTone.error,
            icon: Icons.help_outline_rounded,
            title: switch (_unknown!) {
              _AiConfigUnknown.unbound => '状态未知：未连接宿主，当前入口没有读取接口。',
              _AiConfigUnknown.noOwnedAi => '状态未知：没有可读取的自有 AI 档案。',
              _AiConfigUnknown.malformed => '状态未知：宿主响应无法验证。',
              _AiConfigUnknown.unavailable => '状态未知：宿主暂不可用，读取失败。',
            },
            detail: switch (_unknown!) {
              _AiConfigUnknown.unbound =>
                '不会自动重试。未知不代表未配置，也不代表已配置。',
              _AiConfigUnknown.noOwnedAi =>
                '请先在“我的 AI”创建或启用 AI，再重新打开本页。',
              _AiConfigUnknown.malformed ||
              _AiConfigUnknown.unavailable =>
                '不会自动重试。未知不代表未配置，也不代表已配置。',
            },
          ),
        if (_snapshot != null)
          for (final entry in _snapshot!.entries)
            Padding(
              padding: const EdgeInsets.only(bottom: JySpace.md),
              child: JySlab(
                key: ValueKey('ai-config-entry-${entry.title}'),
                tone: JyTone.raised,
                padding: const EdgeInsets.all(JySpace.md),
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Text(
                      '${entry.title} · ${_statusLabel(entry.status)}',
                      style: Theme.of(context).textTheme.titleSmall
                          ?.copyWith(color: JyPalette.of(context).text1),
                    ),
                    for (final line in entry.lines)
                      SelectableText(
                        line,
                        style: Theme.of(context).textTheme.bodySmall
                            ?.copyWith(color: JyPalette.of(context).text2),
                      ),
                  ],
                ),
              ),
            ),
        for (final section in widget.additionalSections) section,
      ],
    ),
  );
}
