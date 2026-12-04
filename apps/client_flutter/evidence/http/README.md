# HTTP 风险确认：Before / After 证据

- Before：main `001738f`（#242 已合并登录页 HTTP/HTTPS 开关，无风险确认对话框）
- After：本 PR 在其上新增开启前风险确认与设置页明文连接提示
- 同一场景：登录页 HTTP 开关，浅色主题，生产 `buildAppTheme`

## 开启开关（Before，390×844）

`evidence/onboarding-http-switch/after.png`：开关直接启用 HTTP，没有二次确认。

## 开启开关（After，390×844）

![consent](after/consent-390x844-light.png)

开启前弹出「允许不安全 HTTP？」对话框，说明密码、登录令牌、消息和附件会明文传输；取消不保存偏好、不发起请求。

## 真实设备补充（1080×2400）

![consent-device](after/consent-1080x2400-light.png)

同一对话框在 API 36 模拟器上的真实渲染。另有默认关闭画面 `after/onboarding-switch-off-1080x2400-light.png`：HTTPS 默认，开启前需要确认。

## 设置页明文提示

`lib/features/settings/connection_security_notice.dart` 在当前宿主为跨机 HTTP 时显示警告；回环 HTTP 与 HTTPS 不显示。对应 Widget 测试见 `test/http_consent_ui_test.dart`。

## 说明

- 390×844 对比图为生产主题渲染，部分对话框标签在测试字体回退下显示为方框；1080×2400 图是真实设备渲染，可读完整文案。
- 设备端功能验证：`integration_test/http_smoke_test.dart`（API 36），默认拒绝、显式允许后登录阿里云 HTTP 宿主、refresh 保留许可、重启恢复会话均通过。
