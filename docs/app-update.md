# 应用内更新（服务器拉取安装包）

Android 客户端在 **设置 → 关于 → 应用更新** 里检查并安装新版本：从你自己的宿主
拉取最新 APK，校验 SHA-256 后交给系统安装程序确认。之后发布新版本只需要把
APK 放到宿主的安装包目录，不需要再逐个设备传包。

## 1. 用户侧流程

1. 打开 **设置 → 关于 → 应用更新**。
2. 点 **检查更新**：客户端向宿主读取最新安装包清单，与本机 `versionCode` 比较。
   - 服务器没有发布安装包：显示"服务器还没有发布安装包"。
   - 服务器版本不比本机新：显示"已是最新版本"，不会提供降级安装。
   - 有更新：显示版本号与大小，点 **下载并安装**。
3. 下载写入应用私有目录（`Android/data/com.jingyu.client_flutter/files/app-updates/`），
   边下边算 SHA-256；大小与摘要都匹配才会进入安装步骤，失败或取消都会删除半成品。
4. 首次安装需要在系统设置里允许本应用"安装未知应用"（页面会给出入口），
   然后在系统安装界面确认。应用不会静默安装。

## 2. 服务器侧：只放 APK

宿主新增模块 `app_update`，只读一个目录：

- 目录由 `JINGYU_APP_RELEASE_DIR` 指定；未设置时为 `<JINGYU_DATA_DIR>/app-releases`。
- 目录不存在或没有符合约定的文件时，清单返回 `available: false`，不影响宿主其它功能。
- **文件名约定**：`<前缀>-<versionName>+<versionCode>.apk`（前缀任意，例如 `jingyu`），例如
  `jingyu-1.1.0+8.apk`。`versionName`/`versionCode` 必须与
  `apps/client_flutter/pubspec.yaml` 的 `version: 1.1.0+8` 一致。
- 不符合约定的文件（例如 `app-release.apk`、`*.part` 临时文件）会被忽略；同版本号取修改时间最新者，
  不同版本号取 `versionCode` 最大者。
- 每次检查都会重新扫描目录，**上传后无需重启宿主**。SHA-256 按
  `(文件名, 大小, 修改时间)` 缓存，同一份文件只计算一次。

### 用工具生成版本化副本与交付清单（推荐）

发布包的真实版本在 APK 的二进制 `AndroidManifest.xml`（AXML）里；不要让发版人手工把
`app-release.apk` 改成带版本的文件名（手误会造成宿主按错误版本判断更新）。仓库提供
`tool/stage_app_update_release.py`：纯 Python 标准库读取 APK 内的 AXML（chunk/字符串池/
`<manifest>` 属性，支持 UTF-16 与 UTF-8 字符串池），**不需要 Android SDK、aapt 或 apkanalyzer**：

```bash
# 在仓库根目录，构建出通用 app-release.apk 之后运行
python tool/stage_app_update_release.py app-release.apk \
  --output-dir build/app-update \
  --pubspec apps/client_flutter/pubspec.yaml \
  --commit "$(git rev-parse HEAD)" \
  --run-id "local-$(date -u +%Y%m%dT%H%M%SZ)"
# 也可以用显式期望版本代替 --pubspec（二者互斥）：
#   --expected-version 1.1.0+8
```

工具会：

1. 从 APK 的 `AndroidManifest.xml` 读取 `versionCode`、`versionName` 与 `package`；
2. 与 `apps/client_flutter/pubspec.yaml` 的 `version:`（默认读取仓库内该文件）或
   `--expected-version` 的 `<versionName>+<versionCode>` **同时核对**两段版本；可用
   `--expected-package com.jingyu.client_flutter` 额外核对 APK 的包名（CI 已传入）；
3. 拒绝以下输入（退出码 1，不产生任何输出）：
   - 版本不符（APK 内版本与 pubspec/显式期望不一致）；
   - `.part` 未完成文件、截断/损坏的 ZIP、缺少 `AndroidManifest.xml` 的 APK；
   - 小于 1024 字节的 APK（宿主目录会把它当作占位文件忽略）；
   - 源文件名本身是宿主版本命名（如 `jingyu-1.0.2+3.apk`）但其中声明的版本与
     APK 内 `AndroidManifest.xml` 不一致（错名）；
4. 以原子方式写出版本化副本（先写 `<文件名>.part` 再 rename）与交付清单
   `app-update-manifest.json`（同样 `.part` 再 rename）；重复发布同一版本会原子替换旧副本。
   失败时清理 `.part`，不会留下半成品可见文件。

默认输出：

- `build/app-update/jingyu-1.1.0+8.apk`（文件名符合宿主约定；`--prefix` 可改前缀）；
- `build/app-update/app-update-manifest.json`（`--manifest` 可改路径）。清单是交付/审计记录，
  **宿主只按 APK 文件名解析版本，不读取该 JSON**；同一次构建的副本 SHA-256 与清单一致，
  并与 `app-release.apk` 相同。

