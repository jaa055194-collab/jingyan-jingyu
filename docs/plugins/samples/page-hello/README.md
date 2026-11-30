# 页面示例

最小 Android WebView 页面插件。安装和运行说明见 [`06-webview-plugin-runtime.md`](../../06-webview-plugin-runtime.md)。

打包（PowerShell，在 `docs/plugins/samples` 下）：

```powershell
Compress-Archive -Path page-hello/* -DestinationPath page-hello.zip -Force
Move-Item page-hello.zip page-hello.jingyu-plugin -Force
```

然后在插件中心选择该 `.jingyu-plugin`，确认声明的 `host` 和 `ui.chrome` 权限。安装后启用，在详情页点“运行页面插件”。

页面不会联网、不会播放声音，点击按钮只通过桥修改当前插件页标题并显示轻提示。