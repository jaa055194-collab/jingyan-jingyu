/// B6 发布者信任配置的跨启动持久化。
///
/// 该入口点暴露纯 Dart 的 [PluginTrustState] 模型、存储接口与内存实现；
/// 客户端文件实现（`trust.json`）与信任界面在 Flutter 侧组合。显式导入本
/// 入口，避免把信任类型混进旧运行时 barrel。
library;

export 'src/plugin_trust.dart';
