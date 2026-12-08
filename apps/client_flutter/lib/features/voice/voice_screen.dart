import 'package:jingyu_core/jingyu_core.dart';
import 'package:material_ui/material_ui.dart';

import '../../net/host_connection.dart';
import '../../net/voice_api.dart';
import '../../ui/ui.dart';

/// Read-only voice profile inspector (developer tool).
///
/// Only GET [VoiceApi.readProfile] is used; the ticket-issuing call is never
/// invoked. The host addresses a voice profile by AI profile id, which is not
/// the same as an AI account id, so the id is entered explicitly rather than
/// inferred. Parameter values are never rendered (keys only) to avoid leaking
/// any vendor or secret material. States are honest: missing/denied/unknown.
///
/// v3 layout (批次 4 §2.5): the page stays a Telegram-style open list — one
/// short read action, an honest status sentence, then the profile as labelled
/// rows with hairlines instead of a floating card. No list rows are tappable
/// and no audio is rendered: the host still offers no voice asset list.
class VoiceScreen extends StatefulWidget {
  const VoiceScreen({super.key, this.loadProfile});

  final Future<VoiceProfileView> Function(String aiId)? loadProfile;

  @override
  State<VoiceScreen> createState() => _VoiceScreenState();
}

enum _VoiceState {
  unbound,
  idle,
  inputRequired,
  loading,
  present,
  missing,
  denied,
  malformed,
  unavailable,
}

class _VoiceScreenState extends State<VoiceScreen> {
  static const double _contentMaxWidth = 720;

  final _input = TextEditingController();
  late _VoiceState _state;
  VoiceProfileView? _profile;

  @override
  void initState() {
    super.initState();
    _state = widget.loadProfile == null
        ? _VoiceState.unbound
        : _VoiceState.idle;
  }

  @override
  void dispose() {
    _input.dispose();
    super.dispose();
  }

  Future<void> _read() async {
    final load = widget.loadProfile;
    final aiId = _input.text.trim();
    if (load == null) {
      setState(() {
        _state = _VoiceState.unbound;
        _profile = null;
      });
      return;
    }
    if (aiId.isEmpty) {
      setState(() {
        _state = _VoiceState.inputRequired;
        _profile = null;
      });
      return;
    }
    setState(() {
      _state = _VoiceState.loading;
      _profile = null;
    });
    try {
      final profile = await load(aiId);
      if (!mounted) return;
      setState(() {
        _profile = profile;
        _state = _VoiceState.present;
      });
    } on HostRequestException catch (error) {
      if (!mounted) return;
      setState(() {
        _profile = null;
        _state = switch (error.failure.code) {
          FailureCode.notFound => _VoiceState.missing,
          FailureCode.forbidden ||
          FailureCode.unauthenticated => _VoiceState.denied,
          _ => _VoiceState.unavailable,
        };
      });
    } on FormatException {
      if (!mounted) return;
      setState(() {
        _profile = null;
        _state = _VoiceState.malformed;
      });
    } catch (_) {
      if (!mounted) return;
      setState(() {
        _profile = null;
        _state = _VoiceState.unavailable;
      });
    }
  }

  String _paramsKeys(Map<String, Object?>? params) {
    if (params == null) return '无';
    if (params.isEmpty) return '空';
    return params.keys.join('、');
  }

  String _stateText() => switch (_state) {
    _VoiceState.unbound => '未连接宿主：当前入口没有注入音色档案读取接口。',
    _VoiceState.idle => '输入 AI 档案 id 后读取；只读，不会签发票据或修改配置。',
    _VoiceState.inputRequired => '请先输入 AI 档案 id，再进行读取。',
    _VoiceState.loading => '正在读取…',
    _VoiceState.present => '已读取音色档案（只读）。',
    _VoiceState.missing =>
      '未配置音色档案（宿主返回不存在）：该 AI 尚未在宿主音色工作台配置，'
          '不是权限问题。',
    _VoiceState.denied => '无权读取该音色档案（已登录但被拒绝）。',
    _VoiceState.malformed =>
      '状态未知：宿主响应无法验证。不会自动重试；'
          '未知不代表已配置，也不代表未配置。',
    _VoiceState.unavailable =>
      '状态未知：宿主暂不可用或读取失败。不会自动重试；'
          '未知不代表已配置，也不代表未配置。',
  };

