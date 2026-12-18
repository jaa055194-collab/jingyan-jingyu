# 第三方软件声明（THIRD_PARTY_NOTICES）

> 本项目自身许可见根目录 [LICENSE](LICENSE)（MIT）。以下组件保留各自许可，本文件仅作登记与归属说明，不改变第三方版权。

本文件登记本项目（鲸言鲸语）引入的第三方开源组件及其许可证：

- Dart 包依赖：通过 `pubspec.yaml` 声明、由 pub 解析后落于本地 pub 缓存，本仓库不内嵌其源码。
- Android 依赖：通过 Gradle 声明、从 Google Maven 解析，本仓库不内嵌其源码。
- 构建时拉取的运行时：由脚本按固定版本与 SHA-256 下载，不进仓库；Android 构建把它与其许可证文件一起打进安装包。
- 改编片段：改编进本仓库源码的第三方代码，在对应文件头保留原版权与许可声明。

完整许可证文本以上游仓库、本地 pub 缓存或 Gradle 缓存中的 `LICENSE` 文件为准；本文件仅作登记与归属说明。

## Dart 包依赖

### archive

- 版本：3.6.1
- 许可证：MIT
- 上游：<https://github.com/brendan-duncan/archive>
- 用途：纯 Dart 的 zip 解码与条目读取，用于插件包（bundle）安全校验（`validatePluginPackage`）。

### crypto

- 版本：3.0.x
- 许可证：BSD-3-Clause
- 上游：<https://github.com/dart-lang/crypto>
- 用途：计算插件包字节的 sha256，用于完整性比对（`validatePluginPackage`）；并为每个插件 bundle 派生稳定的私有 WebView origin（`PluginWebLaunch`）。

### cryptography

- 版本：2.9.0（B5 直接依赖，约束 `^2.9.0`）
- 许可证：Apache-2.0
- 上游：<https://github.com/dint-dev/cryptography>
- 用途：插件发布者 detached Ed25519 签名的验签；签名绑定实际加载的 bundle id/version 与归档 sha256，信任键、撤销与有效期由调用方注入，不进行联网密钥发现。

### pointycastle

- 版本：3.9.1（宿主直接依赖，约束 `^3.9.1`）
- 许可证：MIT
- 上游：<https://github.com/bcgit/pc-dart>
- 用途：宿主存储的跨平台 AES-256-GCM（Linux/其它 POSIX 上没有 Windows BCrypt 时的纯 Dart 实现）与迁移/备份包的 PBKDF2-HMAC-SHA256 派生；密文格式与 Windows BCrypt 实现一致。

### IANA Time Zone Database（tzdata 2026e）— public domain

- 来源：IANA Time Zone Database，版本 2026e（<https://www.iana.org/time-zones>），数据本身为 public domain。
- 用途：`packages/jingyu_core/lib/src/time/iana_tz_data.dart` 为签入的紧凑 Dart 常量时区数据（1970-01-01..2038-01-01 的偏移与 DST 跳变），供宿主/core 离线解析 IANA 时区，不依赖运行时文件或网络。
- 生成：`packages/jingyu_core/tool/generate_iana_tz_data.dart` 在开发期从 pub 包 `timezone` 0.11.2 内置的 `latest_all.tzf`（tzdata 2026e）导出；该包为 BSD-3-Clause（Copyright (c) 2014, timezone project authors），仅作开发期生成工具（dev_dependency），不进入运行时依赖。

### jingyu_llama_android / llama.cpp

