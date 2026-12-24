import 'package:material_ui/material_ui.dart';

import '../../net/lifecycle_api.dart';
import '../../ui/ui.dart';
import 'import_package_flow.dart';
import 'local_package_picker.dart';

/// R3/E1 PR2: minimal usable recovery from a LOCAL v2 account package zip.
///
/// The entry is independent of the in-memory export bundle: pick → parse +
/// verify (manifest / SHA256SUMS) → register batch → upload chunks with
/// progress → preflight → explicit per-AI mapping (existing target or
/// `create:true`, fail-closed) → freeze → commit → per-domain results,
/// conflicts, memory source-missing / watermark counts and declared missing.
/// Failures keep the batchId and retry the same batch; a published batch
/// shows its receipt again instead of starting over or recreating AI.
///
/// The section renders only fixed labels and validated summary metadata —
/// never file content, native paths, secrets or upstream error text.
class ImportRecoverySection extends StatefulWidget {
  const ImportRecoverySection({
    super.key,
    required this.transport,
    required this.picker,
    required this.canWritePlaintext,
    this.listTargets,
  });

  final ImportPackageTransport transport;
  final LocalPackagePicker picker;
  final bool canWritePlaintext;

  /// Reads the current account's own AI profiles as mapping targets. When it
  /// fails, only `create:true` remains available and the reason is shown.
  final Future<List<ImportTargetProfile>> Function()? listTargets;

  @override
  State<ImportRecoverySection> createState() => _ImportRecoverySectionState();
}

enum _RecoveryStep { idle, working, readyForMapping, frozen, published }

enum _RecoveryNoticeKind { info, success, error }

class _ImportRecoverySectionState extends State<ImportRecoverySection> {
  late final ImportPackageFlow _flow = ImportPackageFlow(
    transport: widget.transport,
  );

  _RecoveryStep _step = _RecoveryStep.idle;
  String? _packageName;
  int? _packageBytes;

  /// The locally verified package, kept so an explicitly confirmed copy can
  /// re-upload into its new batch without re-picking.
  LoadedAccountPackage? _package;
  ImportBatch? _batch;
  ImportPreflightResponse? _preflight;
  List<ImportTargetProfile> _targets = const [];
  bool _targetsUnavailable = false;
  final Map<String, ImportMappingChoice> _choices = {};
  ImportMappingResponse? _frozen;
  ImportCommitResponse? _result;
  ImportPackageProgress? _progress;
  String? _notice;
  _RecoveryNoticeKind _noticeKind = _RecoveryNoticeKind.info;

  /// Host Q5: the last step asked for an explicit new-copy confirmation.
  bool _copyRequired = false;
  int? _copySuggestedVersion;

  bool get _busy => _step == _RecoveryStep.working;

  /// The last step ended in an error notice: offer same-batch retry/restart.
  bool get _failed => _noticeKind == _RecoveryNoticeKind.error;

  void _setNotice(String message, _RecoveryNoticeKind kind) {
    _notice = message;
    _noticeKind = kind;
  }

  void _reset({
    required String notice,
    _RecoveryNoticeKind kind = _RecoveryNoticeKind.info,
  }) {
    _step = _RecoveryStep.idle;
    _packageName = null;
    _packageBytes = null;
    _package = null;
    _batch = null;
    _preflight = null;
    _targets = const [];
    _targetsUnavailable = false;
    _choices.clear();
    _frozen = null;
    _result = null;
    _progress = null;
    _copyRequired = false;
    _copySuggestedVersion = null;
    _setNotice(notice, kind);
  }

  // --- step runner -----------------------------------------------------------

