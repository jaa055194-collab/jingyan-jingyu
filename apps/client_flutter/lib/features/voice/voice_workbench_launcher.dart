/// 音色工作台入口（阶段七，FR-31）。
///
/// 工作台按“AI 档案 id”寻址，而设置页只有本人 AI 账户列表；本页先让用户选
/// 一个本人 AI，再经既有 `OwnerAiDirectApi.registerOrResolve` 解析出档案 id，
/// 然后打开 [VoiceWorkbenchScreen]。解析失败/未接线都诚实提示，不猜测 id。
///
/// v3 布局（批次 4 §2.5）：Telegram 式开放列表——圆形 AI 头像 + 名称 +
/// 一句状态 + 发丝线；入口条件、Key、文案与回调保持不变。
library;

import 'dart:typed_data';

import 'package:material_ui/material_ui.dart';

import '../../app/runtime.dart';
import '../../app/shell_view_model.dart';
import '../../net/voice_workbench_api.dart';
import '../../ui/ui.dart';
import 'voice_workbench_screen.dart';

class VoiceWorkbenchLauncherScreen extends StatefulWidget {
  const VoiceWorkbenchLauncherScreen({super.key, required this.model});

  final ShellViewModel model;

  @override
  State<VoiceWorkbenchLauncherScreen> createState() =>
      _VoiceWorkbenchLauncherScreenState();
}