  ({IconData icon, Color color}) _stateLook(JyPalette palette) =>
      switch (_state) {
        _VoiceState.unbound ||
        _VoiceState.idle => (
          icon: Icons.info_outline_rounded,
          color: palette.text3,
        ),
        _VoiceState.inputRequired => (
          icon: Icons.edit_note_rounded,
          color: palette.warning,
        ),
        _VoiceState.loading => (
          icon: Icons.hourglass_empty_rounded,
          color: palette.text3,
        ),
        _VoiceState.present => (
          icon: Icons.check_circle_outline_rounded,
          color: palette.success,
        ),
        _VoiceState.missing => (
          icon: Icons.search_off_rounded,
          color: palette.warning,
        ),
        _VoiceState.denied => (
          icon: Icons.lock_outline_rounded,
          color: palette.danger,
        ),
        _VoiceState.malformed ||
        _VoiceState.unavailable => (
          icon: Icons.help_outline_rounded,
          color: palette.warning,
        ),
      };

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final palette = JyPalette.of(context);
    final pagePad = MediaQuery.sizeOf(context).width < 720
        ? JySpace.pageNarrow
        : JySpace.pageWide;
    final look = _stateLook(palette);
    return Scaffold(
      appBar: AppBar(title: const Text('语音音色')),
      body: SafeArea(
        child: SingleChildScrollView(
          key: const Key('voice-page'),
          padding: EdgeInsetsDirectional.fromSTEB(
            pagePad,
            JySpace.lg,
            pagePad,
            JySpace.x5,
          ),
          child: Center(
            child: ConstrainedBox(
              constraints: const BoxConstraints(maxWidth: _contentMaxWidth),
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.stretch,
                children: <Widget>[
                  Text(
                    '只读：查看某 AI 的音色档案。AI 档案 id 与 AI 账户 id 不是同一个概念，需显式输入；不自动推断、不签发票据、不修改配置。',
                    style: theme.textTheme.bodyMedium?.copyWith(
                      color: palette.text1,
                    ),
                  ),
                  const SizedBox(height: JySpace.sm),
                  Text(
                    '提示：档案 id 形如 ai_…，在“我的 AI”创建后由宿主生成；本页读取的 provider/model/voiceId '
                    '仅为配置元数据，不代表音色可用、已授权或可发起语音通话。',
                    key: const Key('voice-help'),
                    style: theme.textTheme.bodySmall?.copyWith(
                      color: palette.text2,
                    ),
                  ),
                  const SizedBox(height: JySpace.xl),
                  _hairline(palette),
                  const SizedBox(height: JySpace.lg),
                  Semantics(
                    container: true,
                    header: true,
                    child: Text(
                      '读取音色档案',
                      style: theme.textTheme.titleLarge?.copyWith(
                        color: palette.text1,
                      ),
                    ),
                  ),
                  const SizedBox(height: JySpace.xs),
                  Text(
                    '按宿主生成的 AI 档案 id 读取；读取不会签发票据，也不会改动任何配置。',
                    style: theme.textTheme.bodySmall?.copyWith(
                      color: palette.text2,
                    ),
                  ),
                  const SizedBox(height: JySpace.md),
                  TextField(
                    key: const Key('voice-ai-id'),
                    controller: _input,
                    enabled:
                        widget.loadProfile != null &&
                        _state != _VoiceState.loading,
                    decoration: InputDecoration(
                      labelText: 'AI 档案 id',
                      helperText: widget.loadProfile == null
                          ? '当前入口未接线宿主连接，读取不可用'
                          : '例如 ai_xxx；留空无法读取',
                      border: const OutlineInputBorder(),
                    ),
                    onSubmitted: (_) => _read(),
                  ),
                  const SizedBox(height: JySpace.md),
                  Align(
                    alignment: AlignmentDirectional.centerStart,
                    child: JyPressable(
                      borderRadius: BorderRadius.circular(JyRadius.md),
                      child: FilledButton(
                        key: const Key('voice-read'),
                        onPressed:
                            widget.loadProfile == null ||
                                _state == _VoiceState.loading
                            ? null
                            : _read,
                        child: const Text('读取'),
                      ),
                    ),
                  ),
                  const SizedBox(height: JySpace.lg),
                  // 状态短句：永远是真实状态，未知不写成已配置。
                  Semantics(
                    liveRegion: true,
                    child: Row(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: <Widget>[
                        Padding(
                          padding: const EdgeInsets.only(top: 2),
                          child: ExcludeSemantics(
                            child: Icon(look.icon, size: 18, color: look.color),
                          ),
                        ),
                        const SizedBox(width: JySpace.sm),
                        Expanded(
                          child: Text(
                            _stateText(),
                            style: theme.textTheme.bodyMedium?.copyWith(
                              color: palette.text1,
                            ),
                          ),
                        ),
                      ],
                    ),
                  ),
                  if (_state == _VoiceState.loading)
                    const Padding(
                      padding: EdgeInsets.symmetric(vertical: JySpace.lg),
                      child: Center(child: JyBusyIndicator(label: '正在读取音色档案')),
                    ),
                  if (_state == _VoiceState.present && _profile != null) ...[
                    const SizedBox(height: JySpace.xl),
                    _profileView(context, palette, _profile!),
                  ],
                  const SizedBox(height: JySpace.xl),
                  _hairline(palette),
                  const SizedBox(height: JySpace.lg),
                  Semantics(
                    container: true,
                    header: true,
                    child: Text(
                      '语音文件',
                      style: theme.textTheme.titleLarge?.copyWith(
                        color: palette.text1,
                      ),
                    ),
                  ),
                  const SizedBox(height: JySpace.xs),
                  _assetsUnavailable(context, palette),
                ],
              ),
            ),
          ),
        ),
      ),
    );
  }

  Widget _profileView(
    BuildContext context,
    JyPalette palette,
    VoiceProfileView profile,
  ) {
    final theme = Theme.of(context);
    return Column(
      key: const Key('voice-profile'),
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: <Widget>[
        Row(
          children: <Widget>[
            JyAvatar(label: profile.aiId, size: 44, kind: JyAvatarKind.ai),
            const SizedBox(width: JySpace.md),
            Expanded(
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: <Widget>[
                  Text(
                    'AI 档案：${profile.aiId}',
                    style: theme.textTheme.titleMedium?.copyWith(
                      color: palette.text1,
                    ),
                  ),
                  Text(
                    '只读元数据；不代表音色可用或已授权。',
                    style: theme.textTheme.bodySmall?.copyWith(
                      color: palette.text3,
                    ),
                  ),
                ],
              ),
            ),
          ],
        ),
        const SizedBox(height: JySpace.sm),
        _infoRow(
          context,
          palette,
          Icons.storefront_outlined,
          'provider：${profile.provider}',
        ),
        _infoRow(
          context,
          palette,
          Icons.memory_outlined,
          'model：${profile.model}',
        ),
        _infoRow(
          context,
          palette,
          Icons.record_voice_over_outlined,
          'voiceId：${profile.voiceId}',
        ),
        _infoRow(
          context,
          palette,
          Icons.history_rounded,
          'revision：${profile.revision}',
          tabular: true,
        ),
        _infoRow(
          context,
          palette,
          Icons.verified_user_outlined,
          'consentRef：${profile.consentRef}',
        ),
        _infoRow(
          context,
          palette,
          Icons.schedule_rounded,
          'activatedAt：${profile.activatedAt.toUtc().toIso8601String()}',
          tabular: true,
        ),
        _infoRow(
          context,
          palette,
          Icons.pending_outlined,
          '待生效 revision：${profile.pendingRevision?.toString() ?? '无'}',
          tabular: true,
        ),
        _infoRow(
          context,
          palette,
          Icons.tune_rounded,
          '待生效参数键：${_paramsKeys(profile.pendingParams)}',
        ),
        _infoRow(
          context,
          palette,
          Icons.tune_rounded,
          '参数键：${_paramsKeys(profile.params)}',
        ),
        const SizedBox(height: JySpace.sm),
        Text(
          '已配置音色档案仅表示配置存在，不代表可用或已授权；本页不签发票据、不做厂商调用。',
          style: theme.textTheme.bodySmall?.copyWith(color: palette.text3),
        ),
      ],
    );
  }

  Widget _infoRow(
    BuildContext context,
    JyPalette palette,
    IconData icon,
    String text, {
    bool tabular = false,
  }) {
    final theme = Theme.of(context);
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: <Widget>[
        Padding(
          padding: const EdgeInsets.symmetric(vertical: JySpace.sm),
          child: Row(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: <Widget>[
              ExcludeSemantics(
                child: SizedBox.square(
                  dimension: 32,
                  child: DecoratedBox(
                    decoration: ShapeDecoration(
                      color: palette.signalSoft,
                      shape: const CircleBorder(),
                    ),
                    child: Icon(icon, size: 18, color: palette.onSignalSoft),
                  ),
                ),
              ),
              const SizedBox(width: JySpace.md),
              Expanded(
                child: Text(
                  text,
                  style: theme.textTheme.bodyMedium?.copyWith(
                    color: palette.text1,
                    fontFeatures: tabular ? JyTypography.tabularFigures : null,
                  ),
                ),
              ),
            ],
          ),
        ),
        _hairline(palette),
      ],
    );
  }

  Widget _assetsUnavailable(BuildContext context, JyPalette palette) {
    final theme = Theme.of(context);
    return Container(
      key: const Key('voice-assets-unavailable'),
      decoration: ShapeDecoration(
        color: palette.raised,
        shape: JyShapes.rounded(JyRadius.md),
      ),
      padding: const EdgeInsets.all(JySpace.md),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: <Widget>[
          Text(
            '当前不可用：宿主未提供语音资产/文件列表路由。',
            style: theme.textTheme.bodyMedium?.copyWith(color: palette.text1),
          ),
          const SizedBox(height: JySpace.xs),
          Text(
            '合成音频不落盘，仅返回短期可播放句柄；宿主没有可列的音频 blob 元数据。',
            style: theme.textTheme.bodySmall?.copyWith(color: palette.text2),
          ),
          const SizedBox(height: JySpace.xs),
          Text(
            '本页不列出语音文件、不播放、也不渲染任何音频内容；此处如实标注缺口，不代表没有配置音色。',
            style: theme.textTheme.bodySmall?.copyWith(color: palette.text3),
          ),
        ],
      ),
    );
  }

  Widget _hairline(JyPalette palette) =>
      Divider(height: 1, thickness: 1, color: palette.hairline);
}
