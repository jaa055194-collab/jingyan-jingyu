/// 插件宿主运行时版本兼容性与精确豁免评估。
///
/// 这是声明边界，不是恶意代码沙箱。豁免必须由上层在用户显式确认风险后
/// 传入；本函数不授权新插件，也不验证会话历史。
library;

import 'package:jingyu_client_kit/jingyu_client_kit.dart';
import 'package:pub_semver/pub_semver.dart';

/// 当前插件运行时契约版本。
///
/// 0.2.0 增加受限 `document.save` / `document.present` 能力；新包通过
/// `engines.jingyu` 要求宿主至少具备该桥，旧 APK 会诚实拒绝而不是加载后
/// 才发现方法不存在。
const String jingyuPluginRuntimeVersion = '0.2.0';

/// 一次插件/宿主运行时兼容性评估。
class PluginCompatibility {
  const PluginCompatibility({
    required this.bundleId,
    required this.version,
    required this.runtimeVersion,
    required this.requirement,
    required this.compatible,
    required this.exempted,
    required this.message,
  });

  final String bundleId;
  final String version;
  final String runtimeVersion;
  final String? requirement;
  final bool compatible;

  /// 只有精确 `bundleId@version` 与精确运行时版本都匹配才为 true。
  final bool exempted;

  final String message;

  bool get allowed => compatible || exempted;
}

/// 评估 `engines.jingyu` 与精确豁免。
PluginCompatibility evaluatePluginCompatibility(
  PluginBundle bundle, {
  String runtimeVersion = jingyuPluginRuntimeVersion,
  Map<String, List<String>> exemptions = const <String, List<String>>{},
}) {
  Version? parsedRuntime;
  try {
    parsedRuntime = Version.parse(runtimeVersion);
  } on FormatException {
    parsedRuntime = null;
  }
  final requirement = bundle.hostVersionConstraintRaw;
  final compatible = parsedRuntime != null &&
      bundle.isRuntimeCompatible(runtimeVersion);
  final key = '${bundle.id}@${bundle.version}';
  final exactExemption = exemptions[key]?.contains(runtimeVersion) ?? false;
  final exempted = !compatible && exactExemption;

  final String message;
  if (parsedRuntime == null) {
    message = '宿主运行时版本 $runtimeVersion 不是合法 SemVer';
  } else if (compatible && exactExemption) {
    message = '插件 $key 已满足宿主 $runtimeVersion；既有精确豁免未扩大范围';
  } else if (compatible) {
    message = '插件 $key 与宿主运行时 $runtimeVersion 兼容';
  } else if (exempted) {
    message = '插件 $key 使用仅针对宿主 $runtimeVersion 的精确豁免；'
        '不兼容仍可能导致崩溃或数据损坏';
  } else if (requirement == null) {
    message = '插件 $key 与宿主运行时 $runtimeVersion 不兼容';
  } else {
    message = '插件 $key 声明 engines.jingyu=$requirement，'
        '与宿主运行时 $runtimeVersion 不兼容';
  }

  return PluginCompatibility(
    bundleId: bundle.id,
    version: bundle.version.toString(),
    runtimeVersion: runtimeVersion,
    requirement: requirement,
    compatible: compatible,
    exempted: exempted,
    message: message,
  );
}

/// 与 [evaluatePluginCompatibility] 相同的低层值版本，供已恢复的快照使用。
PluginCompatibility evaluatePluginCompatibilityValues({
  required String bundleId,
  required String version,
  required String runtimeVersion,
  String? requirement,
  Map<String, List<String>> exemptions = const <String, List<String>>{},
}) {
  Version? parsedRuntime;
  try {
    parsedRuntime = Version.parse(runtimeVersion);
  } on FormatException {
    parsedRuntime = null;
  }
  VersionConstraint? constraint;
  var validRequirement = true;
  if (requirement != null) {
    try {
      constraint = VersionConstraint.parse(requirement);
    } on FormatException {
      validRequirement = false;
    }
  }
  final compatible = parsedRuntime != null &&
      validRequirement &&
      (constraint == null || constraint.allows(parsedRuntime));
  final key = '$bundleId@$version';
  final exactExemption = exemptions[key]?.contains(runtimeVersion) ?? false;
  final exempted = !compatible && exactExemption;

  final String message;
  if (parsedRuntime == null) {
    message = '宿主运行时版本 $runtimeVersion 不是合法 SemVer';
  } else if (!validRequirement) {
    message = '插件 $key 声明了非法 engines.jingyu 区间：$requirement';
  } else if (compatible && exactExemption) {
    message = '插件 $key 已满足宿主 $runtimeVersion；既有精确豁免未扩大范围';
  } else if (compatible) {
    message = '插件 $key 与宿主运行时 $runtimeVersion 兼容';
  } else if (exempted) {
    message = '插件 $key 使用仅针对宿主 $runtimeVersion 的精确豁免；'
        '不兼容仍可能导致崩溃或数据损坏';
  } else if (requirement == null) {
    message = '插件 $key 与宿主运行时 $runtimeVersion 不兼容';
  } else {
    message = '插件 $key 声明 engines.jingyu=$requirement，'
        '与宿主运行时 $runtimeVersion 不兼容';
  }
  return PluginCompatibility(
    bundleId: bundleId,
    version: version,
    runtimeVersion: runtimeVersion,
    requirement: requirement,
    compatible: compatible,
    exempted: exempted,
    message: message,
  );
}