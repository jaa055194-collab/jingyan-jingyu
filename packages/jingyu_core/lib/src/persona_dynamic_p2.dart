/// PR-2B：旧人格卡「动态 P2 键」的统一过滤规则。
///
/// 生活引擎心跳曾经把「当前心情 / 能量 / 近期关注话题 / 当前所在」直接写进人格卡
/// P2。PR-2B 起这些短期状态只来自 organism 事件账本的短期投影，不再落库；但存量
/// 人格卡上可能残留旧值。两条提示读取路径（结构化层组装与 raw-JSON 回退）必须共
/// 用同一条规则：
///
/// * 存储层动态键**永远不进提示**（陈旧事实不是事实，未知一律省略，不编造）；
/// * 其它个人偏好照常保留；
/// * 短期投影值（如提供）覆盖进最终 P2，作为唯一的动态状态来源。
library;

/// 存储层不得进提示的动态 P2 键集合（含旧生活心跳写过的全部键）。
const Set<String> personaDynamicP2Keys = <String>{
  '当前心情',
  '能量',
  '近期关注话题',
  '当前所在',
  // PR-2C-3：短期在场投影（房间/当前动作/在场者）同样只来自宿主合法投影，
  // 存量人格卡上的同名键一律滤除，不能冒充当前事实。
  '当前动作',
  '在场者',
};

/// 返回去掉全部动态键后的 P2 副本；不含动态键时原样返回（引用不变）。
Map<String, String> filterStoredDynamicP2(Map<String, String> stored) {
  var copy = stored;
  for (final key in personaDynamicP2Keys) {
    if (copy.containsKey(key)) {
      if (identical(copy, stored)) copy = Map<String, String>.of(stored);
      copy.remove(key);
    }
  }
  return copy;
}

/// 组合存储层 P2 与短期投影：先滤掉存储层动态键，再叠加重放的短期投影值。
/// [shortTerm] 为 null 或空时等价于 [filterStoredDynamicP2]。
Map<String, String> applyShortTermP2(
  Map<String, String> stored,
  Map<String, String>? shortTerm,
) {
  final filtered = filterStoredDynamicP2(stored);
  if (shortTerm == null || shortTerm.isEmpty) return filtered;
  return <String, String>{...filtered, ...shortTerm};
}
