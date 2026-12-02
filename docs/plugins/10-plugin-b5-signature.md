# 10 · B5 插件发布者签名（PAR-17）

## 1. 交付范围与信任模型

本批新增 `package:jingyu_plugin_runtime/plugin_signature.dart` 的分离式发布者签名验证，并以**可选、向后兼容**方式接入 `PluginInstaller.inspect`。调用方通过 `PluginInstaller(signatureVerifier: ...)` 注入信任策略，并在 `inspect(source, signatureEnvelope: decodedEnvelope)` 传入分离式 envelope；验签失败会返回不可安装的 inspection，不保留可提交字节，也不会进入 `PluginManager`。既有 `PluginManager`、市场索引和 UI 未改动。

v1 使用直接可信的原始 Ed25519 公钥：

- `keyId` 固定为 `SHA-256(raw public key)` 的 64 位小写十六进制；不能由调用方另行声明。
- `PluginSignatureTrustStore` 在构造时复制并冻结 trusted keys 与 revoked key ids。后续修改调用方传入的 list/set/公钥数组不会影响已构造的 trust store。
- 没有 root/delegated publisher 证书链，没有网络撤服查询；revocation 只是本地快照中的 key id 集合。撤销未知 id 不给该 id 增加任何信任。
- key 可带可选 `notBefore` / `notAfter`，均为 UTC 边界且两个边界都有效。该窗口由宿主注入的验证时钟（未提供时系统时钟）评估；envelope 中没有时间戳，因此这不是签名内的时间证明。

`cryptography` 是本批新增直接依赖，解析版本 2.9.0（Apache-2.0）；Ed25519 key/signature API 以该版本为准。`crypto` 继续负责本地 SHA-256。

## 2. Detached envelope

envelope 必须是已解码 JSON object，且**恰好只有四个字段**；未知字段、大小写不符、非小写十六进制和错误长度都按 malformed fail-closed：

```json
{
  "schemaVersion": 1,
  "algorithm": "ed25519",
  "keyId": "<64 个小写十六进制字符，SHA-256(raw public key)>",
  "signature": "<128 个小写十六进制字符，64 字节 Ed25519 signature>"
}
```

`PluginSignaturePolicy.optional` 只对 `envelope == null` 表示“接受显式未签名包”；它不是错误回退通道。提供过 envelope 但 malformed、key 未知/撤销、签名不匹配时，optional 同样拒绝。`required` 是 verifier 默认值。

结果用状态而不是异常表达失败。`accepted` 只表示满足所配置的 unsigned/signature policy；`unsignedAllowed` 时 `isPublisherVerified` 仍为 false，不能当作发布者身份已认证。诊断不回显 envelope 内容或签名字节。

## 3. 被签名的字节与防替换绑定

verifier 只接受已经成功的 `PluginBundleLoadResult` 和产生该结果的 retained package bytes：

1. `loadResult.ok` 且 `bundle` 非空，否则 `bundleNotLoaded`。
2. 在第一个 `await` 前复制 retained bytes，避免调用方在异步验证期间修改原数组。
3. 重新计算 SHA-256，并要求与 loader result / loaded bundle 保留的两个 digest 一致，否则 `packageHashMismatch`。
4. 只从**成功加载后的** `bundle.id` 和 `bundle.version.toString()`，以及上一步真实 digest 重构 canonical bytes。API 不接受调用方单独传入 payload、bundle id/version 或 package hash。

canonical v1 message 为：

```text
UTF8("jingyu.plugin.package.signature.v1") || 0x00
|| uint32be(len(UTF8(bundle.id)))        || UTF8(bundle.id)
|| uint32be(len(UTF8(bundle.version)))   || UTF8(bundle.version)
|| raw 32-byte SHA-256(package bytes)
```

domain、长度前缀和 raw digest 固定协议歧义；改变包字节、bundle id 或版本都会得到不同 message。发布者应按同一格式在包外生成 detached envelope。

## 4. 使用边界

