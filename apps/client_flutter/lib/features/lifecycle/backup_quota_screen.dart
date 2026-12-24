import 'package:material_ui/material_ui.dart';

import '../../app/status_panel.dart';
import '../../net/lifecycle_api.dart';
import '../../net/own_ai_api.dart';
import '../../platform/native_platform.dart';
import '../../ui/ui.dart';
import 'backup_files.dart';
import 'export_package_flow.dart';
import 'import_package_flow.dart';
import 'import_recovery_section.dart';
import 'local_package_picker.dart';

/// 导出范围提示（NFR-08 诚实口径；P2-10 分域能力）。
///
/// * 旧聊天包（`scope:'chatHistory'`）保留原文提示；
/// * 新包（`scope:'accountData'`）按能力表如实说明不包含的域（明确不支持域、
///   未导出域、超出传输预算而部分排除的域）；只有 `completeAccountExport==true`
///   才不提示。
/// 只输出域名与固定文案，不回显任何文件内容或密钥。
String _exportScopeNotice(Object? coverage) {
  if (coverage is! Map) return '';
  final chatOnly =
      coverage['scope'] == 'chatHistory' &&
      coverage['completeAccountExport'] == false;
  if (chatOnly) {
    return '\n当前仅导出有权读取的聊天记录；不包含人格、记忆和附件内容，不是完整账号备份。';
  }
  if (coverage['completeAccountExport'] != false) return '';
  const unsupportedLabels = <String, String>{
    'aiProviders': 'provider/密钥配置',
    'accountSettings': '账号设置',
    'uploadedModelAssets': 'VRM 模型资产',
    'deviceLocalModels': '设备本地模型',
  };
  const domainLabels = <String, String>{
    'chatHistory': '聊天',
    'persona': '人格',
    'memories': '记忆',
    'attachments': '附件',
  };
  final missing = <String>[];
  void add(String label) {
    if (label.isNotEmpty && !missing.contains(label)) missing.add(label);
  }

  final unsupported = coverage['unsupportedDomains'];
  if (unsupported is List) {
    for (final item in unsupported) {
      final id = item is Map ? item['id'] : item;
      add(unsupportedLabels[id] ?? '');
    }
  }
  final excluded = coverage['excludedDomains'];
  if (excluded is List) {
    for (final id in excluded) {
      final label = domainLabels[id] ?? unsupportedLabels[id];
      if (label != null) add('$label（未导出）');
    }
  }
  final partial = coverage['partialDomains'];
  if (partial is List) {
    for (final id in partial) {
      final label = domainLabels[id];
      if (label != null) add('$label（超出传输预算的部分未导出）');
    }
  }
  if (missing.isEmpty) return '';
  return '\n当前导出不包含：${missing.join('、')}。不是完整账号备份。';
}

/// Read-only quota/disk + lifecycle view with EXPLICIT export/import actions.
///
/// Reads are non-destructive. Export is non-destructive (returns the account
/// bundle in memory; only summary metadata is rendered). Import is a mutation:
/// it requires an explicit mode choice and a confirmation dialog, and is never
/// auto-run. Cleanup is a **read-only preview** (host retention-preview route):
/// it shows what a cleanup WOULD remove and honestly states that execution is
/// not provided — nothing on this screen deletes data. It opens no ticket,
/// prints no secret or file contents, and does not change consent or model
/// configuration.
class BackupQuotaScreen extends StatefulWidget {
  const BackupQuotaScreen({
    super.key,
    this.loadQuota,
    this.loadSurvey,
    this.api,
    this.backupFiles,
    this.exportPackageTransport,
    this.backupPackages,
    this.maxExportPackageBytes = ExportPackageFlow.defaultMaxPackageBytes,
    this.canWritePlaintext = true,
    this.importPackageTransport,
    this.localPackagePicker,
    this.listImportTargets,
  });

  final Future<LifecycleQuotaStatus> Function()? loadQuota;
  final Future<LifecycleDepartureSurvey> Function()? loadSurvey;

  /// When provided, reads and explicit export/import actions use it. The current
  /// Settings entry passes only the read loaders; without this the write actions
  /// are honestly disabled rather than invented.
  final LifecycleApi? api;

  /// Optional platform file destination. Save stays unavailable unless injected.
  final BackupFileStore? backupFiles;

  /// v2 account package transport. When omitted, [api] is used, so the real
  /// settings entry needs no separate wiring; tests inject a fake transport.
  final ExportPackageTransport? exportPackageTransport;

  /// Optional destination for the completed zip. When omitted but a transport
  /// exists, the platform save dialog bridge is used.
  final BackupPackageStore? backupPackages;

