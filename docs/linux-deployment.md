# Linux 部署运维手册（阿里云轻量 2C2G）

本文把「鲸言鲸语」宿主从 Windows 家用电脑迁到阿里云 Linux 的完整步骤写清楚：购买后初始化、安装 Dart、部署宿主、systemd 自启、首次初始化账号、从 Windows 迁移数据/密钥、加密备份、域名与 TLS、回滚和验收。

适用：Alibaba Cloud Linux 3、Ubuntu 22.04/24.04 等带 systemd 的 x86_64 发行版。宿主仍是 `apps/host` 的 Dart 服务（`dart run bin/server.dart`），本文只涉及宿主端部署，不改客户端与业务语义。

> 现状与边界：Linux 行为由 GitHub Actions `ubuntu-latest`（`.github/workflows/ci.yml` 的 `linux-host` job）与 `tool/linux_host_smoke.sh` 覆盖；真实阿里云实例、域名、备案与 TLS 需你在服务器上按本文执行并验收。安装脚本与 systemd 单元没有在无 systemd 的开发机上实跑过，只做了 `bash -n`、模板渲染和静态审查。Windows 本机部署见 [host-setup.md](host-setup.md)。

## 0. 快速路径（已经买好服务器时）

```bash
# 1) 安装 Dart 3.9+（见第 2 节）与 libsqlite3
# 2) 克隆/上传本仓库到服务器（例如 /root/jingyu-src）
cd /root/jingyu-src

# 3) 首次安装：先不启动服务，便于初始化管理员或导入旧数据
sudo bash tool/install_host_linux.sh --skip-service

# 4) 初始化管理员（全新数据目录）或导入 Windows 迁移包（第 5/6 节）

# 5) 启动并设置开机自启
sudo systemctl enable --now jingyu-host
curl -fsS http://127.0.0.1:8787/api/v1/health
```

## 1. 选型与购买

- **规格**：轻量应用服务器 2 核 2 GB 起。宿主是单进程 Dart 服务，2C2G 可跑；图片/语音附件多时优先加内存或换 ECS。
- **带宽**：常见套餐写「200 Mbps 峰值带宽」。峰值是短时出方向上限，不等于持续保障，也不是入方向；大量图片/视频下载会明显受限，别把它当成专线。
- **系统**：Alibaba Cloud Linux 3（兼容 RHEL 8，用 `dnf`）或 Ubuntu 22.04（用 `apt`）。两者本文都给命令；不要选没有 systemd 的精简镜像。
- **磁盘**：系统盘 40 GB 起。数据目录 `media/` 会随图片/语音增长，长期部署建议单独挂数据盘到 `/var/lib/jingyu-host`（只有空目录才能挂载）。
- **地域**：中国大陆地域的服务器对公网提供网站/接口服务需要域名 ICP 备案（见第 8 节）；没有域名与备案时，优先只做本机/尾网访问。

## 2. 安装 Dart SDK（>= 3.9）

仓库 `pubspec.yaml` 要求 Dart `^3.9.0`。先装依赖工具：

```bash
# Alibaba Cloud Linux 3
sudo dnf install -y curl unzip tar libsqlite3 sqlite chrony

# Ubuntu 22.04/24.04
sudo apt-get update
sudo apt-get install -y curl unzip tar libsqlite3-0 sqlite3 chrony
```

安装 Dart（官方压缩包，发行版无关）：

```bash
cd /tmp
curl -fsSLO https://storage.googleapis.com/dart-archive/channels/stable/release/latest/sdk/dartsdk-linux-x64-release.zip
sudo unzip -q dartsdk-linux-x64-release.zip -d /usr/lib
sudo ln -sfn /usr/lib/dart-sdk/bin/dart /usr/local/bin/dart
dart --version   # 期望 Dart SDK version: 3.9 或更高
```

Ubuntu/Debian 也可以用官方 apt 源安装（命令见 <https://dart.dev/get-dart>）；Alibaba Cloud Linux 3 用上面的压缩包方式最省事。