```dart
import 'package:jingyu_plugin_runtime/jingyu_plugin_runtime.dart';
import 'package:jingyu_plugin_runtime/plugin_ecosystem.dart';
import 'package:jingyu_plugin_runtime/plugin_signature.dart';

final loadResult = loadPluginBundle(retainedBytes, platform: platform);
final verifier = PluginSignatureVerifier(
  trustStore: PluginSignatureTrustStore(
    trustedKeys: [TrustedPublisherKey(publicKeyBytes: key)],
    revokedKeyIds: revokedKeyIds,
  ),
  policy: PluginSignaturePolicy.required,
);
final result = await verifier.verify(
  loadResult: loadResult,
  retainedPackageBytes: retainedBytes,
  envelope: decodedEnvelope,
  now: hostTrustedInstant, // 可选；测试/宿主时钟注入
);
if (!result.accepted) {
  // 按 status 呈现失败；不得进入安装/启动。
}
```

安装源流程直接使用同一 verifier：

```dart
final installer = PluginInstaller(
  manager: manager,
  reader: reader,
  platform: platform,
  signatureVerifier: verifier,
  clock: hostClock,
);
final inspection = await installer.inspect(
  source,
  signatureEnvelope: decodedEnvelope,
);
if (!inspection.ok || inspection.signature?.isPublisherVerified != true) {
  // 不向用户展示为已验证发布者，也不能 apply。
}
```

未配置 verifier 时，installer 使用空的本地 trust store 与 `optional` 策略：无 envelope 的旧包保持 `unsignedAllowed`，提供 envelope 则 fail-closed（默认空 trust store 会得到 `unknownKey`）。配置 `required` verifier 后，无 envelope 返回 `signatureRequired`。成功 inspection 防御性复制 envelope 的形状字段；跨 installer 执行 install/update 时，`_apply` 会用当前 installer 的策略和 trust store 对保留 bytes/envelope 重新验签，不能把 optional 或另一信任域的结果带入 required。无论是否签名，既有 user approval、permissions、包校验、版本、依赖和平台检查均不跳过；`_apply` 仍只提交 inspection 私有保留的同一批 bytes 与 digest。日志只增加 status/keyId/hash，不记录 envelope 或签名字节。

若直接使用 verifier 而不使用 installer，host 必须自己完成组合顺序：load 成功 → 用同一批 retained bytes 调用 verifier → 根据 result 做授权。verifier 内部复制 bytes 只保证单次验证期间不被并发修改；跨调用、持久化、安装替换和并发更新的事务仍由调用方负责。本模块不读取文件、不联网、不维护进程级锁。

## 5. 明确未包含

- 没有接入私有市场/远程索引的签名元数据或任何 UI；签名默认仍是可选策略，不自动把历史未签名包标为恶意。
- 没有 PKI/root/delegation、x.509、key rotation 协议或网络 revocation。
- envelope 没有 timestamps/nonces，因此不提供 freshness 抗重放；freshness 属于调用方分发策略。
- 不宣称签名包在所有运行路径都可信：Dart Host 工厂、MCP 进程等既有能力边界不变。
- 没有实现动态包生成流水线或 HMR；没有 Android 真机验收。
- 用户于 2026-12-01 明确“没有 Windows 端了，Windows 只承担服务器”，因此本批不实现 Windows 客户端 WebView2/插件页适配，也不把 Windows 客户端列为待交付缺口。

## 6. 验证

采用测试先行。独立 verifier 的测试先因模块缺失 RED，再实现到 20/20 通过；installer 组合测试先因 `signatureVerifier` / `signatureEnvelope` / evidence / `signatureInvalid` 尚不存在而编译 RED，再实现到 `plugin_installation_test.dart` 28/28 通过。其中 4 个用例专门证明跨 installer 的 install/update 不能绕过当前 required 策略或不同 trust store。最终 `jingyu_plugin_runtime` 全量验证：`dart analyze --fatal-infos` 返回 exit 0 / `No issues found!`；`dart test` 返回 exit 0，结果为 `00:46 +425 ~1: All tests passed!`（1 个既有 POSIX-only skip）。这些测试证明安装检查边界的签名门禁，但不构成真实发布者运营、市场元数据或真机分发验收证据。