  /// In-memory export budget. The flow refuses anything above it rather than
  /// truncating the zip or writing partial output.
  final int maxExportPackageBytes;

  /// Whether the surrounding session is currently unlocked and still bound to
  /// the account whose bundle is in memory. A pushed route survives a lock, so
  /// this is re-evaluated by the caller on every build; when false, no local
  /// plaintext write or host write is offered.
  final bool canWritePlaintext;

  /// R3/E1 PR2: transport for the v2 recovery flow from a LOCAL package zip.
  /// When omitted, [api] is used; without either the recovery section is not
  /// offered at all. Independent of the in-memory `_exported` bundle.
  final ImportPackageTransport? importPackageTransport;

  /// Optional local package open boundary for recovery. When omitted but a
  /// recovery transport exists, the platform document picker bridge is used.
  final LocalPackagePicker? localPackagePicker;

  /// Optional loader for the current account's own AI profiles (mapping
  /// targets). When omitted but [api] is set, the existing own-AI read route
  /// is used; disabled profiles are never offered as targets.
  final Future<List<ImportTargetProfile>> Function()? listImportTargets;

  @override
  State<BackupQuotaScreen> createState() => _BackupQuotaScreenState();
}

enum _QuotaReadFailure { unbound, malformed, unavailable }

class _BackupQuotaScreenState extends State<BackupQuotaScreen> {
  LifecycleQuotaStatus? _quota;
  LifecycleDepartureSurvey? _survey;
  LifecycleCleanupPreview? _cleanupPreview;
  bool _cleanupLoading = false;
  bool _cleanupUnknown = false;
  bool _loading = true;
  _QuotaReadFailure? _unknown;

  LifecycleExportBundle? _exported;
  LifecycleImportMode _mode = LifecycleImportMode.personaOnly;
  String? _actionNotice;
  bool _busy = false;

  // R3/E1: the v2 offline-restorable account package. Only scope metadata and
  // progress/result notices live here; package bytes are never kept for render.
  LifecycleExportPreflightV2? _packagePreflight;
  LifecycleExportPackage? _packageJob;
  ExportPackageProgress? _packageProgress;
  String? _packageNotice;
  JyBannerKind _packageNoticeKind = JyBannerKind.info;

  @override
  void initState() {
    super.initState();
    _load();
    _loadCleanupPreview();
  }

  @override
  void didUpdateWidget(BackupQuotaScreen oldWidget) {
    super.didUpdateWidget(oldWidget);
    // A lock/account change must not leave the previous account's exported
    // bundle in memory or writable from this already-pushed route.
    if (!widget.canWritePlaintext &&
        (_exported != null ||
            _packagePreflight != null ||
            _packageJob != null)) {
      _exported = null;
      _packagePreflight = null;
      _packageJob = null;
      _packageProgress = null;
      _packageNotice = null;
      _actionNotice = '账号已锁定或变化，已清除内存中的导出内容。';
    }
  }

  /// Read-only cleanup preview. Never executes anything; the host has no
  /// user-triggered cleanup execution route, so the button stays non-destructive
  /// and the section honestly notes that execution is not yet provided.
  Future<void> _loadCleanupPreview() async {
    final api = widget.api;
    if (api == null) return;
    setState(() => _cleanupLoading = true);
    try {
      final preview = await api.readCleanupPreview();
      if (!mounted) return;
      setState(() {
        _cleanupPreview = preview;
        _cleanupLoading = false;
        _cleanupUnknown = false;
      });
    } catch (_) {
      if (!mounted) return;
      setState(() {
        _cleanupPreview = null;
        _cleanupLoading = false;
        _cleanupUnknown = true;
      });
    }
  }

  static String _cleanupKindLabel(String kind) => switch (kind) {
    'video' => '视频',
    'voice' => '语音',
    _ => kind,
  };

