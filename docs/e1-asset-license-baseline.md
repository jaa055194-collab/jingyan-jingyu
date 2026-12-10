# E1 资产与许可盘点 / 宿主版本核对 / 真机基线缺口（非真机）

> 工单：`world-live2d-plan-8f9ce087ffe0` E1（非真机部分）。调研员：vrm-dist。日期：2026-12-11。
> **性质：只读盘点。本环境无可用 Android 设备，本文不做任何真机测量**；所有性能数字均为目标值/设计预算，非实测，按 NFR-04「目标与实测分开」如实标注。
> 盘点基线：GitHub `jaa055194-collab/jingyan-jingyu` **main HEAD `e0235d50c1a230c16d5cf1cb7e720c1f552f2830`**（2026-12-11 经 `gh api` 查询；盘点开始时为 `a202b0a0`，期间 **#312 宿主行走权威/室内隐私门禁合并**使 main 前进到 `e0235d5`，本文已按 `e0235d5` 更新宿主版本结论）。资产/许可事实（§1/§2）在 `a202b0a0→e0235d5` 间未变（#312/#311 不改资产/许可登记），核对引用 `git show a202b0a0:<path>` 与 `e0235d5` 一致。
> 标注口径：**【已验证 file:line】**＝逐行读到；**【推断】**＝由已验证事实推导；**【建议】**＝提案；**【待确认】**＝需需求方/运维拍板；**【未测】**＝无设备未取样。
> 关联：方案 v2.1 §17 E1；`docs/requirements-traceability.md`「E1 待办」一节；`docs/acceptance.md` §S/§T。

---

## 1. 仓库内资产盘点（VRM / Live2D / 室内 / 动画）

### 1.1  tracked 模型/3D 资产全集

- 【已验证 `git ls-tree -r a202b0a0`】**全仓库只有 2 个 tracked `.glb` 资产**，均为同一合成夹具的副本：
  - `packages/jingyu_live2d_web/web/vrm/default.glb`（8,860 B）
  - `packages/jingyu_street3d_web/web/assets/vrm/default.glb`（8,860 B，逐字节副本，SHA-256 `8ae0dd9b171244c2191f1d8aefd02dac49e5e360bc67dc976c6b74802abb0722`）
- 【已验证】**没有任何 tracked `.vrm` / `.moc3` / `.model3.json` / `.vrma` 文件**（`git ls-tree` 过滤零命中）。用户模型按 FR-38/FR-39 仅设备本地，不入仓库。
- 【已验证 `packages/jingyu_street3d_web/CREDITS.md`「随包默认 VRM 夹具」】`default.glb` 是仓库自造合成 VRM 1.0 测试夹具（`tool/vrm-preview/synthetic-fixture.mjs` 生成），meta：`name="Jingyu Synthetic Test Rig (not a production asset)"`、`licenseUrl=https://vrm.dev/licenses/1.0/`、`otherLicenseUrl=https://creativecommons.org/publicdomain/zero/1.0/`、`allowRedistribution=true`、CC0-1.0。**只有一个人形网格，无表情/springbone/纹理**，只能证明加载/骨架/姿态/渲染链路，**不是生产形象**。
- 【推断】因此当前 VRM 渲染（#309 已合并）用的是合成占位；真实可再分发 CC0 VRM 资产**尚未入库**（方案 §8.2/M5/E7 资产工单待办）。

### 1.2 VRM 运行时（vendored）

- 【已验证 `THIRD_PARTY_NOTICES.md:165-166`、`packages/jingyu_street3d_web/CREDITS.md`「three-vrm 3.4.3」】
  - `@pixiv/three-vrm` **3.4.3**（MIT）：`packages/jingyu_live2d_web/web/vrm/vendor/three-vrm.module.js`（961,365 B，SHA `fe5122cb…`），并原样复制到 `packages/jingyu_street3d_web/web/vendor/vrm/`。
  - three.js：街区页面用 **r160**（`street3d_web/web/vendor/three.module.js`，1,272,972 B，`REVISION='160'`）；Live2D/VRM 兜底页与 `GLTFLoader`/`BufferGeometryUtils` 用 **r180**（`live2d_web/web/vrm/vendor/`）。
  - 【已验证 notes-vrm-world.md §1】three-vrm 3.4.3 只从裸模块 `'three'` 导入，import map 指向页面 r160，**r160 下可用（方案 A），未升 r180**；r180 仅作对照探针。