  /// Registers → uploads → preflight, preserving the current batchId on
  /// resume. Never re-registers while a batch already exists for this pick.
  Future<void> _runThroughPreflight(LoadedAccountPackage package) async {
    final batch = _batch ?? await _flow.register(package);
    if (!mounted) return;
    _batch = batch;
    await _flow.uploadAll(
      package,
      batch,
      onProgress: (progress) {
        if (!mounted) return;
        setState(() => _progress = progress);
      },
    );
    if (!mounted) return;
    setState(
      () =>
          _progress = const ImportPackageProgress(phase: ImportPhase.preflight),
    );
    final preflight = await _flow.preflight(batch.batchId);
    if (!mounted) return;
    _preflight = preflight;
    // Choices keyed by sources that no longer exist are dropped; a resumed
    // batch keeps the user's mapping choices for the remaining sources.
    _choices.removeWhere(
      (source, _) => preflight.sourceAiProfiles.every(
        (profile) => profile.sourceAiProfileId != source,
      ),
    );
  }

  Future<void> _loadTargets() async {
    final loader = widget.listTargets;
    if (loader == null) {
      _targets = const [];
      _targetsUnavailable = true;
      return;
    }
    try {
      final targets = await loader();
      if (!mounted) return;
      _targets = targets;
      _targetsUnavailable = false;
    } on Object {
      if (!mounted) return;
      _targets = const [];
      _targetsUnavailable = true;
    }
  }

  Future<void> _startRecovery() async {
    if (_busy || !widget.canWritePlaintext) return;
    setState(() {
      _reset(notice: '', kind: _RecoveryNoticeKind.info);
      _step = _RecoveryStep.working;
      _progress = const ImportPackageProgress(phase: ImportPhase.load);
    });
    try {
      final picked = await widget.picker.pick();
      if (!mounted) return;
      if (picked == null) {
        setState(() {
          _reset(notice: '已取消选择本地账号包。', kind: _RecoveryNoticeKind.info);
        });
        return;
      }
      final package = _flow.loadPackage(picked.bytes);
      if (!mounted) return;
      setState(() {
        _packageName = picked.name;
        _packageBytes = picked.bytes.length;
        _package = package;
      });
      await _runThroughPreflight(package);
      await _loadTargets();
      if (!mounted) return;
      final blockers = _preflight!.blockers;
      setState(() {
        _progress = null;
        _copyRequired = false;
        if (!_preflight!.ready || blockers.isNotEmpty) {
          final codes = blockers.isEmpty
              ? ''
              : '（${blockers.map((blocker) => '${blocker.domain}/${blocker.code}').join('、')}）';
          _setNotice(
            '宿主预检未通过，已停止导入$codes。'
            '声明缺失的模型/字节见下方列表，不算阻断项。',
            _RecoveryNoticeKind.error,
          );
        } else {
          _setNotice(
            '本地账号包已解析并上传完成，预检通过。请为每个来源 AI 显式选择映射目标。',
            _RecoveryNoticeKind.success,
          );
          _step = _RecoveryStep.readyForMapping;
        }
      });
    } on ImportPackageException catch (error) {
      if (!mounted) return;
      setState(() {
        _progress = null;
        _setNotice(error.message, _RecoveryNoticeKind.error);
        _copyRequired = error.kind == ImportPackageFailure.copyRequired;
        _copySuggestedVersion = error.suggestedMappingVersion;
        // A registered batch keeps its id for resume; only a failure before
        // registration returns to the clean idle state.
        _step = _batch == null
            ? _RecoveryStep.idle
            : _RecoveryStep.readyForMapping;
      });
    } on Object {
      if (!mounted) return;
      setState(() {
        _progress = null;
        _setNotice(
          '恢复失败或结果未确认；不会自动重试。可重试同一批次，不重复创建 AI。',
          _RecoveryNoticeKind.error,
        );
        _step = _batch == null
            ? _RecoveryStep.idle
            : _RecoveryStep.readyForMapping;
      });
    }
  }