  Widget _cleanupRows(Map<String, int> counts) {
    final lines = <Widget>[
      for (final kind in counts.keys)
        Text('${_cleanupKindLabel(kind)}：${counts[kind]}'),
    ];
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: lines,
    );
  }

  Future<void> _load() async {
    final api = widget.api;
    final quota = api != null ? api.readQuota : widget.loadQuota;
    final survey = api != null ? api.readDepartureSurvey : widget.loadSurvey;
    if (quota == null || survey == null) {
      if (mounted) {
        setState(() {
          _loading = false;
          _unknown = _QuotaReadFailure.unbound;
        });
      }
      return;
    }
    try {
      final q = await quota();
      final s = await survey();
      if (!mounted) return;
      setState(() {
        _quota = q;
        _survey = s;
        _loading = false;
        _unknown = null;
      });
    } catch (error) {
      // Keep invalid host data separate from an actual transport/server outage.
      if (!mounted) return;
      setState(() {
        _quota = null;
        _survey = null;
        _loading = false;
        _unknown = error is FormatException
            ? _QuotaReadFailure.malformed
            : _QuotaReadFailure.unavailable;
      });
    }
  }

  Future<void> _export() async {
    final api = widget.api;
    if (api == null || _busy) return;
    setState(() {
      _busy = true;
      _actionNotice = null;
    });
    try {
      final bundle = await api.exportBundle();
      if (!mounted) return;
      setState(() {
        _exported = bundle;
        final coverage = bundle.manifest['coverage'];
        final scopeNotice = _exportScopeNotice(coverage);
        _actionNotice =
            '已导出到内存：文件 ${bundle.fileCount} 个，计数 ${bundle.counts}，'
            '校验和${bundle.hasChecksums ? '存在' : '缺失'}。仅显示摘要，不显示文件内容或密钥。'
            '$scopeNotice';
      });
    } catch (_) {
      if (mounted) {
        setState(() => _actionNotice = '导出失败或结果未确认；不会自动重试。');
      }
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  Future<void> _saveToFile() async {
    final store = widget.backupFiles;
    final bundle = _exported;
    if (store == null || bundle == null || _busy || !widget.canWritePlaintext) {
      return;
    }
    setState(() {
      _busy = true;
      _actionNotice = null;
    });
    try {
      final saved = await store.save(bundle);
      if (!mounted) return;
      setState(() {
        _actionNotice = saved == null
            ? '已取消保存。'
            : '已保存导出文件：${saved.name}（${_bytes(saved.bytes)}）。'
                  '文件含聊天明文，不受应用锁保护，请妥善保管。';
      });
    } catch (_) {
      if (mounted) {
        setState(() => _actionNotice = '导出文件保存失败或结果未确认；不会自动重试。');
      }
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  // --- R3/E1: 完整账号包（可离线恢复） ---------------------------------------

  ExportPackageTransport? get _packageTransport =>
      widget.exportPackageTransport ?? widget.api;

  BackupPackageStore? get _packageStore {
    final injected = widget.backupPackages;
    if (injected != null) return injected;
    if (_packageTransport == null) return null;
    return NativeBackupPackageStore(NativePlatform());
  }

  ExportPackageFlow? _newPackageFlow() {
    final transport = _packageTransport;
    final store = _packageStore;
    if (transport == null || store == null) return null;
    return ExportPackageFlow(
      transport: transport,
      store: store,
      maxPackageBytes: widget.maxExportPackageBytes,
    );
  }

  Future<void> _preflightAccountPackage() async {
    final flow = _newPackageFlow();
    if (flow == null || _busy) return;
    setState(() {
      _busy = true;
      _packagePreflight = null;
      _packageJob = null;
      _packageNotice = null;
      _packageProgress = const ExportPackageProgress(
        phase: ExportPackagePhase.preflight,
      );
    });
    try {
      final preflight = await flow.fetchPreflight();
      if (!mounted) return;
      setState(() {
        _packagePreflight = preflight;
        _packageProgress = null;
      });
    } on ExportPackageException catch (error) {
      if (!mounted) return;
      setState(() {
        _packageProgress = null;
        _packageNotice = error.message;
        _packageNoticeKind = JyBannerKind.error;
      });
    } catch (_) {
      if (!mounted) return;
      setState(() {
        _packageProgress = null;
        _packageNotice = '预检失败或结果未确认；不会自动重试。';
        _packageNoticeKind = JyBannerKind.error;
      });
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  Future<void> _exportAccountPackage() async {
    final flow = _newPackageFlow();
    if (flow == null || _busy || !widget.canWritePlaintext) return;
    setState(() {
      _busy = true;
      // A newly created package replaces the host's previous job. Do not keep
      // showing an older scope or an older missing-model list as current.
      _packagePreflight = null;
      _packageJob = null;
      _packageNotice = null;
      _packageProgress = const ExportPackageProgress(
        phase: ExportPackagePhase.preflight,
      );
    });
    try {
      final result = await flow.run(
        onProgress: (progress) {
          if (!mounted) return;
          setState(() => _packageProgress = progress);
        },
      );
      if (!mounted) return;
      setState(() {
        _packagePreflight = result.preflight;
        _packageJob = result.package;
        _packageProgress = null;
        final saved = result.saved;
        if (saved == null) {
          _packageNotice = '已取消保存；已构建的账号包没有写入本机。';
          _packageNoticeKind = JyBannerKind.info;
        } else {
          _packageNotice =
              '已保存账号包：${saved.name}（${_bytes(saved.bytes)}，'
              '共 ${result.entryCount} 个文件）。'
              '导出范围按下方说明；仅显示摘要，不显示文件内容或密钥。'
              '保存的账号包含账号数据明文，不受应用锁保护，请妥善保管。';
          _packageNoticeKind = JyBannerKind.success;
        }
      });
    } on ExportPackageException catch (error) {
      if (!mounted) return;
      setState(() {
        _packageProgress = null;
        _packageNotice = error.message;
        _packageNoticeKind = JyBannerKind.error;
      });
    } catch (_) {
      if (!mounted) return;
      setState(() {
        _packageProgress = null;
        _packageNotice = '账号包导出失败或结果未确认；不会自动重试，也不会保存不完整的账号包。';
        _packageNoticeKind = JyBannerKind.error;
      });
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  static String _packageDomainLabel(String id) => switch (id) {
    'chatHistory' => '聊天',
    'persona' => '人格',
    'memories' => '记忆',
    'attachments' => '附件',
    'aiProviders' => 'AI 配置（不含密钥）',
    'uploadedModelAssets' => 'VRM 模型资产',
    'accountSettings' => '账号设置',
    'deviceLocalModels' => '设备本地模型',
    _ => id,
  };

  static String _packageDomainsText(Iterable<String> ids) {
    final labels = ids.map(_packageDomainLabel).toList();
    return labels.isEmpty ? '无' : labels.join('、');
  }

  static String _packageCountsText(
    LifecycleExportPreflightV2 preflight,
    LifecycleExportPackage? job,
  ) {
    final counts = job?.counts;
    int? read(String packageKey, String domainId, String domainKey) =>
        counts?[packageKey] ?? preflight.domain(domainId)?.counts[domainKey];
    String show(int? value) => value == null ? '—' : '$value';
    return [
      '会话 ${show(read('conversations', 'chatHistory', 'conversations'))}',
      '消息 ${show(read('messages', 'chatHistory', 'messages'))}',
      '记忆 ${show(read('memories', 'memories', 'count'))}',
      '附件 ${show(read('attachments', 'attachments', 'count'))}',
      '人格 ${show(read('persona', 'persona', 'count'))}',
      'provider ${show(read('providers', 'aiProviders', 'providers'))}',
      'binding ${show(read('bindings', 'aiProviders', 'bindings'))}',
      '模型 ${show(read('models', 'uploadedModelAssets', 'count'))}',
    ].join(' · ');
  }

  static String _packageMissingText(
    LifecycleExportPreflightV2 preflight,
    LifecycleExportPackage? job,
  ) {
    final domain = preflight.domain('uploadedModelAssets');
    final included =
        domain != null &&
        domain.exportSupported &&
        domain.state != 'excluded' &&
        domain.state != 'unsupported';
    if (job == null) {
      return included
          ? '缺失 VRM 模型资产：预检不判断模型字节缺件；创建导出包后按清单确认，'
                '缺失项恢复时回默认形象。'
          : '缺失 VRM 模型资产：模型资产域未导出，无法确认缺件。';
    }
    if (job.missingModels.isNotEmpty) {
      final names = job.missingModels
          .map((model) => model.label)
          .toSet()
          .join('、');
      return '缺失 VRM 模型资产：$names（恢复时回默认形象）。';
    }
    return included ? '缺失 VRM 模型资产：无。' : '缺失 VRM 模型资产：模型资产域未导出，无法确认缺件。';
  }

  /// Honest "not a complete account backup" notice for every excluded,
  /// unsupported or partially exported domain.
  static String? _packageScopeNotice(
    LifecycleExportPreflightV2 preflight,
    LifecycleExportPackage? job,
  ) {
    final parts = <String>[
      for (final id in preflight.excludedDomains)
        '${_packageDomainLabel(id)}（未导出）',
      for (final entry in preflight.unsupportedDomains)
        '${_packageDomainLabel(entry.id)}（不支持）',
      for (final id in job?.partialDomains ?? const <String>[])
        '${_packageDomainLabel(id)}（部分未导出）',
    ];
    if (parts.isEmpty && preflight.complete) return null;
    final detail = parts.isEmpty
        ? '宿主标记本次导出范围不完整'
        : '当前导出不包含：${parts.join('、')}';
    return '$detail。不是完整账号备份。';
  }

  Widget _packageScope() {
    final preflight = _packagePreflight!;
    final job = _packageJob;
    final notice = _packageScopeNotice(preflight, job);
    return JyGroup(
      key: const Key('package-scope'),
      header: '导出范围（v2）',
      footer: '只显示域名、计数与边界；不显示文件内容、密钥或本机路径。',
      children: [
        _fieldRow('包含域：${_packageDomainsText(preflight.includedDomains)}'),
        _fieldRow('空域：${_packageDomainsText(preflight.emptyDomains)}'),
        _fieldRow('未导出域：${_packageDomainsText(preflight.excludedDomains)}'),
        _fieldRow(
          '不支持域：${_packageDomainsText(preflight.unsupportedDomains.map((entry) => entry.id))}',
        ),
        _fieldRow(
          '计数：${_packageCountsText(preflight, job)}',
          key: const Key('package-counts'),
        ),
        _fieldRow(
          _packageMissingText(preflight, job),
          key: const Key('package-missing-models'),
        ),
        if (notice != null)
          _fieldRow(notice, key: const Key('package-scope-notice')),
      ],
    );
  }

  List<Widget> _accountPackageSection(ButtonStyle secondaryButtonStyle) {
    final transport = _packageTransport;
    final store = _packageStore;
    final canAct = widget.canWritePlaintext && !_busy;
    final text = Theme.of(context).textTheme;
    final palette = JyPalette.of(context);
    return <Widget>[
      const SizedBox(height: JySpace.lg),
      Text('完整账号包（可离线恢复）', style: text.titleMedium),
      const SizedBox(height: 4),
      Text(
        'v2 账号包按域分块下载并校验，最后在内存中打包为一个 .zip；'
        '只有全部文件校验通过才写入保存，遇到授权变化需重新导出。',
        style: text.bodySmall?.copyWith(color: palette.text3),
      ),
      const SizedBox(height: JySpace.sm),
      Wrap(
        spacing: 8,
        runSpacing: 8,
        children: [
          FilledButton(
            key: const Key('preflight-account-package'),
            style: secondaryButtonStyle,
            onPressed: canAct && transport != null
                ? _preflightAccountPackage
                : null,
            child: const Text('预检导出范围'),
          ),
          FilledButton(
            key: const Key('export-account-package'),
            onPressed: canAct && transport != null && store != null
                ? _exportAccountPackage
                : null,
            child: const Text('导出并保存账号包'),
          ),
        ],
      ),
      if (transport == null)
        const Text('连接宿主并解锁后可预检与导出完整账号包。')
      else if (!widget.canWritePlaintext)
        const Text('当前已锁定或账号状态已变化：账号包预检与导出已停用。')
      else if (store == null)
        const Text('本机文件保存不可用：仍可预检，导出并保存账号包不可用。'),
      if (_packageProgress != null)
        Padding(
          padding: const EdgeInsets.only(top: JySpace.sm),
          child: JyBanner(
            key: const Key('package-progress'),
            kind: JyBannerKind.info,
            message: _packageProgressText(_packageProgress!),
          ),
        ),
      if (_packageNotice != null)
        Padding(
          padding: const EdgeInsets.only(top: JySpace.sm),
          child: JyBanner(
            key: const Key('package-notice'),
            kind: _packageNoticeKind,
            message: _packageNotice!,
          ),
        ),
      if (_packagePreflight != null)
        Padding(
          padding: const EdgeInsets.only(top: JySpace.sm),
          child: _packageScope(),
        ),
    ];
  }

  static String _packageProgressText(ExportPackageProgress progress) =>
      switch (progress.phase) {
        ExportPackagePhase.preflight => '正在预检导出范围…',
        ExportPackagePhase.create => '正在创建导出包…',
        ExportPackagePhase.download =>
          '正在下载：文件 ${progress.fileIndex}/${progress.fileCount} · '
              '分块 ${progress.chunkIndex}/${progress.chunkCount}'
              '${progress.chunkCount == 0 ? '（空文件）' : ''}',
        ExportPackagePhase.archive => '正在打包为一个 .zip…',
        ExportPackagePhase.save => '正在保存账号包…',
      };

  Future<void> _import() async {
    final api = widget.api;
    final bundle = _exported;
    if (api == null || bundle == null || _busy) return;
    final selected = await showDialog<LifecycleImportMode>(
      context: context,
      builder: (dialogContext) {
        var mode = _mode;
        return StatefulBuilder(
          builder: (context, setLocal) => AlertDialog(
            title: const Text('确认导入'),
            content: SingleChildScrollView(
              child: Column(
                mainAxisSize: MainAxisSize.min,
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  const Text(
                    '导入会写入当前账号数据；与现有数据冲突时生成新 id、不覆盖。'
                    '当前宿主导入仍为内存参考实现，重启后不会保留。请选择范围并确认。',
                  ),
                  const SizedBox(height: 8),
                  Wrap(
                    spacing: 8,
                    children: [
                      ChoiceChip(
                        key: const Key('import-mode-personaOnly'),
                        label: const Text('仅人格'),
                        selected: mode == LifecycleImportMode.personaOnly,
                        onSelected: (_) => setLocal(
                          () => mode = LifecycleImportMode.personaOnly,
                        ),
                      ),
                      ChoiceChip(
                        key: const Key('import-mode-personaAndConversations'),
                        label: const Text('人格 + 聊天记录'),
                        selected:
                            mode == LifecycleImportMode.personaAndConversations,
                        onSelected: (_) => setLocal(
                          () => mode =
                              LifecycleImportMode.personaAndConversations,
                        ),
                      ),
                    ],
                  ),
                ],
              ),
            ),
            actions: [
              TextButton(
                onPressed: () => Navigator.of(dialogContext).pop(),
                child: const Text('取消'),
              ),
              FilledButton(
                key: const Key('import-confirm'),
                onPressed: () => Navigator.of(dialogContext).pop(mode),
                child: const Text('确认导入'),
              ),
            ],
          ),
        );
      },
    );
    if (selected == null || !mounted) return;
    setState(() {
      _mode = selected;
      _busy = true;
      _actionNotice = null;
    });
    try {
      final report = await api.importBundle(bundle, mode: selected);
      if (!mounted) return;
      setState(() {
        _actionNotice =
            '导入完成（${selected == LifecycleImportMode.personaOnly ? '仅人格' : '人格 + 聊天'}）：'
            '人格 ${report.importedPersona}，会话 ${report.importedConversations}，'
            '消息 ${report.importedMessages}，记忆 ${report.importedMemories}，'
            '附件 ${report.importedAttachments}，冲突 ${report.conflicts.length}，'
            '校验和${report.checksumVerified ? '通过' : '未通过'}。'
            '当前宿主导入仍为内存参考实现，重启后不会保留。';
      });
    } catch (_) {
      if (mounted) {
        setState(() => _actionNotice = '导入失败或结果未确认；不会自动重试。');
      }
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  static String _bytes(int value) {
    const kib = 1024, mib = 1024 * 1024, gib = 1024 * 1024 * 1024;
    if (value >= gib) {
      return '${(value / gib).toStringAsFixed(1)} GiB';
    }
    if (value >= mib) {
      return '${(value / mib).toStringAsFixed(1)} MiB';
    }
    if (value >= kib) {
      return '${(value / kib).toStringAsFixed(1)} KiB';
    }
    return '$value B';
  }

  static JyBannerKind _noticeKind(String notice) {
    if (notice.contains('失败') || notice.contains('未确认')) {
      return JyBannerKind.error;
    }
    if (notice.contains('已导出') ||
        notice.contains('已保存') ||
        notice.contains('导入完成') ||
        notice.contains('已清除')) {
      return JyBannerKind.success;
    }
    return JyBannerKind.info;
  }

  @override
  Widget build(BuildContext context) {
    final api = widget.api;
    final actionsAvailable = api != null;
    final palette = JyPalette.of(context);
    final text = Theme.of(context).textTheme;
    final secondaryButtonStyle = FilledButton.styleFrom(
      backgroundColor: palette.raised,
      foregroundColor: palette.text1,
      side: BorderSide(color: palette.outline),
    );
    return Scaffold(
      appBar: AppBar(title: const Text('配额与生命周期状态')),
      body: Center(
        child: ConstrainedBox(
          constraints: const BoxConstraints(maxWidth: 720),
          child: SingleChildScrollView(
            padding: const EdgeInsets.fromLTRB(
              JySpace.lg,
              JySpace.lg,
              JySpace.lg,
              JySpace.x5,
            ),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Text(
                  '只读配额/清点；导出为非破坏性，导入为显式写操作（需确认），清理仅只读预览、不执行删除。不代表可用、已授权或已清理。',
                  style: text.bodySmall?.copyWith(color: palette.text3),
                ),
                const SizedBox(height: JySpace.md),
                if (_loading)
                  const Padding(
                    padding: EdgeInsets.all(JySpace.xl),
                    child: Center(child: JyBusyIndicator(label: '正在读取用量')),
                  ),
                if (_unknown != null)
                  StatusPanel(
                    key: const Key('lifecycle-unknown'),
                    tone: StatusTone.error,
                    icon: Icons.help_outline_rounded,
                    title: switch (_unknown!) {
                      _QuotaReadFailure.unbound =>
                        '状态未知：未连接宿主，当前入口没有读取接口；不会自动重试。',
                      _QuotaReadFailure.malformed =>
                        '状态未知：宿主响应无法验证。不会自动重试或推测配置。',
                      _QuotaReadFailure.unavailable =>
                        '状态未知：宿主暂不可用。不会自动重试或推测配置。',
                    },
                  ),
                if (!_loading && _unknown == null && _quota != null)
                  JyGroup(
                    header: '配额与磁盘',
                    children: [
                      _fieldRow('已用：${_bytes(_quota!.usedBytes)}'),
                      _fieldRow('配额：${_bytes(_quota!.quotaBytes)}'),
                      if (_quota!.reservedBytes > 0)
                        _fieldRow('在途预占：${_bytes(_quota!.reservedBytes)}'),
                      _fieldRow(
                        '磁盘可用：${_bytes(_quota!.diskFreeBytes)} / '
                        '${_bytes(_quota!.diskTotalBytes)}',
                      ),
                      if (_quota!.alerts.isNotEmpty)
                        _fieldRow(
                          '最近阈值告警：${_quota!.alerts.first.threshold == 'full_100' ? '已达 100%' : '已达 80%'}'
                          '（已用 ${_bytes(_quota!.alerts.first.usedBytes)}，'
                          '预占 ${_bytes(_quota!.alerts.first.reservedBytes)}）',
                        ),
                    ],
                  ),
                if (!_loading &&
                    _unknown == null &&
                    _quota != null &&
                    _quota!.quotaWarning)
                  Padding(
                    padding: const EdgeInsets.only(top: JySpace.sm),
                    child: JyBanner(
                      key: const Key('quota-warning'),
                      kind: JyBannerKind.error,
                      message: '已达到 80% 聊天配额：满额后仅拦截大于 50 MiB 的新文件，≤50 MiB 文件与语音仍可发送；请清理或导出。',
                    ),
                  ),
                if (!_loading &&
                    _unknown == null &&
                    _quota != null &&
                    _quota!.diskWarning)
                  Padding(
                    padding: const EdgeInsets.only(top: JySpace.sm),
                    child: JyBanner(
                      key: const Key('disk-warning'),
                      kind: JyBannerKind.error,
                      message: '磁盘剩余低于 10%：已暂停全部新上传，优先保护数据库。',
                    ),
                  ),
                if (!_loading && _unknown == null && _survey != null)
                  JyGroup(
                    header: '生命周期对象清点',
                    footer: '此处为离开/清理前的对象清点，不等于已清理。',
                    children: [
                      for (final entry in _survey!.objectCounts.entries)
                        _fieldRow('${entry.key}：${entry.value}'),
                      _fieldRow('待匿名化动态：${_survey!.momentsToAnonymize}'),
                      _fieldRow('对象合计：${_survey!.totalObjects}'),
                    ],
                  ),
                const SizedBox(height: JySpace.lg),
                Text(
                  '操作（显式点击，不会自动执行）',
                  style: Theme.of(context).textTheme.titleMedium,
                ),
                const SizedBox(height: JySpace.sm),
                Wrap(
                  spacing: 8,
                  runSpacing: 8,
                  children: [
                    FilledButton(
                      key: const Key('export-lifecycle'),
                      onPressed:
                          actionsAvailable && widget.canWritePlaintext && !_busy
                          ? _export
                          : null,
                      child: const Text('导出'),
                    ),
                    FilledButton(
                      key: const Key('save-lifecycle'),
                      style: secondaryButtonStyle,
                      onPressed:
                          actionsAvailable &&
                              widget.canWritePlaintext &&
                              widget.backupFiles != null &&
                              !_busy &&
                              _exported != null
                          ? _saveToFile
                          : null,
                      child: const Text('保存到文件'),
                    ),
                    FilledButton(
                      key: const Key('import-lifecycle'),
                      style: secondaryButtonStyle,
                      onPressed:
                          actionsAvailable &&
                              widget.canWritePlaintext &&
                              !_busy &&
                              _exported != null
                          ? _import
                          : null,
                      child: const Text('导入'),
                    ),
                  ],
                ),
                const SizedBox(height: 4),
                if (!actionsAvailable) const Text('请先登录并解锁后使用导出/导入。'),
                if (actionsAvailable && _exported == null)
                  const Text('导入需先成功导出到内存。'),
                if (actionsAvailable && widget.backupFiles == null)
                  const Text('未接线本机文件保存：导出仍可查看，保存到文件不可用。'),
                if (actionsAvailable)
                  const Text('保存的文件为聊天明文，不受应用锁保护；宿主导入当前仍为内存参考实现，重启后不会保留。'),
                if (actionsAvailable && !widget.canWritePlaintext)
                  JyBanner(
                    key: const Key('lifecycle-write-locked'),
                    kind: JyBannerKind.info,
                    message: '当前已锁定或账号状态已变化：保存和导入已停用。',
                  ),
                ..._accountPackageSection(secondaryButtonStyle),
                if (widget.importPackageTransport != null || api != null)
                  ImportRecoverySection(
                    transport: widget.importPackageTransport ?? api!,
                    picker:
                        widget.localPackagePicker ??
                        NativeLocalPackagePicker(NativePlatform()),
                    canWritePlaintext: widget.canWritePlaintext,
                    listTargets:
                        widget.listImportTargets ??
                        (api != null
                            ? () async {
                                final accounts = await OwnAiApi(api.connection)
                                    .list();
                                return [
                                  for (final account in accounts)
                                    if (!account.disabled)
                                      ImportTargetProfile(
                                        id: account.accountId,
                                        displayName: account.displayName,
                                      ),
                                ];
                              }
                            : null),
                  ),
                if (actionsAvailable) ...[
                  Text(
                    '清理预览（只读，不执行）',
                    style: Theme.of(context).textTheme.titleMedium,
                  ),
                  const SizedBox(height: 8),
                  if (_cleanupLoading)
                    const Padding(
                      padding: EdgeInsets.symmetric(vertical: JySpace.sm),
                      child: Center(child: JyBusyIndicator(label: '正在读取清理预览')),
                    )
                  else if (_cleanupUnknown)
                    JyBanner(
                      key: const Key('cleanup-preview-unknown'),
                      kind: JyBannerKind.error,
                      message: '清理预览读取失败或结果未知；不会自动重试。',
                    )
                  else if (_cleanupPreview != null) ...[
                    Text('运行日：${_cleanupPreview!.dayKey}'),
                    const Text('将提醒（即将到期）：'),
                    _cleanupRows(_cleanupPreview!.remindSoon),
                    const Text('将过期删除（blob 将被清理，保留消息占位）：'),
                    _cleanupRows(_cleanupPreview!.expiring),
                    const Text('当前持有的可过期媒体：'),
                    _cleanupRows(_cleanupPreview!.totalHeld),
                    if (_cleanupPreview!.items.isNotEmpty) ...[
                      const SizedBox(height: 8),
                      const Text('即将到期 / 已到期条目（到期前可在本页「导出」；到期后读取停止，原消息保留占位）：'),
                      for (final item in _cleanupPreview!.items)
                        Text(
                          '${_cleanupKindLabel(item.kind)} · ${_bytes(item.sizeBytes)} · '
                          '${item.state == 'expired' ? '已到期' : '剩余 ${item.daysLeft} 天'}',
                          key: Key('expiring-${item.attachmentId}'),
                        ),
                    ],
                  ],
                  OutlinedButton(
                    key: const Key('cleanup-preview-refresh'),
                    onPressed: _cleanupLoading ? null : _loadCleanupPreview,
                    child: const Text('刷新清理预览'),
                  ),
                  JyBanner(
                    key: const Key('cleanup-execution-gap'),
                    kind: JyBannerKind.info,
                    message: '执行尚未提供：宿主仅有每日系统清理任务，本页只做只读预览，不会删除任何数据。',
                  ),
                ] else
                  JyBanner(
                    key: const Key('cleanup-execution-gap'),
                    kind: JyBannerKind.info,
                    message: '清理：宿主未提供清理 HTTP 接口（缺口），本页不执行清理。',
                  ),
                if (_actionNotice != null)
                  Padding(
                    padding: const EdgeInsets.only(top: JySpace.sm),
                    child: JyBanner(
                      key: const Key('lifecycle-action-notice'),
                      kind: _noticeKind(_actionNotice!),
                      message: _actionNotice!,
                    ),
                  ),
              ],
            ),
          ),
        ),
      ),
    );
  }

  /// One key/value line inside a [JyGroup] section, with tabular figures.
  Widget _fieldRow(String label, {Key? key}) => Padding(
    padding: const EdgeInsets.symmetric(
      horizontal: JySpace.lg,
      vertical: JySpace.sm,
    ),
    child: Text(
      label,
      key: key,
      style: Theme.of(context).textTheme.bodyMedium
          ?.copyWith(fontFeatures: JyTypography.tabularFigures),
    ),
  );
}