- 【已验证 `CREDITS.md`】`cloneSkinnedScene()` 改编自 three.js `SkeletonUtils.clone()`（MIT），未单独 vendored；**无 VRMA/动画片段**，idle/walk/sit/wave 为程序化姿态（`vrm-motion.js`），无额外动画资产许可。

### 1.3 Live2D 运行时与模型

- 【已验证 `THIRD_PARTY_NOTICES.md:89-94`】**PurismCore v1.1.0**（MIT，Copyright 2026 Sakura Motion Project）：`PurismCore-v1.1.0-Web.zip`，pinned SHA-256 `ee229d1b28c33a9f57f02c777f8633141042cd771e5e47bf4795ba345b3a0b39`。`packages/jingyu_live2d_web/tool/fetch_purismcore.ps1` 下载校验后只把 `purismcore.js`＋`LICENSE` 复制到 **git 忽略**的 `web/runtime/purismcore/`；Android 构建打进安装包。
- 【已验证 `git ls-tree`】**PurismCore 运行时不在 git**（只有 fetch 工具与 `docs/research/purismcore-model-compatibility.md`）。【推断】构建机必须先跑 fetch 脚本，否则 APK 不含运行时（缺失只告警，见 task-2 B6）。
- 【已验证 `THIRD_PARTY_NOTICES.md:108-134`】Live2D 行为层代码改编自多个 MIT 上游并保留版权/许可全文：pixi-live2d-display（视线焦点）、airi（眨眼/扫视/呼吸/口型）、Kokoro-Engine（口型 EMA）、Mocari（physics/pose，**未用其示例模型**）、psd2live（运行时目录 MIT，仓库根 GPL-3.0 未用其他文件）。
- 【已验证 `THIRD_PARTY_NOTICES.md:138-140`】CubismSpecs（`e2de04dd4514`）公开格式说明（motion3/exp3/physics3/pose3）用作解析参考，**上游无 LICENSE**；未复制其文本或 Cubism Framework/Samples 代码；**Cubism Framework 未随包分发**。
- 【已验证】**仓库无 `.moc3`/模型包**；用户 Live2D 模型仅设备本地（FR-39）。

### 1.4 室内 / 街区资产

- 【已验证 `packages/jingyu_street3d_web/CREDITS.md`「各文件的来源」】街区 `street.js`/`villa.js`/`home.js` 等为**本项目编写的程序化低模**（box/cyl/ball 拼装），**无室内 glTF/GLB 资产**；家具是按 assetId 猜尺寸的 box（task-3 C3）。
- 【已验证 `CREDITS.md`「feiyu 房间模板」】feiyu-room-template（MIT，提交 `201a4ec`）只改编**代码**，**未带模板素材**；模板的 CC BY-NC-SA 4.0 宠物立绘/动画/音效与 `da-feiyu.glb`/`da-feiyu.opt.glb` **不在本包**。
- 【已验证 `Test-Path`】外部 Blender 依赖**存在**：`D:\tools\blender`（Blender 便携版）与 `D:\jingyu-blender\blend\sample_flat.blend`（400㎡ 样板间主文件）。【待确认】该工程几何/贴图（Poly Haven CC0 等）进入仓库/APK 的授权与最终导出产物状态——属 E3/M2 室内资产工单（task-11 进行中），本盘点不代替其授权核验。
- 【推断】当前室内可进入（E3）若用 Blender 导出 GLB 则需新增 tracked 资产＋许可登记；若用程序化室内则无新资产但外观为占位。两种路径的资产缺口都需在 E3 交付时登记。

### 1.5 资产盘点小结

