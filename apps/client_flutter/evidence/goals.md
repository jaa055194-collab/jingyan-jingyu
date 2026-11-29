# CR-06 共同目标（每日习惯打卡）：Before/After 证据

| 截图 | 生产代码 revision | 结果 |
| --- | --- | --- |
| [Before](goals/goals-before-settings-1008f05.png) | `1008f056c424ab5d24ca2935b1e129467a70a3ac`（origin/main，基线 worktree `wt-base-goals`） | 设置页滚动到真实底部：我的 AI 分区之后没有任何「创作与陪伴」分区，也没有「共同目标」入口（driver 断言 `find.byKey(Key('open-goals'))`/`find.text('创作与陪伴')`/`find.text('共同目标')` 全部为空）。 |
| [After · 设置入口](goals/goals-after-settings.png) | `119926a`（本切片分支 `agent/fpb-goals` 的功能提交） | 同一页面、同一底部锚点：新增「创作与陪伴」分区与「共同目标」入口，整条入口在 390×844 视口内（driver 断言 entry rect 在 0..844）。 |
| [After · 目标列表](goals/goals-after-list.png) | `119926a` | 依次点入口；宿主回执后渲染「我的目标」「她的目标 · 小鲸」：标题/备注、连续 3 天·最佳 9 天 / 连续 2 天·最佳 2 天、最近 7 天打卡点、仅按服务端 streak 推导的「3 天徽章」、今日已打卡+撤销、未打卡的「今日打卡」按钮。 |
| [After · 创建 sheet](goals/goals-after-create.png) | `119926a` | 点「新建目标」打开创建 sheet：主体下拉（默认「我自己（当前账号）」）、标题、备注、显式时区偏移 `UTC+08:00` 与「不推断、不自动跟随旅行改时区」说明；空标题提交只在本地报错，driver 断言没有额外宿主请求。 |
| [After · 打卡回执](goals/goals-after-checked.png) | `119926a` | 对 AI 目标点「今日打卡」：先发一次 `POST /api/v1/goals/goal-2/checks`（不带日期），宿主回执后卡片变为「今日已打卡」、连续 3 天·最佳 3 天、出现「3 天徽章」，并显示「宿主已记录 2026-11-29 打卡。」 |

## 场景与口径

- 视口统一 `390 × 844` 逻辑像素，DPR 1，浅色主题（`_FixtureRuntime.themeMode = ThemeMode.light`），字体 scale 1.0。
- CJK 字体 `C:\Windows\Fonts\simhei.ttf`，图标字体 Flutter SDK `bin/cache/artifacts/material_fonts/materialicons-regular.otf`；同一 driver 在两侧加载同一组字体（simhei 同时注册为 `Roboto`/`Ahem`/`FlutterTest`，否则当前 harness 会渲染成方框）。
- Before/After 使用同一个 driver（`CAPTURE_MODE=before|after` 区分）、同一个 fixture 连接、同一个「设置页真实底部」锚点；driver 在跳转后循环 `jumpTo(maxScrollExtent)` 直到 lazy 估算稳定，再断言 `|pixels-max|<1`。
- Before 的 driver 不 import 任何新类型、不引用 `Routes.goals*` 新常量（基线编译可通过），只按 key/文本断言入口缺失；After 的 driver 通过真实 UI 操作（设置入口 → 列表 → 创建 sheet → 打卡）并使用 wire 字面量路径。
- 截图未做任何编辑，均为 `RenderRepaintBoundary.toImage` 的原样 PNG。

## 交互断言摘要（driver 内）

- 打开设置前后 `connection.requests` 为空（入口本身不触发读取）；点入口后恰好一次 `GET /api/v1/goals`。
- 列表断言标题/备注/两个分组标题/两条 streak 文本/7 个 day key/3 天徽章存在、30 天徽章不存在、已打卡与未打卡状态按钮。
- 创建 sheet：断言主体下拉、标题/备注输入、`goal-create-offset` 文本、空标题提交不产生请求。
- 打卡：断言一次 `POST /api/v1/goals/goal-2/checks` 且 body 为空（客户端不传日期），回执前卡片保持原状态、回执后 streak/徽章/notice 全部来自回执。

