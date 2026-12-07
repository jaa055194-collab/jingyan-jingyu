# AC-12 生图首片追踪（非完整验收）

> 来源：v4.2 FR-57~60、FR-59 默认表、NFR-05/06/10、AC-12；`docs/architecture/02-decisions.md`
> C-8 与其优先级说明。2026-12-06 用户另决定：生成前审核暂由响应生图模型提供商负责，
> 不新增独立审核器。本文件只记录当前分支的宿主控制面首片；`docs/acceptance.md`
> 与 `docs/requirements-traceability.md` 由另一个纯文档收尾 PR 持有，待其合并后再
> 再做 canonical 矩阵更新。不得把本片计为 AC-12 主链通过。

| ID | 判据摘要 | 当前分支实现 | 检查 | 状态/缺口 |
|---|---|---|---|---|
| AC12-S01 | 未绑定生图时工具不可见 | `generate_image_visible` 由 `imageGen` 绑定 + `image_enabled` + `on_user_request` 共同计算；未绑定/未开启均为 false | `image_generation_test` 默认、绑定、启用、clear 后禁用；`image_generation_routes_test` 默认与 HTTP 投影 | 部分已验证：宿主 API 投影通过；Android/桌面 `/画图` 入口未接 |
| AC12-S02 | FR-59 细开关默认值 | migration 506 持久化 `image_enabled=0`、`on_user_request=1`、其他生产者开关=0、`approval_required` 固定 true、`daily_cap=5` | 默认投影与不可写硬字段测试 | 部分已验证：仅宿主设置；生产者流程未接 |
| AC12-S03 | `to_friends` 硬关/逐好友授权 | 设置投影固定 `to_friends=false`，HTTP 禁止改写；未实现逐好友授权行 | HTTP 400 测试 | 默认硬关已验证；C-8 逐好友授权后的发送行为仍未实现 |
| AC12-S04 | 审批 | 设置固定 `approval_required=true` | HTTP 拒绝改写 | 审批类型未入统一收件箱；日记/朋友圈/礼物投递未接 |
| AC12-S05 | 生成与标注 | OpenAI-compatible `/images/generations` b64 一次出站；PNG/JPEG 魔数校验；附件库 owner 存储；记录带 `generated=true` 与 `generatedLabel=生成` | adapter 29 项、service 成功/幂等/附件、HTTP 成功测试 | 附件库资产已验证；聊天/好友/日记/朋友圈/礼物实际投递未接 |
| AC12-S06 | 禁真人/公众人物/未成年人/冒充 | 按 2026-12-06 用户决定，由响应生图模型提供商负责审核；本片保留 `RuleBasedImagePromptPolicy` 词面拒绝，HTTP 只暴露 category | service 四类禁止与 calls=0；HTTP category 测试 | 提供商审核能力与输出边界未实测；词面基线不构成语义保证 |
| AC12-S07 | `daily_cap` 生效 | 每 AI/日按 `currentDayKey` 串行记账；in-flight 占位、失败释放、幂等重复不新增 | cap1 阻塞、失败释放与成功计数；HTTP cap0/category 测试 | 服务层已验证；尚未接入 FR-58 预算与真实多并发宿主 |
| AC12-S08 | 安全与隐私 | `UrlGuard` 出站复验、不跟随重定向、b64 限制 8MiB、prompt 加密、密钥不出 HTTP、审计无 prompt | adapter 失败泄密测试、service 加密回读、HTTP 严格输入 | 未测真实厂商；本机 provider 生图窄例外暂不支持 |
| AC12-S09 | 跨用户隔离 | service/route owner 来自认证主体；跨 owner AI 404 | route/service foreign AI 测试 | 已验证当前 API 面 |

## 待产品/架构决定（不可在测试中悄悄选择）

1. `to_friends`：C-8 已声明优先于 v4.2，但完整键、授权人、撤回、群/朋友圈排除仍需统一。
2. 审批点：生成后审批只阻止发布，还是生成本身也要审批；拒绝/编辑/过期/批量语义未定。
3. 附件/投递归属：AI 发图需要 AI-owned 附件或共享引用，礼物当前要求 owner-owned。
4. 日记账导出：本片新增表尚未加入用户导出清单；离开清理由既有表驱动兜底覆盖。
5. `/画图` UI 与设置入口的端侧位置和旧插件 `image_gen` 映射。

## 剩余验收证据

真机、真实生图厂商及其审核能力、AI 主动/日记/朋友圈/礼物投递、统一收件箱、
Android/桌面 UI Before/After 均未完成。任何套件通过数都不等于 AC-12 验收通过。