| 类别 | 仓库内现状 | 缺口 |
|---|---|---|
| VRM 模型 | 仅合成 CC0 夹具 default.glb（8,860 B，非生产） | 真实可再分发 CC0 VRM 未入库（M5/E7 资产工单） |
| VRM 运行时 | three-vrm 3.4.3 + three r160/r180 vendored（MIT，已登记） | 无（真实模型 MToon/纹理/springbone 路径未实证） |
| VRM 动画 | 程序化姿态，无 VRMA | 许可明确的 VRMA 片段未引入（可选） |
| Live2D 运行时 | PurismCore v1.1.0 MIT，git 忽略，构建期 fetch | 构建机 fetch 校验未在本环境验证（无设备/无构建） |
| Live2D 模型 | 无（仅设备本地） | 符合 FR-39，无缺口 |
| 室内资产 | 程序化低模，无 GLB | 样板间 GLB 未导出入库（E3/M2）；Blender 授权待确认 |
| 街区/别墅 | 程序化（feiyu MIT 代码改编，无 NC-SA 素材） | 高细节资产未引入（画质工单） |

---

## 2. 许可登记核对（junrar / three-vrm 等）

> 核对 `THIRD_PARTY_NOTICES.md`（根）、`packages/jingyu_street3d_web/CREDITS.md`、`packages/jingyu_live2d_web` 相关登记、`apps/client_flutter/android/app/build.gradle.kts`、随包许可文件。

| 组件 | 版本 | 许可 | 登记位置 | 核对结论 |
|---|---|---|---|---|
| junrar | 8.1.2 | **UnRAR License**（Alexander Roshal） | 【已验证 `THIRD_PARTY_NOTICES.md:171-174`】＋`build.gradle.kts` `implementation("com.github.junrar:junrar:8.1.2")`＋随包 `apps/client_flutter/android/app/src/main/assets/licenses/junrar.txt`（tracked） | **已登记**。JAR 247,983 B（Maven Central）。UnRAR 条款：可自由分发/可随软件包分发，但**不得用于重建 RAR 压缩算法**；分发修改版须在文档/源码注释明示「不得开发与 RAR/WinRAR 兼容的压缩器」。notices:171 注明 README 已含该声明，随包 junrar.txt 为许可全文（含条款 2 限制）。【建议】构建发布前复核 README/随包声明确实包含该限制语句 |
| slf4j-api（junrar 传递依赖） | 2.0.17 | MIT | 【已验证 `THIRD_PARTY_NOTICES.md:173`】 | **已登记**。应用未提供日志后端，junrar 只在 logcat 打印一行「no providers were found」 |
| @pixiv/three-vrm | 3.4.3 | MIT | 【已验证 `THIRD_PARTY_NOTICES.md:166`、`street3d_web/CREDITS.md`】＋`LICENSE-three-vrm.txt`（SHA `387a4612…`） | **已登记**，两包副本哈希一致 |
| three.js（街区页面） | r160 | MIT | 【已验证 `street3d_web/CREDITS.md`「three.js r160」】＋`LICENSE-three.txt` | **已登记**，3 文件哈希核对 |
| three.js（VRM 兜底/GLTFLoader/BufferGeometryUtils） | r180 | MIT | 【已验证 `THIRD_PARTY_NOTICES.md:165`、`street3d_web/CREDITS.md`】 | **已登记** |
| PurismCore Web 运行时 | v1.1.0 | MIT | 【已验证 `THIRD_PARTY_NOTICES.md:89-94`】pinned SHA，git 忽略，构建期 fetch，LICENSE 随包 | **已登记**。【未测】构建机 fetch 与随包 LICENSE 未在本环境验证 |
| feiyu-room-template | 3.0.0（`201a4ec`） | MIT（代码） | 【已验证 `street3d_web/CREDITS.md`】`LICENSE-feiyu-room-template.txt`（SHA `c8ba59c3…`） | **已登记**；CC BY-NC-SA 素材/da-feiyu.glb 明确排除 |
| 默认 VRM 夹具 default.glb | 合成 | CC0-1.0 | 【已验证 `THIRD_PARTY_NOTICES.md:167`、`CREDITS.md`】meta allowRedistribution=true | **已登记**；非生产形象 |
| Live2D 行为改编（pixi-live2d-display/airi/Kokoro/Mocari/psd2live） | 见 notices | MIT | 【已验证 `THIRD_PARTY_NOTICES.md:108-134`】文件头保留版权/许可全文 | **已登记**；Mocari 示例模型（Live2D Free Material License）未使用 |
| CubismSpecs 格式说明 | `e2de04dd4514` | 上游无 LICENSE | 【已验证 `THIRD_PARTY_NOTICES.md:138-140`】 | **已登记为格式参考**；未复制文本/Framework/Samples |
| Kurolace 权重（宿主，默认关） | embed/reranker | Apache-2.0 | 【已验证 `THIRD_PARTY_NOTICES.md:153`】随模型 `apps/host/assets/kurolace/licenses/` | **已登记**（与 3D 形象无关，列作完整性） |