检查依赖库（宿主的 SQLite 走系统 `libsqlite3`，缺了会在启动时失败）：

```bash
ldconfig -p | grep libsqlite3     # 应看到 libsqlite3.so.0
```

## 3. 系统准备

```bash
# 时间同步（登录/令牌校验对时间敏感）
sudo systemctl enable --now chronyd || sudo systemctl enable --now chrony

# 2G 内存建议加 2G swap，避免首次编译/并发时 OOM
sudo fallocate -l 2G /swapfile
sudo chmod 600 /swapfile
sudo mkswap /swapfile
sudo swapon /swapfile
echo '/swapfile none swap sw 0 0' | sudo tee -a /etc/fstab
```

**防火墙/安全组最小放行**（在阿里云控制台「轻量应用服务器 → 防火墙」加规则，必要时再配系统防火墙）：

- 只放行 **22/tcp（SSH）**，来源最好限制为你自己的出口 IP。
- **不要放行 8787**：宿主必须保持 `127.0.0.1`，由同机受信 HTTPS 反代或 tailnet 暴露。
- 需要公网 HTTPS 时才放行 **80/tcp 与 443/tcp**（Caddy/Nginx 用）。

```bash
# Alibaba Cloud Linux 3（firewalld 若启用）
sudo firewall-cmd --permanent --add-service=ssh
sudo firewall-cmd --permanent --add-service=http --add-service=https   # 仅在有 HTTPS 反代时
sudo firewall-cmd --reload
sudo firewall-cmd --list-all

# Ubuntu（ufw 若启用）
sudo ufw allow OpenSSH
sudo ufw allow 80/tcp && sudo ufw allow 443/tcp   # 仅在有 HTTPS 反代时
sudo ufw enable && sudo ufw status verbose
```

## 4. 安装宿主

把仓库放到服务器（`git clone` 或 `scp` 上传均可），在仓库根目录执行：

```bash
# 推荐首次安装：只装文件与 unit，不启动服务
sudo bash tool/install_host_linux.sh --skip-service

# 已有数据/已初始化过时，可直接安装并启动
sudo bash tool/install_host_linux.sh
```

脚本是幂等的，默认值如下，可用参数覆盖（`--help` 查看全部）：

| 项 | 默认值 | 说明 |
|---|---|---|
| 程序目录 | `/opt/jingyu-host` | `apps/host` 与它依赖的 `packages/*`，root 所有 |
| 数据目录 | `/var/lib/jingyu-host` | 0700，归运行用户 `jingyu` |
| 缓存目录 | `/var/cache/jingyu-host` | pub cache、`.dart_tool`、运行用户 HOME |
| 备份目录 | `/var/backups/jingyu` | 0700，默认不启用定时备份 |
| 环境文件 | `/etc/jingyu/host.env` | 0600，含 `JINGYU_DATA_DIR/JINGYU_BIND/JINGYU_PORT` |
| 服务单元 | `/etc/systemd/system/jingyu-host.service` | 由 `tool/systemd/jingyu-host.service` 渲染 |
| 运行用户 | `jingyu` | 系统用户，`nologin` |

脚本会：创建 `jingyu` 用户/组 → 复制程序 → `dart pub get`（PUB_CACHE 在缓存目录）→ 创建 0700 数据目录与 0600 环境文件 → 安装 systemd 单元（含可选备份 timer）→ `systemctl daemon-reload` → 按需 `enable --now` 并等待 `/api/v1/health` 通过。失败时会打印 `systemctl status`、`journalctl` 与回滚命令。

安装后检查：

```bash
systemctl status jingyu-host --no-pager
journalctl -u jingyu-host -n 100 --no-pager
ls -ld /opt/jingyu-host /var/lib/jingyu-host /etc/jingyu/host.env
```