## 哈希

| 产物 | SHA-256 |
| --- | --- |
| Before（设置页底部，无入口） | `653DD69AEBEB3C7952E0BA7EB378D8136D1CAB31F351E967BC76C4816A4894FE` |
| After · 设置入口 | `31E490E8A5EC11FCAAEC863AC0133710A1A5EB6F81E858DDA67A2DFCCC87D199` |
| After · 目标列表 | `C529AD2520D22B5C227735B5826CA25EDBC327E7F7E4D63F3127712A465C1C39` |
| After · 创建 sheet | `E246D93D1BD3ABD9C767CE123DD77023C876F6F41850FDA74E017194A165FAA4` |
| After · 打卡回执 | `D78139CBD3DB77C7A0C2ACC6CE19DBA09B5BA86ECEEA637571C8A01AD595CA28` |
| Capture driver | `E3B4C31FDDB79D254E709AC2598DE9E459BA2A2BD17A87D55B5EBBE57AB060A7` |
| 客户端 `pubspec.lock`（Before/After 同一份） | `DCE07B47D3B19B718CA8A78EE3D5CD7E5F1FD339364535B2B515B0744FB18B92` |

自检：五张 PNG 头部均为 `390×844`、文件非空、SHA-256 两两不同；Before/After 设置页逐 4 像素采样有 3716/20678 个采样点不同，差异区间从 `(16,112)` 到 `(372,656)`（顶部应用栏与滚动锚点一致，差异集中在下半屏的新分区与"我的 AI"位置）。

## 复现

在 `1008f05` 的 detached worktree 与 `agent/fpb-goals`（`119926a`）各放同一 driver 到 `apps/client_flutter/evidence/goals_capture_test.dart`，两侧 `flutter pub get` 后：

```text
flutter test --no-pub evidence/goals_capture_test.dart \
  --dart-define=CAPTURE_PATH=<absolute PNG path> \
  --dart-define=CAPTURE_MODE=<before|after> \
  --dart-define=CAPTURE_STAGE=<settings|list|create|checked> \
  --dart-define=CAPTURE_CJK_FONT=C:\Windows\Fonts\simhei.ttf \
  --dart-define=CAPTURE_ICON_FONT=<Flutter SDK>\bin\cache\artifacts\material_fonts\materialicons-regular.otf
```

Before 仅 `CAPTURE_MODE=before CAPTURE_STAGE=settings`；After 依次跑 `settings/list/create/checked`。

## 诚实局限

- 这是 Flutter widget harness + fixture `HostConnection` 的渲染，不是真实宿主机/Android/Windows 设备验收，也不是无障碍或视觉签收。
- fixture 返回的是固定合成数据（checkDay `2026-11-29`、两条目标），打卡的「宿主回执」由 fixture 伪造；真实 SQLite+AES 与真实认证路由的正反边界由宿主测试覆盖（`apps/host/test/goals_service_test.dart`、`goals_routes_test.dart`），但本证据没有跑真实宿主机 E2E。
- 创建 sheet 截图中的 `UTC+08:00` 来自运行机器当前本地偏移；宿主只接受显式偏移，跨时区旅行不重算，这是本片记录的产品缺口。
- 本片无 AI 教练提醒、模型周复盘、目标拆解到日程、系统通知、weekly/custom 目标；UI 与文档都按缺口如实标注，截图中不可见的部分不代表已实现。
- Before/After 不是同内容像素级 diff：After 新增了整个「创作与陪伴」分区，因此底部锚点显示的其它内容也不同；driver 用显式断言证明 Before 无入口、After 有入口。