- 实现：仓库内 `packages/jingyu_llama_android` 的自有 Dart FFI/C++ 薄封装，Android ARM64 / API 26+；不使用第三方插件的 `jni_wrapper.cpp`。
- llama.cpp：b8201 源码快照，原样取自 `llama_flutter_android 0.2.6`（pub archive SHA-256 `7f31b242a8a19ad2ee3a7cbf1ed4ac3bb17c19d4e360d19ae1ea24bdd86f5b05`）的 `android/src/main/cpp/llama.cpp`；快照归档 3,775,390 字节，SHA-256 `fd691e5ff562d7200480c56d181894b31aea5e7a11342b8513e2cc81e6dd03d7`，CMake 每次配置强制核对。
- 许可证：llama.cpp MIT（Copyright (c) 2023-2026 The ggml authors）。上游：<https://github.com/ggml-org/llama.cpp>；来源包归属 <https://github.com/dragneel2074/Llama-Flutter>。
- 用途：在 Android 应用内直接加载 GGUF 并生成文本；不启动兼容 HTTP 服务，不保留跨回复 KV context，不写 prompt/path/token 日志。完整许可文本随 `apps/client_flutter/assets/licenses/llama_runtime.txt` 打进应用，可在「手机本机模型 → 许可与来源」阅读。

### Qwen2.5 0.5B Instruct GGUF（按需下载，不随 APK 预装）

- 模型/权重许可：Apache-2.0，Copyright 2023 Alibaba Cloud；上游 <https://huggingface.co/Qwen/Qwen2.5-0.5B-Instruct-GGUF>，模型许可全文来自 <https://github.com/QwenLM/Qwen> 并随 `qwen2.5.txt` 打进应用。
- 固定 revision：`9217f5db79a29953eb74d5343926648285ec7e67`；文件 `qwen2.5-0.5b-instruct-q4_k_m.gguf`；精确大小 `491400032` 字节；SHA-256 `74a4da8c9fdbcd15bd1f6d01d621410d31c6fc00986f5eb687824e7b93d7a9db`。
- 用途：用户在手机设置中显式确认后，下载到应用私有的 no-backup 模型目录；只有大小、SHA-256、GGUF 头部、原生加载和试运行全部通过才可选择。下载源或内容损坏不会替换旧权重。

### path（传递依赖）

- 版本：随依赖解析（1.9.x）
- 许可证：BSD-3-Clause
- 上游：<https://github.com/dart-lang/path>
- 用途：`archive` 的运行时传递依赖（路径处理），非本项目直接依赖。

### pub_semver

- 版本：2.2.1
- 许可证：BSD-3-Clause
- 上游：<https://github.com/dart-lang/tools/tree/main/pkgs/pub_semver>
- 用途：解析插件 bundle 的语义化版本与依赖版本区间（`PluginBundle` / `PluginDependency`）。

### collection（传递依赖）

- 版本：随依赖解析（1.19.x）
- 许可证：BSD-3-Clause
- 上游：<https://github.com/dart-lang/collection>
- 用途：`pub_semver` 的运行时传递依赖，非本项目直接依赖。

## Android 依赖

### androidx.webkit

- 版本：1.18.0
- 许可证：Apache-2.0
- 上游：<https://github.com/androidx/androidx/tree/androidx-main/webkit>
- 用途：Android 端 Live2D 预览。`WebViewAssetLoader` 只在 `https://appassets.androidplatform.net` 上按白名单提供查看器文件与暂存的模型文件；`WebViewCompat.addWebMessageListener` 承载页面与 Flutter 之间的 `Live2DBridge` 消息。

## 构建时拉取的运行时

### PurismCore Web 运行时

- 版本：v1.1.0（`PurismCore-v1.1.0-Web.zip`，SHA-256 `ee229d1b28c33a9f57f02c777f8633141042cd771e5e47bf4795ba345b3a0b39`）
- 许可证：MIT（Copyright (c) 2026 Sakura Motion Project）
- 上游：<https://github.com/SakuraMotion/PurismCore>
- 用途：Live2D 查看器中的 Cubism Core 兼容运行时 `purismcore.js`。`packages/jingyu_live2d_web/tool/fetch_purismcore.ps1` 下载并校验后，只把 `purismcore.js` 与 `LICENSE` 复制到被 git 忽略的 `web/runtime/purismcore/`；Android 构建把这两个文件一起打进安装包。
- 不分发任何模型、`.moc3` 或纹理；上游 `LICENSE_TESTDATA`（CC0）覆盖的测试数据不进仓库，也不进安装包。

