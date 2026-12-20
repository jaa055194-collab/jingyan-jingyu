/// R3/D2 文档申请、生成、校验、落库与回执流水线（纯 Dart）。
///
/// 复用 D1 `jingyu_documents` 的 IR 校验 / 预算 / 可取消写出 / 回读校验，
/// 以及 G4a `jingyu_tool_adapter` 的逐次审批、恰好一次认领、回执与对账。
/// 宿主（`apps/host`）通过 [DocumentPersistence]、[DocumentTempArea] 与
/// [DocumentAdmission] 三个端口接入真实 SQLite / 对象存储 / 授权额度；
/// 本包同时给出内存参考实现，供 DSH/Android 适配层与测试使用。
library;

export 'src/format.dart';
export 'src/models.dart';
export 'src/pipeline.dart';
export 'src/ports.dart';
export 'src/preview.dart';
export 'src/reference.dart';