### 2.1 许可缺口 / 待复核

- 【建议】**真实生产 CC0 VRM**：尚未选定/入库；引入时须核验许可（CC0/可再分发）、体积、meta（`allowRedistribution`/`avatarPermission`），并登记 THIRD_PARTY_NOTICES/CREDITS（M5/E7 资产工单）。
- 【待确认】**Blender 样板间资产授权**：`D:\jingyu-blender` 几何＋Poly Haven CC0 素材进入仓库/APK 的许可与署名（E3/M2）；本盘点只确认外部工程存在，不代替授权核验。
- 【建议】**junrar UnRAR 声明合规**：发布前确认随包文档/README 含「不得开发 RAR/WinRAR 兼容压缩器」声明（UnRAR 条款 2 要求）；notices 已注明，建议构建期复核。
- 【未测】**PurismCore 构建期 fetch**：无设备/无构建，未验证 fetch 脚本在构建机成功下载＋SHA 校验＋LICENSE 随包。
- 【已验证】**无 Cubism SDK/Core 随仓库分发**；符合 NFR-12「不捆绑/分发 Cubism SDK/Core」。PurismCore 是 MIT 兼容运行时（非官方 Cubism SDK），其随包分发已在 notices 登记。

---

## 3. 宿主版本核对（main 头 vs 现网部署）

### 3.1 版本参照点

| 参照 | 修订 | 说明 | 证据 |
|---|---|---|---|
| **GitHub main HEAD** | `e0235d5` | 本文盘点基线（2026-12-11 查询；#312 合并后的 main） | 【已验证 `gh api repos/.../git/refs/heads/main`】 |
| 盘点开始时 main | `a202b0a0` | 盘点开始时的 main；期间 #312 合并前进到 `e0235d5` | 【已验证 `gh api` 两次查询】 |
| 调研基线镜像 | `9a263fa` 的 apps/host | task-2/3/4 调研所用；`app-update-c20ba83fa7fa/repo` 镜像 370/370 blob 与 9a263fa apps/host 一致 | 【已验证 `research/host-import.md:14-15`】 |
| 主检出工作树 | `9a263fa`（branch agent/video-script） | sparse-checkout＋partial clone，**非 main**；apps/host 不在磁盘 | 【已验证 `git rev-parse`、`research/host-import.md:12-13`】 |
| 旧快照（废弃） | `jingyu-host-07f82f7`（PR #211） | 缺 journey/reception/迁移 907，**不能代表现状** | 【已验证 `research/host-import.md:17-21`】 |
| **#312（已合并）** | merge `e0235d5` | 宿主行走权威＋室内 presence 隐私门禁＋迁移 908＋形象停用路由＋批量 presence 路由 | 【已验证 `git log -1 e0235d5`＝"Merge pull request #312"】 |
| **现网实际部署版本** | **未知** | 仓库无部署版本清单/manifest；docs 描述部署流程但不记录现网运行修订 | 【待确认】见 §3.3 |

### 3.2 main 相对调研基线的宿主差异（9a263fa → e0235d5）

