# 私有 DSH 集成构建（仅 opt-in）

这条路径把已锁定的官方 DSH 运行时和私有适配层打进鲸言鲸语 APK；它不是公开发布流的默认值，也不会改变公开包的 `runtime_unavailable` 回退。

## 输入与边界

- 基线：`main=a7e523f3`（提交 PR 前必须 rebase 到当前 main）。
- 官方运行时：来自官方单 ABI DSH APK 的 `assets/runtime/` 与对应 ABI 原生库，使用 `tool/prepare_private_dsh_runtime.py` 先校验再暂存到仓库外目录。当前已锁定的是 `dshGoPin=ee03be9f5a72750c77372148007f22fa22af1e63`、`dsh=0.3.0-rc.2`、`node=24.22.3`。
- ABI：每次只构建一个 `arm64-v8a` 或 `x86_64`；不把多个 rootfs 混进一个 universal 包，也不把没有运行时支持的 ABI 标为 DSH 支持。
- 源码：私有构建时从明确的 `JINGYU_DSH_GO_HOME` 暂存 `TarExtractor.kt`、`ParallelXZInputStream.kt`、`AssetSeekableInputStream.kt`，不把上游 AGPL 源码或 201MB rootfs 提交到公开仓库。许可证审查与分发义务仍需私有发布方负责。
- 目标 SDK：不擅自降低 targetSdk；是否能在 Android 26–36 真机上执行 PRoot 仍需真机验证。

## 暂存官方载荷

```powershell
python tool/prepare_private_dsh_runtime.py `
  --apk <official-arm64.apk> `
  --abi arm64-v8a `
  --output-dir <outside-repo>/runtime-stage/arm64-v8a `
  --expected-apk-sha256 <official-apk-sha256>
```

工具会核对官方 APK、manifest、rootfs 字节数/SHA-256、所需 `libproot.so`、`libproot-loader.so`、`libtalloc.so`、`libandroid-shmem.so` 和运行时许可，然后输出 `private-runtime-lock.json`。缺任一项即失败，不产生可用暂存目录。

## 构建私有 APK

```powershell
python tool/build_private_dsh_apk.py `
  --abi arm64-v8a `
  --runtime-dir <outside-repo>/runtime-stage/arm64-v8a `
  --dsh-go-home <dsh-Go-checkout> `
  --output-dir <outside-repo>/deliver/arm64-v8a `
  --commit <commit-sha> `
  --unsigned
```

`--unsigned` 是显式的本地验证选项，生成不可直接安装的未签名 APK；没有它，仍沿用现有受保护签名门禁，不能用 debug key 冒充发布签名。输出目录只在以下检查全部通过后才生成：

1. 最终 APK ZIP CRC、manifest schema/ABI、rootfs/layer 字节数与 SHA-256；
2. 运行时 xz/gz/zst/tar 资产未压缩存储；
3. manifest 声明的原生库与四个必需 PRoot 库；
4. 私有驱动、注入入口和上游解包类的真实 DEX 描述符；
5. 现有 APK license/resource gate。

输出包括 `PRIVATE-DSH-PROVENANCE.json`、`PRIVATE-DSH-APK-GATE.json` 和 `apk-licenses.json`。`runtimeVerified` 永远是 `false`：静态打包通过不等于真机运行通过。

## 运行时适配范围与未完成验收

- 已实现私有 `OfficialRuntimeDriver` 注入、官方 manifest/归档校验、PRoot 启动、严格 token/回环端口就绪、按 generation 的启动/停止围栏、PID 文件与 UID 校验下的 SIGTERM→SIGQUIT 停止，以及原子首次安装/同版本复用。
- 已实现公开默认 no-op 与私有实现的分离；`MainActivity` 在创建 runtime channel 前安装驱动，未改前台服务启停或设置页开关。
- 会话导入、人格材料绑定、电话任务计数/审批遥测仍保持公开接口的诚实不支持状态，不能据此宣称完整私有 DSH 功能已验收。
- 真机安装、rootfs 解包、官方页面鉴权、真实模型一轮、读写工具、进程清理、账号隔离和 API 26–36 兼容性尚未验证。
- 运行时升级遇到不同或未识别的已有 rootfs 会拒绝覆盖，需后续提供明确的用户重置流程；冷启动/强杀后的残留 PRoot/Node 清理也需专项验证。

## 测试

```powershell
python -m unittest discover -s tool -p 'test_*private_dsh*.py'
# 公开 Android JVM 回归（不要设置 JINGYU_PRIVATE_DSH）
cd apps/client_flutter/android
.\gradlew.bat :app:testDebugUnitTest --no-daemon
```

私有 Android JVM 单测需要设置 `JINGYU_PRIVATE_DSH=true`、`JINGYU_DSH_ABI`、`JINGYU_DSH_RUNTIME_DIR`、`JINGYU_DSH_GO_HOME`，再运行同一 Gradle 任务。私有 runtime/source 输入和真实 APK 不进入公开 CI。