  /// Resume: re-run upload/preflight for the same batch (e.g. after a failed
  /// chunk upload or a stale preflight), then return to the mapping step.
  Future<void> _retryPreflight() async {
    if (_busy || _batch == null) return;
    setState(() {
      _step = _RecoveryStep.working;
      _progress = const ImportPackageProgress(phase: ImportPhase.load);
    });
    try {
      final picked = await widget.picker.pick();
      if (!mounted) return;
      if (picked == null) {
        setState(() {
          _setNotice('已取消选择本地账号包；批次保留，可再次重试。', _RecoveryNoticeKind.info);
          _step = _preflight == null
              ? _RecoveryStep.idle
              : _RecoveryStep.readyForMapping;
        });
        return;
      }
      final package = _flow.loadPackage(picked.bytes);
      if (!mounted) return;
      if (package.totalBytes != _batch!.totalBytes) {
        throw const ImportPackageException(
          ImportPackageFailure.format,
          '所选本地账号包与当前批次不一致；已停止，请选择原账号包或放弃本批次。',
        );
      }
      setState(() {
        _packageName = picked.name;
        _packageBytes = picked.bytes.length;
        _package = package;
      });
      await _runThroughPreflight(package);
      await _loadTargets();
      if (!mounted) return;
      setState(() {
        _progress = null;
        _copyRequired = false;
        _setNotice('批次已续跑并重新预检通过。', _RecoveryNoticeKind.success);
        _step = _RecoveryStep.readyForMapping;
      });
    } on ImportPackageException catch (error) {
      if (!mounted) return;
      setState(() {
        _progress = null;
        _setNotice(error.message, _RecoveryNoticeKind.error);
        _copyRequired = error.kind == ImportPackageFailure.copyRequired;
        _copySuggestedVersion = error.suggestedMappingVersion;
        _step = _RecoveryStep.readyForMapping;
      });
    } on Object {
      if (!mounted) return;
      setState(() {
        _progress = null;
        _setNotice('续跑失败或结果未确认；批次保留，可稍后重试同一批次。', _RecoveryNoticeKind.error);
        _step = _RecoveryStep.readyForMapping;
      });
    }
  }

  Future<void> _freeze() async {
    final preflight = _preflight;
    if (_busy || preflight == null) return;
    final problem = _flow.mappingProblem(preflight, _choices);
    if (problem != null) {
      setState(() {
        _setNotice('$problem（未冻结映射，未创建 AI。）', _RecoveryNoticeKind.error);
      });
      return;
    }
    setState(() {
      _step = _RecoveryStep.working;
      _progress = const ImportPackageProgress(phase: ImportPhase.mapping);
      _notice = null;
    });
    try {
      final frozen = await _flow.freezeMapping(_batch!.batchId, _choices);
      if (!mounted) return;
      setState(() {
        _frozen = frozen;
        _progress = null;
        _setNotice(
          '映射已冻结（mappingVersion ${frozen.mappingVersion}）'
          '${frozen.createdProfiles.isEmpty ? '' : '；新建 ${frozen.createdProfiles.length} 个 AI（失败续跑将复用）'}。'
          '确认后开始发布。',
          _RecoveryNoticeKind.success,
        );
        _step = _RecoveryStep.frozen;
      });
    } on ImportPackageException catch (error) {
      if (!mounted) return;
      setState(() {
        _progress = null;
        _setNotice(error.message, _RecoveryNoticeKind.error);
        _copyRequired = error.kind == ImportPackageFailure.copyRequired;
        _copySuggestedVersion = error.suggestedMappingVersion;
        _step = _RecoveryStep.readyForMapping;
      });
    } on Object {
      if (!mounted) return;
      setState(() {
        _progress = null;
        _setNotice('冻结映射失败或结果未确认；批次保留，可重试同一批次。', _RecoveryNoticeKind.error);
        _step = _RecoveryStep.readyForMapping;
      });
    }
  }

