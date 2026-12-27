# 鲸言鲸语

自托管的 AI 聊天软件，提供 Android 客户端与可运行在 Windows/Linux 的跨平台宿主，自用与朋友小圈子。需求见 [鲸言鲸语-需求规格-v4.2.md](鲸言鲸语-需求规格-v4.2.md)。

## 当前状态

当前代码已包含领域/协议/宿主与客户端内核、Android 客户端、宿主模块、插件与 3D 世界等大量实现，但**不等于全部需求已验收**。最新候选对账与发布放行边界见 [docs/implementation-status.md](docs/implementation-status.md) 和 [docs/r3/v2/README.md](docs/r3/v2/README.md)；模块约束见 [docs/modules](docs/modules/README.md)。

## 目录

```text
packages/jingyu_core        领域原语（标识、Result、时钟、可见性、记忆分层、预算分层）
packages/jingyu_protocol    线协议（帧、路由、错误码、严格编解码）
packages/jingyu_host_kit    宿主模块框架（模块、注册表、路由、管线）
packages/jingyu_client_kit  客户端内核（插件、发件箱、同步游标）
apps/host                   宿主服务
docs/architecture           分层规则与需求口径
docs/modules                给实现模型的逐模块编写指令（M01–M13）
docs/plugins                插件规范与素材许可
tool/check.ps1              全仓分析与测试
```

## 运行

需要 Dart 3.9 及以上（本机 Flutter 3.50 自带 Dart 3.14）。

首次部署、同机登录和跨设备访问见[宿主启动与连接](docs/host-setup.md)。第一期包的范围及验证入口见[第一期候选包](docs/phase-one/README.md)。开发检查：

```powershell
powershell -ExecutionPolicy Bypass -File tool/check.ps1 # pub get + analyze + test
```

## 许可

本项目源码以 [MIT License](LICENSE) 授权（版权主体与许可选择由项目所有者确认；如需改用 Apache-2.0 等其它许可，请在合并前提出）。第三方组件保留各自许可，见 [THIRD_PARTY_NOTICES.md](THIRD_PARTY_NOTICES.md)；MIT 全文不替代第三方声明。

## 给实现模型

先读 [docs/modules/README.md](docs/modules/README.md)，再读你领到的模块文件。不要改 `packages/*` 的框架接口。
