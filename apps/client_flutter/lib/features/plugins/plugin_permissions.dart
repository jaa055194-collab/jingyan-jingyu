/// 插件分发层权限 scope 的中文标签、说明与风险级别。
///
/// scope 来自插件方案 v3 §5 / 能力桥方法目录（`chat.send`、`message.read` 等）。
/// UI 只展示声明与文案，不把“声明了权限”表述成“已授权生效”或“已隔离”。
library;

/// 权限风险级别。
enum PluginPermissionRisk { low, medium, high }

/// 权限风险级别的中文标签。
String pluginPermissionRiskLabel(PluginPermissionRisk risk) => switch (risk) {
  PluginPermissionRisk.low => '低风险',
  PluginPermissionRisk.medium => '中风险',
  PluginPermissionRisk.high => '高风险',
};

/// 单个权限 scope 的展示信息。
class PluginPermissionInfo {
  const PluginPermissionInfo({
    required this.label,
    required this.description,
    required this.risk,
  });

  final String label;
  final String description;
  final PluginPermissionRisk risk;

  String get riskLabel => pluginPermissionRiskLabel(risk);
}

const PluginPermissionInfo _unknown = PluginPermissionInfo(
  label: '未识别的权限',
  description: '此版本界面未收录该 scope 的说明；请仅在你信任插件来源时安装。',
  risk: PluginPermissionRisk.high,
);

/// 已知 scope -> 展示信息。
const Map<String, PluginPermissionInfo> pluginPermissionCatalog = {
  'host': PluginPermissionInfo(
    label: '宿主基础能力',
    description: '读取宿主版本信息、写日志、请求打开外部链接。',
    risk: PluginPermissionRisk.medium,
  ),
  'chat.send': PluginPermissionInfo(
    label: '发送消息',
    description: '以当前账号身份向会话发送文本或卡片。',
    risk: PluginPermissionRisk.high,
  ),
  'chat.read': PluginPermissionInfo(
    label: '读取会话列表',
    description: '读取当前账号可见的会话元数据（不含消息正文）。',
    risk: PluginPermissionRisk.medium,
  ),
  'message.read': PluginPermissionInfo(
    label: '读取消息',
    description: '读取当前账号可见会话中的消息内容。',
    risk: PluginPermissionRisk.high,
  ),
  'message.events': PluginPermissionInfo(
    label: '接收新消息事件',
    description: '订阅新消息到达事件（只含事件，不含历史正文）。',
    risk: PluginPermissionRisk.medium,
  ),
  'model.invoke': PluginPermissionInfo(
    label: '调用模型',
    description: '经宿主预算与权限检查调用已配置的模型能力。',
    risk: PluginPermissionRisk.high,
  ),
  'storage': PluginPermissionInfo(
    label: '插件私有存储',
    description: '读写按插件隔离的私有键值存储。',
    risk: PluginPermissionRisk.low,
  ),
  'ui.slot': PluginPermissionInfo(
    label: '注册界面插槽',
    description: '在宿主允许的界面插槽中渲染插件提供的内容。',
    risk: PluginPermissionRisk.medium,
  ),
  'ui.chrome': PluginPermissionInfo(
    label: '界面标题与提示',
    description: '修改插件窗口标题或显示短暂提示。',
    risk: PluginPermissionRisk.low,
  ),
  'world.read': PluginPermissionInfo(
    label: '读取世界布局',
    description: '读取世界/街区布局元数据。',
    risk: PluginPermissionRisk.medium,
  ),
  'world.write': PluginPermissionInfo(
    label: '修改世界布局',
    description: '写入世界/街区布局变更。',
    risk: PluginPermissionRisk.high,
  ),
  'world.events': PluginPermissionInfo(
    label: '世界在场事件',
    description: '订阅世界在场与状态事件。',
    risk: PluginPermissionRisk.medium,
  ),
  'events': PluginPermissionInfo(
    label: '订阅事件',
    description: '订阅宿主广播的通用事件。',
    risk: PluginPermissionRisk.medium,
  ),
  'commands': PluginPermissionInfo(
    label: '注册斜杠指令',
    description: '向聊天输入区注册斜杠指令。',
    risk: PluginPermissionRisk.low,
  ),
  'config': PluginPermissionInfo(
    label: '读写插件配置',
    description: '读写本插件的配置项。',
    risk: PluginPermissionRisk.medium,
  ),
  'notify': PluginPermissionInfo(
    label: '发送通知',
    description: '请求宿主显示系统通知。',
    risk: PluginPermissionRisk.medium,
  ),
};

/// 查询 scope 的展示信息；未知 scope 按高风险展示，避免低估。
PluginPermissionInfo pluginPermissionInfo(String scope) =>
    pluginPermissionCatalog[scope] ?? _unknown;

/// 按风险从高到低、同风险按 scope 排序后的权限列表。
List<String> sortedPluginPermissions(Iterable<String> scopes) {
  final list = scopes.toSet().toList();
  int rank(PluginPermissionRisk risk) => switch (risk) {
    PluginPermissionRisk.high => 0,
    PluginPermissionRisk.medium => 1,
    PluginPermissionRisk.low => 2,
  };
  list.sort((a, b) {
    final byRisk = rank(pluginPermissionInfo(a).risk)
        .compareTo(rank(pluginPermissionInfo(b).risk));
    return byRisk != 0 ? byRisk : a.compareTo(b);
  });
  return list;
}