停止/重启与信号：systemd 默认向宿主发送 **SIGTERM**，Ctrl+C / `kill -INT` 则是 **SIGINT**。`apps/host/bin/server.dart` 对两者都做优雅停机（关闭 HTTP 监听并执行 `host.shutdown()` 收起数据库）后 `exit(0)`。所以 `systemctl stop/restart`、`docker stop` 都会走优雅路径，unit 不需要 `KillSignal` 覆盖；请保留足够的 `TimeoutStopSec`（默认 30s），不要在超时后立刻 SIGKILL，否则下次启动要先做 WAL 恢复。冒烟脚本会对 SIGINT 与 SIGTERM 两条路径分别断言「退出码 0、端口释放、重启后数据一致」。

## 5. 首次初始化（全新数据目录）

服务未启动时（`--skip-service` 或先 `systemctl stop jingyu-host`），用 `bin/init_accounts.dart` 创建管理员。下面的方式通过 stdin 传口令，避免口令出现在命令行参数/`ps` 历史里：

```bash
read -rsp '管理员口令（至少 12 位，不要含换行）: ' ADMIN_PASSWORD; echo
sudo -u jingyu sh -c '
  IFS= read -r JINGYU_ADMIN_PASSWORD || exit 1
  export JINGYU_ADMIN_PASSWORD
  export JINGYU_DATA_DIR=/var/lib/jingyu-host
  export JINGYU_ADMIN_NAME=Root
  cd /opt/jingyu-host/apps/host
  exec /usr/local/bin/dart run bin/init_accounts.dart
' <<< "$ADMIN_PASSWORD"
unset ADMIN_PASSWORD
```

成功会打印 `Administrator account: <账号 ID>`，请私下保存。随后启动：

```bash
sudo systemctl enable --now jingyu-host
curl -fsS http://127.0.0.1:8787/api/v1/health   # {"status":"ok"}
```

- 全新部署时数据目录会生成 `host.sqlite` 与 `host.sqlite.kek`（0600，POSIX 文件保护 KEK；Windows 上是 DPAPI，两者不可直接互换）。
- 邀请码在客户端登录后由管理员签发；管理员登录方式与 Windows 一致（账号 ID + 密码 + 设备名）。
- `JINGYU_BIND`/`JINGYU_PORT` 在 `/etc/jingyu/host.env`，改完 `sudo systemctl restart jingyu-host`。宿主不会自动加载 `host.env`，但 systemd 会把它作为环境变量注入。

## 6. 从 Windows 迁移数据与密钥

迁移工具是 `apps/host/tool/host_migrate.dart`。**它的子命令与参数以最终实现的 `--help` 为准**；工具文档见 `docs/testing/host-migration-tool.md`（若尚未合入，以 `dart run tool/host_migrate.dart --help` 为准）。命令模板如下：

### 6.1 旧机（Windows）导出加密包

在旧机仓库根目录的 PowerShell 中：

```powershell
Set-Location .\apps\host
# 口令写进独立文件，避免进命令行历史；文件权限用 Windows 账号保护
dart run tool/host_migrate.dart export --online `
  --data-dir "$env:LOCALAPPDATA\Jingyu\host-data" `
  --out D:\jingyu-migration\host-20261203.jyhostpkg `
  --passphrase-file D:\jingyu-migration\passphrase.txt

dart run tool/host_migrate.dart verify `
  --package D:\jingyu-migration\host-20261203.jyhostpkg `
  --passphrase-file D:\jingyu-migration\passphrase.txt
```

把 `.jyhostpkg` 用 `scp`/SFTP 传到 Linux 服务器（例如 `/root/jingyu-migration/`）。**不要**只复制 `host.sqlite` 和 `host.sqlite.kek`：DPAPI 保护的文件换机/换用户就解不开；加密包内的 `kek.bin` 由工具在目标机重新封装为 POSIX 0600 文件。

### 6.2 新机（Linux）校验并导入

```bash
# 先做恢复演练（不碰正式数据目录）
cd /opt/jingyu-host/apps/host
sudo -u jingyu env HOME=/var/cache/jingyu-host \
  /usr/local/bin/dart run tool/host_migrate.dart drill \
  --package /root/jingyu-migration/host-20261203.jyhostpkg \
  --work-dir /var/lib/jingyu-host-drill \
  --passphrase-file /root/jingyu-migration/passphrase.txt

