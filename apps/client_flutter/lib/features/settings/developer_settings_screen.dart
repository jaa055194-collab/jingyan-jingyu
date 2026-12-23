import 'dart:io';

import 'package:material_ui/material_ui.dart';

import '../../app/runtime.dart';
import '../../app/shell_view_model.dart';
import '../../net/attachment_api.dart';
import '../../net/local_model_api.dart';
import '../../net/model_diagnostics_api.dart';
import '../../net/owner_ai_direct_api.dart';
import '../../net/owner_ai_readiness_api.dart';
import '../../net/search_api.dart';
import '../../net/voice_call_api.dart';
import '../../net/world_api.dart';
import '../../ui/ui.dart';
import '../ai_config/ai_config_panel.dart';
import '../ai_config/model_diagnostics_screen.dart';
import '../attachments/attachments_list_screen.dart';
import '../attachments/attachments_screen.dart';
import '../diagnostics/module_test_panel.dart';
import '../model_center/android_local_model_controller.dart';
import '../model_center/android_local_model_screen.dart';
import '../model_center/local_model_settings_screen.dart';
import '../search/search_screen.dart';
import '../voice/voice_call_list_screen.dart';
import '../voice/voice_workbench_launcher.dart';
import '../world/street3d_perf_screen.dart';
import '../world/world_status_screen.dart';
import 'ai_config_route.dart';
import 'model_hub_route.dart';
import 'settings_screen.dart';

/// Diagnostic and configuration entries moved off the short Settings page.
///
/// Every row keeps the key and behavior it had in Settings: same reads, same
/// writes, same honest unbound/unknown states. The page itself is a route, so
/// system back returns to Settings with its scroll position.
class DeveloperSettingsScreen extends StatelessWidget {
  const DeveloperSettingsScreen({super.key, required this.model});

  final ShellViewModel model;

