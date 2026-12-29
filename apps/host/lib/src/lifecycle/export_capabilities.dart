/// P2-10：按数据域与版本声明的导出/导入能力表（FR-65 / AC-29）。
///
/// 导出 manifest、`POST /lifecycle/export/preflight` 与
/// `POST /lifecycle/import/preflight` 共用本表：哪些域会随包带走、哪些域
/// 明确不支持以及原因，都从这里读取，避免"能力声明"和实现漂移。
///
/// 表是**只追加**的：已有域的版本与语义不原地修改；新增能力用新版本或新域声明。
/// 边界文案面向用户，只描述域与规则，不含用户数据或内部存储细节。
library;

/// 能力表版本。manifest / 预检响应用它标记"按哪一版能力表判定"。
const int exportCapabilityVersion = 1;

/// 一个数据域的导出/导入能力声明。
class ExportDomainCapability {
  const ExportDomainCapability({
    required this.id,
    required this.version,
    required this.exportSupported,
    required this.importSupported,
    required this.summary,
    this.boundary,
  });

  /// 稳定域名（manifest.domains[].id / 预检 domains[].id）。
  final String id;

  /// 域格式版本（独立于导出包 formatVersion）。
  final int version;

  final bool exportSupported;
  final bool importSupported;

  /// 该域包含什么（面向用户）。
  final String summary;

  /// 明确不覆盖的边界说明；不支持域必须有值。
  final String? boundary;

  Map<String, Object?> toJson() => <String, Object?>{
    'id': id,
    'version': version,
    'exportSupported': exportSupported,
    'importSupported': importSupported,
    'summary': summary,
    if (boundary != null) 'boundary': boundary,
  };
}

/// v1 能力表。顺序即 manifest / 预检中的展示顺序。
///
/// FR-65 的四个数据域（聊天、记忆、AI 配置/人格、附件）为导出/导入支持；
/// 其余数据域显式声明边界（VRM 模型资产、设备本地模型、provider 凭据配置、
/// 账号级设置），由预检向用户明示，不静默假装已导出。
const List<ExportDomainCapability> exportDomainCapabilities = [
  ExportDomainCapability(
    id: 'chatHistory',
    version: 1,
    exportSupported: true,
    importSupported: true,
    summary: '会话与消息（可见聊天历史的 JSONL；含删除空洞证明后的可见后缀）',
    boundary: '会话类型/群名/成员等会话元数据不在 v1 包内；导入后恢复为仅 owner 可见的 joined 历史会话。',
  ),
  ExportDomainCapability(
    id: 'persona',
    version: 1,
    exportSupported: true,
    importSupported: true,
    summary: 'AI 配置/人格：当前人格卡（P0/P1/P2 与 v2 块），不含密钥',
    boundary:
        '只导出当前人格卡，不导人格历史/回滚轨迹；导入要求目标账号有且仅有一个自有 AI profile；'
        'provider/model 绑定与 BYOK 密钥不在此域（见 aiProviders）。',
  ),
  ExportDomainCapability(
    id: 'memories',
    version: 1,
    exportSupported: true,
    importSupported: true,
    summary: '记忆快照：T0/T1 记忆正文与来源引用（T2 只计数，不导出明文）',
    boundary:
        'T2 私密记忆不进导出明文（仅 excludedT2Count）；导入绑定目标账号唯一 AI profile，'
        '目标缺失的跨用户账户引用按文档规则归并，来源消息只保留目标已存在的引用。',
  ),
  ExportDomainCapability(
    id: 'attachments',
    version: 1,
    exportSupported: true,
    importSupported: true,
    summary: '附件索引与字节（附件桶内，1 MiB JSON 传输预算内联 blob）',
    boundary:
        '仅 owner 名下附件；blob 字节以 base64 内联，受单次 JSON 请求 1 MiB 约束，放不下的条目标'
        ' bytesIncluded=false 并计入 manifest.excluded.attachmentBytes；缺字节的包导入时整体拒绝，不落悬挂索引。'
        '经附件通道上传的模型文件（kind=live2d 等）按本域处理；VRM 独立资产库不在此域。',
  ),
  ExportDomainCapability(
    id: 'aiProviders',
    version: 1,
    exportSupported: false,
    importSupported: false,
    summary: 'provider / model 绑定与 BYOK 密钥配置',
    boundary:
        'BYOK 明文密钥与信封密文永不导出（NFR-11/FR-65）；无密钥 provider 的恢复语义'
        '（密钥重填、默认禁用、绑定冲突）需产品决策，v1 不导出也不导入，预检中明示。',
  ),
  ExportDomainCapability(
    id: 'accountSettings',
    version: 1,
    exportSupported: false,
    importSupported: false,
    summary: '账号级设置、设备、凭据、配额与用量记录',
    boundary: '不属 FR-65 的数据域；设备/凭据/token 等安全敏感内容永不导出，v1 不随包迁移。',
  ),
  ExportDomainCapability(
    id: 'uploadedModelAssets',
    version: 1,
    exportSupported: false,
    importSupported: false,
    summary: '服务端 VRM/模型资产库（字节与索引）',
    boundary:
        'VRM 资产库走独立存储通道与独立配额（单模型 ≤64 MiB、每账号 ≤10 个/≤2 GiB），'
        '其索引标记 backup_excluded=1，不进入共享备份/导出索引；1 MiB JSON 导出通道无法承载 64 MiB 模型字节。'
        '模型字节按其存储通道/备份处理，v1 不随导出包携带，预检中明示（FR-65 剩余项）。',
  ),
  ExportDomainCapability(
    id: 'deviceLocalModels',
    version: 1,
    exportSupported: false,
    importSupported: false,
    summary: '设备本地模型（本机模型文件与 local_model_configs 登记）',
    boundary: '设备本地 Live2D/模型文件不进入共享备份，也不随账号导出（FR-64）；各设备独立管理。',
  ),
];

