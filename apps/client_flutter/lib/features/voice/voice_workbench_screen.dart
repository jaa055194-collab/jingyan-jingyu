/// Android 音色工作台（FR-31，阶段七 §3.4）。
///
/// 依赖注入：只通过 [VoiceWorkbenchApiContract] 与宿主交互，测试注入 fake；
/// 试听/预览只生成字节并展示摘要，**自动播放是禁止的**：播放必须点按钮并经
/// 调用方注入的 [previewPlayback]，页面本身不创建任何播放器、不落盘。
///
/// 页面覆盖：档案卡、创建/绑定已有 voice_id、参数编辑（stage + 句边界 apply）、
/// revision 历史与回滚、A/B 预览（current vs pending）、同意记录、样本质检表、
/// 删除二次确认；厂商到期/保活与目录均按“未知/不可用”诚实标注，不伪造。
///
/// v3 布局（批次 4 §2.5）：按真实任务分区（当前档案 → 参数 → 试听 → 创建 →
/// 历史 → 目录 → 同意 → 样本 → 删除），开放版面 + 发丝线，不再叠卡片墙；
/// 每个滑块写清当前值、单位与范围；试听只由注入播放通道的真实调用驱动，
/// 没有播放回调就禁用；失败保留输入与上下文，不自动重试。
library;

import 'package:jingyu_core/jingyu_core.dart';
import 'package:material_ui/material_ui.dart';

import '../../net/host_connection.dart';
import '../../net/voice_api.dart';
import '../../net/voice_workbench_api.dart';
import '../../ui/ui.dart';

/// 音色工作台页面。
class VoiceWorkbenchScreen extends StatefulWidget {
  const VoiceWorkbenchScreen({
    super.key,
    required this.aiId,
    this.api,
    this.previewPlayback,
    this.onBack,
  });

  /// 本人 AI 档案 id（工作台按 AI 档案寻址，而非 AI 账户 id）。
  final String aiId;

  /// 宿主 API；为 null 表示未接线：所有写入口禁用并显示“未接线”。
  final VoiceWorkbenchApiContract? api;

  /// 预览播放回调：由调用方接真实播放通道；页面只把字节交出去，绝不自动调用。
  /// 回调必须在播放通道没有真正开始时抛错，不得把失败当成功返回。
  final Future<void> Function(List<int> bytes, String mime)? previewPlayback;

  /// 可选返回回调；为 null 时沿用 Navigator 默认返回。
  final VoidCallback? onBack;

  @override
  State<VoiceWorkbenchScreen> createState() => _VoiceWorkbenchScreenState();
}

class _VoiceWorkbenchScreenState extends State<VoiceWorkbenchScreen> {
  static const double _contentMaxWidth = 760;

  final _createProvider = TextEditingController();
  final _createModel = TextEditingController();
  final _createVoiceId = TextEditingController();
  final _createConsentRef = TextEditingController();
  final _createGrantedBy = TextEditingController();
  final _previewText = TextEditingController(text: '你好，我是你的 AI 伙伴。');
  final _instruction = TextEditingController();
  final _emotion = TextEditingController();
  final _sampleDuration = TextEditingController(text: '20');
  final _sampleRate = TextEditingController(text: '24000');
  final _sampleChannels = TextEditingController(text: '1');
  final _sampleConsent = TextEditingController();
  final _sampleSilence = TextEditingController(text: '0.2');
  final _sampleClipping = TextEditingController(text: '0.001');
  final _sampleSnr = TextEditingController(text: '25');

  VoiceProfileView? _profile;
  List<VoiceRevisionView> _history = <VoiceRevisionView>[];
  List<VoiceConsentView> _consents = <VoiceConsentView>[];
  VoiceAccountVoicesView? _voices;
  VoicePreviewView? _currentPreview;
  VoicePreviewView? _pendingPreview;
  String? _sampleId;

  double _speed = 1.0;
  double _pitch = 0;
  double _volume = 1.0;
  bool _consentChecked = false;
  bool _sampleBgm = false;
  bool _sampleReverb = false;
  bool _sampleMultiVoice = false;

  bool _busy = false;
  String? _error;
  String? _status;

  /// 正在交给注入播放通道的是哪一路预览；null 表示没有真实播放。
  /// 试听状态只由此驱动，页面不生成假波形或自动播放。
  String? _previewPlaying;

  /// 是否至少完成过一次成功的档案读取（含“未配置”这一真实结果）。
  /// 读取失败时保持 false，避免把“没读到”写成“没有配置”。
  bool _loadedProfile = false;