  /// Host Q5: the user explicitly confirmed creating a new copy with the new
  /// mapping. Re-registers at the next mapping version with
  /// `confirmCreateCopy:true` and continues the same upload → preflight →
  /// mapping → commit flow on the new batch.
  Future<void> _createCopy() async {
    if (_busy || _batch == null) return;
    setState(() {
      _step = _RecoveryStep.working;
      _progress = const ImportPackageProgress(phase: ImportPhase.register);
      _notice = null;
    });
    try {
      var package = _package;
      if (package == null) {
        final picked = await widget.picker.pick();
        if (!mounted) return;
        if (picked == null) {
          setState(() {
            _step = _RecoveryStep.readyForMapping;
            _setNotice('已取消选择本地账号包；未创建新副本。', _RecoveryNoticeKind.info);
          });
          return;
        }
        package = _flow.loadPackage(picked.bytes);
        if (!mounted) return;
        setState(() {
          _packageName = picked.name;
          _packageBytes = picked.bytes.length;
          _package = package;
        });
      }
      // Highest version this client knows: the preflight version and the
      // batch's persisted status; the host's suggested version wins when set.
      var knownMax = _preflight?.mappingVersion ?? 0;
      try {
        final status = await _flow.status(_batch!.batchId);
        if (status.mappingVersion > knownMax) knownMax = status.mappingVersion;
      } on Object {
        // Status is advisory; the preflight version still bounds the copy.
      }
      final version = nextCopyMappingVersion(
        hostSuggested: _copySuggestedVersion,
        knownMax: knownMax,
      );
      final batch = await _flow.register(
        package,
        mappingVersion: version,
        confirmCreateCopy: true,
      );
      if (!mounted) return;
      setState(() {
        _batch = batch;
        _preflight = null;
        _frozen = null;
        _result = null;
        _copyRequired = false;
        _copySuggestedVersion = null;
      });
      await _runThroughPreflight(package);
      await _loadTargets();
      if (!mounted) return;
      setState(() {
        _progress = null;
        _setNotice(
          '已显式确认并创建新副本（批次 ${batch.batchId}，mappingVersion $version'
          '${batch.newCopy ? '，newCopy' : ''}）。'
          '请核对映射后再次冻结；旧批次与已冻结映射保持不变。',
          _RecoveryNoticeKind.success,
        );
        _step = _RecoveryStep.readyForMapping;
      });
    } on ImportPackageException catch (error) {
      if (!mounted) return;
      setState(() {
        _progress = null;
        _setNotice(error.message, _RecoveryNoticeKind.error);
        _copyRequired = error.kind == ImportPackageFailure.copyRequired;
        _copySuggestedVersion = error.suggestedMappingVersion;
        _step = _batch == null
            ? _RecoveryStep.idle
            : _RecoveryStep.readyForMapping;
      });
    } on Object {
      if (!mounted) return;
      setState(() {
        _progress = null;
        _setNotice('创建新副本失败或结果未确认；未改变已有批次，可稍后重试。', _RecoveryNoticeKind.error);
        _step = _batch == null
            ? _RecoveryStep.idle
            : _RecoveryStep.readyForMapping;
      });
    }
  }

  Future<void> _commit() async {
    if (_busy || _batch == null) return;
    setState(() {
      _step = _RecoveryStep.working;
      _progress = const ImportPackageProgress(phase: ImportPhase.commit);
      _notice = null;
    });
    try {
      final result = await _flow.commit(_batch!.batchId);
      if (!mounted) return;
      setState(() {
        _result = result;
        _progress = null;
        _setNotice(
          '导入已发布（批次 ${result.batchId}，回执已由宿主保存）。'
          '同批次再次确认会返回同一回执，不会重复导入。',
          _RecoveryNoticeKind.success,
        );
        _step = _RecoveryStep.published;
      });
    } on ImportPackageException catch (error) {
      if (!mounted) return;
      setState(() {
        _progress = null;
        _setNotice(error.message, _RecoveryNoticeKind.error);
        _step = _RecoveryStep.frozen;
      });
    } on Object {
      if (!mounted) return;
      setState(() {
        _progress = null;
        _setNotice(
          '发布失败或结果未确认；批次保留，可重试同一批次，不重复创建 AI。',
          _RecoveryNoticeKind.error,
        );
        _step = _RecoveryStep.frozen;
      });
    }
  }