## 改编片段

### PurismCore viewer 示例

- 版本：v1.1.0 的 `src/samples/viewer/graphics.c` 与 `src/samples/viewer/shaders/draw.frag`
- 许可证：MIT（Copyright (c) 2026 Sakura Motion Project）
- 上游：<https://github.com/SakuraMotion/PurismCore/tree/v1.1.0/src/samples/viewer>
- 改编位置：`packages/jingyu_live2d_web/web/live2d_renderer_webgl.js` 的相机计算（`updateProjection()`、`computeFit()`，对应上游 `WorldToScreen()`、`FitView()`），以及 `DRAW_FRAGMENT_SHADER` 的乘算色、屏幕色与预乘步骤。文件头保留原版权与许可声明。

### pixi-live2d-display（FocusController）

- 来源：`guansss/pixi-live2d-display@31317b37d5e22955a44d5b11f37f421e94a11269`，`src/cubism-common/FocusController.ts` L3-86 与 `src/cubism4/Cubism4InternalModel.ts` L239-249。
- 许可证：MIT（Copyright (c) 2020 Guan）。上游：<https://github.com/guansss/pixi-live2d-display>
- 改编位置：`packages/jingyu_live2d_web/web/live2d_behavior.js` 的视线焦点插值与视线参数映射（ES5 重写）。文件头保留原版权与 MIT 全文。

### airi（眨眼、扫视间隔、呼吸与口型释放）

- 来源：`moeru-ai/airi@68b35a7b4e7f90fb5e3d6bcbe98c98b17c1cfa9f`，`packages/stage-ui-live2d/src/composables/live2d/motion-manager.ts` L317-507、L791-840，`stores/motion-control.ts` L100-106、L148-215，`utils/eye-motions.ts` L1-32，`composables/live2d/animation.ts` L19-23。
- 许可证：MIT（Copyright (c) 2024-PRESENT Neko Ayaka）。上游：<https://github.com/moeru-ai/airi>
- 改编位置：`packages/jingyu_live2d_web/web/live2d_behavior.js` 的眨眼时序与缓动、扫视目标与间隔表、呼吸曲线默认值、口型 smoothstep 释放（ES5 重写）。文件头保留原版权与 MIT 全文。

### Kokoro-Engine（口型平滑因子）

- 来源：`chyinan/Kokoro-Engine@0272b2f009011dace181570a4faf7455c7ba8426`，`src/features/live2d/LipSyncProcessor.ts` L80-88。
- 许可证：MIT（Copyright (c) 2026 chyinan）。上游：<https://github.com/chyinan/Kokoro-Engine>
- 改编位置：`packages/jingyu_live2d_web/web/live2d_behavior.js` 的帧率无关口型 EMA 因子。文件头保留原版权与 MIT 全文。

### Mocari（physics3 与 pose3 求值）

- 来源：`Eatgrapes/Mocari@29a4792f93b7075049cee080ba11a3c834efd01c`，`src/core/physics.rs`（物理粒子链、归一化、固定步长与输出）与 `src/json/pose3.rs`（姿态组淡入与链接部件）。
- 许可证：MIT（Copyright (c) 2026 Eatgrapes）。上游：<https://github.com/Eatgrapes/Mocari>
- 改编位置：`packages/jingyu_live2d_web/web/live2d_physics.js` 与 `web/live2d_pose.js`（ES5 重写）。文件头列出逐段行号并保留原版权与 MIT 全文。未使用 Mocari 的示例模型（Live2D Free Material License）。

### psd2live（仅 physics.rs 的角度方向包裹循环）

- 来源：`tsunehimatoi/psd2live@f6d27de4baebe2f25144e1cc2422dc50a34b5e01`，仅 `runtime/src/physics.rs` L44-53。
- 许可证：运行时目录为 MIT（Copyright (c) 2026 PSD2Live contributors）；仓库根目录为 GPL-3.0，未使用其任何其他文件。上游：<https://github.com/tsunehimatoi/psd2live>
- 改编位置：`packages/jingyu_live2d_web/web/live2d_physics.js` 的 `directionToRadian` 包裹循环。文件头保留其版权与 MIT 全文。

