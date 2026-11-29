# CR-02 时间胶囊 Before / After 证据

## 场景

同一个驱动（`apps/client_flutter/evidence/capsules_capture_test.dart`）在生产外壳
`WhaleChatApp(model: fixtureRuntime)` 里走真实 UI：

| 画面 | Before（基线 1008f05） | After（本分支） |
| --- | --- | --- |
| 设置页同一滚动位置 | 隐私与安全/设备会话 → **本人规则问候** → 我的 AI 配置 → 插件；**无「时间胶囊」入口**（驱动断言 `findsNothing`） | 同一滚动位置新增「创作与陪伴 › 时间胶囊」入口；其余页面不变 |
| 胶囊列表 | — | 一条未到期锁定（`未到开启时间 · 内容已加密`，无查看正文入口，只有取消）、一条已到期等待投递（`已到期 · 等待投递`，有查看入口）；列表文字不含任何正文 |
| 到期查看确认 | — | 点「查看内容」先出现 v2 底部 sheet 确认；确认前驱动断言**没有** `/content` 请求 |
| 到期查看结果 | — | 确认后才 `GET .../content`，显示宿主回执的正文，可关闭 |
| 创建 sheet | — | 正文输入（≤4000）、目标 AI 从既有本人 AI 列表选择、开启日期时间选择；默认开启时间晚于服务端当前时刻 |

Fixture（两种模式共用）：本人 AI 列表 `小鲸 / ai-fixture`；两条胶囊
`2031-12-31`（sealed）、`2026-11-20`（sealed，服务端 now=`2026-11-29T12:00:00Z`）；
到期正文由 fixture `/content` 返回。驱动按 `CAPTURE_MODE=before|after` 区分，**基线
路径不 import 任何新类型**，所有交互只通过既有外壳/设置入口/按钮 key 完成。

## 视口与主题

- 视口 `390 × 844`，DPR `1`，`ThemeMode.light`（`_CaptureRuntime.themeMode`）。
- CJK：`C:\Windows\Fonts\simhei.ttf` 注册到 `Ahem`/`Roboto`/`FlutterTest` 三个族
  （flutter_test 默认 Ahem 会画方块）；图标 `MaterialIcons` 用 Flutter SDK 的
  `bin/cache/artifacts/material_fonts/materialicons-regular.otf`。
- 设置页两模式都用同一固定拖动偏移（`Offset(0, -320)`）定位到同一分区。

## Revision

- Before（只读基线 worktree `wt-base-capsules`，detached）：`1008f05`
- After（本分支 `agent/fpb-capsules`，客户端/证据提交）：`7d2b86d`

## 驱动与运行命令

- driver SHA-256：`aaa036d39b5eed3f892303e02f6236c7ba1e8a73302ae9f517233d912158833d`
- Before（在 `wt-base-capsules/apps/client_flutter`，先把 driver 拷进去）：
  ```
  flutter test evidence/capsules_capture_test.dart \
    --dart-define=CAPTURE_MODE=before \
    --dart-define=CAPTURE_DIR=evidence/capsules-before \
    --dart-define=CAPTURE_CJK_FONT=C:/Windows/Fonts/simhei.ttf \
    --dart-define=CAPTURE_ICON_FONT=<flutter-sdk>/bin/cache/artifacts/material_fonts/materialicons-regular.otf
  ```
- After（在 `wt-capsules/apps/client_flutter`）：
  ```
  flutter test evidence/capsules_capture_test.dart \
    --dart-define=CAPTURE_MODE=after \
    --dart-define=CAPTURE_DIR=evidence/capsules \
    --dart-define=CAPTURE_CJK_FONT=C:/Windows/Fonts/simhei.ttf \
    --dart-define=CAPTURE_ICON_FONT=<flutter-sdk>/bin/cache/artifacts/material_fonts/materialicons-regular.otf
  ```

两次运行均 `All tests passed!`（Before 约 7s，After 约 15s）。

## 产物（`apps/client_flutter/evidence/capsules/`）

全部 PNG 头部尺寸 390×844、非空、6 个 SHA-256 互异（自检通过）。

| 文件 | SHA-256 | 对应 |
| --- | --- | --- |
| `before-settings.png` | `ac5b8b74d2435536483d529ade8ba65c7ee4305fdc35c83062a0385313310570` | Before：设置页同位置，无时间胶囊入口 |
| `after-settings.png` | `7866df10de4da82efa5b746b3fae0a3fbab056be77c7689fc89a4db98f54ce00` | After：设置页同一位置出现「创作与陪伴 › 时间胶囊」 |
| `after-list.png` | `3b79ef8c76e86ea5fc65b61a015fabb9e36065993678d0e1db27736a7bb01969` | After：两条胶囊（未到期锁定 / 已到期等待投递），无正文 |
| `after-view-confirm.png` | `2ee6652ce505da1a4068f4f828f3eac3afcb0ed876b0ff134930199060381f96` | After：到期查看前的确认 sheet（此时尚未请求正文） |
| `after-view-content.png` | `a318d1a004ad38884eabe1de63d9a56fc862b7e125a16e21eca796c4a24a54a2` | After：宿主回执后才展示的正文 |
| `after-create.png` | `cd3938355d1d9ff3d45aa2209a12c6136380a45ad1ea77dfdc53590ef357c75e` | After：创建 sheet（AI 下拉、正文、开启时间） |

## 驱动内的交互断言（截图之外）

- Before：设置页同一滚动位置断言 `Key('open-time-capsules')` 与文字「时间胶囊」均不存在。
- After 列表：断言两种状态文案各一；断言未到期胶囊**没有**查看入口；断言此时
  fixture 只收到 `GET /api/v1/time-capsules`，从未收到 `/content`；页面不含正文片段。
- After 查看：点「查看内容」→ 断言确认 sheet 出现、fixture 仍无 `/content` →
  点「查看」→ 断言 `/content` 恰好出现、正文可见 → 关闭。
- After 创建：断言正文输入、AI 下拉、开启时间选择器存在，输入正文后截图。
- 每一步后 `tester.takeException()` 必须为空（无溢出/异常）。

## 诚实局限

- 未在真机 / 真实宿主 / 真实模型上运行；fixture 连接只返回固定 JSON。投递行为由
  宿主测试（真实 SQLite + AES-GCM + FakeClock）覆盖，而不是本证据驱动。
- 创建 sheet 的默认开启时间取决于运行时刻（随本地时区显示），截图里的时间文案
  不是固定值；驱动只断言它晚于服务端当前时间，未断言具体日期。
- 未截取取消确认、失败/离线态、会话清除态；这些由 widget 测试覆盖，不作为本次
  视觉证据。
- 本片无标题字段、无照片/语音胶囊、无投递推送、无 AI 自选时机；管理端没有正文
  读取路由。以上均为有意缺口，不在此证据中假装实现。