  @override
  void initState() {
    super.initState();
    if (widget.api != null) {
      // 首帧后再拉取，避免在挂载阶段调用 setState。
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (mounted) _refresh();
      });
    }
  }

  @override
  void dispose() {
    _createProvider.dispose();
    _createModel.dispose();
    _createVoiceId.dispose();
    _createConsentRef.dispose();
    _createGrantedBy.dispose();
    _previewText.dispose();
    _instruction.dispose();
    _emotion.dispose();
    _sampleDuration.dispose();
    _sampleRate.dispose();
    _sampleChannels.dispose();
    _sampleConsent.dispose();
    _sampleSilence.dispose();
    _sampleClipping.dispose();
    _sampleSnr.dispose();
    super.dispose();
  }

  // ---- 数据加载 ----

  Future<void> _refresh() async {
    final api = widget.api;
    if (api == null) return;
    await _guard(() async {
      VoiceProfileView? profile;
      try {
        profile = await api.readProfile(widget.aiId);
      } on HostRequestException catch (error) {
        if (error.failure.code != FailureCode.notFound) rethrow;
      }
      var history = <VoiceRevisionView>[];
      if (profile != null) {
        try {
          history = await api.readHistory(widget.aiId);
        } on HostRequestException catch (error) {
          if (error.failure.code != FailureCode.notFound) rethrow;
        }
      }
      final consents = await api.readConsents(widget.aiId);
      VoiceAccountVoicesView? voices;
      try {
        voices = await api.readAccountVoices();
      } catch (_) {
        // 目录不可读不影响档案；保持“未知”，不伪造列表。
      }
      if (!mounted) return;
      setState(() {
        _profile = profile;
        _history = history;
        _consents = consents;
        _voices = voices;
        _currentPreview = null;
        _pendingPreview = null;
        _loadedProfile = true;
        if (profile != null) _syncParamsFrom(profile);
        _status = profile == null ? '尚未配置音色档案。' : '已读取音色档案与历史。';
      });
    });
  }

  void _syncParamsFrom(VoiceProfileView profile) {
    final params = profile.params;
    _speed = _paramNumber(params['speed'], 0.5, 2.0) ?? 1.0;
    _pitch = _paramNumber(params['pitch'], -12, 12) ?? 0;
    _volume = _paramNumber(params['volume'], 0, 2) ?? 1.0;
    _instruction.text = params['instruction'] is String
        ? params['instruction']! as String
        : '';
    _emotion.text = params['emotion'] is String
        ? params['emotion']! as String
        : '';
  }

  double? _paramNumber(Object? value, double min, double max) =>
      value is num && value.isFinite && value >= min && value <= max
      ? value.toDouble()
      : null;

  Future<void> _guard(Future<void> Function() action) async {
    if (_busy) return;
    setState(() {
      _busy = true;
      _error = null;
      _status = null;
    });
    try {
      await action();
    } on HostRequestException catch (error) {
      if (mounted) setState(() => _error = _friendlyFailure(error));
    } on FormatException catch (error) {
      if (mounted) {
        setState(
          () => _error = error.message.isEmpty
              ? '响应无法验证：状态未知，不会自动重试。'
              : error.message,
        );
      }
    } catch (_) {
      if (mounted) setState(() => _error = '状态未知：未连接宿主或响应异常，不会自动重试。');
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  String _friendlyFailure(HostRequestException error) =>
      switch (error.failure.code) {
        FailureCode.unauthenticated => '需要重新登录：当前未认证或登录已失效。',
        FailureCode.forbidden => '无权操作该 AI 的音色档案。',
        FailureCode.notFound => '未找到该 AI 的音色档案（未配置或非本人 AI）。',
        FailureCode.conflict => '该 AI 已有音色档案，不能重复创建。',
        FailureCode.invalidArgument => '请求参数无效，已被宿主拒绝。',
        FailureCode.modelUnavailable => '厂商语音暂不可用：未配置或调用失败。',
        FailureCode.unavailable => '宿主暂不可用，请稍后再试。',
        FailureCode.rateLimited => '操作过于频繁，请稍后再试。',
        FailureCode.budgetExhausted => '额度不足，暂不可用。',
        FailureCode.internal => '宿主响应异常（内部错误）。',
      };

  // ---- 操作 ----

  Future<void> _createProfile() async {
    final api = widget.api;
    if (api == null) return;
    await _guard(() async {
      final profile = await api.createProfile(
        widget.aiId,
        provider: _createProvider.text.trim(),
        model: _createModel.text.trim(),
        voiceId: _createVoiceId.text.trim(),
        consentRef: _createConsentRef.text.trim(),
        grantedBy: _createGrantedBy.text.trim(),
      );
      final history = await api.readHistory(widget.aiId);
      final consents = await api.readConsents(widget.aiId);
      if (!mounted) return;
      setState(() {
        _profile = profile;
        _history = history;
        _consents = consents;
        _syncParamsFrom(profile);
        _status = '已创建音色档案：revision ${profile.revision} 已生效。';
      });
    });
  }

  Future<void> _saveParams() async {
    final api = widget.api;
    if (api == null) return;
    await _guard(() async {
      final params = <String, Object?>{
        'speed': _speed,
        'pitch': _pitch,
        'volume': _volume,
        if (_instruction.text.trim().isNotEmpty)
          'instruction': _instruction.text.trim(),
        if (_emotion.text.trim().isNotEmpty) 'emotion': _emotion.text.trim(),
      };
      // 先 stage（句边界前不生效），再 apply（句边界生效），顺序不可交换。
      final staged = await api.stageParams(widget.aiId, params);
      if (!mounted) return;
      setState(() => _profile = staged);
      final applied = await api.applyParams(widget.aiId);
      final history = await api.readHistory(widget.aiId);
      if (!mounted) return;
      setState(() {
        _profile = applied;
        _history = history;
        _syncParamsFrom(applied);
        _status = '已保存：revision ${applied.revision} 已在句边界生效。';
      });
    });
  }

  Future<void> _rollback(int revision) async {
    final api = widget.api;
    if (api == null) return;
    await _guard(() async {
      final staged = await api.rollback(widget.aiId, revision);
      if (!mounted) return;
      setState(() => _profile = staged);
      // 回滚同样只是 stage，必须 apply 才在句边界生效。
      final applied = await api.applyParams(widget.aiId);
      final history = await api.readHistory(widget.aiId);
      if (!mounted) return;
      setState(() {
        _profile = applied;
        _history = history;
        _syncParamsFrom(applied);
        _status =
            '已回滚到 revision $revision，并在句边界生效为 revision ${applied.revision}。';
      });
    });
  }

  Future<void> _preview({required bool pending}) async {
    final api = widget.api;
    if (api == null) return;
    final text = _previewText.text.trim();
    if (text.isEmpty || text.length > VoiceWorkbenchLimits.maxPreviewChars) {
      setState(() => _error = '预览文本必须为 1–500 字。');
      return;
    }
    await _guard(() async {
      final preview = await api.preview(
        widget.aiId,
        text: text,
        pending: pending,
      );
      if (!mounted) return;
      setState(() {
        if (pending) {
          _pendingPreview = preview;
        } else {
          _currentPreview = preview;
        }
        _status = pending
            ? '已生成待生效 revision ${preview.revision} 的预览。'
            : '已生成当前 revision ${preview.revision} 的预览。';
      });
    });
  }

  Future<void> _playPreview(
    VoicePreviewView preview, {
    required String slot,
  }) async {
    final playback = widget.previewPlayback;
    if (playback == null || _previewPlaying != null) return;
    setState(() {
      _previewPlaying = slot;
      _error = null;
    });
    try {
      await playback(preview.bytes, preview.mime);
      if (!mounted) return;
      setState(() => _status = '预览已开始播放（本页不会自动播放）。');
    } catch (_) {
      if (!mounted) return;
      setState(() => _error = '播放未开始或播放通道不可用；预览摘要仍保留，可重新生成。');
    } finally {
      if (mounted) setState(() => _previewPlaying = null);
    }
  }

  Future<void> _submitSample() async {
    final api = widget.api;
    if (api == null) return;
    final duration = double.tryParse(_sampleDuration.text.trim());
    final rate = int.tryParse(_sampleRate.text.trim());
    final channels = int.tryParse(_sampleChannels.text.trim());
    final silence = double.tryParse(_sampleSilence.text.trim());
    final clipping = double.tryParse(_sampleClipping.text.trim());
    final snr = double.tryParse(_sampleSnr.text.trim());
    if (duration == null ||
        rate == null ||
        channels == null ||
        silence == null ||
        clipping == null ||
        snr == null) {
      setState(() => _error = '样本的数值字段必须是数字。');
      return;
    }
    final sample = VoiceSampleInput(
      durationSeconds: duration,
      sampleRateHz: rate,
      channels: channels,
      consentRef: _sampleConsent.text.trim(),
      hasBgm: _sampleBgm,
      hasReverb: _sampleReverb,
      silenceRatio: silence,
      clippingRatio: clipping,
      snrDb: snr,
      multiVoice: _sampleMultiVoice,
    );
    final invalid = sample.validate();
    if (invalid != null) {
      setState(() => _error = invalid);
      return;
    }
    await _guard(() async {
      final sampleId = await api.importSample(widget.aiId, sample);
      if (!mounted) return;
      setState(() {
        _sampleId = sampleId;
        _status = '样本已登记 $sampleId：只保存质检元数据，不保存音频。';
      });
    });
  }

  Future<void> _confirmDelete() async {
    final confirmed = await showDialog<bool>(
      context: context,
      builder: (dialogContext) => AlertDialog(
        title: const Text('删除音色档案？'),
        content: const Text(
          '将删除该 AI 的音色档案与音频引用；同意记录会保留。'
          '删除后需要重新创建档案才能继续试听，删除不可恢复。',
        ),
        actions: [
          TextButton(
            key: const Key('voice-wb-delete-cancel'),
            onPressed: () => Navigator.of(dialogContext).pop(false),
            child: const Text('取消'),
          ),
          FilledButton(
            key: const Key('voice-wb-delete-confirm'),
            onPressed: () => Navigator.of(dialogContext).pop(true),
            child: const Text('删除'),
          ),
        ],
      ),
    );
    if (confirmed != true) return;
    final api = widget.api;
    if (api == null) return;
    await _guard(() async {
      final result = await api.deleteProfile(widget.aiId);
      if (!mounted) return;
      setState(() {
        _profile = null;
        _history = <VoiceRevisionView>[];
        _consents = result.consents;
        _currentPreview = null;
        _pendingPreview = null;
        _status = '已删除档案；同意记录保留 ${result.consents.length} 条。';
      });
    });
  }

  // ---- 构建 ----

  @override
  Widget build(BuildContext context) {
    final api = widget.api;
    final canWrite = api != null && !_busy;
    final theme = Theme.of(context);
    final palette = JyPalette.of(context);
    final width = MediaQuery.sizeOf(context).width;
    final pagePad = width < 720
        ? JySpace.pageNarrow
        : (width - _contentMaxWidth) / 2 < JySpace.pageWide
        ? JySpace.pageWide
        : (width - _contentMaxWidth) / 2;
    return Scaffold(
      appBar: AppBar(
        title: const Text('音色工作台'),
        leading: widget.onBack == null
            ? null
            : IconButton(
                key: const Key('voice-wb-back'),
                tooltip: '返回',
                onPressed: widget.onBack,
                icon: const Icon(Icons.arrow_back),
              ),
        actions: [
          IconButton(
            key: const Key('voice-wb-refresh'),
            tooltip: '重新读取',
            onPressed: canWrite ? _refresh : null,
            icon: const Icon(Icons.refresh),
          ),
        ],
      ),
      body: SafeArea(
        child: ListView(
          key: const Key('voice-wb-page'),
          padding: EdgeInsetsDirectional.fromSTEB(
            pagePad,
            JySpace.lg,
            pagePad,
            JySpace.x5,
          ),
          children: [
            Text(
              'AI 档案：${widget.aiId}',
              key: const Key('voice-wb-top'),
              style: theme.textTheme.titleLarge?.copyWith(color: palette.text1),
            ),
            const SizedBox(height: JySpace.xs),
            Text(
              '本页只操作本人 AI 的音色档案；参数改动先登记，再在句边界生效。'
              '厂商到期/保活策略未知，需人工确认。',
              style: theme.textTheme.bodySmall?.copyWith(color: palette.text2),
            ),
            const SizedBox(height: JySpace.md),
            if (_error != null)
              JyBanner(
                key: const Key('voice-wb-error-banner'),
                message: _error!,
                messageKey: const Key('voice-wb-error'),
                onClose: () => setState(() => _error = null),
              ),
            if (_error != null) const SizedBox(height: JySpace.md),
            if (_status != null)
              JyBanner(
                kind: JyBannerKind.info,
                message: _status!,
                messageKey: const Key('voice-wb-status'),
              ),
            if (_status != null) const SizedBox(height: JySpace.md),
            if (_busy)
              Row(
                children: [
                  const SizedBox.square(
                    dimension: 16,
                    child: JyBusyIndicator(label: '正在处理'),
                  ),
                  const SizedBox(width: JySpace.sm),
                  Text(
                    '处理中…',
                    key: const Key('voice-wb-busy'),
                    style: theme.textTheme.bodySmall?.copyWith(
                      color: palette.text2,
                    ),
                  ),
                ],
              ),
            if (api == null)
              JyBanner(
                key: const Key('voice-wb-unwired'),
                message: '未接线：未连接宿主工作台 API；读取与所有写入口暂不可用。',
                messageKey: const Key('voice-wb-unwired-text'),
              ),
            _profileSection(api),
            _paramsSection(canWrite),
            _previewSection(canWrite),
            _createSection(canWrite),
            _historySection(canWrite),
            _voicesSection(),
            _consentsSection(),
            _sampleSection(canWrite),
            _deleteSection(canWrite),
          ],
        ),
      ),
    );
  }

  // ---- 分区骨架 -------------------------------------------------------------

  Widget _section({
    Key? key,
    required String title,
    String? description,
    required List<Widget> children,
  }) {
    final theme = Theme.of(context);
    final palette = JyPalette.of(context);
    return Column(
      key: key,
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        const SizedBox(height: JySpace.xl),
        Divider(height: 1, thickness: 1, color: palette.hairline),
        const SizedBox(height: JySpace.lg),
        Semantics(
          container: true,
          header: true,
          child: Text(
            title,
            style: theme.textTheme.titleLarge?.copyWith(color: palette.text1),
          ),
        ),
        if (description != null) ...[
          const SizedBox(height: JySpace.xs),
          Text(
            description,
            style: theme.textTheme.bodySmall?.copyWith(color: palette.text2),
          ),
        ],
        const SizedBox(height: JySpace.sm),
        ...children,
      ],
    );
  }

  Widget _textField(
    String label,
    TextEditingController controller, {
    Key? key,
    bool enabled = true,
    String? helper,
    TextInputType? keyboardType,
    int? maxLength,
  }) => Padding(
    padding: const EdgeInsets.only(bottom: JySpace.md),
    child: TextField(
      key: key,
      controller: controller,
      enabled: enabled,
      keyboardType: keyboardType,
      maxLength: maxLength,
      decoration: InputDecoration(
        labelText: label,
        helperText: helper,
        border: const OutlineInputBorder(),
      ),
    ),
  );

  Widget _infoLine(String text, {bool tabular = false}) {
    final theme = Theme.of(context);
    final palette = JyPalette.of(context);
    return Padding(
      padding: const EdgeInsets.symmetric(vertical: JySpace.xs),
      child: Text(
        text,
        style: theme.textTheme.bodyMedium?.copyWith(
          color: palette.text1,
          fontFeatures: tabular ? JyTypography.tabularFigures : null,
        ),
      ),
    );
  }

  Widget _caption(String text) {
    final theme = Theme.of(context);
    final palette = JyPalette.of(context);
    return Text(
      text,
      style: theme.textTheme.bodySmall?.copyWith(color: palette.text3),
    );
  }

  /// 一个滑块加上当前值、单位与范围；值用等宽数字，避免拖动时跳动。
  Widget _sliderBlock({
    required String label,
    required String readout,
    required String range,
    required double value,
    required double min,
    required double max,
    required int divisions,
    required ValueChanged<double>? onChanged,
    required Key sliderKey,
  }) {
    final theme = Theme.of(context);
    final palette = JyPalette.of(context);
    return Padding(
      padding: const EdgeInsets.only(bottom: JySpace.md),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Row(
            children: [
              Expanded(
                child: Text(
                  label,
                  style: theme.textTheme.titleMedium?.copyWith(
                    color: palette.text1,
                  ),
                ),
              ),
              const SizedBox(width: JySpace.sm),
              Text(
                readout,
                style: theme.textTheme.labelLarge?.copyWith(
                  color: palette.text1,
                  fontFeatures: JyTypography.tabularFigures,
                ),
              ),
            ],
          ),
          Slider(
            key: sliderKey,
            value: value,
            min: min,
            max: max,
            divisions: divisions,
            label: readout,
            onChanged: onChanged,
          ),
          Row(
            children: [
              Expanded(child: _caption('范围 $range')),
              if (onChanged != null) _caption('保存后在句边界生效'),
            ],
          ),
        ],
      ),
    );
  }

  // ---- 当前档案（焦点） ------------------------------------------------------

  Widget _profileSection(VoiceWorkbenchApiContract? api) {
    final profile = _profile;
    final theme = Theme.of(context);
    final palette = JyPalette.of(context);
    return _section(
      title: '当前档案',
      description: '唯一焦点：当前生效的 revision 与待生效改动；读取失败时保留已读取内容。',
      children: [
        if (api == null)
          Text(
            '未接线：无法读取档案。',
            key: const Key('voice-wb-profile-unwired'),
            style: theme.textTheme.bodyMedium?.copyWith(color: palette.text2),
          )
        else if (profile == null)
          Text(
            _busy
                ? '正在读取音色档案…（一次有界读取，不自动重试）'
                : !_loadedProfile && _error != null
                ? '音色档案尚未读取成功；不会自动重试，输入与已有内容未改动。'
                : '尚未配置音色档案（未配置不是权限问题；创建成功后立即生效）。',
            key: const Key('voice-wb-no-profile'),
            style: theme.textTheme.bodyMedium?.copyWith(color: palette.text2),
          ),
        if (profile != null)
          Column(
            key: const Key('voice-wb-profile'),
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              Row(
                children: [
                  JyAvatar(label: widget.aiId, size: 48, kind: JyAvatarKind.ai),
                  const SizedBox(width: JySpace.md),
                  Expanded(
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        Text(
                          '已生效 revision ${profile.revision}',
                          style: theme.textTheme.titleLarge?.copyWith(
                            color: palette.text1,
                          ),
                        ),
                        _caption(
                          profile.pendingRevision == null
                              ? '没有待生效 revision。'
                              : '有待生效 revision，保存/回滚后才在句边界切换。',
                        ),
                      ],
                    ),
                  ),
                ],
              ),
              const SizedBox(height: JySpace.sm),
              Divider(height: 1, thickness: 1, color: palette.hairline),
              _infoLine('provider：${profile.provider}'),
              _infoLine('model：${profile.model}'),
              _infoLine('voiceId：${profile.voiceId}'),
              _infoLine('revision：${profile.revision}', tabular: true),
              _infoLine(
                '待生效 revision：${profile.pendingRevision ?? '无'}',
                tabular: true,
              ),
              _infoLine('consentRef：${profile.consentRef}'),
              _infoLine(
                'activatedAt：${profile.activatedAt.toUtc().toIso8601String()}',
                tabular: true,
              ),
            ],
          ),
        const SizedBox(height: JySpace.sm),
        Text(
          '厂商到期/保活策略未知，需人工确认；宿主未提供到期字段，本页不伪造提醒。',
          key: const Key('voice-wb-expiry-hint'),
          style: theme.textTheme.bodySmall?.copyWith(color: palette.text3),
        ),
      ],
    );
  }

  // ---- 参数编辑 -------------------------------------------------------------

  bool get _createReady =>
      widget.api != null &&
      !_busy &&
      _consentChecked &&
      _createProvider.text.trim().isNotEmpty &&
      _createModel.text.trim().isNotEmpty &&
      _createVoiceId.text.trim().isNotEmpty &&
      _createConsentRef.text.trim().isNotEmpty &&
      _createGrantedBy.text.trim().isNotEmpty;

  Widget _paramsSection(bool canWrite) {
    final enabled = canWrite && _profile != null;
    return _section(
      title: '参数编辑（保存 = stage + 句边界 apply）',
      description: '改动先登记为待生效参数，apply 后才成为新 revision；不改变 voice_id/provider。',
      children: [
        _sliderBlock(
          label: '语速',
          readout: '${_speed.toStringAsFixed(2)}×',
          range: '0.5–2.0×',
          value: _speed,
          min: VoiceWorkbenchLimits.minSpeed,
          max: VoiceWorkbenchLimits.maxSpeed,
          divisions: 30,
          onChanged: enabled ? (value) => setState(() => _speed = value) : null,
          sliderKey: const Key('voice-wb-speed'),
        ),
        _sliderBlock(
          label: '音调',
          readout: '${_pitch.toStringAsFixed(0)} 半音',
          range: '-12–12 半音',
          value: _pitch,
          min: VoiceWorkbenchLimits.minPitch,
          max: VoiceWorkbenchLimits.maxPitch,
          divisions: 48,
          onChanged: enabled ? (value) => setState(() => _pitch = value) : null,
          sliderKey: const Key('voice-wb-pitch'),
        ),
        _sliderBlock(
          label: '音量',
          readout: '${_volume.toStringAsFixed(2)}×',
          range: '0–2×',
          value: _volume,
          min: VoiceWorkbenchLimits.minVolume,
          max: VoiceWorkbenchLimits.maxVolume,
          divisions: 40,
          onChanged: enabled
              ? (value) => setState(() => _volume = value)
              : null,
          sliderKey: const Key('voice-wb-volume'),
        ),
        _textField(
          'instruction（风格指令，≤200 字，可留空）',
          _instruction,
          key: const Key('voice-wb-instruction'),
          enabled: enabled,
          maxLength: VoiceWorkbenchLimits.maxStyleChars,
          helper: '只在保存后生效；留空表示不额外指定风格。',
        ),
        _textField(
          'emotion（情绪，≤200 字，可留空）',
          _emotion,
          key: const Key('voice-wb-emotion'),
          enabled: enabled,
          maxLength: VoiceWorkbenchLimits.maxStyleChars,
          helper: '只在保存后生效；留空表示不额外指定情绪。',
        ),
        FilledButton(
          key: const Key('voice-wb-params-save'),
          onPressed: enabled ? _saveParams : null,
          child: const Text('保存（stage + 句边界 apply）'),
        ),
      ],
    );
  }

  // ---- 创建 / 绑定 ----------------------------------------------------------

  Widget _createSection(bool canWrite) {
    final enabled = canWrite;
    return _section(
      title: '创建 / 绑定已有 voice_id',
      description: '绑定厂商已存在的 voice_id；本切片不做上传克隆，不做跨厂商自动切换。',
      children: [
        _textField(
          'provider（厂商）',
          _createProvider,
          key: const Key('voice-wb-create-provider'),
          enabled: enabled,
          helper: '固定厂商，不跨厂商自动切换',
        ),
        _textField(
          'model',
          _createModel,
          key: const Key('voice-wb-create-model'),
          enabled: enabled,
        ),
        _textField(
          'voiceId（已有音色标识）',
          _createVoiceId,
          key: const Key('voice-wb-create-voice-id'),
          enabled: enabled,
          helper: '绑定厂商已存在的 voice_id；本切片不做上传克隆',
        ),
        _textField(
          'consentRef（同意声明引用）',
          _createConsentRef,
          key: const Key('voice-wb-create-consent-ref'),
          enabled: enabled,
        ),
        _textField(
          'grantedBy（授权人）',
          _createGrantedBy,
          key: const Key('voice-wb-create-granted-by'),
          enabled: enabled,
        ),
        CheckboxListTile(
          key: const Key('voice-wb-consent-checkbox'),
          value: _consentChecked,
          onChanged: enabled
              ? (value) => setState(() => _consentChecked = value ?? false)
              : null,
          title: const Text('我确认已获得本人或已授权声音的同意；禁第三方、未成年人'),
          contentPadding: EdgeInsets.zero,
          controlAffinity: ListTileControlAffinity.leading,
          dense: true,
        ),
        const SizedBox(height: JySpace.sm),
        FilledButton(
          key: const Key('voice-wb-create'),
          onPressed: _createReady ? _createProfile : null,
          child: const Text('创建并激活'),
        ),
      ],
    );
  }

  // ---- 历史 -----------------------------------------------------------------

  Widget _historySection(bool canWrite) {
    final profile = _profile;
    final currentRevision = profile?.revision;
    final enabled = canWrite && profile != null;
    return _section(
      title: 'revision 历史与回滚',
      description: '回滚同样先登记，再在句边界生效，不会改写历史 revision。',
      children: [
        if (_history.isEmpty)
          Text(
            '暂无 revision 历史。',
            key: const Key('voice-wb-history-empty'),
            style: _captionStyle(),
          )
        else
          for (final revision in _history)
            Padding(
              padding: const EdgeInsets.only(bottom: JySpace.sm),
              child: Column(
                key: Key('voice-wb-history-${revision.revision}'),
                crossAxisAlignment: CrossAxisAlignment.stretch,
                children: [
                  Row(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Expanded(
                        child: Column(
                          crossAxisAlignment: CrossAxisAlignment.start,
                          children: [
                            Text(
                              'revision ${revision.revision} · '
                              '${revision.revision == currentRevision ? '当前生效' : '历史'}',
                              style: Theme.of(context).textTheme.titleSmall,
                            ),
                            _caption(_paramsSummary(revision.params)),
                            _caption(
                              revision.createdAt.toUtc().toIso8601String(),
                            ),
                          ],
                        ),
                      ),
                      const SizedBox(width: JySpace.sm),
                      TextButton(
                        key: Key('voice-wb-rollback-${revision.revision}'),
                        onPressed:
                            enabled && revision.revision != currentRevision
                            ? () => _rollback(revision.revision)
                            : null,
                        child: const Text('回滚并生效'),
                      ),
                    ],
                  ),
                  Divider(
                    height: 1,
                    thickness: 1,
                    color: JyPalette.of(context).hairline,
                  ),
                ],
              ),
            ),
      ],
    );
  }

  String _paramsSummary(Map<String, Object?> params) {
    if (params.isEmpty) return '参数：空';
    final parts = <String>[];
    for (final key in VoiceWorkbenchLimits.paramKeys) {
      if (!params.containsKey(key)) continue;
      final value = params[key];
      if (value is String) {
        parts.add(
          '$key=${value.length > 16 ? '${value.substring(0, 16)}…' : value}',
        );
      } else {
        parts.add('$key=$value');
      }
    }
    return parts.isEmpty ? '参数：空' : parts.join('，');
  }

  // ---- 试听 -----------------------------------------------------------------

  Widget _previewSection(bool canWrite) {
    final enabled = canWrite && _profile != null;
    final hasPending = _profile?.pendingRevision != null;
    final playing = _previewPlaying;
    return _section(
      key: const Key('voice-wb-preview-section'),
      title: '试听预览（A/B：current vs pending）',
      description:
          '只展示宿主返回的大小/时长/哈希摘要；试听必须点按钮并交给外部播放回调，'
          '本页不自动播放、不落盘。',
      children: [
        _textField(
          '预览文本（1–500 字）',
          _previewText,
          key: const Key('voice-wb-preview-text'),
          enabled: enabled,
          maxLength: VoiceWorkbenchLimits.maxPreviewChars,
        ),
        Wrap(
          spacing: JySpace.sm,
          runSpacing: JySpace.sm,
          children: [
            OutlinedButton(
              key: const Key('voice-wb-preview-current'),
              onPressed: enabled ? () => _preview(pending: false) : null,
              child: const Text('预览当前 revision'),
            ),
            OutlinedButton(
              key: const Key('voice-wb-preview-pending'),
              onPressed: enabled && hasPending
                  ? () => _preview(pending: true)
                  : null,
              child: const Text('预览待生效 revision'),
            ),
          ],
        ),
        const SizedBox(height: JySpace.md),
        if (_currentPreview != null)
          _previewResult(
            preview: _currentPreview!,
            label: '当前',
            slot: 'current',
            summaryKey: const Key('voice-wb-current-summary'),
            playKey: const Key('voice-wb-play-current'),
            playing: playing == 'current',
          ),
        if (_pendingPreview != null)
          _previewResult(
            preview: _pendingPreview!,
            label: '待生效',
            slot: 'pending',
            summaryKey: const Key('voice-wb-pending-summary'),
            playKey: const Key('voice-wb-play-pending'),
            playing: playing == 'pending',
          ),
        if (_currentPreview == null && _pendingPreview == null)
          Text(
            '尚未生成预览。',
            key: const Key('voice-wb-preview-empty'),
            style: _captionStyle(),
          ),
        const SizedBox(height: JySpace.sm),
        if (playing != null)
          Text(
            '正在试听…（由注入的播放通道驱动，结束即停止）',
            key: const Key('voice-wb-preview-playing'),
            style: _captionStyle(),
          ),
      ],
    );
  }

  Widget _previewResult({
    required VoicePreviewView preview,
    required String label,
    required String slot,
    required Key summaryKey,
    required Key playKey,
    required bool playing,
  }) {
    final digest = preview.sha256.length >= 12
        ? '${preview.sha256.substring(0, 12)}…'
        : preview.sha256;
    return Padding(
      padding: const EdgeInsets.only(bottom: JySpace.sm),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Text(
            '$label revision：${preview.revision} · ${preview.mime} · '
            '${preview.size} 字节 · ${preview.durationMs} ms · sha256 $digest',
            key: summaryKey,
            style: Theme.of(context).textTheme.bodySmall?.copyWith(
              color: JyPalette.of(context).text2,
              fontFeatures: JyTypography.tabularFigures,
            ),
          ),
          const SizedBox(height: JySpace.xs),
          OutlinedButton(
            key: playKey,
            onPressed: widget.previewPlayback == null || _previewPlaying != null
                ? null
                : () => _playPreview(preview, slot: slot),
            child: Text(
              widget.previewPlayback == null
                  ? '不可试听（仅摘要）'
                  : playing
                  ? '正在试听…'
                  : '试听（不自动播放）',
            ),
          ),
        ],
      ),
    );
  }

  // ---- 目录 / 同意 / 样本 ----------------------------------------------------

  Widget _voicesSection() {
    final voices = _voices;
    final theme = Theme.of(context);
    final palette = JyPalette.of(context);
    return _section(
      title: '可绑定音色目录',
      description: '目录来自宿主；不可用或未读取时如实标注，不伪造厂商列表。',
      children: [
        if (voices == null)
          Text(
            '未读取目录（未接线或响应无效）。',
            key: const Key('voice-wb-voices-unknown'),
            style: theme.textTheme.bodyMedium?.copyWith(color: palette.text2),
          )
        else ...[
          Text(
            voices.available
                ? '厂商目录可用：${voices.voices.length} 个音色。'
                : '厂商目录不可用：${voices.reason ?? 'unknown'}；不伪造厂商列表。',
            key: const Key('voice-wb-voices'),
            style: theme.textTheme.bodyMedium?.copyWith(color: palette.text1),
          ),
          for (final voice in voices.voices)
            Padding(
              padding: const EdgeInsets.only(top: JySpace.xs),
              child: Text(
                '${voice.provider} / ${voice.model} / ${voice.voiceId}'
                '（${voice.source}）',
                style: theme.textTheme.bodySmall?.copyWith(
                  color: palette.text2,
                  fontFeatures: JyTypography.tabularFigures,
                ),
              ),
            ),
          if (voices.voices.isEmpty)
            Text(
              '本机未配置默认音色。',
              style: theme.textTheme.bodySmall?.copyWith(color: palette.text3),
            ),
        ],
      ],
    );
  }

  Widget _consentsSection() => _section(
    title: '同意记录（删除档案后仍保留）',
    description: '同意声明只读；删除档案不会删除同意记录。',
    children: [
      if (_consents.isEmpty)
        Text(
          '暂无同意记录。',
          key: const Key('voice-wb-consents-empty'),
          style: _captionStyle(),
        )
      else
        for (final consent in _consents)
          Padding(
            key: Key('voice-wb-consent-${consent.consentRef}'),
            padding: const EdgeInsets.only(bottom: JySpace.sm),
            child: Text(
              '${consent.consentRef} · ${consent.grantedBy} · '
              '${consent.grantedAt.toUtc().toIso8601String()}\n'
              '范围：${consent.scope}',
              style: Theme.of(context).textTheme.bodySmall
                  ?.copyWith(color: JyPalette.of(context).text2),
            ),
          ),
    ],
  );

  Widget _sampleSection(bool canWrite) {
    final enabled = canWrite;
    return _section(
      title: '样本质检表（只登记元数据，不保存音频）',
      description: '数值字段在本地预检，失败不发送请求；样本只登记质检元数据。',
      children: [
        _textField(
          '时长（秒，10–30）',
          _sampleDuration,
          key: const Key('voice-wb-sample-duration'),
          enabled: enabled,
          keyboardType: const TextInputType.numberWithOptions(decimal: true),
          helper: '范围 10–30 秒',
        ),
        _textField(
          '采样率 Hz（≥16000）',
          _sampleRate,
          key: const Key('voice-wb-sample-rate'),
          enabled: enabled,
          keyboardType: TextInputType.number,
          helper: '最小 16000 Hz',
        ),
        _textField(
          '声道数（必须 1）',
          _sampleChannels,
          key: const Key('voice-wb-sample-channels'),
          enabled: enabled,
          keyboardType: TextInputType.number,
          helper: '只接受单声道',
        ),
        SwitchListTile(
          key: const Key('voice-wb-sample-bgm'),
          value: _sampleBgm,
          onChanged: enabled
              ? (value) => setState(() => _sampleBgm = value)
              : null,
          title: const Text('含 BGM（样本必须无 BGM）'),
          contentPadding: EdgeInsets.zero,
          dense: true,
        ),
        SwitchListTile(
          key: const Key('voice-wb-sample-reverb'),
          value: _sampleReverb,
          onChanged: enabled
              ? (value) => setState(() => _sampleReverb = value)
              : null,
          title: const Text('含混响（样本必须无混响）'),
          contentPadding: EdgeInsets.zero,
          dense: true,
        ),
        SwitchListTile(
          key: const Key('voice-wb-sample-multi'),
          value: _sampleMultiVoice,
          onChanged: enabled
              ? (value) => setState(() => _sampleMultiVoice = value)
              : null,
          title: const Text('含多人声（样本必须单人声）'),
          contentPadding: EdgeInsets.zero,
          dense: true,
        ),
        _textField(
          '静音占比（0–1，须 ≤0.5）',
          _sampleSilence,
          key: const Key('voice-wb-sample-silence'),
          enabled: enabled,
          keyboardType: const TextInputType.numberWithOptions(decimal: true),
          helper: '范围 0–1，最大 0.5',
        ),
        _textField(
          '削波占比（0–1，须 ≤0.01）',
          _sampleClipping,
          key: const Key('voice-wb-sample-clipping'),
          enabled: enabled,
          keyboardType: const TextInputType.numberWithOptions(decimal: true),
          helper: '范围 0–1，最大 0.01',
        ),
        _textField(
          '信噪比 dB（须 ≥15）',
          _sampleSnr,
          key: const Key('voice-wb-sample-snr'),
          enabled: enabled,
          keyboardType: const TextInputType.numberWithOptions(decimal: true),
          helper: '范围 ≥15 dB',
        ),
        _textField(
          'consentRef（同意声明引用，必填）',
          _sampleConsent,
          key: const Key('voice-wb-sample-consent'),
          enabled: enabled,
          helper: '必填；与样本质检一起登记',
        ),
        FilledButton(
          key: const Key('voice-wb-sample-submit'),
          onPressed: enabled ? _submitSample : null,
          child: const Text('登记样本元数据'),
        ),
        if (_sampleId != null) ...[
          const SizedBox(height: JySpace.sm),
          Text(
            'sampleId：$_sampleId（仅元数据，未上传音频）',
            key: const Key('voice-wb-sample-id'),
            style: Theme.of(context).textTheme.bodyMedium
                ?.copyWith(color: JyPalette.of(context).text1),
          ),
        ],
      ],
    );
  }

  Widget _deleteSection(bool canWrite) {
    final enabled = canWrite && _profile != null;
    return _section(
      title: '删除档案',
      description: '删除会移除档案与音频引用；同意记录保留，删除不可恢复。',
      children: [
        OutlinedButton(
          key: const Key('voice-wb-delete'),
          onPressed: enabled ? _confirmDelete : null,
          child: const Text('删除音色档案'),
        ),
      ],
    );
  }

  TextStyle? _captionStyle() =>
      Theme.of(context).textTheme.bodySmall
          ?.copyWith(color: JyPalette.of(context).text3);
}
