import 'dart:convert';

import 'package:flutter/services.dart';
import 'package:material_ui/material_ui.dart';

import '../../app/runtime.dart';
import '../../app/shell_view_model.dart';
import '../../ui/ui.dart';
import 'street3d_quality.dart';
import 'street3d_telemetry.dart';

/// R3/W6 developer diagnostics for the 3D street: the opt-in 1 Hz capture
/// switch, the current explicit quality tier, the latest stats window and a
/// sanitized copy-to-clipboard export. It never shows account ids, names,
/// real space ids, URLs or model ids — only counters and tier facts.
class Street3DPerfScreen extends StatefulWidget {
  const Street3DPerfScreen({super.key, required this.model, this.telemetry});

  final ShellViewModel model;
  final Street3DTelemetryController? telemetry;

  @override
  State<Street3DPerfScreen> createState() => _Street3DPerfScreenState();
}

class _Street3DPerfScreenState extends State<Street3DPerfScreen> {
  Street3DTelemetryController get _telemetry =>
      widget.telemetry ?? Street3DTelemetryController.instance;

  ClientRuntime? get _runtime =>
      widget.model is ClientRuntime ? widget.model as ClientRuntime : null;

  bool _capture = false;
  Street3DQuality _quality = street3dDefaultQuality;

  @override
  void initState() {
    super.initState();
    _capture = _runtime?.street3dPerfCapture ?? false;
    _quality = _runtime?.street3dQuality ?? street3dDefaultQuality;
    _telemetry.addListener(_onTelemetry);
  }

  @override
  void dispose() {
    _telemetry.removeListener(_onTelemetry);
    super.dispose();
  }

  void _onTelemetry() {
    if (mounted) setState(() {});
  }

  Future<void> _setCapture(bool value) async {
    final runtime = _runtime;
    if (runtime == null) return;
    await runtime.setStreet3dPerfCapture(value);
    if (mounted) setState(() => _capture = value);
  }

  Future<void> _copyExport() async {
    final text = const JsonEncoder.withIndent('  ')
        .convert(_telemetry.toExportJson());
    await Clipboard.setData(ClipboardData(text: text));
    if (!mounted) return;
    ScaffoldMessenger.of(context).showSnackBar(
      const SnackBar(content: Text('已复制脱敏采集 JSON（仅计数与档位）')),
    );
  }

  String _ms(double? value) => value == null ? '—' : '${value.toStringAsFixed(1)} ms';
  String _num(double? value, [int digits = 1]) =>
      value == null ? '—' : value.toStringAsFixed(digits);