# 导入到正式数据目录（目标非空时必须 --force，旧目录会改名保留可回滚）
sudo systemctl stop jingyu-host
sudo -u jingyu env HOME=/var/cache/jingyu-host \
  /usr/local/bin/dart run tool/host_migrate.dart import \
  --package /root/jingyu-migration/host-20261203.jyhostpkg \
  --data-dir /var/lib/jingyu-host \
  --force \
  --passphrase-file /root/jingyu-migration/passphrase.txt

sudo chown -R jingyu:jingyu /var/lib/jingyu-host
sudo systemctl start jingyu-host
curl -fsS http://127.0.0.1:8787/api/v1/health
```

导入后建议核对（账号/设备/消息/附件计数以迁移工具摘要和客户端显示为准）：

```bash
sudo -u jingyu sqlite3 /var/lib/jingyu-host/host.sqlite \
  "PRAGMA integrity_check; SELECT count(*) AS accounts FROM account;"
ls -l /var/lib/jingyu-host/host.sqlite.kek   # 应为 -rw------- jingyu jingyu
```

**在 Linux 侧完成登录、消息读取和备份验证之前，不要删除旧 Windows 数据目录。**

## 7. 对外访问：只允许受信 HTTPS 或同机环回

客户端的安全规则（`apps/client_flutter/lib/net/account_auth.dart`）：**非环回地址必须用受信证书的 HTTPS**，`http://<公网 IP>:8787`、`https://<IP>`（自签/不受信证书）都会被客户端拒绝并报 `Invalid host origin; HTTPS is required`。因此：

- 同机健康检查：`http://127.0.0.1:8787` 可用；Linux 服务器只运行宿主，不提供桌面客户端。
- Android 手机：需要 **受信 HTTPS 域名**（Caddy/Nginx + Let's Encrypt）或 **tailnet HTTPS**（见 [host-setup.md](host-setup.md) 第 2 节的 Tailscale Serve 思路）。
- 不要把宿主直接绑 `0.0.0.0` 暴露到公网；健康检查的 `curl` 能通不代表客户端会接受。

### 7.1 可选：域名 + Caddy（Ubuntu 示例）

前提：域名已解析到服务器公网 IP；中国大陆地域服务器上的域名需完成 ICP 备案（见 7.2）。

```bash
# 安装 Caddy：以 Caddy 官方文档为准（Ubuntu 可用其 apt 源；Alibaba Cloud Linux 3 可用官方 RHEL 说明或发行版 nginx + certbot）
# /etc/caddy/Caddyfile
your.domain.example {
    encode gzip
    reverse_proxy 127.0.0.1:8787
}
```

```bash
sudo systemctl reload caddy
sudo firewall-cmd --permanent --add-service=http --add-service=https && sudo firewall-cmd --reload
# 或: sudo ufw allow 80/tcp && sudo ufw allow 443/tcp
curl -fsS https://your.domain.example/api/v1/health   # 在能访问该域名的机器上执行
```

客户端地址填 `https://your.domain.example`（不含路径），证书必须被系统信任。

### 7.2 ICP 备案与合规提醒

在中国大陆地域的阿里云服务器上通过域名向公网提供网站/接口服务，按工信部要求需要完成 ICP 备案；未备案域名访问通常会被云厂商拦截。具体要求与流程以阿里云最新文档为准。只做本机/尾网访问、不绑定域名对外提供服务的场景，不涉及对外备案，但仍应遵守当地法规与云服务条款。

## 8. 备份（加密迁移包）

备份工具与迁移工具是同一个 CLI：`export` 生成的加密包既是迁移包也是生产备份。建议启用 systemd timer 做每日备份：