  // --- rendering -------------------------------------------------------------

  static String _bytes(int value) {
    const kib = 1024, mib = 1024 * 1024, gib = 1024 * 1024 * 1024;
    if (value >= gib) return '${(value / gib).toStringAsFixed(1)} GiB';
    if (value >= mib) return '${(value / mib).toStringAsFixed(1)} MiB';
    if (value >= kib) return '${(value / kib).toStringAsFixed(1)} KiB';
    return '$value B';
  }

  static String _countsText(Map<String, int> counts) {
    const order = [
      'conversations',
      'messages',
      'memories',
      'attachments',
      'persona',
      'providers',
      'bindings',
      'models',
    ];
    const labels = {
      'conversations': '会话',
      'messages': '消息',
      'memories': '记忆',
      'attachments': '附件',
      'persona': '人格',
      'providers': 'provider',
      'bindings': 'binding',
      'models': '模型',
    };
    return [for (final key in order) '${labels[key]} ${counts[key] ?? 0}']
        .join(' · ');
  }

  static String _progressText(
    ImportPackageProgress progress,
  ) => switch (progress.phase) {
    ImportPhase.load => '正在解析本地账号包…',
    ImportPhase.register => '正在登记导入批次…',
    ImportPhase.upload =>
      '正在上传：文件 ${progress.fileIndex}/${progress.fileCount} · '
          '分块 ${progress.chunkIndex}/${progress.chunkCount} · '
          '${_bytes(progress.uploadedBytes)} / ${_bytes(progress.totalBytes)}',
    ImportPhase.preflight => '正在预检批次…',
    ImportPhase.mapping => '正在冻结映射…',
    ImportPhase.commit => '正在发布导入…',
  };

  ButtonStyle _secondaryStyle() {
    final palette = JyPalette.of(context);
    return FilledButton.styleFrom(
      backgroundColor: palette.raised,
      foregroundColor: palette.text1,
      side: BorderSide(color: palette.outline),
    );
  }

