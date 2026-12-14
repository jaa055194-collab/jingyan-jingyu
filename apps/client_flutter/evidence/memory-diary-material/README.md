# 记忆库未授权态与日记素材开关 — Before / After 证据

固定条件：390×844 逻辑像素、DPR 1、浅色、同一 fixture（记忆库：宿主对
`/memory-library/*` 一律 403；日记：一条 2026-12-14 的私密日记 + 默认关的
日记素材开关）、真实 widget 渲染（非模拟器、非真机）。

| 场景 | Before（基线 `0a70798d`） | After（本分支） |
|---|---|---|
| 记忆库 · 米粒（未授权） | `before/memory-library-unauthorized.png` | `after/memory-library-unauthorized.png` |
| 她的日记 · 米粒 | `before/diary-screen.png` | `after/diary-screen.png` |

- Before 由同一场景的捕获测试在基线 `0a70798d` 的临时工作树渲染（取证后已移除
  该工作树与捕获文件），After 由
  `test/memory_diary_material_evidence_test.dart` 在本分支渲染。
- 复现 After：`flutter test --update-goldens test/memory_diary_material_evidence_test.dart`
  （在 `apps/client_flutter` 下）。
- 限制：测试环境只加载了中文字体（`C:\Windows\Fonts\msyh.ttc`），图标字体未
  加载，所以图标显示为方框；这是取证环境的限制，文字与布局为真实渲染。

## SHA-256

```
b3b1067e09ecd5bd75a1373fbeefdb52e458239e1d54a4245c2ecc2ad2a4801c  before/memory-library-unauthorized.png
9ef890fd915e604a5b89c4c4b34085adbb7b33256f2d5a9133066e487ee9b252  before/diary-screen.png
d126127f15ce9916a858650bbe0546f6f8b7f1195b2a7af91568d597a676e1c9  after/memory-library-unauthorized.png
48d02a50c974a0730c4f93e9eceb68a3c9b8450b5133b704327cf8cbe2908fa5  after/diary-screen.png
```
