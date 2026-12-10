# Work Modes 插件源码与整包

`bundle/` 是可导入插件目录；`dist/` 是 `plugin_sdk.dart pack` 产出的整包。源码和测试在仓库内维护，运行时不依赖 CDN。

```powershell
# 本目录
npm install --ignore-scripts
npm run check

# 仓库根进入 runtime，复用现有校验/打包器
Push-Location packages/jingyu_plugin_runtime
dart bin/plugin_sdk.dart check ../../docs/plugins/samples/work-modes/bundle android
dart bin/plugin_sdk.dart pack ../../docs/plugins/samples/work-modes/bundle ../../docs/plugins/samples/work-modes/dist/jingyu.work_modes-1.0.1.jingyu-plugin android
Pop-Location
```

插件配置页可分别为工作模式和开发模式导入 `.md` 技能文件（每个最多 32768 字节）。文件只作为所选中模式的提示文本，不执行脚本；切换模式后只使用当前模式的技能。

Node 测试覆盖模式拼接、OOXML 生成/受控修改、ZIP 安全、配置与清单；Playwright 用真实本机 Chrome 在 390×844 视口验证页面行为和文档桥请求。Flutter/Android 的宿主行为由客户端测试与设备验收另行覆盖，不由这些浏览器测试冒充。
