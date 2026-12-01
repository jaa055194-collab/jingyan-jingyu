const sdk = window.JingyuPluginSdk.createPluginSdk();
const status = document.getElementById('status');
let registration;

sdk.subscribe('host.ready', (params) => {
  status.textContent = `宿主已就绪：${params.pluginId}`;
});

async function register() {
  if (registration) return;
  registration = await sdk.ui.registerSlot({
    slot: 'settings.section',
    handle: 'settings-panel',
    kind: 'webview',
    entry: 'settings.html',
    title: '插件问候设置',
    order: 10,
  });
  status.textContent = '已注册：设置 → 插件 → 插件问候设置';
  await sdk.ui.setTitle('槽位已注册');
}

document.getElementById('register').addEventListener('click', () => {
  register().catch((error) => {
    status.textContent = `注册失败（${error.code ?? 'unknown'}）`;
  });
});

sdk.host.getInfo().then((info) => {
  status.textContent = `已连接：${info.bundleId}`;
}).catch((error) => {
  status.textContent = `连接失败（${error.code ?? 'unknown'}）`;
});
