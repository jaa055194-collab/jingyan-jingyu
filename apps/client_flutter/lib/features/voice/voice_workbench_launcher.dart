/// 音色工作台入口（阶段七，FR-31）。
///
/// 工作台按“AI 档案 id”寻址，而设置页只有本人 AI 账户列表；本页先让用户选
/// 一个本人 AI，再经既有 `OwnerAiDirectApi.registerOrResolve` 解析出档案 id，
/// 然后打开 [VoiceWorkbenchScreen]。解析失败/未接线都诚实提示，不猜测 id。
library;

import 'dart:typed_data';

import 'package:material_ui/material_ui.dart';

import '../../app/runtime.dart';
import '../../app/shell_view_model.dart';
import '../../net/voice_workbench_api.dart';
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
            previewPlayback: (bytes, mime) async {
              // 试听只由用户点击触发；这里复用 runtime 的单一播放槽，长度有界。
              if (bytes.isEmpty || bytes.length > 2 * 1024 * 1024) return;
              await runtime.playVoiceBytes(Uint8List.fromList(bytes));
            },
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
    return Scaffold(
      appBar: AppBar(title: const Text('音色工作台')),
      body: ListView(
        padding: const EdgeInsets.all(16),
        children: [
          Text(
            '工作台按 AI 档案寻址。选择一个本人 AI 后打开：可绑定已有 voice_id、'
            '调整参数 revision、A/B 试听、回滚或删除档案。',
            style: text.bodyMedium,
          ),
          const SizedBox(height: 8),
          Text(
            '真实厂商的“上传录音→克隆音色”和到期保活策略未知；页面只按宿主实际能力显示，'
            '不会把未配置说成可用。',
            key: const Key('voice-workbench-launcher-notice'),
            style: text.bodySmall,
          ),
          const SizedBox(height: 12),
          if (_notice != null)
            Text(
              _notice!,
              key: const Key('voice-workbench-launcher-error'),
              style: text.bodySmall?.copyWith(
                color: Theme.of(context).colorScheme.error,
              ),
            ),
          if (ais.isEmpty)
            const ListTile(
              key: Key('voice-workbench-launcher-empty'),
              contentPadding: EdgeInsets.zero,
              leading: Icon(Icons.info_outline),
              title: Text('还没有本人 AI'),
              subtitle: Text('先在“我的 AI”创建一个 AI，再回来配置音色。'),
            )
          else
            for (final ai in ais)
              ListTile(
                key: Key('voice-workbench-launcher-${ai.accountId}'),
                contentPadding: EdgeInsets.zero,
                leading: const Icon(Icons.record_voice_over_outlined),
                title: Text(ai.displayName),
                subtitle: Text('账户 ${ai.accountId} · 打开音色工作台'),
                trailing: _busyAccountId == ai.accountId
                    ? const SizedBox(
                        width: 20,
                        height: 20,
                        child: CircularProgressIndicator(strokeWidth: 2),
                      )
                    : const Icon(Icons.chevron_right),
                onTap: _busyAccountId == null
                    ? () => _open(ai.accountId, ai.displayName)
                    : null,
              ),
        ],
      ),
    );
  }
}
