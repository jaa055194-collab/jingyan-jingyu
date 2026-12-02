const sdk = window.JingyuPluginSdk.createPluginSdk();
const result = document.getElementById('result');

document.getElementById('read').addEventListener('click', async () => {
  try {
    const config = await sdk.settings.read();
    result.textContent = JSON.stringify(config);
    await sdk.ui.toast('已读取本插件配置');
  } catch (error) {
    result.textContent = `读取失败（${error.code ?? 'unknown'}）`;
  }
});
