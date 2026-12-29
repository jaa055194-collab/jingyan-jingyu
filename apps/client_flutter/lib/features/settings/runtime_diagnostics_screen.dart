import 'package:material_ui/material_ui.dart';

import '../../ui/ui.dart';
import '../diagnostics/runtime_diagnostics.dart';

class RuntimeDiagnosticsScreen extends StatelessWidget {
  const RuntimeDiagnosticsScreen({super.key, required this.diagnostics});

  final RuntimeDiagnostics diagnostics;

  static String _message(DiagnosticUpload result) => switch (result) {
    DiagnosticUpload.sent => '鲸言宿主已确认收到这批日志。',
    DiagnosticUpload.empty => '当前账号没有待上传的日志。',
    DiagnosticUpload.offline => '请先解锁并连接已登录的鲸言宿主。',
    DiagnosticUpload.unsupported => '当前宿主尚未提供日志接口，日志已保留在本机。',
    DiagnosticUpload.failed => '本次上传未获确认，日志已保留在本机。',
    DiagnosticUpload.cancelled => '上传已取消。',
    DiagnosticUpload.busy => '正在上传，请稍候。',
  };

  Future<void> _upload(BuildContext context) async {
    final result = await diagnostics.uploadOnce();
    if (!context.mounted || result == DiagnosticUpload.cancelled) return;
    ScaffoldMessenger.of(context)
        .showSnackBar(SnackBar(content: Text(_message(result))));
  }

  @override
  Widget build(BuildContext context) => Scaffold(
    appBar: AppBar(title: const Text('运行日志')),
    body: SafeArea(
      child: ListenableBuilder(
        listenable: diagnostics,
        builder: (context, _) => ListView(
          padding: const EdgeInsets.all(JySpace.lg),
          children: [
            const Text(
              '日志帮助定位启动、连接和界面异常。只记录本机时间、模块、版本、错误码、耗时和发生异常的功能区域，时间不会上传给宿主。',
            ),
            const SizedBox(height: JySpace.md),
            const Text(
              '不记录聊天内容、文件、密钥、请求正文或完整错误堆栈。日志在本机加密保留最多 7 天，宿主收到后保留 14 天。',
            ),
            const SizedBox(height: JySpace.lg),
            if (diagnostics.failed)
              const Text('本机安全存储或应用版本不可用。已暂停记录与上传，未保存的设置请在重启后核对。')
            else if (!diagnostics.ready)
              const LinearProgressIndicator()
            else ...[
              JyGroup(
                children: [
                  SwitchListTile(
                    key: const Key('diagnostics-recording'),
                    title: const Text('记录运行日志'),
                    subtitle: const Text('关闭后停止新增，已有日志仍按上传设置处理。'),
                    value: diagnostics.recording,
                    onChanged: diagnostics.setRecording,
                  ),
                  SwitchListTile(
                    key: const Key('diagnostics-automatic'),
                    title: const Text('自动上传'),
                    subtitle: const Text('只上传当前账号在此宿主下的日志。未登录时的记录仅保留在本机。'),
                    value: diagnostics.automatic,
                    onChanged: diagnostics.setAutomatic,
                  ),
                ],
              ),
              const SizedBox(height: JySpace.lg),
              FilledButton.icon(
                key: const Key('diagnostics-upload-once'),
                icon: const Icon(Icons.cloud_upload_outlined),
                label: Text(diagnostics.busy ? '正在上传…' : '手动上传一次'),
                onPressed: diagnostics.busy || !diagnostics.online
                    ? null
                    : () => _upload(context),
              ),
              const SizedBox(height: JySpace.md),
              Text(
                !diagnostics.online
                    ? '请先解锁并连接已登录的鲸言宿主。'
                    : '仅发送一批待上传日志，最多 50 条。不会修改自动上传设置。',
              ),
              if (diagnostics.lastUpload case final result?) ...[
                const SizedBox(height: JySpace.md),
                Text(_message(result)),
              ],
            ],
          ],
        ),
      ),
    ),
  );
}
