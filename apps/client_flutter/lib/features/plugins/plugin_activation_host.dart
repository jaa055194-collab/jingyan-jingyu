/// 生产激活宿主适配：包字节读取、MCP HTTP 出口守卫、宿主策略与服务组装。
///
/// 本文件只负责把 `jingyu_plugin_runtime` 的激活服务接到客户端平台能力上：
/// - 包字节只从已安装包落盘存储读取真实内容，读后即用、不缓存；
/// - 每次 MCP HTTP 请求都先解析主机名并拒绝非公网地址，再把连接固定到该数值
///   地址；重定向与代理由传输层关闭；
/// - 默认策略只授予 Host 扩展的六个 scope 与 `mcp`，不授予 `process.spawn`，
///   也没有任何精确进程白名单，因此 Android/桌面默认都无法启动 MCP stdio；
/// - 诊断与异常文本不含工具参数、工具结果、MCP 配置值、主机名或异常正文。
///
/// 注意：`PluginPackageBytesReader` 是函数 typedef，Dart 不允许类把函数类型作为
/// `implements` 的父类型，因此 [PluginHostPackageBytesReader] 实现同样的
/// `call(String)` 签名并作为函数传递。
library;

import 'dart:async';
import 'dart:io';
import 'dart:typed_data';

import 'package:jingyu_plugin_runtime/jingyu_plugin_runtime.dart';
import 'package:jingyu_plugin_runtime/plugin_b4.dart';
import 'package:jingyu_plugin_runtime/plugin_mcp_io.dart';

import '../../data/plugin_state_store.dart';

/// 从已安装包存储读取真实包字节的读取器。
///
/// 行为：
/// - 只接受 64 位小写 `sha256`；非法摘要直接返回 `null`，不拼路径、不触发 IO；
/// - 包缺失（或空文件）返回 `null`，由激活服务记录为 `packageMissing`；
/// - 不做任何缓存：每次激活都重新读取，避免把不可信字节留在内存里；
/// - 读取失败（超出上限、IO 错误）向上抛出，由激活服务转为无正文失败。
final class PluginHostPackageBytesReader {
  PluginHostPackageBytesReader(this._packages);

  final PluginPackageStore _packages;

  static final RegExp _sha256Pattern = RegExp(r'^[0-9a-f]{64}$');

  /// 与 [PluginPackageBytesReader] 一致的函数签名。
  Future<Uint8List?> call(String sha256Hex) async {
    if (!_sha256Pattern.hasMatch(sha256Hex)) return null;
    final bytes = await _packages.readPackage(sha256Hex);
    if (bytes == null || bytes.isEmpty) return null;
    return bytes;
  }
}

/// 生产 MCP HTTP 出口守卫。
///
/// 每次请求先解析主机名，拒绝 loopback、私有、链路本地、组播、未指定地址与
/// IPv6 ULA（同时识别 IPv4 映射/兼容地址），DNS 结果为空同样拒绝；通过后把
/// 首个地址固定给传输层。诊断只包含稳定问题码，不包含主机名、URL 或异常正文。
///
/// [lookup] 仅供测试注入；生产默认使用 [InternetAddress.lookup]。
final class PluginMcpHttpGuard implements McpHttpGuard {
  PluginMcpHttpGuard({
    Future<List<InternetAddress>> Function(String host)? lookup,
    this.timeout = const Duration(seconds: 5),
  }) : _lookup = lookup ?? InternetAddress.lookup;

  final Future<List<InternetAddress>> Function(String host) _lookup;

  /// DNS 解析的硬上限；超时按网络拒绝处理。
  final Duration timeout;

  static const McpException _denied = McpException(
    McpIssueCode.networkDenied,
    'MCP HTTP 主机未解析到允许的公网地址',
  );
  static const McpException _unresolvable = McpException(
    McpIssueCode.networkDenied,
    'MCP HTTP 主机无法解析',
  );
  static const McpException _lookupTimeout = McpException(
    McpIssueCode.networkDenied,
    'MCP HTTP 主机解析超时',
  );

  @override
  Future<McpHttpAuthorization> authorize(McpHttpRequest request) async {
    final Uri uri = request.uri;
    if ((uri.scheme != 'http' && uri.scheme != 'https') || uri.host.isEmpty) {
      throw _denied;
    }
    final List<InternetAddress> addresses;
    try {
      addresses = await _lookup(uri.host).timeout(timeout);
    } on TimeoutException {
      throw _lookupTimeout;
    } on Object {
      throw _unresolvable;
    }
    if (addresses.isEmpty) throw _denied;
    for (final InternetAddress address in addresses) {
      if (!_isPublicAddress(address)) throw _denied;
    }
    // 固定首个已校验地址；传输层只连这个数值地址。
    return McpHttpAuthorization(address: addresses.first);
  }
}