  @override
  Widget build(BuildContext context) {
    final palette = JyPalette.of(context);
    final text = Theme.of(context).textTheme;
    final latest = _telemetry.latest;
    final window = latest?.window;
    final profile = latest?.profile;
    final assets = latest?.assets;
    final actions = latest?.actions;
    final canChange = _runtime != null;
    return Scaffold(
      appBar: AppBar(title: const Text('3D 性能诊断')),
      body: SafeArea(
        child: ListView(
          padding: const EdgeInsets.fromLTRB(
            JySpace.pageNarrow,
            JySpace.sm,
            JySpace.pageNarrow,
            JySpace.xxl,
          ),
          children: [
            Padding(
              padding: const EdgeInsets.symmetric(horizontal: JySpace.xs),
              child: Text(
                '只读诊断。采集只在进入 3D 街区（在线或离线自宅）时生效，每秒回传一个窗口；导出只含脱敏计数与档位，不含账号、昵称、空间或模型标识。',
                style: text.bodySmall?.copyWith(color: palette.text3),
              ),
            ),
            const SizedBox(height: JySpace.sm),
            JyGroup(
              children: [
                SwitchListTile(
                  key: const Key('street3d-capture-toggle'),
                  title: const Text('开启 3D 性能采集'),
                  subtitle: const Text(
                    'statsIntervalMs=1000；正式包默认关闭，按需开启后重新进入 3D 街区',
                  ),
                  value: _capture,
                  onChanged: canChange ? _setCapture : null,
                ),
                ListTile(
                  key: const Key('street3d-perf-quality'),
                  title: const Text('当前画质档'),
                  subtitle: Text(
                    canChange
                        ? '${_quality.detail}；固定渲染比例，不自动降分辨率'
                        : '${_quality.detail}（当前环境无法读取本机偏好）',
                  ),
                  trailing: Text(_quality.label),
                ),
              ],
            ),
            const JySectionHeader(title: '最近采集窗口'),
            if (latest == null)
              Padding(
                key: const Key('street3d-perf-empty'),
                padding: const EdgeInsets.symmetric(horizontal: JySpace.xs),
                child: Text(
                  '尚无采集窗口。开启采集后进入 3D 街区（或离线自宅），再回到这里查看；旧页面没有 v1.8 window 块时只显示 fps/frameMs。',
                  style: text.bodySmall?.copyWith(color: palette.text3),
                ),
              )
            else
              JyGroup(
                children: [
                  _row('窗口', '第 ${window?.windowSeq ?? 0} 个 · 段 ${window?.segment ?? 0} · 保留 ${_telemetry.windows.length}/${_telemetry.limit}'),
                  _row('模式', latest.mode),
                  _row(
                    '绘制帧 / 墙钟',
                    window == null
                        ? '—（旧页面无 window 块）'
                        : '${window.frames} 帧 / ${window.durationMs} ms',
                  ),
                  _row('FPS（页面）', latest.fps.toStringAsFixed(1)),
                  if (window != null) ...[
                    _row('提交间隔 P50 / P95 / P99', '${_num(window.p50Ms)} / ${_num(window.p95Ms)} / ${_num(window.p99Ms)} ms'),
                    _row('1% low', window.low1Fps == null ? '样本不足（${window.low1Unavailable ?? '—'}）' : '${window.low1Fps!.toStringAsFixed(2)} fps（最慢 1% 均值 ${_num(window.slow1MeanMs)} ms）'),
                    _row('CPU 步进 均值 / 峰值', '${_num(window.cpuStepMeanMs)} / ${_num(window.cpuStepPeakMs)} ms'),
                    _row('draw calls 均值 / 峰值', '${_num(window.callsMean)} / ${window.callsPeak}'),
                    _row('triangles / geometries / textures', '${window.triangles} / ${window.geometries} / ${window.textures}'),
                    _row('丢间隔', '${window.dropped}'),
                  ],
                  if (latest.heapUsedMb != null)
                    _row('JS 堆', '${latest.heapUsedMb!.toStringAsFixed(1)} MB'),
                  if (profile != null)
                    _row(
                      '生效画质',
                      '${profile.quality}（profile v${profile.profileVersion}）· 自适应 ${profile.adaptiveResolution ? '开' : '关'} · 像素比 ${_num(profile.pixelRatio, 2)} · 比例 ${_num(profile.renderScale, 2)} · 缓冲 ${profile.bufferWidth}×${profile.bufferHeight} · 抗锯齿 ${profile.antialias ? '开' : '关'} · 阴影 ${profile.shadowMapSize}²',
                    ),
                  if (assets != null)
                    _row(
                      '室内资产',
                      '${assets.mode} · shell ${assets.shellReady ? '就绪' : '未就绪'} · 当前区 ${assets.currentCellReady ? '就绪' : '未就绪'} · 已载 ${assets.loadedCells} 区 · 门叶 ${assets.doorLeaves} · 可见角色 ${assets.visibleActors} · VRM ${assets.vrmInstances}',
                    ),
                  if (latest.milestones.isNotEmpty)
                    _row(
                      '内容里程碑',
                      [
                        if (latest.milestones['pageReadyMs'] != null) 'ready ${_ms(latest.milestones['pageReadyMs'])}',
                        if (latest.milestones['homeReceivedMs'] != null) '收到 home ${_ms(latest.milestones['homeReceivedMs'])}',
                        if (latest.milestones['shellAttachedMs'] != null) 'shell ${_ms(latest.milestones['shellAttachedMs'])}',
                        if (latest.milestones['cellAttachedMs'] != null) '当前区 ${_ms(latest.milestones['cellAttachedMs'])}',
                        if (latest.milestones['firstContentSubmitMs'] != null) '首个真实内容帧 ${_ms(latest.milestones['firstContentSubmitMs'])}',
                        if (latest.milestones['interactiveReadyMs'] != null) '可操作 ${_ms(latest.milestones['interactiveReadyMs'])}',
                      ].join(' · '),
                    ),
                  if (actions != null)
                    _row(
                      '动作往返（页面侧诊断）',
                      '提交 ${actions.submitted} · 回执 ${actions.applied} · 失败/淘汰 ${actions.failed} · 待回 ${actions.pending}'
                      '${actions.samples.isEmpty ? '' : ' · 样本 ${actions.samples.map((s) => '${s.kind} ${s.ms.toStringAsFixed(0)}ms').join('、')}'}',
                    ),
                ],
              ),
            const SizedBox(height: JySpace.md),
            Wrap(
              spacing: JySpace.sm,
              runSpacing: JySpace.sm,
              children: [
                FilledButton.tonalIcon(
                  key: const Key('street3d-export-copy'),
                  onPressed: _telemetry.windows.isEmpty ? null : _copyExport,
                  icon: const Icon(Icons.copy_all_outlined),
                  label: const Text('复制脱敏采集 JSON'),
                ),
                TextButton(
                  key: const Key('street3d-export-clear'),
                  onPressed: _telemetry.windows.isEmpty
                      ? null
                      : () {
                          _telemetry.clear();
                          setState(() {});
                        },
                  child: const Text('清空内存缓冲'),
                ),
              ],
            ),
            const SizedBox(height: JySpace.sm),
            Padding(
              padding: const EdgeInsets.symmetric(horizontal: JySpace.xs),
              child: Text(
                '30 fps 验收口径：活动窗口 1000 × Σframes / ΣdurationMs（只计 running 窗口）；1% low 仅在样本 ≥100 个间隔时给出，样本不足显示为 —。页面侧动作往返不是双机主指标；中端 Android 真机 30 fps、双机动作 P95、PSS 与温升仍待真机采集。',
                style: text.bodySmall?.copyWith(color: palette.text3),
              ),
            ),
          ],
        ),
      ),
    );
  }

  Widget _row(String label, String value) => ListTile(
    dense: true,
    visualDensity: VisualDensity.compact,
    title: Text(label),
    subtitle: Text(value),
  );
}