清单字段示例（实际值由工具从 APK 读取/计算）：

```json
{
  "schemaVersion": 1,
  "fileName": "jingyu-1.1.0+8.apk",
  "versionName": "1.1.0",
  "versionCode": 8,
  "packageName": "com.jingyu.client_flutter",
  "sizeBytes": 12345678,
  "sha256": "64 位小写十六进制 SHA-256",
  "source": "app-release.apk",
  "commit": "构建提交 SHA",
  "runId": "CI run id 或本地标识",
  "prefix": "jingyu",
  "generatedAt": "2026-12-15T00:00:00Z"
}
```

CI 中 `.github/workflows/android-release.yml` 在现有许可证/ABI/资源与签名来源门禁
（`check_release_apk_licenses.py`、`verify_android_release_artifacts.py`）**之后**自动调用该工具，
把版本化副本与清单写入 `app-update/` 并随原有 APK/AAB/`SHA256SUMS` 等制品一并上传；它不改变原有
受验制品集合，也不替代原有签名与 ABI 门禁。上传后把 `app-update/jingyu-<版本>.apk`（以及清单）
部署到宿主安装包目录即可。

### 手工发布一个新版本

```bash
# 1) 递增 apps/client_flutter/pubspec.yaml 的 version（versionCode 必须比线上大）
# 2) 构建受保护签名的 release APK（见 apps/client_flutter/android/RELEASE_SIGNING.md
#    与 .github/workflows/android-release.yml），得到 app-release.apk
# 3) 用上面的工具生成版本化副本（build/app-update/jingyu-1.1.0+8.apk）；也可以不做第 3 步
#    而直接手工改名，但必须保证文件名里的版本与 APK 内 AndroidManifest.xml 完全一致
# 4) 先传临时名，再原子改名，避免用户下载到写了一半的包：
scp app-release.apk <user>@<host>:/tmp/jingyu-1.1.0+8.apk.part
ssh <user>@<host> 'mkdir -p /var/lib/jingyu/app-releases && \
  mv /tmp/jingyu-1.1.0+8.apk.part /var/lib/jingyu/app-releases/jingyu-1.1.0+8.apk'
# 5) 若使用自定义目录，在宿主环境里设置 JINGYU_APP_RELEASE_DIR=/var/lib/jingyu/app-releases
```

使用工具时，第 4 步改为上传 `build/app-update/jingyu-1.1.0+8.apk`（仍建议先传 `.part` 再
`mv` 到正式名）；清单可一并上传留档，不必放进安装包目录。

旧版本 APK 可以留在目录里（客户端只会拿 `versionCode` 最大的那份；同版本号取修改时间最新者）；
确认不再需要回滚时再删除。目录只放 APK，不要放数据库、密钥或备份。`.part` 与不符合命名的文件
（包括通用 `app-release.apk`）会被宿主忽略。文件要让运行宿主的用户可读（例如
`chown jingyu:jingyu` 或 `chmod 644`），否则清单会把它当作不可读而跳过。

## 3. 接口

两个路由都需要登录（`Access.authenticated`），不向匿名请求开放：

| 路由 | 说明 |
|---|---|
| `GET /api/v1/app/update` | 清单：`available`、`fileName`、`versionName`、`versionCode`、`sizeBytes`、`sha256`、`publishedAt`、`downloadPath`；没有发布时只有 `{"available": false}` |
| `GET /api/v1/app/update/download/{fileName}` | 二进制 APK（`application/vnd.android.package-archive`），`Content-Length` 为精确字节数 |

路由常量在 `packages/jingyu_protocol/lib/src/routes.dart`（`Routes.appUpdate`、
`Routes.appUpdateDownload`）。模块在 `apps/host/lib/src/app_update/`，装配在
`composePlatform` 与 `defaultModules` 末尾。

## 4. 安全边界

- 清单与下载都要求登录；安装包目录只读，宿主不提供上传接口。
- 下载文件名经过白名单校验（单层、无 `/`、`\`、`..`），不能越出安装包目录。
- 客户端校验精确字节数与 SHA-256，校验失败不交给安装程序。
- Android 系统安装程序本身要求升级包与已安装应用**同签名**，篡改包无法覆盖安装。
- 安装始终经过系统安装界面确认；"安装未知应用"授权由用户显式给出。
- 内部响应头（含服务器文件路径）在 `http_server.dart` 写出前剥掉，不会发给客户端。

## 5. 已知限制

- 仅 Android 客户端；其它平台入口如实显示不可用。
- 不做断点续传：下载失败或取消后重新下载整包。
- 不做后台自动检查或推送，检查由用户点击触发。
- 旧宿主没有这两个路由时，客户端提示"宿主版本较旧"，需要先升级宿主。
- 第一个带本功能的 APK 仍需按旧方式安装一次；之后的版本才能走应用内更新。