  @override
  Widget build(BuildContext context) => Scaffold(
    appBar: AppBar(title: const Text('开发者')),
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
              '以下入口沿用原有功能与行为；只读检查不代表可用、已授权或已清理。',
              style: Theme.of(context).textTheme.bodySmall
                  ?.copyWith(color: JyPalette.of(context).text3),
            ),
          ),
          const JySectionHeader(title: '只读检查'),
          JyGroup(
            children: [
              _entry(
                context,
                key: const Key('open-module-test'),
                icon: Icons.monitor_heart_outlined,
                title: '模块测试与性能探针',
                subtitle: '列出已接入模块，并测量本机帧率/帧耗时与内存（显存需真机原生工具）',
                onTap: () => Navigator.of(context).push(
                  MaterialPageRoute<void>(
                    builder: (_) => Scaffold(
                      appBar: AppBar(title: const Text('模块测试与性能探针')),
                      body: const ModuleTestPanel(),
                    ),
                  ),
                ),
              ),
              _entry(
                context,
                key: const Key('open-street3d-perf'),
                icon: Icons.speed_outlined,
                title: '3D 性能诊断',
                subtitle: '查看/开启 3D 每秒采集、当前画质档与最近窗口；仅导出脱敏计数（R3/W6）',
                onTap: () => Navigator.of(context).push(
                  MaterialPageRoute<void>(
                    builder: (_) => Street3DPerfScreen(model: model),
                  ),
                ),
              ),
              _entry(
                context,
                key: const Key('open-world-status'),
                icon: Icons.public_outlined,
                title: '世界状态',
                subtitle: '只读查看世界布局/在场/形象的安全元数据；未知如实标注',
                onTap: () {
                  final runtime = model;
                  final connection = runtime is ClientRuntime
                      ? runtime.connection
                      : null;
                  final load = connection == null
                      ? null
                      : (String spaceId) => WorldStatusScreen.loadFrom(
                          WorldApi(connection),
                          spaceId,
                        );
                  Navigator.of(context).push(
                    MaterialPageRoute<void>(
                      builder: (_) => WorldStatusScreen(
                        load: load,
                        publicVrmService: runtime is ClientRuntime ? runtime.publicVrm : null,
                      ),
                    ),
                  );
                },
              ),
              SwitchListTile(
                key: const Key('toggle-my-attachments-new-entry'),
                contentPadding: const EdgeInsets.symmetric(
                  horizontal: JySpace.lg,
                ),
                dense: true,
                visualDensity: VisualDensity.compact,
                title: const Text('普通入口使用新版「我的附件」'),
                subtitle: const Text(
                  '开：设置→「我的附件」打开新版列表（预览/隐藏/撤销/下载卡/保存分享，与旧入口共用 A1 可见性）；'
                  '关：普通入口退回旧「附件列表」。设备级偏好，仅影响本机入口，不改服务端数据。',
                ),
                value: model.myAttachmentsNewEntry,
                // No `model.busy` gate here: this page is also rendered by test
                // doubles that implement ShellViewModel through noSuchMethod, and
                // the switch only writes a device-local entry preference.
                onChanged: model.setMyAttachmentsNewEntry,
              ),
              _entry(
                context,
                key: const Key('open-attachments-list'),
                icon: Icons.attach_file_outlined,
                title: '附件列表',
                subtitle: '只读列出当前账号附件元数据；不显示正文或文件字节，不清理不删除',
                onTap: () {
                  final runtime = model;
                  final connection = runtime is ClientRuntime
                      ? runtime.connection
                      : null;
                  AttachmentLister? listAttachments;
                  if (connection != null) {
                    final api = AttachmentApi(connection);
                    listAttachments =
                        ({
                          String? conversationId,
                          required int limit,
                          DateTime? before,
                        }) => api.listAttachments(
                          conversationId: conversationId,
                          limit: limit,
                          before: before,
                        );
                  }
                  Navigator.of(context).push(
                    MaterialPageRoute<void>(
                      builder: (_) => AttachmentsListScreen(
                        listAttachments: listAttachments,
                      ),
                    ),
                  );
                },
              ),
              _entry(
                context,
                key: const Key('open-attachment-viewer'),
                icon: Icons.description_outlined,
                title: '附件元数据',
                subtitle: '按显式输入的 attachmentId 只读查看单条元数据；不显示正文或文件字节',
                onTap: () {
                  final runtime = model;
                  final connection = runtime is ClientRuntime
                      ? runtime.connection
                      : null;
                  Future<AttachmentMetadata> Function(String attachmentId)?
                  readAttachment;
                  if (connection != null) {
                    final api = AttachmentApi(connection);
                    readAttachment = api.readAttachment;
                  }
                  Navigator.of(context).push(
                    MaterialPageRoute<void>(
                      builder: (_) =>
                          AttachmentsScreen(readAttachment: readAttachment),
                    ),
                  );
                },
              ),
              _entry(
                context,
                key: const Key('open-voice-workbench'),
                icon: Icons.graphic_eq_outlined,
                title: '音色工作台',
                subtitle:
                    '为本人 AI 绑定已有音色、调整参数 revision、A/B 试听、回滚或删除档案；'
                    '厂商克隆与到期保活未接入时如实标注，不伪造可用。',
                onTap: () => Navigator.of(context).push(
                  MaterialPageRoute<void>(
                    builder: (_) => VoiceWorkbenchLauncherScreen(model: model),
                  ),
                ),
              ),
              _entry(
                context,
                key: const Key('open-voice-call-list'),
                icon: Icons.call_outlined,
                title: '语音通话列表',
                subtitle: '只读列出当前账号发起的通话元数据；不接听、不播放、不显示转写正文',
                onTap: () {
                  final runtime = model;
                  final connection = runtime is ClientRuntime
                      ? runtime.connection
                      : null;
                  VoiceCallLister? listCalls;
                  if (connection != null) {
                    final api = VoiceCallApi(connection);
                    listCalls =
                        ({
                          String? status,
                          required int limit,
                          DateTime? before,
                        }) => api.listCalls(
                          status: status,
                          limit: limit,
                          before: before,
                        );
                  }
                  Navigator.of(context).push(
                    MaterialPageRoute<void>(
                      builder: (_) => VoiceCallListScreen(listCalls: listCalls),
                    ),
                  );
                },
              ),
              _entry(
                context,
                key: const Key('open-ai-config'),
                icon: Icons.fact_check_outlined,
                title: 'AI 运行配置体检',
                subtitle: '只读查看人格/绑定/预算/provider 配置元数据；不等于模型可用或已授权',
                onTap: () {
                  final runtime = model;
                  final connection = runtime is ClientRuntime
                      ? runtime.connection
                      : null;
                  final owner = model.connectedAccountId;
                  final owned = <String>[
                    for (final ai in model.ownAiAccounts)
                      if (!ai.disabled) ai.accountId,
                  ];
                  final canLoad = connection != null && owner != null;
                  final loadForAccount = canLoad
                      ? (String aiAccountId) => AiConfigPanel.resolveAndLoad(
                          OwnerAiDirectApi(connection),
                          OwnerAiReadinessApi(connection),
                          aiAccountId: aiAccountId,
                          expectedOwnerAccountId: owner,
                        )
                      : null;
                  Navigator.of(context).push(
                    MaterialPageRoute<void>(
                      builder: (_) => AiConfigPanel(
                        loadForAccount: loadForAccount,
                        ownedAiAccountIds: canLoad ? owned : const <String>[],
                      ),
                    ),
                  );
                },
              ),
              _entry(
                context,
                key: const Key('open-model-diagnostics'),
                icon: Icons.insights_outlined,
                title: '模型能力与预算诊断',
                subtitle:
                    '只读查看已保存 provider 的模型目录、今日用量（pending 标为未知）与 7 日趋势；'
                    '需主动请求，不自动重试，不写绑定或预算',
                onTap: () => Navigator.of(context).push(
                  MaterialPageRoute<void>(
                    builder: (_) {
                      final runtime = model;
                      final connection =
                          runtime is ClientRuntime &&
                              runtime.authenticated &&
                              !runtime.locked
                          ? runtime.connection
                          : null;
                      final api = connection == null
                          ? null
                          : ModelDiagnosticsApi(connection);
                      // Profile ids are not account ids; the page does not infer one.
                      return ModelDiagnosticsScreen(
                        session: api == null ? null : model,
                        readCatalog: api?.readModelCatalog,
                        readTodayUsage: api?.readTodayUsage,
                        readRolling7Trend: api?.readRolling7Trend,
                        readBudget: api?.readBudget,
                      );
                    },
                  ),
                ),
              ),
              _entry(
                context,
                key: const Key('open-lifecycle-status'),
                icon: Icons.storage_outlined,
                title: '配额与生命周期状态',
                subtitle: '只读查看当前账号配额与生命周期对象清点；不代表可用或已授权',
                onTap: () {
                  Navigator.of(context).push(
                    MaterialPageRoute<void>(
                      builder: (_) => ListenableBuilder(
                        listenable: model,
                        builder: (_, _) =>
                            SettingsScreen.lifecycleScreenFor(model),
                      ),
                    ),
                  );
                },
              ),
              _entry(
                context,
                key: const Key('open-message-search'),
                icon: Icons.manage_search_outlined,
                title: '消息搜索',
                subtitle: '按关键词分域搜索会话、消息、文件、链接、收藏与动态；不建立客户端索引，不保证覆盖全部历史',
                onTap: () => Navigator.of(context).push(
                  MaterialPageRoute<void>(
                    builder: (_) {
                      final runtime = model;
                      final connection =
                          runtime is ClientRuntime &&
                              runtime.authenticated &&
                              !runtime.locked
                          ? runtime.connection
                          : null;
                      Future<void> openConversation(String id) async {
                        if (runtime is! ClientRuntime) return;
                        final opened = await runtime.openSearchConversation(
                          conversationId: id,
                        );
                        if (!opened) {
                          throw StateError('search target unavailable');
                        }
                      }

                      Future<void> openHit(SearchHit hit) async {
                        if (runtime is! ClientRuntime) return;
                        final bool opened;
                        switch (hit) {
                          case MessageHit():
                            opened = await runtime.openSearchHit(
                              conversationId: hit.conversationId,
                              messageId: hit.messageId,
                              seq: hit.seq,
                            );
                          case LinkHit():
                            opened = await runtime.openSearchHit(
                              conversationId: hit.conversationId,
                              messageId: hit.messageId,
                              seq: hit.seq,
                            );
                          case FavoriteHit(
                                :final conversationId,
                                :final messageId,
                              )
                              when hit.hasSourceMessage:
                            opened = await runtime.openSearchHit(
                              conversationId: conversationId!,
                              messageId: messageId!,
                              seq: 0,
                            );
                          default:
                            throw StateError('unsupported search hit');
                        }
                        if (!opened) throw StateError('search target unavailable');
                      }

                      return SearchScreen(
                        search: connection == null
                            ? null
                            : SearchApi(connection).searchMessages,
                        session: connection == null ? null : model,
                        onOpenConversation: openConversation,
                        onOpenHit: openHit,
                        closeOnOpen: true,
                      );
                    },
                  ),
                ),
              ),
            ],
          ),
          const JySectionHeader(title: '修改配置'),
          JyGroup(
            children: [
              _entry(
                context,
                key: const Key('open-model-hub'),
                icon: Icons.hub_outlined,
                title: '模型接入',
                subtitle: '查看 Provider 与当前绑定，分别配置 chat、chatFast 和 imageGen',
                onTap: () => openModelHub(context, model),
              ),
              _entry(
                context,
                key: const Key('open-ai-config-write'),
                icon: Icons.edit_note_outlined,
                title: 'AI 运行配置',
                subtitle: '编辑人格/Provider/聊天绑定/预算；api_key 遮蔽输入，绝不明文回显',
                onTap: () => openAiConfigEditor(context, model),
              ),
              _entry(
                context,
                key: const Key('open-local-model'),
                icon: Icons.memory_outlined,
                title: '本机小模型',
                subtitle: '登记并切换到本机 OpenAI 兼容模型；更换或卸载只改绑定',
                onTap: () {
                  final runtime = model;
                  final connection =
                      runtime is ClientRuntime &&
                          runtime.authenticated &&
                          !runtime.locked
                      ? runtime.connection
                      : null;
                  Navigator.of(context).push(
                    MaterialPageRoute<void>(
                      builder: (_) => LocalModelSettingsScreen(
                        api: connection == null
                            ? null
                            : LocalModelApi(connection),
                      ),
                    ),
                  );
                },
              ),
              if (Platform.isAndroid)
                _entry(
                  context,
                  key: const Key('open-android-local-model'),
                  icon: Icons.download_for_offline_outlined,
                  title: '手机本机模型',
                  subtitle: '内置 llama.cpp；按需下载并校验 GGUF，供本机私聊使用',
                  onTap: () => Navigator.of(context).push(
                    MaterialPageRoute<void>(
                      builder: (_) => AndroidLocalModelScreen(
                        controller: AndroidLocalModelController.shared,
                      ),
                    ),
                  ),
                ),
            ],
          ),
        ],
      ),
    ),
  );

  Widget _entry(
    BuildContext context, {
    required Key key,
    required IconData icon,
    required String title,
    required String subtitle,
    required VoidCallback onTap,
  }) => ListTile(
    key: key,
    contentPadding: const EdgeInsets.symmetric(horizontal: JySpace.lg),
    dense: true,
    visualDensity: VisualDensity.compact,
    leading: JyIconTile(icon: icon),
    title: Text(title),
    subtitle: Text(subtitle),
    trailing: const Icon(Icons.chevron_right),
    onTap: onTap,
  );
}