class _VoiceWorkbenchLauncherScreenState
    extends State<VoiceWorkbenchLauncherScreen> {
  static const double _contentMaxWidth = 720;

  String? _busyAccountId;
  String? _notice;

  Future<void> _open(String aiAccountId, String displayName) async {
    final runtime = widget.model;
    if (runtime is! ClientRuntime || _busyAccountId != null) return;
    final connection = runtime.connection;
    if (connection == null) {
      setState(() => _notice = '未连接宿主：音色工作台暂不可用。');
      return;
    }
    setState(() {
      _busyAccountId = aiAccountId;
      _notice = null;
    });
    try {
      await runtime.loadOwnAiDirectConsent(aiAccountId);
      final state = runtime.ownAiDirectState(aiAccountId);
      final profileId = state.profileId;
      if (profileId == null || profileId.isEmpty) {
        if (!mounted) return;
        setState(() => _notice = '无法确认该 AI 的档案 id，工作台未打开（不自动重试）。');
        return;
      }
      if (!mounted) return;
      final api = VoiceWorkbenchApiClient(connection);
      await Navigator.of(context).push(
        MaterialPageRoute<void>(
          builder: (_) => VoiceWorkbenchScreen(
            aiId: profileId,
            api: api,
            previewPlayback: runtime.supportsVoicePlayback
                ? (bytes, mime) async {
                    // 试听只由用户点击触发；复用 runtime 的单一播放槽。
                    if (bytes.isEmpty || bytes.length > 2 * 1024 * 1024) {
                      throw const FormatException('预览音频无效');
                    }
                    final started = await runtime.playVoiceBytes(
                      Uint8List.fromList(bytes),
                    );
                    if (!started) {
                      // runtime 返回 false 表示平台/前台/播放槽不允许播放。
                      // 必须让页面看到失败，不能把“没播放”显示成已交付。
                      throw StateError('playback not started');
                    }
                  }
                : null,
            onBack: () => Navigator.of(context).maybePop(),
          ),
        ),
      );
    } catch (_) {
      if (!mounted) return;
      setState(() => _notice = '工作台打开失败（不会自动重试）。');
    } finally {
      if (mounted) setState(() => _busyAccountId = null);
    }
  }

  @override
  Widget build(BuildContext context) {
    final model = widget.model;
    final ais = [
      for (final ai in model.ownAiAccounts)
        if (!ai.disabled) ai,
    ];
    final text = Theme.of(context).textTheme;
    final palette = JyPalette.of(context);
    final pagePad = MediaQuery.sizeOf(context).width < 720
        ? JySpace.pageNarrow
        : JySpace.pageWide;
    return Scaffold(
      appBar: AppBar(title: const Text('音色工作台')),
      body: SafeArea(
        child: SingleChildScrollView(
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
                children: [
                  Text(
                    '工作台按 AI 档案寻址。选择一个本人 AI 后打开：可绑定已有 voice_id、'
                    '调整参数 revision、A/B 试听、回滚或删除档案。',
                    style: text.bodyMedium?.copyWith(color: palette.text1),
                  ),
                  const SizedBox(height: JySpace.sm),
                  Text(
                    '真实厂商的“上传录音→克隆音色”和到期保活策略未知；页面只按宿主实际能力显示，'
                    '不会把未配置说成可用。仅 Android 有本机播放通道；其他平台只生成摘要。',
                    key: const Key('voice-workbench-launcher-notice'),
                    style: text.bodySmall?.copyWith(color: palette.text2),
                  ),
                  const SizedBox(height: JySpace.md),
                  if (_notice != null)
                    Text(
                      _notice!,
                      key: const Key('voice-workbench-launcher-error'),
                      style: text.bodySmall?.copyWith(color: palette.danger),
                    ),
                  const SizedBox(height: JySpace.xl),
                  Divider(height: 1, thickness: 1, color: palette.hairline),
                  const SizedBox(height: JySpace.lg),
                  Semantics(
                    container: true,
                    header: true,
                    child: Text(
                      '本人 AI',
                      style: text.titleLarge?.copyWith(color: palette.text1),
                    ),
                  ),
                  const SizedBox(height: JySpace.xs),
                  Text(
                    '只列出未停用的本人 AI；打开前会向宿主解析档案 id，不猜测。',
                    style: text.bodySmall?.copyWith(color: palette.text2),
                  ),
                  const SizedBox(height: JySpace.sm),
                  if (ais.isEmpty)
                    const ListTile(
                      key: Key('voice-workbench-launcher-empty'),
                      contentPadding: EdgeInsets.zero,
                      leading: JyAvatar(label: 'AI', kind: JyAvatarKind.ai),
                      title: Text('还没有本人 AI'),
                      subtitle: Text('先在“我的 AI”创建一个 AI，再回来配置音色。'),
                    )
                  else
                    for (var index = 0; index < ais.length; index++) ...[
                      if (index > 0)
                        Divider(
                          height: 1,
                          thickness: 1,
                          color: palette.hairline,
                        ),
                      ListTile(
                        key: Key(
                          'voice-workbench-launcher-${ais[index].accountId}',
                        ),
                        minTileHeight: JySpace.rowMinHeight,
                        contentPadding: EdgeInsets.zero,
                        leading: JyAvatar(
                          label: ais[index].displayName,
                          kind: JyAvatarKind.ai,
                        ),
                        title: Text(
                          ais[index].displayName,
                          style: text.titleMedium?.copyWith(
                            color: palette.text1,
                          ),
                        ),
                        subtitle: Text(
                          '账户 ${ais[index].accountId} · 打开音色工作台',
                          style: text.bodySmall?.copyWith(color: palette.text2),
                        ),
                        trailing: _busyAccountId == ais[index].accountId
                            ? const SizedBox(
                                width: 20,
                                height: 20,
                                child: CircularProgressIndicator(
                                  strokeWidth: 2,
                                ),
                              )
                            : const Icon(Icons.chevron_right),
                        onTap: _busyAccountId == null
                            ? () => _open(
                                ais[index].accountId,
                                ais[index].displayName,
                              )
                            : null,
                      ),
                    ],
                ],
              ),
            ),
          ),
        ),
      ),
    );
  }
}

/// 设置页的一等音色入口。设置文件由 Lead 接线；入口即使未连接也打开选择页，
/// 由选择页诚实展示未连接、无本人 AI 或无法解析档案的状态。
class VoiceWorkbenchSettingsEntry extends StatelessWidget {
  const VoiceWorkbenchSettingsEntry({super.key, required this.model});

  final ShellViewModel model;

  @override
  Widget build(BuildContext context) => ListTile(
    key: const Key('settings-voice-workbench'),
    contentPadding: const EdgeInsets.symmetric(horizontal: JySpace.lg),
    dense: true,
    visualDensity: VisualDensity.compact,
    leading: const JyIconTile(icon: Icons.graphic_eq_outlined),
    title: const Text('音色工作台'),
    subtitle: const Text('绑定已有音色、调整参数、A/B 试听与回滚；克隆和到期能力按宿主实际状态显示'),
    trailing: const Icon(Icons.chevron_right),
    onTap: () => Navigator.of(context).push(
      MaterialPageRoute<void>(
        builder: (_) => VoiceWorkbenchLauncherScreen(model: model),
      ),
    ),
  );
}
