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
- **文件名约定**：`<任意前缀>-<versionName>+<versionCode>.apk`，例如
  `jingyu-1.0.2+3.apk`。`versionName`/`versionCode` 必须与
  `apps/client_flutter/pubspec.yaml` 的 `version: 1.0.2+3` 一致。
- 不符合约定的文件（例如 `app-release.apk`）会被忽略；同版本号取修改时间最新者，
  不同版本号取 `versionCode` 最大者。
- 每次检查都会重新扫描目录，**上传后无需重启宿主**。SHA-256 按
  `(文件名, 大小, 修改时间)` 缓存，同一份文件只计算一次。

### 发布一个新版本

```bash
# 1) 递增 apps/client_flutter/pubspec.yaml 的 version（versionCode 必须比线上大）
# 2) 构建受保护签名的 release APK（见 apps/client_flutter/android/RELEASE_SIGNING.md
#    与 .github/workflows/android-release.yml），得到 app-release.apk
# 3) 先传临时名，再原子改名，避免用户下载到写了一半的包：
scp app-release.apk <user>@<host>:/tmp/jingyu-1.0.2+3.apk.part
ssh <user>@<host> 'mkdir -p /var/lib/jingyu/app-releases && \
  mv /tmp/jingyu-1.0.2+3.apk.part /var/lib/jingyu/app-releases/jingyu-1.0.2+3.apk'
# 4) 若使用自定义目录，在宿主环境里设置 JINGYU_APP_RELEASE_DIR=/var/lib/jingyu/app-releases
```

旧版本 APK 可以留在目录里（客户端只会拿 `versionCode` 最大的那份）；确认不再需要
回滚时再删除。目录只放 APK，不要放数据库、密钥或备份。文件要让运行宿主的用户
可读（例如 `chown jingyu:jingyu` 或 `chmod 644`），否则清单会把它当作不可读而跳过。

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
