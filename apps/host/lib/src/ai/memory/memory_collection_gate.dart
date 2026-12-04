/// 统一“别记/别外传”禁止采集闸门（A-08，FR-49）。
///
/// 需求口径（`jingyu_core/memory.dart` 载明的需求方 2026-11-13 答复第 7 条）：
/// **“别记”意味着禁止采集**，不是“降级保存到 T2”。因此本闸门必须先于任何
/// 校验、计数、加密、落库、索引与日志运行；命中时调用方立即返回，零写入、
/// 零索引、零检索日志。
///
/// 只作用于**可信原文**（宿主从加密存储解密出的主人本人文字），绝不作用于
/// 模型输出或未经落库校验的 HTTP 文本。
library;

/// 匹配前去除全部空白，覆盖“别 记”之类分隔写法。
final RegExp _whitespace = RegExp(r'\s+');

/// 禁止采集表达：别/不要/不准/不许/禁止（含繁体）× 记/存/保存/外传/外泄/
/// 泄露/告诉别人/跟别人说 等。宁可误拦（例如“识别记录”里相邻的“别记”），
/// 也不放过明确的禁止采集表达——误拦的代价只是少一条记忆，漏拦则是隐私事故。
final RegExp _optOut = RegExp(
  '(?:别|別|不要|不准|不许|禁止)'
  '(?:记|記|记录|記錄|存|保存|外传|外傳|往外传|往外傳|外泄|泄露|'
  '告诉别人|告訴別人|跟别人说|跟別人說)',
);

/// 可信原文是否命中“别记/别外传”禁止采集闸门。
bool memoryCollectionOptedOut(String trustedOriginalText) {
  final normalized = trustedOriginalText.replaceAll(_whitespace, '');
  return _optOut.hasMatch(normalized);
}