### motion3 / exp3 / physics3 / pose3 公开格式

- 来源：Live2D/CubismSpecs `e2de04dd4514`，`FileFormats/motion3.json.md`、`FileFormats/exp3.json.md`、`FileFormats/physics3.json.md` 与 `FileFormats/pose3.json.md`（公开格式说明；上游没有 LICENSE 文件）。
- 上游：<https://github.com/Live2D/CubismSpecs>
- 用途：`packages/jingyu_live2d_web/web` 的 motion、expression、physics 与 pose 模块按公开格式说明实现解析与求值，没有复制其文本或 Cubism Framework/Samples 的代码；Cubism Framework 只用作行为参考，未随包分发。

### Flutter 平台视图测试替身

- 来源：flutter/flutter 的 `packages/flutter/test/services/fake_platform_views.dart`
- 许可证：BSD-3-Clause（Copyright 2014 The Flutter Authors）
- 上游：<https://github.com/flutter/flutter/blob/master/packages/flutter/test/services/fake_platform_views.dart>
- 改编位置：`apps/client_flutter/test/live2d_native_fake.dart`，仅为测试代码，不进安装包。文件头保留原版权与许可声明。

### Kurolace Memory Models（随宿主内置，不联网下载）

- 实现：`apps/host/lib/src/ai/memory/kurolace_{assets,runtime,tokenizer}.dart` 的 Dart ONNX 封装与 BERT WordPiece 分词；推理由 `onnxruntime_core` + `onnxruntime_binaries` 在宿主进程内完成，模型文件随 `apps/host/assets/kurolace/` 分发。
- 模型：`kurolace-embed-small-zh-v1.1`（512d 粗排，`model_quantized.onnx` 23,991,106 字节，SHA-256 `68e29cf60aadf478ef8fd4479d53e050149614ecce6db5aeca2363a7b8bc5c3f`）；`kurolace-reranker-tiny-zh-v1`（精排，`model_quantized.onnx` 24,271,371 字节，SHA-256 `cfb9a598cdf921019b8a49457b40d8f67b8ab46ec2ff7fa2bbc874c0ef2e9961`）。两份 `vocab.txt` 均为 109,540 字节，SHA-256 `45bbac6b341c319adc98a532532882e91a9cefc0329aa57bac9ae761c27b291c`。
- 代码/文档许可证：Apache-2.0（Copyright (c) 2026 Kurolace contributors）；全文随模型放在 `apps/host/assets/kurolace/licenses/Kurolace-Apache-2.0.txt`。上游：<https://github.com/bxybfy-hash/kurolace-memory-models>；权重镜像来源：<https://huggingface.co/kurolace/kurolace-embed-small-zh-v1.1>、<https://huggingface.co/kurolace/kurolace-reranker-tiny-zh-v1>。
- 权重附加限制：上游 README 明确模型权重仅供学习、研究与个人项目交流；商业部署前须自行核验其上游公开数据集（PsyQA/SoulChat/NaturalConv/LCQMC/LCCC 等）的许可。本项目按所有者确认的非商业个人项目范围内置；如用途变化，须先重新核验并取得相应许可。
- 隐私：只在用户显式开启该 AI 的“Kurolace 语义检索”开关后才加载模型；仅对已获授权、active 的本人私聊 T0/T1 记忆做排序，不写入模型文件、不下载、不记录正文或向量；失败自动回退最新优先。

## 说明

- Dart 包与 Android 依赖均以依赖方式使用，未修改其源代码；PurismCore 运行时原样分发，未作修改。
- MIT、BSD-3-Clause 与 Apache-2.0 均要求再分发时保留原版权声明与许可证文本；相应全文见各上游仓库及 pub、Gradle 缓存中的 `LICENSE` 文件。PurismCore 的 `LICENSE` 随运行时一起打进安装包。
- 本清单仅登记当前已引入的组件；后续新增依赖须在此补充登记。