  Widget _mappingRow(ImportSourceAiProfile profile) {
    final palette = JyPalette.of(context);
    final text = Theme.of(context).textTheme;
    final source = profile.sourceAiProfileId;
    final choice = _choices[source];
    return Padding(
      key: Key('import-mapping-row-$source'),
      padding: const EdgeInsets.symmetric(vertical: JySpace.xs),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Text(
            '来源：${profile.label}（${profile.sourceAiAccountId}）',
            style: text.bodyMedium,
          ),
          const SizedBox(height: 4),
          Wrap(
            spacing: 8,
            runSpacing: 8,
            children: [
              for (final target in _targets)
                ChoiceChip(
                  key: Key('import-mapping-target-$source-${target.id}'),
                  label: Text(target.displayName),
                  selected:
                      choice != null &&
                      !choice.create &&
                      choice.targetAiProfileId == target.id,
                  onSelected: (selected) {
                    if (!selected) return;
                    setState(
                      () => _choices[source] = ImportMappingChoice.existing(
                        target.id,
                      ),
                    );
                  },
                ),
              ChoiceChip(
                key: Key('import-mapping-create-$source'),
                label: const Text('新建 AI'),
                selected: choice?.create == true,
                onSelected: (selected) {
                  if (!selected) return;
                  setState(
                    () => _choices[source] = const ImportMappingChoice.create(),
                  );
                },
              ),
            ],
          ),
          if (_targetsUnavailable && choice == null)
            Text(
              '当前无法读取本账号 AI 列表；只能选择新建。',
              style: text.bodySmall?.copyWith(color: palette.text3),
            ),
        ],
      ),
    );
  }

  List<Widget> _body() {
    final text = Theme.of(context).textTheme;
    final palette = JyPalette.of(context);
    final secondary = _secondaryStyle();
    final canAct = widget.canWritePlaintext && !_busy;
    return [
      Text(
        '从本地账号包恢复（v2）：选择一个 .zip 账号包，客户端先在本地核对 manifest 与 '
        'SHA-256，再按 256 KiB 分块上传到当前宿主，逐 AI 显式映射后发布。'
        '不需要连接源宿主；失败可续跑同一批次，已发布批次重试只返回原回执。',
        style: text.bodySmall?.copyWith(color: palette.text3),
      ),
      const SizedBox(height: JySpace.sm),
      Wrap(
        spacing: 8,
        runSpacing: 8,
        children: [
          FilledButton(
            key: const Key('import-local-package'),
            onPressed: canAct ? _startRecovery : null,
            child: const Text('从本地账号包恢复'),
          ),
          if (_failed &&
              _batch != null &&
              !_busy &&
              _frozen == null &&
              !_copyRequired)
            FilledButton(
              key: const Key('import-retry'),
              style: secondary,
              onPressed: _retryPreflight,
              child: const Text('重试同一批次（续跑）'),
            ),
          if (_copyRequired && _batch != null && !_busy)
            FilledButton(
              key: const Key('import-create-copy'),
              onPressed: canAct ? _createCopy : null,
              child: const Text('创建新副本并使用新映射'),
            ),
          if ((_failed || _step == _RecoveryStep.published) && !_busy)
            FilledButton(
              key: const Key('import-restart'),
              style: secondary,
              onPressed: () {
                setState(() {
                  _reset(
                    notice:
                        '已放弃本批次界面状态；宿主批次与已冻结映射不受影响。'
                        '重新选择账号包会登记新批次。',
                    kind: _RecoveryNoticeKind.info,
                  );
                });
              },
              child: const Text('放弃本批次并重新开始'),
            ),
        ],
      ),
      if (!widget.canWritePlaintext) const Text('当前已锁定或账号状态已变化：本地账号包恢复已停用。'),
      if (_progress != null)
        Padding(
          padding: const EdgeInsets.only(top: JySpace.sm),
          child: JyBanner(
            key: const Key('import-progress'),
            kind: JyBannerKind.info,
            message: _progressText(_progress!),
          ),
        ),
      if (_notice != null && _notice!.isNotEmpty)
        Padding(
          padding: const EdgeInsets.only(top: JySpace.sm),
          child: JyBanner(
            key: const Key('import-notice'),
            kind: switch (_noticeKind) {
              _RecoveryNoticeKind.info => JyBannerKind.info,
              _RecoveryNoticeKind.success => JyBannerKind.success,
              _RecoveryNoticeKind.error => JyBannerKind.error,
            },
            message: _notice!,
          ),
        ),
      if (_preflight != null) ...[
        Padding(
          padding: const EdgeInsets.only(top: JySpace.sm),
          child: JyGroup(
            key: const Key('import-preflight'),
            header: '预检结果（批次 ${_preflight!.batchId}）',
            footer: '只显示域名、计数与状态；不显示文件内容、密钥或本机路径。',
            children: [
              _row(
                '计数：${_countsText(_preflight!.counts.values)}',
                key: const Key('import-preflight-counts'),
              ),
              _row(
                '声明的缺失（manifest 声明，不算阻断）：'
                '${_preflight!.declaredMissing.isEmpty ? '无' : _preflight!.declaredMissing.map((item) => item.label).join('、')}（恢复时回默认形象）',
                key: const Key('import-declared-missing'),
              ),
              if (_preflight!.blockers.isNotEmpty)
                _row(
                  '阻断项：${_preflight!.blockers.map((blocker) => '${blocker.domain}/${blocker.code}').join('、')}',
                  key: const Key('import-blockers'),
                ),
              if (_preflight!.problems.isNotEmpty)
                _row(
                  '问题：${_preflight!.problems.map((problem) => problem.code).join('、')}',
                ),
            ],
          ),
        ),
        JyGroup(
          key: const Key('import-mapping'),
          header: 'AI 映射（逐个显式选择）',
          footer:
              '每个来源 AI 二选一：绑定到现有自有 AI，或新建。'
              '新建的 AI 首次分配后由批次持久绑定；失败续跑/重试复用，不重复创建。'
              '漏映射或重复占用同一目标会被拒绝。',
          children: [
            if (_preflight!.sourceAiProfiles.isEmpty)
              const Text('本包不含需要映射的 AI 配置。'),
            for (final profile in _preflight!.sourceAiProfiles)
              _mappingRow(profile),
            if (_preflight!.sourceAiProfiles.isNotEmpty)
              Padding(
                padding: const EdgeInsets.only(top: JySpace.sm),
                child: Wrap(
                  spacing: 8,
                  runSpacing: 8,
                  children: [
                    FilledButton(
                      key: const Key('import-freeze-mapping'),
                      onPressed:
                          canAct &&
                              _step == _RecoveryStep.readyForMapping &&
                              _flow.mappingProblem(_preflight!, _choices) ==
                                  null
                          ? _freeze
                          : null,
                      child: const Text('冻结映射'),
                    ),
                    if (_step == _RecoveryStep.frozen)
                      FilledButton(
                        key: const Key('import-commit'),
                        onPressed: canAct ? _commit : null,
                        child: const Text('确认并发布导入'),
                      ),
                  ],
                ),
              ),
          ],
        ),
      ],
      if (_result != null)
        Padding(
          padding: const EdgeInsets.only(top: JySpace.sm),
          child: JyGroup(
            key: const Key('import-result'),
            header: '导入结果（已发布）',
            footer: '回执由宿主保存；此处只显示分域数量与统计，不显示回执内容。',
            children: [
              _row(
                '分域：${_result!.domains.isEmpty ? '宿主未返回分域结果' : _result!.domains.map((domain) {
                        final count = domain.count;
                        return '${domain.domain}'
                            '${count == null ? '' : ' $count'}';
                      }).join('、')}',
                key: const Key('import-result-domains'),
              ),
              _row('计数：${_countsText(_result!.imported.values)}'),
              _row(
                '冲突：${_result!.conflicts.length}'
                '${_result!.conflicts.isEmpty ? '' : '（${_result!.conflicts.map((conflict) => conflict.kind).toSet().join('、')}）'}',
                key: const Key('import-result-conflicts'),
              ),
              _row(
                '记忆来源缺失：${_result!.memorySourceMissing} · '
                '删除水位命中：${_result!.memoryWatermarkHits}',
                key: const Key('import-result-memory'),
              ),
              _row(
                '新建 AI：${_result!.createdProfiles.isEmpty ? '无' : _result!.createdProfiles.length} 个',
              ),
              _row(_result!.receiptSaved ? '回执已由宿主保存。' : '宿主未返回回执。'),
              if (_step == _RecoveryStep.published)
                Padding(
                  padding: const EdgeInsets.only(top: JySpace.sm),
                  child: OutlinedButton(
                    key: const Key('import-receipt'),
                    onPressed: canAct ? _commit : null,
                    child: const Text('再次确认回执（同批次返回原回执）'),
                  ),
                ),
            ],
          ),
        ),
    ];
  }

  Widget _row(String label, {Key? key}) => Padding(
    padding: const EdgeInsets.symmetric(vertical: JySpace.xs),
    child: Text(label, key: key, style: Theme.of(context).textTheme.bodyMedium),
  );

  @override
  Widget build(BuildContext context) {
    final text = Theme.of(context).textTheme;
    final palette = JyPalette.of(context);
    return Column(
      key: const Key('import-recovery'),
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        const SizedBox(height: JySpace.lg),
        Text('从本地账号包恢复（v2）', style: text.titleMedium),
        ..._body(),
        if (_packageName != null)
          Padding(
            padding: const EdgeInsets.only(top: JySpace.xs),
            child: Text(
              '已选择的账号包：$_packageName（${_bytes(_packageBytes ?? 0)}）',
              style: text.bodySmall?.copyWith(color: palette.text3),
            ),
          ),
      ],
    );
  }
}