/// 按 id 查能力声明；未知域返回 null（调用方按"未知/不支持"处理）。
ExportDomainCapability? exportDomainCapability(String id) {
  for (final capability in exportDomainCapabilities) {
    if (capability.id == id) return capability;
  }
  return null;
}

/// R3/E1：v2 能力表版本。v2 导出包 manifest 与 v2 预检响应用它标记判定口径。
const int exportCapabilityVersionV2 = 2;

/// R3/E1 v2 能力表：四域 + 非密钥 AI 配置 + 服务端模型资产。
///
/// v1 能力表保持不变（老包与老预检按原语义读）；v2 把此前显式不支持的
/// `aiProviders` 与 `uploadedModelAssets` 变为可导出/可导入（PR2 恢复闭环），
/// 并给出用户可读的边界说明。
const List<ExportDomainCapability> exportDomainCapabilitiesV2 = [
  ExportDomainCapability(
    id: 'chatHistory',
    version: 2,
    exportSupported: true,
    importSupported: true,
    summary: '会话与消息（可见聊天历史的 JSONL；含删除空洞证明后的可见后缀）',
    boundary: '会话类型/群名/成员等会话元数据不在包内；导入后恢复为仅 owner 可见的 joined 历史会话。',
  ),
  ExportDomainCapability(
    id: 'persona',
    version: 2,
    exportSupported: true,
    importSupported: true,
    summary: 'AI 配置/人格：当前人格卡（P0/P1/P2 与 v2 块），不含密钥',
    boundary: '只导出当前人格卡，不导人格历史/回滚轨迹；多 AI 时按目标 profile 逐个映射或新建。',
  ),
  ExportDomainCapability(
    id: 'memories',
    version: 2,
    exportSupported: true,
    importSupported: true,
    summary: '记忆快照：T0/T1 记忆正文与来源引用（T2 只计数，不导出明文）',
    boundary: 'T2 私密记忆不进导出明文（仅 excludedT2Count）；来源引用按本批次实际写入的消息映射重建。',
  ),
  ExportDomainCapability(
    id: 'attachments',
    version: 2,
    exportSupported: true,
    importSupported: true,
    summary: '附件索引与字节（v2 包内字节为独立文件 attachments/<id>，逐文件记录大小与摘要）',
    boundary:
        '仅 owner 名下且当前获准的附件；字节读不到的条目标 bytesIncluded=false 并计入 manifest 的缺件统计，'
        '缺件在导入时按域规则处理，不伪造可恢复。旧版 v1 JSON 包仍兼容读取。',
  ),
  ExportDomainCapability(
    id: 'aiProviders',
    version: 2,
    exportSupported: true,
    importSupported: true,
    summary: '非密钥 AI 配置：provider 名称/清洗后的端点/能力、模型目录、绑定与生成参数',
    boundary:
        '密钥、密文、掩码、认证头、带凭据的 URL、用量账本、预留、授权与设备路径不导出；'
        '含密钥 provider 以 requiresCredential=true、credentialState=placeholder 导出，导入后默认禁用并需重新填写密钥。',
  ),
  ExportDomainCapability(
    id: 'uploadedModelAssets',
    version: 2,
    exportSupported: true,
    importSupported: true,
    summary: '服务端 VRM 模型资产字节与索引（models/index.json + models/<assetId>.vrm）',
    boundary:
        '仅本人已完成的模型资产（草稿不导出）；单件 ≤64 MiB、每账号 ≤10 件/≤2 GiB；'
        '源端已知缺失的模型记 missing 不随包携带，恢复时回默认形象；恢复后默认私有。',
  ),
  ExportDomainCapability(
    id: 'accountSettings',
    version: 2,
    exportSupported: false,
    importSupported: false,
    summary: '账号级设置、设备、凭据、配额与用量记录',
    boundary: '不属 FR-65 的数据域；设备/凭据/token 等安全敏感内容永不导出，不随包迁移。',
  ),
  ExportDomainCapability(
    id: 'deviceLocalModels',
    version: 2,
    exportSupported: false,
    importSupported: false,
    summary: '设备本地模型（本机模型文件与 local_model_configs 登记）',
    boundary: '设备本地 Live2D/模型文件不进入共享备份，也不随账号导出（FR-64）；各设备独立管理。',
  ),
  ExportDomainCapability(
    id: 'organismInstanceState',
    version: 2,
    exportSupported: false,
    importSupported: false,
    summary: '有机体实例版本头、来源游标与初始化回执',
    boundary:
        'O6 实例头、来源游标与初始化回执属于宿主运行期投影，不随 v2 包导出或导入；'
        '导入/换机后在目标实例上按当前账号归属与授权代次重新建立，不沿用旧来源水位。',
  ),
  ExportDomainCapability(
    id: 'organismActionPreferences',
    version: 2,
    exportSupported: false,
    importSupported: false,
    summary: '有机体动作偏好（语音输入、朗读、收藏读取、落座的 allow/ask/disabled）',
    boundary:
        '动作偏好默认不随 v2 包导出或导入：新实例按安全默认（需确认 ask）初始化，'
        '主人需在目标端重新设置并重新授权；敏感操作仍需重新审批。'
        '日常撤权与收紧会写入独立证据日志，恢复旧备份时只收紧重放，不恢复旧 allow。',
  ),
];

/// 按 id 查 v2 能力声明；未知域返回 null。
ExportDomainCapability? exportDomainCapabilityV2(String id) {
  for (final capability in exportDomainCapabilitiesV2) {
    if (capability.id == id) return capability;
  }
  return null;
}

/// 能力表按域分组的默认不支持说明（固定顺序）。
List<Map<String, Object?>> unsupportedCapabilityNotices() => [
  for (final capability in exportDomainCapabilities)
    if (!capability.exportSupported || !capability.importSupported)
      <String, Object?>{
        'id': capability.id,
        'reason': capability.boundary ?? capability.summary,
      },
];
