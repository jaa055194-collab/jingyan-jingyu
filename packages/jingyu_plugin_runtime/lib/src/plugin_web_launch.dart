/// WebView 页面插件的启动描述。
///
/// 本文件只做纯 Dart 推导：把已通过校验的 [LoadedPluginBundle] 行映射为
/// 平台视图所需的 origin、入口地址、CSP 与桥名。文件系统暂存、WebView 创建和
/// 能力网关仍由平台外壳注入。
library;

import 'dart:convert';

import 'package:crypto/crypto.dart';
import 'package:jingyu_client_kit/jingyu_client_kit.dart';

import 'plugin_loader.dart';
import 'plugin_sandbox.dart';

/// 插件页面里用于和宿主互发 JSON-RPC 消息的全局桥对象名。
const String pluginWebBridgeName = 'JingyuPluginBridge';

/// Android 平台视图注册的类型名。
const String pluginWebViewType = 'jingyu/plugin_view';

/// 每个 bundle 独占的、只由 WebViewAssetLoader 应答的 HTTPS 主机后缀。
const String pluginWebOriginSuffix = '.plugin.jingyu.invalid';

/// 页面资源在私有 origin 下的固定路径前缀。
const String pluginWebUrlPrefix = '/plugin/';

/// 已校验 WebView 插件行的启动描述。
///
/// `origin` 是平台视图真正加载的私有 HTTPS origin；[policy] 里的逻辑 origin
/// 继续用于审计和策略表述。两者一一对应，且不会发起 DNS 或外网请求。
class PluginWebLaunch {
  const PluginWebLaunch._({
    required this.bundleId,
    required this.pluginId,
    required this.entry,
    required this.originHost,
    required this.entryPath,
    required this.policy,
  });

  /// bundle id。
  final String bundleId;

  /// bundle 内插件行 id。
  final String pluginId;

  /// 包内入口文件路径（正斜杠分隔）。
  final String entry;

  /// 平台视图的私有 HTTPS 主机名。
  final String originHost;

  /// 入口在私有 origin 下的 URL 路径（已按段编码）。
  final String entryPath;

  /// 既有沙箱策略；逻辑 origin、CSP、权限范围都由它提供。
  final PluginSandboxPolicy policy;

  /// 完整入口 URL。
  Uri get entryUri => Uri.parse('https://$originHost$entryPath');

  /// 平台视图创建参数；[assetRootPath] 是调用方已完成安全暂存的绝对目录。
  Map<String, Object?> platformViewParams({required String assetRootPath}) {
    if (assetRootPath.isEmpty || assetRootPath.contains('\u0000')) {
      throw ArgumentError.value(assetRootPath, 'assetRootPath', '必须是非空路径');
    }
    return <String, Object?>{
      'assetRootPath': assetRootPath,
      'originHost': originHost,
      'entryPath': entryPath,
      'bridgeName': pluginWebBridgeName,
      'csp': pluginSandboxCsp,
      'logicalOrigin': policy.origin,
    };
  }

  /// 由已加载的 bundle 和 WebView 行推导启动描述。
  ///
  /// 入口缺失、文件不在包内、非 WebView 行或路径试图离开包根时抛
  /// [ArgumentError]；这些条件在加载器里已经校验，这里做纵深防御。
  factory PluginWebLaunch.forEntry({
    required LoadedPluginBundle bundle,
    required LoadedPluginEntry entry,
    Set<String>? grantedPermissions,
  }) {
    if (entry.runtime != PluginRuntime.webview) {
      throw ArgumentError.value(
        entry.runtime.name,
        'entry.runtime',
        '只支持 webview',
      );
    }
    final rawEntry = entry.entry;
    if (rawEntry == null || rawEntry.isEmpty) {
      throw ArgumentError.value(rawEntry, 'entry.entry', 'WebView 行必须有入口文件');
    }
    if (!_isSafePackagePath(rawEntry)) {
      throw ArgumentError.value(rawEntry, 'entry.entry', '入口路径不能离开包根');
    }
    if (!bundle.files.containsKey(rawEntry)) {
      throw ArgumentError.value(rawEntry, 'entry.entry', '入口文件不在包内');
    }

    final policy = PluginSandboxPolicy.forEntry(
      bundleId: bundle.bundle.id,
      entry: entry,
      grantedPermissions: grantedPermissions,
    );
    final digest = sha256
        .convert(
          utf8.encode(
            'jingyu-plugin-web-v1\n${bundle.bundle.id.toLowerCase()}',
          ),
        )
        .toString();
    return PluginWebLaunch._(
      bundleId: bundle.bundle.id,
      pluginId: entry.id,
      entry: rawEntry,
      originHost: '${digest.substring(0, 24)}$pluginWebOriginSuffix',
      entryPath: '$pluginWebUrlPrefix${_encodePackagePath(rawEntry)}',
      policy: policy,
    );
  }

  /// 包内相对路径安全检查：正斜杠、无绝对前缀、无空段/`.`/`..`。
  static bool _isSafePackagePath(String path) {
    if (path.isEmpty ||
        path.startsWith('/') ||
        path.startsWith('\\') ||
        path.contains('\\') ||
        path.contains('\u0000')) {
      return false;
    }
    return path
        .split('/')
        .every(
          (segment) => segment.isNotEmpty && segment != '.' && segment != '..',
        );
  }

  /// 对每个路径段单独编码，保留段之间的 `/`。
  static String _encodePackagePath(String path) =>
      path.split('/').map((segment) => Uri.encodeComponent(segment)).join('/');
}