- 【已验证 `git diff --name-only 9a263fa a202b0a0 -- apps/host`】到 `a202b0a0` 为止 **35 个 apps/host 文件变更**，集中在 `bin/server.dart`、`jingyu_host.dart`、`ai/companion/diary.dart`、`ai/memory/embedding_ranker.dart`、`brain/semantic_memory.dart`、`composition/*`、`models/openai_embedding_adapter.dart`、`models/openai_vision_adapter.dart`、`moments/*`、`voice/*` 及测试（来源 #299 视觉/语音/嵌入、#297 moments seq、#301 diary B0、#304 work-modes 等）；**该区间 world 模块与协议未变**（`git diff -- apps/host/lib/src/world` 与 `-- packages/jingyu_protocol` 均空）。
- 【已验证 `git diff --name-only a202b0a0 e0235d5`＋`git log -1 e0235d5`】**#312 合并（merge `e0235d5`）使 world 模块进入 main**：新增 `apps/host/lib/src/world/walk.dart`（行走权威）、`world_migrations.dart` 增 **Migration 908 "world presence walk and indoor fields"**（`world_presence` 增 `location/cell_id/yaw`）、`presence.dart`/`sqlite_presence_service.dart`（`filterVisiblePresence` 室内隐私门禁）、`database_visit_access_policy.dart`、`layout_store.dart`/`sqlite_space_layout_store.dart`（`LayoutLimits` 房间≤32/单房家具≤128/家具总≤1024）、`world_module.dart`；`packages/jingyu_protocol/lib/src/routes.dart` 增 `worldPresenceSelf`（`POST world/spaces/{spaceId}/presence/self`）、`worldSpacesPresence`（`GET world/spaces/presence?ids=`）、`worldAvatarDisable`（`POST world/avatars/{avatarId}/disable`）。同区间还含 #311 私聊大图预览（`attachments.dart`/`attachment_api.dart`）。
- 【已验证 `git show e0235d5:apps/host/lib/src/world/world_migrations.dart` tail】main `e0235d5` 世界迁移为 **900–908**（908 已含）。
- 【已验证 `git show e0235d5:.../walk.dart` 存在、routes.dart 含三新路由】行走权威/批量 presence/形象停用路由**已在 main**。
- 【推断】因此 main `e0235d5` 的宿主 world 能力＝调研基线（寻路/拜访/接待/形象引用，900–907）**＋#312 的行走权威、室内 presence 隐私门禁、形象停用、批量 presence、迁移 908**。**仍无 world 推送帧**（#312 未改 StreamHub，notes-host-world.md §2.3/§4），室内多人实时动作同步（AC-37）的推送通道仍缺。
- 【推断】task-7 的世界/形象/权限**基础**事实在 main 仍成立，但「无行走权威/无室内隐私过滤/无形象停用路由」的旧结论已被 #312 合并取代；引用 task-7 时须按 `e0235d5` 修正这个别结论。

### 3.3 现网部署差异说明（诚实口径）

- 【待确认】**现网实际运行的宿主修订无法从仓库核实**：仓库内部署文档（`docs/linux-deployment.md`、`docs/host-setup.md`）描述安装/升级流程，但**不记录现网正在运行的 commit/迁移版本**。本盘点无运维访问，不能宣称现网＝main。
- 【建议】部署/升级时记录并核对：①现网宿主 commit；②`world_migrations` 实际版本（main `e0235d5` 为 **900–908**）；③`apps/host` 与 main 的 blob 一致性（沿用 task-2 的 `git hash-object` 比对法）。升级后把新 APK 放入 `app-releases` 目录即可应用内更新（`docs/app-update.md`）。
- 【建议】现网若仍为旧快照（如 07f82f7），会缺 journey/reception/907，导致拜访/接待/形象引用能力误判；部署前务必核对现网版本≥含 907 的修订。
- 【推断】**#312 已合并入 main `e0235d5`**，现网需重新部署才获得行走权威/隐私门禁/迁移 908/形象停用路由；隐私门禁是**行为变更**（旧客户端 `GET presence` 返回记录变少），需在部署说明中声明（notes-host-world.md §4 已记）。现网是否已部署 `e0235d5` 无法从仓库核实，标待确认。

---

## 4. 真机基线缺口清单（设备 / 指标 / 步骤）——【未测】

> **本环境无 Android 设备，以下全部为「待真机执行」的缺口清单，不含任何实测值。** 目标值来自 NFR-04（spec:641）与方案 v2.1；实测须按「设备/场景/画质档/实测值」记录，目标与实测分开。

### 4.1 所需设备矩阵

- 【建议】2–3 台中端 Android（NFR-04 形象渲染基准目标骁龙 888；另备 1 台低配/旧 WebView 对照）；记录型号/SoC/GPU/Android 版本/WebView 版本（Stable/Beta）/屏幕分辨率/DPR/内存。
- 【建议】覆盖不同 DPR（2.0 / 2.75 / 3.5）与 GPU（Adreno/Mali），验证「模糊」根因（DPR≤2 截断、标签 44px）与 VRM 多实例性能。
- 【已验证 task-3 F2】历史真机只验到「3D 街区 WebView 首帧可加载/可返回」（HUAWEI，S11），**30fps/寻路/拜访/门锁/同屏人数均未测**；仓库无 3D/Live2D 截图证据（evidence 目录不在工作树）。