bool _isPublicAddress(InternetAddress address) {
  final Uint8List raw = address.rawAddress;
  if (address.type == InternetAddressType.IPv4) {
    return raw.length == 4 && !_isNonPublicIpv4(raw);
  }
  if (address.type != InternetAddressType.IPv6 || raw.length != 16) return false;
  final List<int>? embedded = _embeddedIpv4(raw);
  if (embedded != null) return !_isNonPublicIpv4(embedded);
  return !_isNonPublicIpv6(raw);
}

/// 识别 `::ffff:a.b.c.d`（IPv4 映射）与已废弃的 `::a.b.c.d`（IPv4 兼容）。
List<int>? _embeddedIpv4(List<int> raw) {
  for (var index = 0; index < 10; index++) {
    if (raw[index] != 0) return null;
  }
  if (raw[10] == 0xff && raw[11] == 0xff) return raw.sublist(12, 16);
  if (raw[10] == 0 && raw[11] == 0) {
    final List<int> last = raw.sublist(12, 16);
    if (last.every((byte) => byte == 0)) return null;
    return last;
  }
  return null;
}

bool _isNonPublicIpv4(List<int> raw) {
  final int first = raw[0];
  final int second = raw[1];
  if (first == 0) return true; // 0.0.0.0/8：未指定 / 本网络
  if (first == 127) return true; // 环回
  if (first == 10) return true; // 私有
  if (first == 172 && second >= 16 && second <= 31) return true; // 私有
  if (first == 192 && second == 168) return true; // 私有
  if (first == 169 && second == 254) return true; // 链路本地
  if (first == 100 && second >= 64 && second <= 127) return true; // CGNAT
  if (first >= 224 && first <= 239) return true; // 组播
  if (first >= 240) return true; // 保留 / 广播
  return false;
}

bool _isNonPublicIpv6(List<int> raw) {
  if (raw.every((byte) => byte == 0)) return true; // :: 未指定
  if (raw[0] == 0xff) return true; // ff00::/8 组播
  if (raw[0] == 0xfe && (raw[1] & 0xc0) == 0x80) return true; // fe80::/10
  if ((raw[0] & 0xfe) == 0xfc) return true; // fc00::/7 ULA
  return false;
}

/// 生产激活策略：默认最小授权、显式拒绝 MCP stdio。
///
/// - 授予六个 Host 扩展 scope 与 `mcp`；
/// - 不授予 `process.spawn`，`allowedProcesses` 为空：Android 不支持 stdio，
///   桌面也保持显式 deny-by-default；
/// - 不保留额外工具名（工具冲突仍按运行时规则拒绝）。
PluginActivationPolicy buildPluginActivationPolicy() {
  return const PluginActivationPolicy(
    grantedScopes: <String>{
      PluginHostExtensionPermission.service,
      PluginHostExtensionPermission.tool,
      PluginHostExtensionPermission.systemPrompt,
      PluginHostExtensionPermission.sessionProjection,
      PluginHostExtensionPermission.event,
      PluginHostExtensionPermission.command,
      'mcp',
    },
    allowedProcesses: <McpAllowedProcess>[],
    reservedToolNames: <String>{},
  );
}

/// 组装生产 [PluginActivationService]。
///
/// - [trustedHostExtensions] 是宿主编译期预注册的可信工厂目录，键的格式由
///   [PluginHostExtensionCatalog] 约定；缺失工厂时激活以 `factoryNotFound` 失败；
/// - [mcpTransportFactory] 仅供测试注入内存传输；生产为 null，使用带
///   [PluginMcpHttpGuard] 的真实 IO 传输工厂；
/// - [onChanged] 用于让界面在激活状态变化时刷新；回调异常不影响服务。
PluginActivationService createPluginActivationService({
  required PluginManager manager,
  required PluginPackageStore packages,
  required String platform,
  Map<String, PluginHostExtension> trustedHostExtensions =
      const <String, PluginHostExtension>{},
  void Function(PluginActivationSnapshot)? onChanged,
  McpTransportFactory? mcpTransportFactory,
}) {
  final PluginHostExtensionCatalog catalog = PluginHostExtensionCatalog(
    trustedHostExtensions,
  );
  final IoMcpTransportFactory ioTransportFactory = IoMcpTransportFactory(
    httpGuard: PluginMcpHttpGuard(),
    platformName: platform,
  );
  return PluginActivationService(
    manager: manager,
    platform: platform,
    readPackage: PluginHostPackageBytesReader(packages).call,
    hostExtensionResolver: catalog.resolve,
    mcpTransportFactory: mcpTransportFactory ?? ioTransportFactory.call,
    policy: buildPluginActivationPolicy(),
    hostServices: const <String, Object>{},
    onChanged: onChanged,
  );
}
