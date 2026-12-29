# 本机 DSH 插件跨重启核验

适用范围为已授权的私有构建材料和隔离测试环境。探针在 `apps/client_flutter/android/app/src/testPrivateDsh/kotlin/com/jingyu/client_flutter/official/PrivateDshProfileProbe.mjs`，不随生产 APK 打包，不修改启动驱动或原始 rootfs 归档。

## 如何判断旧证据

旧工单的 `guest-step4-output.txt` 记录了测试人员补齐 pnpm 启动器执行位后，在 web 配置中安装 `@deepseek-ai/dsh-tool-bash@0.3.0-rc.2`。安装后的 `package.json` 有对应的 `dependencies` 条目。这个包没有声明 `dsh.bundle`，因此只作为普通依赖存在。判断它是否留存，要检查依赖声明和已安装包，不能要求它进入激活列表。

`guest-step5-output.txt` 在执行卸载前已经缺失这个依赖，同一脚本随后调用了 `plugin remove`。两次记录之间缺少连续的清单快照，也无法证明期间没有进行过卸载或重跑脚本。另一次原生应用核验的 `plugin-persistence-before-stop.txt` 和 `plugin-persistence-after-stop.txt` 显示清单大小及修改时间未变，不能仅凭 `cordis.yml` 被重写推断插件被清除。

已检查上游 `local-web.mjs`、`dsh/src/profile-boot.ts`、`dsh-app-boot/src/profile.ts` 与插件管理器。正常 web 入口只在清单缺失时初始化，追加内置 bundle 时保留其他字段。带模板重置参数的恢复入口会替换自定义配置，正常启动并未传入该参数。没有证据支持在应用启动时用旧快照覆盖当前清单，这种做法会使用户明确卸载的包重新出现。

## 分开核验安装、加载和卸载

探针每次创建新的临时用户目录、独立的 DSH 配置和本地 pnpm 存储。测试包只有元数据与空补丁，使用离线文件依赖，禁用安装脚本。探针不读取已有用户配置，也不使用模型服务。每轮结束后清除本次临时目录。请只使用可信的私有构建输入。

1. 在独立 web 配置中安装一个普通依赖和一个声明 `dsh.bundle` 的本地包。
2. 在列出插件前后分别检查清单、磁盘安装版本和 bundle 选择。普通依赖不能被误激活。
3. 连续两次启动独立进程，核对上述状态以及加载器实际解析的 bundle。
4. 经插件管理器明确卸载两个包。再启动两次，确认依赖、安装目录和激活列表都没有恢复它们。

### 构建机模式

从仓库根目录运行。第一个路径参数指向上游 ABI 构建工作目录，其中有 `dsh-prefix` 和 `pnpm-prefix`。第二个指向提供 `local-web.mjs` 与 `boot-cache.mjs` 的上游目录。

```powershell
$probe = 'apps/client_flutter/android/app/src/testPrivateDsh/kotlin/com/jingyu/client_flutter/official/PrivateDshProfileProbe.mjs'
node $probe --stage 'D:/private-runtime/.work/x86_64' 'D:/private-runtime/boot'
```

该模式使用真实 DSH 插件管理器、随构建提供的 pnpm、官方 web 预加载和 `prepareProfile`。每轮都建立新 Node 进程。此模式没有启动 Android、PRoot 或 Web 服务，不覆盖 Android 的权限、进程终止和运行时挂载差异。

### 私有测试 guest 模式

在一次性测试副本中运行，将探针作为单个文件放到 guest 的临时目录，使用构建中原有的 Node 与 DSH 启动器。请勿把探针打入分发归档。

```sh
/opt/node/bin/node /tmp/PrivateDshProfileProbe.mjs --guest
```

这一模式经 `/usr/local/bin/dsh plugin --profile web` 真实调用 pnpm，因而能暴露启动器执行位缺失。每轮先在临时配置上启动完整的 `dsh web`，只监听随机选取的回环端口。探针等待就绪后停止自己创建的子进程，再核对加载结果和包列表。它不打印启动 URL、令牌或子进程输出。出现非零退出时应保留失败阶段与错误码，在全新的临时目录重跑，避免把一次包含卸载的脚本重复用于同一个用户配置。

## 本轮结果

构建机用 x86_64 的 DSH 0.3.0-rc.2 和 pnpm 11.28.5 进行了隔离验证。普通依赖与可激活 bundle 经两次进程重启保留，明确卸载后经两次进程重启均未恢复。未对完整 Android guest 或 ARM64 真机作同等验证。现有证据不足以定位旧记录的清单丢失位置，未改写产品端的插件列表。

## 本机会话跨进程核验

从仓库根目录执行 `node --test tool/private_dsh_sessions.test.mjs` 可检查本机桥接逻辑和写盘失败重试。以下可选探针还会启动三个独立的真实 DSH web 进程，需要本机可运行的 Node、与其平台匹配的原生依赖，以及含 `dsh-prefix` 的私有 ABI 构建目录。探针只用 Python 标准库，不下载依赖。

```powershell
python -B tool/probe_private_dsh_sessions.py `
  --stage 'D:/private-runtime/.work/x86_64' `
  --node 'D:/host-tools/node.exe' `
  --native-modules 'D:/host-tools/node_modules' `
  --koffi 'D:/host-tools/node_modules/@koromix/koffi-win32-x64/win32_x64/koffi.node'
```

当构建目录已具备宿主平台依赖时可省略最后两个选项。`--native-modules` 仅设置子进程的 `NODE_PATH`。`--koffi` 可为 Windows 上复用 Linux 构建材料的测试提供文件锁原生库，版本必须与构建目录中的 `koffi` 一致。缺少该库可能使 JSONL 持久化在创建阶段失败。探针将库复制到一次性目录，通过 Koffi 支持的 `resourcesPath` 加载，保留引擎原有文件锁与写盘检查。

探针创建临时用户目录和独立的 DSH 配置，只将扩展副本中的工作区与收据目录改到测试目录。每次启动使用随机回环端口，使用合成的人格和会话，不调用模型，不输出登录地址或引擎原始日志。三轮依次检查空会话创建、附着、列表与首帧，强制结束进程后重新绑定并核对同一会话和摘要，再次重启后确认只有匹配的已撤销代次可完成清理重试。每轮只终止探针启动的进程。此核验覆盖宿主机 DSH 引擎和桥接扩展，Android 的 PRoot、WebView 与系统权限仍需独立验证。

## 重启后的本机 AI 人设

DSH 首页可能在重启后复用空会话，并让它使用 Standard mode。即使会话 ID 和创建时记录的人设都没变，当前运行的人设也可能已经改变。核验时要同时查看最新会话投影和运行中 Agent 的预设。只有创建记录、授权、代次和工作区均匹配时，才允许重新附着。

1. 在隔离档案中创建一个本机 AI 空会话，退出引擎，保留用户目录。重启后先打开普通首页，再选“打开本机 AI 会话”。
2. 若首页复用了原 ID 并改为标准模式，只读检查应返回未就绪。重新附着只对可选预设、尚未发送过消息且没有进行中轮次的同一空会话恢复绑定。再次核对投影和运行中的预设，确认没有创建副本。
3. 确认页面显示本机 AI 的名称。输入测试草稿但不发送，返回鲸言再进入，检查是否仍是同一会话和草稿。普通首页与指定会话入口都要单独验证。
4. 另一个档案、已开始对话、只有迁移缓存或无法确认当前预设的会话均不得被改写。此时保留映射并报告未就绪。