### 4.2 指标与缺口

| 指标 | 目标/预算（非实测） | 当前状态 | 阻塞的 AC/REQ | 所需步骤 |
|---|---|---|---|---|
| 街区/室内 fps（avg/P95/1% low） | 中端室内 30fps；形象骁龙 888 30–60fps（NFR-04） | 【未测】仅首帧 PASS | AC-22/25/26、REQ-140 | 同屏 8 VRM 居民场景，gfxinfo/perf_probe 记录，长会话热稳定 |
| draw calls / 三角形 / 纹理显存 | 同屏 ≤8，远端关描边/阴影（方案 §9.2） | 【未测】历史 8 完整 VRM 失败（Intel UHD 620，非真机） | AC-25/26 | 渲染统计抓取，LOD/材质合并前后对照 |
| DPR / canvas 后备分辨率 | 修复 DPR≤2 截断（画质工单） | 【未测】代码可证截断（task-3 D2） | 画质/NFR-04 | 同机位 DPR 上限 2 vs 原生 dpr 对照截图 |
| 名牌清晰度 | 近景不糊（标签改 DOM/高分辨率） | 【未测】44px 固定（task-3 D2） | 画质 | 近景名牌 Before/After |
| presence 同步延迟 / 插值 | 2–5Hz、客户端插值（NFR-04） | 【未测】4Hz 权威/2Hz 轮询代码已实现 | AC-22、REQ-134/140 | 双设备同步，记录延迟/抖动 |
| 室内动作同步延迟 | ≤1s（v4.3 NFR-04，实测为准） | 【未测】#312 已合并但**未改 StreamHub，仍无 world 推送帧**；室内动作同步未实现 | AC-37、REQ-134/140 | 2–4 人真机室内同步，P95 延迟 |
| 室内 presence 隐私门禁 | indoor 仅主人+有效访客可见，fail-closed | 【未测】#312 `filterVisiblePresence` 已合并入 main，契约测试通过，**真机未验** | AC-22、REQ-139 | 非访客/非好友读室内 presence 被拒真机用例 |
| 轮盘跟手性 | 本地预测＋宿主校正（方案 §5） | 【未测】#305 客户端轮盘 + #312 宿主行走权威**均已合并**，真机未验 | AC-22 | 真机轮盘操作，input→player 校正延迟 |
| Live2D 真机画质/显存/帧率 | 纹理预算降采样后清晰（task-3 E1） | 【未测】155M 像素真实模型估算 ~57% 线性分辨率 | AC-25/26 | 真实模型包真机导入渲染 |
| VRM 真实模型渲染 | MToon/纹理/springbone 正常 | 【未测】仅合成夹具（无 MToon/纹理/springbone） | AC-25/26/36 | 真实 CC0 VRM 真机加载 |
| RAR 真实包导入 | 单卷未加密 RAR4/5 成功 | 【未测】junrar 路径仅魔数/策略单测，无真实 RAR 样本 | AC-25、REQ-138 | 真实 RAR4/RAR5 包真机导入 |
| 拜访/门锁/超时日志 | 好友小院/室内邀请/第 5 位拒/拉黑/超时回家 | 【未测】服务端策略已实现，真机联机未验 | AC-22/23 | 双设备拜访全链路＋日志 |
| VRM 好友可见 | 好友看到主人导入 VRM | 【未测】宿主资产库未实现（AC-36 未实现） | AC-36、REQ-135 | 待 E8 实现后双设备验证 |
| 温度 / 内存 / 加载时间 | 长会话不降频/OOM | 【未测】 | NFR-04 | 30min 长会话，温度/内存曲线 |

### 4.3 真机基线执行步骤（建议，待设备）

1. 【建议】在 main `e0235d5`（含 #312 行走权威/隐私门禁/迁移 908）构建 APK，记录 commit/迁移版本/APK 体积/SHA-256。
2. 【建议】打开 stats 通道（`hello-ack.config.statsIntervalMs≥1000`，task-3 F1），采集 fps/draw calls/显存。
3. 【建议】同机位拍 Before（main 基线）/After（目标分支）截图：街区全景、VRM 居民近景、室内、名牌近景、轮盘行走。
4. 【建议】按 §4.2 逐项记录「设备/场景/画质档/实测值」，目标与实测分开；达不到如实标未达标，不拿实验室/无头数值冒充真机。
5. 【建议】多人场景需 2–4 台设备＋真实网络（弱网/切网/锁屏/重启），记录延迟 P95、收敛一致性、无幽灵角色/穿墙。
6. 【建议】证据落 `apps/client_flutter/evidence/` 与对应包 evidence 目录，登记到 traceability/acceptance。

