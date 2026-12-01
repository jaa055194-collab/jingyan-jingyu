# 槽位与配置示例

完整、离线可打包的 WebView 插件。`index.html` 经 SDK 注册 `settings.section`；`settings.html` 是宿主在设置槽位中打开的包内页面；`config.schema.json` 在插件详情页生成配置表单。

从 `packages/jingyu_plugin_runtime` 运行：

```powershell
dart bin/plugin_sdk.dart check ../../docs/plugins/samples/slot-settings android
dart bin/plugin_sdk.dart pack ../../docs/plugins/samples/slot-settings <输出路径>/slot-settings.jingyu-plugin android
```

再在 Android 插件中心安装并启用。先运行页面并点“注册设置槽位”，然后回到“设置 → 插件”打开“插件问候设置”。关闭页面、停用或卸载插件会清理该 owner 的注册。

示例只使用本地文件与桥，不访问网络。SDK 副本位于 `sdk/jingyu_plugin_sdk.js`，其源文件为 `docs/plugins/sdk/jingyu_plugin_sdk.js`。