## VRM 兜底资源（D5b）

- **three.js** `0.180.0`：MIT，Copyright 2010-2025 three.js authors；来源 <https://github.com/mrdoob/three.js/tree/r180>。仓库内置 `packages/jingyu_live2d_web/web/vrm/vendor/three.module.js` 与其 `GLTFLoader`/`BufferGeometryUtils`，仅由本地 VRM 兜底页面加载，不发网络请求。MIT 全文见同目录 `LICENSE-three.txt`。
- **@pixiv/three-vrm** `3.4.3`：MIT，Copyright (c) 2019-2025 pixiv Inc.；来源 <https://github.com/pixiv/three-vrm/tree/v3.4.3>。仓库内置 `packages/jingyu_live2d_web/web/vrm/vendor/three-vrm.module.js`。MIT 全文见同目录 `LICENSE-three-vrm.txt`。
- **默认 VRM 资产（Seed-san）**：`packages/jingyu_live2d_web/web/vrm/default.glb` 与 `packages/jingyu_street3d_web/web/assets/vrm/default.glb` 为同一份逐字节副本（**10,917,800 字节**，SHA-256 `624d0d554bc205bbdc33e22a68a2c3c20edebb3e573011ead8878a65e5329b23`）。模型 **Seed-san** by **VirtualCast, Inc.**，来源 <https://github.com/vrm-c/vrm-specification/tree/master/samples/Seed-san/vrm/Seed-san.vrm>，许可 [VRM Public License 1.0](https://vrm.dev/en/licenses/1.0/index)。文件内 `VRMC_vrm.meta`：`allowRedistribution=true`、`avatarPermission=everyone`、`modification=allowModificationRedistribution`、`creditNotation=required`、`licenseUrl=https://vrm.dev/licenses/1.0/`。**再分发须署名 "Seed-san model by VirtualCast, Inc."**。未使用 Cubism SDK/Core 资产；无外部 URI。

## 室内家具与贴图（Poly Haven，CC0 1.0）

- **来源**：[Poly Haven](https://polyhaven.com)，许可 **CC0 1.0 Universal**（<https://creativecommons.org/publicdomain/zero/1.0/>），可再分发、可商用、无需署名。
- **范围**：`packages/jingyu_street3d_web/web/assets/interior/cells/*.glb` 内嵌的室内家具模型与贴图（33 个源模型、9 张贴图、1 个 HDRI 的素材库中，导出使用其子集；房屋平面与壳体为本项目自制）。随包 VRM 形象不是 CC0，见下一节。
- **仓库内记录**：`packages/jingyu_street3d_web/web/assets/interior/source/LICENSES.md`（逐项作者/来源表）与 `source/polyhaven.json`（43 条机器可读记录）；随包 GLB 的字节数与 SHA-256 见 `packages/jingyu_street3d_web/CREDITS.md`。后续新增或替换室内素材须同步更新这两份记录。

## Live2D RAR 解包（设备本机）

- **junrar** `8.1.2`：UnRAR License（Alexander Roshal 及其许可条款，README 另注明“不得用于开发与 RAR/WinRAR 兼容的压缩器”）；来源 <https://github.com/junrar/junrar/tree/8.1.2>，Maven Central `com.github.junrar:junrar:8.1.2`（JAR 247,983 字节）。
- 用途：仅在 Android 设备本机**只读**解包单卷、未加密、非固实的 RAR4/RAR5（`apps/client_flutter/android/.../RarExtractor.kt`），随后把解出的条目重打包为 ZIP，交给既有的 Live2D 包结构校验；不写 RAR、不上传、不分发模型字节。
- 传递依赖：`org.slf4j:slf4j-api:2.0.17`（MIT）；应用未提供日志后端，junrar 只会在 logcat 打印一行“no providers were found”。
- 许可证全文随应用分发：`apps/client_flutter/android/app/src/main/assets/licenses/junrar.txt`（安装包内为 `assets/licenses/junrar.txt`）。