```bash
# 1) 生成随机口令并写入 root-only 环境文件（0600；不要写进仓库/聊天记录）
sudo install -m 600 /dev/null /etc/jingyu/host-backup.env
sudo sh -c 'printf "JINGYU_MIGRATION_PASSPHRASE=%s\n" "$(head -c 32 /dev/urandom | base64)" > /etc/jingyu/host-backup.env'
sudo chmod 600 /etc/jingyu/host-backup.env
# 把口令另存到你的密码管理器：这是恢复备份的唯一口令，丢失无法解密。

# 2) 先手动跑一次，确认 CLI 参数与包能被 verify
sudo systemctl start jingyu-host-backup.service
sudo journalctl -u jingyu-host-backup.service -n 50 --no-pager
ls -l /var/backups/jingyu/

# 3) 启用每日 03:30 定时器（保留 14 天，可在 unit 里调整）
sudo systemctl enable --now jingyu-host-backup.timer
systemctl list-timers jingyu-host-backup.timer
```

- 输出目录 `/var/backups/jingyu`（0700）。定时器每天 03:30 生成 `host-<UTC 时间戳>.jyhostpkg`，`verify` 通过后删除 14 天前旧包；脚本是 `tool/systemd/jingyu-host-backup.sh`。
- 包内包含数据库快照、`media/`、`host.env`、`voice-vendor.json`（如有）和裸 KEK；整体用口令派生的 AES-256-GCM 加密。**备份包 = 全部数据 + 密钥**，请按密钥级别保管。
- 建议把密文包再复制到第二块盘/对象存储（只传密文，并核对 SHA-256 旁文件）。恢复演练（`drill`）是验收项，不是可选项。
- `export --online` 允许宿主运行中导出；如果工具最终参数有变化，以 `dart run tool/host_migrate.dart export --help` 为准，并同步修改 `tool/systemd/jingyu-host-backup.sh`。

## 9. 升级与回滚

**升级**（程序与数据分离，升级不动数据目录）：

```bash
cd /root/jingyu-src
git pull            # 或上传新版本源码
sudo bash tool/install_host_linux.sh     # 幂等重装：更新程序、unit，重启服务
sudo systemctl status jingyu-host --no-pager
```

升级前先做一次备份（`sudo systemctl start jingyu-host-backup.service`），升级后如果宿主起不来：

```bash
# 1) 回滚程序：重新安装旧版本源码
cd /root/jingyu-src-old && sudo bash tool/install_host_linux.sh

# 2) 回滚数据：停服务，换回导入前的目录（import --force 会自动保留 <dir>.pre-import-<时间戳>）
sudo systemctl stop jingyu-host
sudo mv /var/lib/jingyu-host /var/lib/jingyu-host.broken-$(date -u +%Y%m%dT%H%M%SZ)
sudo mv /var/lib/jingyu-host.pre-import-<时间戳> /var/lib/jingyu-host
sudo chown -R jingyu:jingyu /var/lib/jingyu-host
sudo systemctl start jingyu-host
```

## 10. 验收清单

逐项执行并留输出（`<...>` 换成实际值）：

```bash
# 1. 开机自启 + 当前状态
systemctl is-enabled jingyu-host && systemctl is-active jingyu-host

# 2. 健康检查
curl -fsS http://127.0.0.1:8787/api/v1/health          # {"status":"ok"}

# 3. 权限
stat -c '%a %U:%G %n' /var/lib/jingyu-host /var/lib/jingyu-host/host.sqlite.kek /etc/jingyu/host.env
#   数据目录 700 / KEK 600 / 环境文件 600

# 4. 数据库
sudo -u jingyu sqlite3 /var/lib/jingyu-host/host.sqlite "PRAGMA integrity_check; SELECT count(*) FROM account;"

# 5. 停止/重启后仍健康（systemd stop 发 SIGTERM，应优雅退出并释放端口；最终做一次整机 reboot）
sudo systemctl stop jingyu-host
curl -fsS --max-time 2 http://127.0.0.1:8787/api/v1/health || true   # 应连接失败（端口已释放）
sudo systemctl start jingyu-host
curl -fsS http://127.0.0.1:8787/api/v1/health

# 6. 备份：手动跑一次，verify 通过，再 drill 到临时目录
sudo systemctl start jingyu-host-backup.service && sudo journalctl -u jingyu-host-backup.service -n 20 --no-pager

# 7. 客户端：Android 手机用受信 HTTPS 地址登录，能读历史消息、发一条消息并收到回复

# 8. 资源：观察一天
free -h && df -h /var && du -sh /var/lib/jingyu-host /var/backups/jingyu
```

