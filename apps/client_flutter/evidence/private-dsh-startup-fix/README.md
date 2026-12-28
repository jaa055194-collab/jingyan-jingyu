# 私有 DSH 包启动崩溃与引擎启动崩溃 — 模拟器红绿证据

- 基线：`8eaf901f6a5fb5f6f1b8b8a0dae46953c1471e72`（含 #515、#516），未接入本修复。
- 修复：本 PR（release `proguard-rules.pro` + `PrivateDshLaunchPlan` ICU 正则 + `start` 捕获 `Throwable`）。
- 设备：Android Emulator `sdk_gphone64_x86_64`，API 36，x86_64，1080×2400，SELinux Enforcing。
- 安装：`pm install -r` 覆盖同 key 的 `versionCode=12` 旧包（成功升级到 13，`1.3.0`），随后冷启动。
- 包体（After）：`jingyu-private-dsh-x86_64-release.apk`，279,066,791 B，SHA-256 `64bf021a7eae7ee5f1731a47777f809c027ae5b24e426c1486a4f7b821133ee2`，固定 debug key `5cefef894411a93c866ad8c5a15f67a5ffecc79a65928d97e704552eb641fdc9`。
- 包体（Before 启动崩溃）：279,000,999 B，SHA-256 `9084e32c597e3011acf5690dd09736bba30b8a376c42083d065a85b303bb436c`；包体（Before 引擎启动崩溃，WorkManager 修复后）：279,066,787 B，SHA-256 `4f9f389d096b887cd9b8b51de7c56bd88b70fa81f5f03b177537d30506e3bdc9`。

## 一、启动即闪退（release R8 裁剪 WorkManager Room 构造）

**Before**：`before-launch-crash.png`

启动图标点开后进程在 `installContentProviders` 阶段崩溃，桌面回到 Launcher；`topResumedActivity` 为 `com.google.android.apps.nexuslauncher/.NexusLauncherActivity`。

```text
java.lang.RuntimeException: Unable to get provider androidx.startup.InitializationProvider: ... java.lang.NoSuchMethodException: androidx.work.impl.WorkDatabase_Impl.<init> []
Caused by: java.lang.NoSuchMethodException: androidx.work.impl.WorkDatabase_Impl.<init> []
    at java.lang.Class.getDeclaredConstructor(Class.java:3067)
    at androidx.work.WorkManagerInitializer...
```

**After**：`after-launch.png`

`topResumedActivity` 为 `com.jingyu.client_flutter/.MainActivity`，应用进程存活，`logcat -b crash` 为 0 行，真实首页「鲸言鲸语 · 初次设置」可交互；连续 14 次轮询崩溃缓冲均为 0 行。

## 二、开启本机 Agent 时引擎启动崩溃（Android ICU 正则）

**Before**：`before-dsh-start-crash.png`

开启「本机 Agent」后进程崩溃回桌面，崩溃缓冲：

```text
FATAL EXCEPTION: jingyu-private-dsh
java.lang.ExceptionInInitializerError
    at com.jingyu.client_flutter.official.PrivateDshRuntimeDriver.start$lambda$0
Caused by: java.util.regex.PatternSyntaxException: Syntax error in regexp pattern near index 18
    \{[A-Z][A-Z0-9_]*}
    at com.android.icu.util.regex.PatternNative.compileImpl(Native Method)
```

rootfs 首次安装本身已成功（`files/private-dsh` 约 1.17 GB，`rootfs.version = r17-dsh0.3.0-rc.2-node24.22.3-ubuntu24.04.5-9160fccc425a`）。

**After**：`after-dsh-running.png` + `after-dsh-running-snapshot.json`

同一页面显示 `Agent 运行中`；进程快照包含 `libproot.so … dsh web --host 127.0.0.1 --port 3080 --no-open` 与其子进程 `node … @deepseek-ai/dsh/lib/bin.js web`，`OfficialRuntimeService` 为前台服务，回环 `127.0.0.1:3080` 监听，崩溃缓冲 0 行。

DSH 认证拒绝路径：`dsh-noauth-401.json`（无 Cookie `GET /` → 401）、`dsh-wrongtoken-401.json`（错误 token → 401 `dsh web authentication required`）。

## 边界

- 本证据为 API 36 x86_64 模拟器，公共代码路径一致；ARM64 真机无实体设备连接，需另行设备取证。
- 应用内「本机 AI 会话 / 模型中心」仍显示 `本机会话暂不可用`：私有驱动按设计未实现会话/人格绑定钩子（保持公开默认的 unavailable），这与 DSH 引擎是否运行无关。
- 证据文件不包含任何密钥；DSH 启动参数仅含本地路径与固定端口。
