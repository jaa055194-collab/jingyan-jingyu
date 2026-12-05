# 鲸言鲸语 · 文档集

> 手机（Android）+ 电脑（Windows）双端、自托管的 AI 聊天软件。自用与朋友小圈子，不公开发表。
> AI 是独立账号：有人格、记忆、音色、形象、持续生活状态；人与 AI 双向聊天并分享任何内容。

## 文档导航

| 文档 | 说明 |
|---|---|
| [鲸言鲸语-需求规格-v4.2.md](../鲸言鲸语-需求规格-v4.2.md) | **单一事实源**：67 条功能需求 + 12 项创造性功能 + 12 条非功能需求 + 35 条验收判据 |
| [docs/新手使用指南.md](新手使用指南.md) | **给第一次使用的人**：安装、登录与连接、模型/语音 API 怎么填和去哪买、功能说明、常见问题 |
| [docs/安卓 HTTP 连接使用指南.md](安卓%20HTTP%20连接使用指南.md) | **安卓小白直连宿主**：阿里云/局域网地址、HTTP 开关与风险确认、登录、改回 HTTPS、常见报错 |
| [docs/创意功能灵感池.md](创意功能灵感池.md) | 夜间迭代过程：灵感来源、候选功能取舍理由 |
| [docs/history/鲸窝-需求规格-v3.1.md](history/鲸窝-需求规格-v3.1.md) | 前期调研文档（历史依据，仅供追溯，不再约束实现） |
| [architecture/01-layering.md](architecture/01-layering.md) | 分层、依赖方向、硬性规则 |
| [architecture/02-decisions.md](architecture/02-decisions.md) | 需求方 2026-11-13 答复口径与框架方提议规则；与 v4.2 冲突时以它为准 |
| [modules/README.md](modules/README.md) | 给实现模型的逐模块编写指令（M01–M13） |
| [plugins/01-plugin-spec.md](plugins/01-plugin-spec.md) | 客户端插件规范 v1 |
| [plugins/02-assets.md](plugins/02-assets.md) | feiyu-room-template 素材复用与许可 |
| [plugins/03-plugin-runtime.md](plugins/03-plugin-runtime.md) | 插件运行时内核：安全加载、安装管理器、沙箱策略与能力桥 |
| [plugins/04-plugin-ui-and-market.md](plugins/04-plugin-ui-and-market.md) | 插件界面与设备本地私有市场：安装/管理/详情、包校验与权限审批、状态存储 |

## 阅读顺序

1. 先读 v4.2 的「0. 文档约定与阅读指南」；
2. 再读 `architecture/02-decisions.md`，了解需求方对待确认项的答复；
3. 实现某个模块时，读 `modules/README.md` 和对应的模块文件。

## 当前状态

- 需求规格 v4.2 定案；待确认项已由需求方于 2026-11-13 答复（见 `architecture/02-decisions.md`）；
- 程序框架已完成：Dart 包 `jingyu_core`、`jingyu_protocol`、`jingyu_host_kit`、`jingyu_client_kit` 与宿主应用 `apps/host`；客户端外壳按 M11 用 Flutter 创建；
- 宿主部署形态：阿里云 Linux 云服务器，支持 IP 直连 + 用户显式选择明文 HTTP；默认推荐 HTTPS，HTTP 必须主动开启并确认风险。
