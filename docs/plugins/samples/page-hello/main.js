const bridge = window.JingyuPluginBridge;
let nextId = 1;
const pending = new Map();

bridge.addEventListener('message', (event) => {
  let message;
  try {
    message = JSON.parse(event.data);
  } catch {
    return;
  }
  const resolve = pending.get(message.id);
  if (resolve) {
    pending.delete(message.id);
    resolve(message);
  }
});

function request(method, params = {}) {
  const id = nextId++;
  return new Promise((resolve) => {
    pending.set(id, resolve);
    bridge.postMessage(JSON.stringify({ jsonrpc: '2.0', id, method, params }));
  });
}

request('host.getInfo').then((response) => {
  const result = response.result ?? {};
  document.getElementById('status').textContent =
    `已连接：${result.bundleId ?? '未知 bundle'}`;
});

document.getElementById('rename').addEventListener('click', async () => {
  await request('ui.setTitle', { title: '页面已连接宿主' });
  await request('ui.toast', { message: '桥调用成功' });
  document.getElementById('status').textContent = '已通过桥修改标题';
});