## 11. 2C2G 资源注意

- Dart 以 JIT 方式运行 `dart run`，启动时编译脚本会短时吃 CPU/内存；2C2G 够用但不宽裕，务必配 swap。
- 常驻内存随装配模块、并发连接和消息量变化，用 `systemctl status jingyu-host`（Memory 行）与 `ps -o rss= -C dart` 观察；接近 2G 时升配或限制并发。
- `media/` 附件增长最快；定期 `du -sh /var/lib/jingyu-host/media`，并确认备份目录与系统盘分开或至少留足空间。
- 限制 journald 占用，避免日志吃满系统盘：

```bash
sudo journalctl --disk-usage
sudo mkdir -p /etc/systemd/journald.conf.d
printf '[Journal]\nSystemMaxUse=500M\n' | sudo tee /etc/systemd/journald.conf.d/jingyu-host.conf
sudo systemctl restart systemd-journald
```

- 「200M 峰值带宽」只对出方向短时有意义；大量图片/语音的下载体验会受实际带宽与流量包限制。

## 12. 已知限制与未验证项

- 本文命令按 Linux systemd 发行版编写；本仓库的开发机是 Windows，**没有在真实阿里云实例上跑过**。Linux 包检查与宿主冒烟由 GitHub Actions `ubuntu-latest` 执行；真实部署、域名、备案、TLS 需按本文在服务器上验收。
- `tool/install_host_linux.sh`、`tool/systemd/*` 只做了 `bash -n`、模板渲染与静态审查；首次在服务器执行时请先 `--skip-service` 并逐条看输出。
- `tool/linux_host_smoke.sh` 在 Linux 上覆盖 SIGINT 与 SIGTERM 两条优雅停机断言（退出码 0、端口释放、重启后 inode/wrapped_dek 不变）；本机 Windows 只能演练脚本控制流，真实信号路径以 CI `linux-host` 结果为准。
- 备份 timer 包装脚本依赖迁移工具 `apps/host/tool/host_migrate.dart` 的最终 CLI；工具参数若调整，需要同步 `tool/systemd/jingyu-host-backup.sh`。工具未合入时备份 timer 会失败，属预期。
- Windows 专属的停机恢复工具 `apps/host/tool/age_sqlite_recovery.dart` 仍只支持 Windows；Linux 请使用 `host_migrate.dart`。
- 语音厂商（火山豆包）、本机小模型、Flutter 客户端的行为仍以各自文档为准；Linux 宿主不播放音频。
- 数据目录必须放在本机磁盘（不要 NFS/网络盘）：SQLite 的 WAL 与文件锁在网络文件系统上不可靠。

## 13. 参考

- Dart SDK 安装：<https://dart.dev/get-dart>
- 阿里云 ECS/轻量防火墙命令：<https://www.alibabacloud.com/help/en/ecs/user-guide/enable-or-disable-the-system-firewall-in-a-linux-instance>
- Caddy 文档：<https://caddyserver.com/docs/>
- 仓库内相关文档：[host-setup.md](host-setup.md)（Windows 本机与 tailnet）、[docs/testing/host-migration-tool.md](testing/host-migration-tool.md)（迁移/备份工具）、[docs/phase-one/backup-restore.md](phase-one/backup-restore.md)（历史备份审计）