---

## 5. E1 待办条目（映射到 requirements-traceability）

> 详见 `docs/requirements-traceability.md`「E1 资产/许可/宿主版本/真机基线待办（2026-12-11）」一节。下列为缺口待办，**非新需求、不升级任何 REQ/AC 状态**。

| 待办 | 内容 | 状态 | 落点 |
|---|---|---|---|
| E1-T1 | 真实可再分发 CC0 VRM 资产选型/许可核验/入库登记 | 待办 | M5/E7 资产工单 |
| E1-T2 | 室内样板间 GLB 导出＋授权核验＋许可登记（或程序化室内占位声明） | 待办 | E3/M2（task-11） |
| E1-T3 | junrar UnRAR「不得开发 RAR 兼容压缩器」声明发布前复核 | 待办 | 发布检查 |
| E1-T4 | PurismCore 构建期 fetch＋SHA 校验＋LICENSE 随包验证 | 待办（无构建/设备） | 构建机 |
| E1-T5 | 现网部署宿主修订/迁移版本记录与核对（main `e0235d5` 为 900–908；#312 已合并） | 待确认 | 运维/部署 |
| E1-T6 | 真机基线矩阵（§4）执行与证据登记 | 待办（无设备） | 真机阶段 M0 |
| E1-T7 | Blender 样板间素材（Poly Haven CC0 等）进仓库/APK 授权确认 | 待确认 | E3/M2 |

---

## 附：来源索引

- `THIRD_PARTY_NOTICES.md:89-94,108-140,153,165-174`（PurismCore/行为改编/CubismSpecs/Kurolace/three/three-vrm/default.glb/junrar/slf4j）
- `packages/jingyu_street3d_web/CREDITS.md`（feiyu/three-vrm 3.4.3/默认夹具/three r160/技术参考）
- `apps/client_flutter/android/app/build.gradle.kts`（junrar 8.1.2 implementation）
- `apps/client_flutter/android/app/src/main/assets/licenses/junrar.txt`（UnRAR 许可全文，tracked）
- `packages/jingyu_live2d_web/tool/fetch_purismcore.ps1`（PurismCore fetch）
- `apps/host/lib/src/world/world_migrations.dart`（main `e0235d5` 迁移 900–908；908 "world presence walk and indoor fields" 由 #312 引入）、`apps/host/lib/src/world/walk.dart`、`packages/jingyu_protocol/lib/src/routes.dart`（worldPresenceSelf/worldSpacesPresence/worldAvatarDisable）
- `鲸言鲸语-需求规格-v4.2.md:7`（v4.3 变更头）、`:641`（NFR-04）
- `docs/linux-deployment.md`、`docs/host-setup.md`、`docs/app-update.md`（部署/升级流程）
- `research/host-import.md:12-21`（镜像/旧快照对照）、`research/client-3d.md` D2/F2（模糊根因/真机证据缺口）
- 工单 notes：`notes-vrm-world.md`（#309）、`notes-avatar-client.md`（#310）、`notes-host-world.md`（#312）
- 外部依赖：`D:\tools\blender`、`D:\jingyu-blender\blend\sample_flat.blend`（存在性已确认，授权待确认）
- main HEAD `e0235d5`（`gh api`，2026-12-11；盘点开始 `a202b0a0`，期间 #312 合并）；PR #302/303/305/309/310/**312** MERGED、#313 OPEN（`gh pr list`/`git log`）

## 边界声明

- 本盘点**只读**，未改产品代码、未构建、未安装、未播放声音、未做真机测量；唯一写入为本 docs 文档与 traceability 待办条目。
- 所有性能数字为目标/预算，**非实测**；现网部署版本**未核实**，如实标待确认。
- 不升级任何 REQ/AC 状态；许可缺口与资产缺口列为待办，交对应工单/需求方处理。