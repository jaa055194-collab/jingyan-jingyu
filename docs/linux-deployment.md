# Linux 部署运维手册（阿里云轻量 2C2G）

本文把「鲸言鲸语」宿主从 Windows 家用电脑迁到阿里云 Linux 的完整步骤写清楚：购买后初始化、安装 Dart、部署宿主、systemd 自启、首次初始化账号、从 Windows 迁移数据/密钥、加密备份、域名与 TLS、回滚和验收。

适用：Alibaba Cloud Linux 3、Ubuntu 22.04/24.04 等带 systemd 的 x86_64 发行版。宿主仍是 `apps/host` 的 Dart 服务（`dart run bin/server.dart`），本文只涉及宿主端部署，不改客户端与业务语义。

> 现状与边界：Linux 行为由 GitHub Actions `ubuntu-latest`（`.github/workflows/ci.yml` 的 `linux-host` job）与 `tool/linux_host_smoke.sh` 覆盖；真实阿里云实例、域名、备案与 TLS 需你在服务器上按本文执行并验收。安装脚本与 systemd 单元没有在无 systemd 的开发机上实跑过，只做了 `bash -n`、模板渲染和静态审查；W-9 新增的巡检/告警/月度演练单元与告警投递同样未在真实阿里云实例或真实告警接收端上验证。Windows 本机部署见 [host-setup.md](host-setup.md)。

## 0. 快速路径（已经买好服务器时）

```bash
# 1) 安装 Dart 3.9+（见第 2 节）与 libsqlite3
# 2) 备份 timer 默认启用；安装前先创建 0600 口令文件（见第 8 节），
#    否则安装会在改动系统前失败。口令另存密码管理器。
sudo install -d -m 0750 -o root -g root /etc/jingyu
sudo install -m 600 /dev/null /etc/jingyu/host-backup.env
sudo sh -c 'printf "JINGYU_MIGRATION_PASSPHRASE=%s\nJINGYU_BACKUP_KEEP_DAYS=7\nJINGYU_BACKUP_KEEP_COUNT=7\n" "$(head -c 32 /dev/urandom | base64)" > /etc/jingyu/host-backup.env'
sudo chmod 600 /etc/jingyu/host-backup.env

# 3) 克隆/上传本仓库到服务器（例如 /root/jingyu-src）
cd /root/jingyu-src

# 4) 首次安装：先不启动服务，便于初始化管理员或导入旧数据
sudo bash tool/install_host_linux.sh --skip-service

# 5) 初始化管理员（全新数据目录）或导入 Windows 迁移包（第 5/6 节）

# 6) 幂等重装：启动 host，并默认启用每日备份、5 分钟巡检、每月恢复演练
sudo bash tool/install_host_linux.sh
curl -fsS http://127.0.0.1:8787/api/v1/health

# 7) 立即产生并核对首个加密备份（详见第 8 节）
sudo systemctl start jingyu-host-backup.service
sudo journalctl -u jingyu-host-backup.service -n 50 --no-pager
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

把仓库放到服务器（`git clone` 或 `scp` 上传均可），在仓库根目录执行。**备份 timer 默认启用**：普通安装要求 `/etc/jingyu/host-backup.env` 已存在且配置了口令，否则脚本在创建用户/复制程序前失败（先按第 8 节生成口令文件）；仅评估、确实不启用备份时才显式加 `--without-backup-timer`。

```bash
# 推荐首次安装：只装文件与 unit，不启动服务
sudo bash tool/install_host_linux.sh --skip-service

# 已有数据/已初始化过时，可直接安装并启动（同时启用巡检、备份与月度演练 timer）
sudo bash tool/install_host_linux.sh
```

脚本是幂等的，默认值如下，可用参数覆盖（`--help` 查看全部）：

| 项 | 默认值 | 说明 |
|---|---|---|
| 程序目录 | `/opt/jingyu-host` | `apps/host` 与它依赖的 `packages/*`，root 所有 |
| 数据目录 | `/var/lib/jingyu-host` | 0700，归运行用户 `jingyu` |
| 缓存目录 | `/var/cache/jingyu-host` | pub cache、`.dart_tool`、运行用户 HOME |
| 备份目录 | `/var/backups/jingyu` | 0700；每日 03:30 timer **默认启用**（RPO <= 26h；保留最新 7 份 / 每份 7 天） |
| 环境文件 | `/etc/jingyu/host.env` | 0600，含 `JINGYU_DATA_DIR/JINGYU_BIND/JINGYU_PORT` |
| 备份口令 | `/etc/jingyu/host-backup.env` | 0600 root-only；缺失/空口令时安装失败 |
| 告警配置 | `/etc/jingyu/host-alert.env` | 0600 root-only；默认 `METHOD=none`，只在 journal 告警 |
| 巡检 | `jingyu-host-health.timer` | 每 5 分钟；host/health/备份年龄/磁盘，失败触发 alert |
| 月度演练 | `jingyu-host-drill.timer` | 每月 1 日 05:30；解包最新备份并做 `PRAGMA integrity_check` |
| 运行用户 | `jingyu` | 系统用户，`nologin` |
| systemd 内存上限 | `/etc/systemd/system/jingyu-host.service.d/10-memory-limit.conf` | 默认启用；只含 `MemoryHigh`/`MemoryMax`，不设置 `CPUQuota` |

脚本会：创建 `jingyu` 用户/组 → 复制程序 → `dart pub get --enforce-lockfile`（缺锁文件直接失败）→ 创建 0700 数据目录与 0600 环境文件 → 安装 host/backup/health/alert/drill systemd 单元 → `systemctl daemon-reload` → 按需 `enable --now` host 与三个 timer，并等待 `/api/v1/health` 通过。备份 timer 默认启用；`--without-backup-timer` 是唯一显式关闭方式（会同时关闭月度 drill，不推荐）。失败时会打印 `systemctl status`、`journalctl` 与包含全部新单元的卸载/回滚命令。

安装后检查：

```bash
systemctl status jingyu-host --no-pager
systemctl list-timers 'jingyu-host-*' --no-pager
journalctl -u jingyu-host -n 100 --no-pager
ls -ld /opt/jingyu-host /var/lib/jingyu-host /etc/jingyu/host.env /etc/jingyu/host-backup.env /etc/jingyu/host-alert.env
```

`--skip-service` 只安装单元、不做 `enable`；初始化/导入数据后，再按脚本末尾提示启用 `jingyu-host.service`、`jingyu-host-health.timer`（以及默认备份和月度 drill timer）。

### 4.1 systemd 内存上限（默认启用，可关闭）

安装器默认为主 unit 写入独立 drop-in `/etc/systemd/system/jingyu-host.service.d/10-memory-limit.conf`，不修改 `tool/systemd/jingyu-host.service`，所以升级重装不会改写主 unit 模板。该 drop-in **只**包含：

```ini
[Service]
MemoryHigh=<MemoryMax 的 85%，向下取整到 MiB>M
MemoryMax=<MemTotal 的 75%，向下取整到 MiB>M
```

计算规则：

- 先把 `/proc/meminfo` 的 `MemTotal` 向下取整到 MiB；安全上限固定为 `MemTotal - 256 MiB`。
- 默认 `MemoryMax = floor(75% × MemTotal MiB)`，且不会超过安全上限；`MemoryHigh = floor(85% × MemoryMax)`。
- `--memory-max <size>` 显式覆盖计算值，要求带 `K/M/G/T` 后缀的整数（如 `768M`、`1G`），并向下取整到 MiB。显式值同样不得大于 `MemTotal - 256 MiB`，越界时安装器在改动系统前失败，不会写入更大的上限。
- `--no-memory-limit` 不读取 MemTotal、不写入也不删除任何 drop-in，保持主 unit 与升级前的现有行为完全一致。
- 安装器会打印实际写入的 `MemoryHigh`/`MemoryMax`、MemTotal 与安全上限。

常用操作：

```bash
# 查看/修改：显式指定 768 MiB 后重装（仍受 MemTotal-256MiB 限制）
sudo bash tool/install_host_linux.sh --memory-max 768M

# 保持升级前的无内存上限行为；不会创建或删除已有 drop-in
sudo bash tool/install_host_linux.sh --no-memory-limit

# 手工移除已有 drop-in（需要 daemon-reload 并重启后生效）
sudo rm -f /etc/systemd/system/jingyu-host.service.d/10-memory-limit.conf
sudo rmdir /etc/systemd/system/jingyu-host.service.d 2>/dev/null || true
sudo systemctl daemon-reload
sudo systemctl restart jingyu-host
```

达到 `MemoryMax` 时，内核会 OOM-kill 宿主服务进程，systemd 随后按主 unit 的 `Restart=always` 自动重启；因此该上限是保护整机的最后防线，不是容量预留。Agent 的全局单运行闸、队列与 run 限制应让正常用量保持在线以下，不能把 OOM 重启当作常规降级路径。本改动不设置 `CPUQuota` 或其他资源限制。第 11 节关于 journald `SystemMaxUse=500M` 的建议保持不变，仍用于限制日志占用的磁盘空间。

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

## 8. 备份、巡检告警与月度恢复演练

备份工具与迁移工具是同一个 CLI：`export` 生成的加密包既是迁移包也是生产备份。W-9 后**每日加密备份、每 5 分钟巡检、每月恢复演练默认启用**（default-on）；安装脚本在口令缺失时直接失败，不再静默跳过。

### 8.1 安装前配置备份口令（0600）

`/etc/jingyu/host-backup.env` 必须是 root-only（0600），口令同时离线保存到密码管理器。它由 systemd 通过 `EnvironmentFile` 注入，**不进入 argv、仓库或日志**：

```bash
sudo install -d -m 0750 -o root -g root /etc/jingyu
sudo install -m 600 /dev/null /etc/jingyu/host-backup.env
sudo sh -c 'printf "JINGYU_MIGRATION_PASSPHRASE=%s\nJINGYU_BACKUP_KEEP_DAYS=7\nJINGYU_BACKUP_KEEP_COUNT=7\n" "$(head -c 32 /dev/urandom | base64)" > /etc/jingyu/host-backup.env'
sudo chmod 600 /etc/jingyu/host-backup.env
# 把口令另存到你的密码管理器：这是恢复备份的唯一口令，丢失无法解密。

# 检查（不要 cat 口令内容）
stat -c '%a %U:%G %n' /etc/jingyu/host-backup.env   # 期望 600 root:root
```

如果需要改用 root-only 口令文件，可设置 `JINGYU_BACKUP_PASSPHRASE_FILE=/绝对路径`；该文件必须对运行用户 `jingyu` 可读，否则备份/演练会失败。默认推荐上一段的 `JINGYU_MIGRATION_PASSPHRASE` 方式。

安装器行为：备份 timer 默认开启（`--with-backup-timer` 仅为旧命令兼容），仅在显式 `--without-backup-timer` 时跳过备份与月度演练；口令文件缺失、为空或 `JINGYU_BACKUP_PASSPHRASE_FILE` 不可读时，安装会在创建用户/复制程序前失败。

### 8.2 首个加密包、校验与异机副本

```bash
# 1) 手动跑一次；systemd 从 0600 EnvironmentFile 读取口令
sudo systemctl start jingyu-host-backup.service
sudo journalctl -u jingyu-host-backup.service -n 80 --no-pager

# 2) 确认包、.sha256 旁文件和 timer 状态
ls -l /var/backups/jingyu/host-*.jyhostpkg*
systemctl list-timers 'jingyu-host-backup.timer' --no-pager

# 3) 用迁移工具独立 verify（在终端交互输入口令；口令不进入 argv/环境变量）
PACKAGE="$(ls -t /var/backups/jingyu/host-*.jyhostpkg | head -1)"
cd /opt/jingyu-host/apps/host
sudo -u jingyu env HOME=/var/cache/jingyu-host \
  /usr/local/bin/dart run tool/host_migrate.dart verify --package "$PACKAGE"
```

> `verify` 会在终端提示口令并关闭回显；生产定时任务使用 systemd 的 `EnvironmentFile`，不会把口令放进 argv。也可以直接查看备份服务日志中已输出的 `verify: ok`。

- 输出目录 `/var/backups/jingyu`（0700）。timer 每天 03:30（随机延迟最多 15 分钟）生成 `host-<UTC 时间戳>.jyhostpkg`，`verify` 通过后按「保留最新 7 份、每份最多 7 天」清理旧包（含未完成 `.tmp` 清理）；脚本是 `tool/systemd/jingyu-host-backup.sh`，已有保留逻辑，不要另建清理任务。备份服务带资源上限（`MemoryMax=640M`、`CPUQuota=50%`、`IOWeight=50`、`Nice=10`），避免备份导出在低配机上拖垮整机。
- 包内包含数据库快照、`media/`、`logs/`（宿主/备份/巡检/告警 journald 最近 7 天快照，gzip）、`host.env`、`voice-vendor.json`（如有）和裸 KEK；整体用口令派生的 AES-256-GCM 加密。**备份包 = 全部数据 + 密钥**，请按密钥级别保管。
- **RPO <= 26h**：每日 03:30 备份 + 随机延迟，巡检阈值 26 小时；超过会触发 `backup_stale`。
- 必须把密文包和 `.sha256` 复制到第二块盘/对象存储；只复制 `host-*.jyhostpkg` 与 `.sha256`，**不要复制 `host-backup.env`、keystore 或口令**。异机副本的访问控制按密钥级别设置。
- 恢复演练（`drill`）是默认每月的验收项，不是可选项。

### 8.3 巡检、告警与接收端配置

`jingyu-host-health.timer` 每 5 分钟执行一次（`Persistent=true`，停机错过会补跑），检查：

1. `jingyu-host.service` 为 active；
2. `http://127.0.0.1:8787/api/v1/health` 返回 `{"status":"ok"}`；
3. `/var/backups/jingyu` 存在最新的 `host-*.jyhostpkg` 且年龄 <= 93600 秒（26 小时）；
4. 数据目录所在文件系统使用率 < 90%。

健康时打印固定 JSON（含 host、UTC 时间、备份年龄、磁盘百分比）；失败时向 stderr 打印 `{"status":"fail","host":...,"time":...,"reasons":"..."}` 并以非零退出。**不读取数据库内容、不打印口令/备份内容/URL 凭据。**

health service 失败由 `OnFailure=jingyu-host-alert.service` 触发告警。告警配置固定为 `/etc/jingyu/host-alert.env`（0600，root-only，安装器首次创建）：

| 变量 | 默认/取值 | 说明 |
|---|---|---|
| `JINGYU_ALERT_METHOD` | `none` / `curl` / `msmtp` | `none` 只在 journal 记录 WARN，不 crash-loop；配置接收端后改为 `curl` 或 `msmtp` |
| `JINGYU_ALERT_COOLDOWN_SEC` | `3600` | 告警冷却窗口，防止每 5 分钟重复轰炸 |
| `JINGYU_ALERT_CURL_CONFIG` | `/etc/jingyu/host-alert-curl.conf` | curl `--config` 文件（0600）；URL、`Authorization`、receiver token 只放这里 |
| `JINGYU_ALERT_MSMTP` | `/usr/bin/msmtp` | msmtp 可执行文件；SMTP 凭据放 msmtp 自身 root 配置 |
| `JINGYU_ALERT_MSMTP_CONFIG` | `/etc/msmtprc` | msmtp root-only 配置路径（服务启用了 ProtectHome=yes，模板默认不再读取 `/root/.msmtprc`） |
| `JINGYU_ALERT_EMAIL` | 空 | msmtp 收件人（不是密钥） |

webhook 示例（URL/凭据在 0600 配置文件中，**不要**写进 `argv`、URL 查询串、仓库或聊天记录）：

```bash
sudo install -m 600 /dev/null /etc/jingyu/host-alert-curl.conf
sudoedit /etc/jingyu/host-alert-curl.conf
# ---- /etc/jingyu/host-alert-curl.conf 内容示例 ----
# url = "https://alerts.example.invalid/jingyu-host"
# request = "POST"
# header = "Authorization: Bearer <receiver-token>"
# -----------------------------------------------------

sudoedit /etc/jingyu/host-alert.env
# ---- /etc/jingyu/host-alert.env（0600）----
# JINGYU_ALERT_METHOD=curl
# JINGYU_ALERT_CURL_CONFIG=/etc/jingyu/host-alert-curl.conf
# JINGYU_ALERT_COOLDOWN_SEC=3600
# -------------------------------------------

# 手动验证一次（health 健康时不会发告警；可在维护窗口临时停止 host 后测试）
sudo systemctl start jingyu-host-health.service
sudo journalctl -u jingyu-host-health -u jingyu-host-alert -n 50 --no-pager
```

未配置接收端时，alert service 只输出类似 `alert endpoint not configured` 的 WARN 并正常退出，不会形成 crash-loop；投递失败才以非零退出供 journal/systemd 发现。告警正文只包含 host、UTC 时间、reason 和排查命令，不含 URL/凭据。巡检每 5 分钟 + one-shot 告警，**告警延迟 <= 10 分钟**。

### 8.4 月度恢复演练（drill）

`jingyu-host-drill.timer` 默认每月 1 日 05:30 运行（`Persistent=true`，错过补跑），对应:

```bash
sudo systemctl start jingyu-host-drill.service
sudo journalctl -u jingyu-host-drill -n 100 --no-pager
```

service 以 `User=jingyu` 运行，通过 `EnvironmentFile=/etc/jingyu/host-backup.env` 注入口令；脚本执行真实 CLI（已确认存在）：

```bash
/usr/local/bin/dart run tool/host_migrate.dart drill \
  --package /var/backups/jingyu/<最新已核对包>.jyhostpkg \
  --work-dir /var/lib/jingyu-host-drill/<UTC>
sqlite3 /var/lib/jingyu-host-drill/<UTC>/host.sqlite 'PRAGMA integrity_check;'
```

- 演练目标在 systemd `StateDirectory=/var/lib/jingyu-host-drill` 下按 UTC 新建。**实现说明**：因为 `jingyu` 用户不能写 `/var/lib` 根目录，实际目录是 `/var/lib/jingyu-host-drill/<UTC>`，而不是与它平级的 `/var/lib/jingyu-host-drill-<UTC>`；这样既做到“每次新建 UTC 目录”，又不放宽 `/var/lib` 权限。
- 只读取 `/var/backups/jingyu` 的最新包；**正式数据目录 `/var/lib/jingyu-host` 不参与、不写入**。不传 `--data-dir`，口令不进入 argv。
- `drill` 由工具完成包校验、解包、KEK/消息正文探针；service 再对解出的 SQLite 执行 `PRAGMA integrity_check`，必须输出 `ok`，否则 unit 失败。
- 演练目录含恢复后的用户数据（明文媒体/数据库），核对后应删除：`sudo rm -rf /var/lib/jingyu-host-drill/<UTC>`；不要把它纳入备份、对象存储或工单附件。
- 若服务器没有 `sqlite3` CLI，按第 2 节安装（Ubuntu/Debian: `sqlite3`；Alibaba Cloud Linux: `sqlite`）。

### 8.5 RPO、告警与恢复目标

| 指标 | 目标 | 实现/验证 |
|---|---|---|
| RPO | <= 26 小时 | 每日 03:30 备份（+15 分钟内随机延迟），巡检 26h 报警 |
| 备份告警延迟 | <= 10 分钟 | 每 5 分钟巡检 + OnFailure 告警 |
| 恢复演练 | 至少每月 | 每月 1 日 05:30，`Persistent=true` |
| 目标 RTO | <= 4 小时（由部署负责人验收确认） | 从最新密文包 + 离线口令恢复到可用 host；首次异机恢复另预留半天 |
| 恢复负责人 | 实例运维负责人（姓名/联系方式写入验收记录） | 告警接收端与恢复负责人需同一值班体系 |
| 密钥/权限 | 口令文件 0600、备份目录 0700、日志无口令 | `stat` 检查 + journal 抽查 |

## 9. 升级与回滚

**升级**（程序与数据分离，升级不动数据目录）：

```bash
cd /root/jingyu-src
git pull            # 或上传新版本源码
sudo bash tool/install_host_linux.sh     # 幂等重装：更新程序、unit，重启服务
sudo systemctl status jingyu-host --no-pager
```

W-9 之后 `install_host_linux.sh` 默认要求 `/etc/jingyu/host-backup.env` 存在且口令非空，并会重新启用备份/巡检/演练 timer。升级前先确认该 0600 文件和离线口令仍在；确实要临时关闭备份时显式使用 `--without-backup-timer`，不要靠删除 unit 绕过。升级前先做一次备份（`sudo systemctl start jingyu-host-backup.service`），升级后如果宿主起不来：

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

**Android 客户端升级**：宿主升级后，把新 APK 放进安装包目录即可让客户端在
"设置 → 应用更新"里自助更新，不需要再逐台传包。目录由 `JINGYU_APP_RELEASE_DIR`
指定（默认 `<数据目录>/app-releases`），文件名约定与发布步骤见
[应用内更新](app-update.md)。

## 10. 验收清单

逐项执行并留输出（`<...>` 换成实际值）。W-9 的默认备份、巡检告警与月度 drill 必须在真实 systemd 主机上验收；Windows 开发机只能做静态检查。

```bash
# 1. 开机自启 + 当前状态
systemctl is-enabled jingyu-host && systemctl is-active jingyu-host

# 2. 健康检查
curl -fsS http://127.0.0.1:8787/api/v1/health          # {"status":"ok"}

# 3. 权限（口令文件 0600；数据目录 700；KEK 600）
stat -c '%a %U:%G %n' \
  /var/lib/jingyu-host /var/lib/jingyu-host/host.sqlite.kek \
  /etc/jingyu/host.env /etc/jingyu/host-backup.env /etc/jingyu/host-alert.env

# 4. 数据库
sudo -u jingyu sqlite3 /var/lib/jingyu-host/host.sqlite "PRAGMA integrity_check; SELECT count(*) FROM account;"

# 5. 默认 timer 全部 enabled/active
for t in jingyu-host-backup.timer jingyu-host-health.timer jingyu-host-drill.timer; do
  printf '%s enabled=%s active=%s\n' "$t" "$(systemctl is-enabled "$t")" "$(systemctl is-active "$t")"
done
systemctl list-timers 'jingyu-host-*' --no-pager

# 6. 首次备份 + 校验和
sudo systemctl start jingyu-host-backup.service
sudo journalctl -u jingyu-host-backup.service -n 80 --no-pager   # 应包含 export: ok / verify: ok
PACKAGE="$(ls -t /var/backups/jingyu/host-*.jyhostpkg | head -1)"
ls -l "$PACKAGE" "$PACKAGE.sha256" /var/backups/jingyu/
(cd /var/backups/jingyu && sha256sum -c "$(basename "$PACKAGE").sha256")

# 7. 月度 drill：立即手动跑一次（不修改正式数据目录）
sudo systemctl start jingyu-host-drill.service
sudo journalctl -u jingyu-host-drill -n 100 --no-pager          # 应含 drill: ok / integrity_check=ok
LATEST_DRILL="$(ls -td /var/lib/jingyu-host-drill/* | head -1)"
sudo -u jingyu sqlite3 "$LATEST_DRILL/host.sqlite" 'PRAGMA integrity_check;'
# 核对并删除含明文的演练目录：sudo rm -rf "$LATEST_DRILL"

# 8. 告警端到端（维护窗口；先按第 8.3 节配置接收端并确认不在冷却窗口）
sudo systemctl stop jingyu-host
date -u
sudo systemctl start jingyu-host-health.service || true          # 手动触发一次失败
sudo journalctl -u jingyu-host-health -u jingyu-host-alert -n 50 --no-pager
# 从失败到收到告警应 <= 10 分钟；收到后立即恢复：
sudo systemctl start jingyu-host
curl -fsS http://127.0.0.1:8787/api/v1/health

# 9. 日志不含口令/令牌（命中则视为失败）
sudo journalctl -u jingyu-host-backup -u jingyu-host-health -u jingyu-host-alert -u jingyu-host-drill \
  --no-pager | grep -E 'JINGYU_MIGRATION_PASSPHRASE=|Authorization: Bearer|BEGIN .*PRIVATE KEY' \
  && echo 'SECRET LEAK IN LOGS' || echo 'no secret patterns in service logs'

# 10. 资源与 RPO
free -h && df -h /var && du -sh /var/lib/jingyu-host /var/backups/jingyu
find /var/backups/jingyu -maxdepth 1 -name 'host-*.jyhostpkg' -printf '%TY-%Tm-%TdT%TH:%TMZ %p\n' | sort -r | head
# 最新包年龄应 <= 26h；巡检失败时应 <= 10min 内触发告警

# 11. 客户端：Android 手机用受信 HTTPS 地址登录，能读历史消息、发一条消息并收到回复
```

补充验收记录（写入部署工单）：

- [ ] 新装普通安装：缺少 `/etc/jingyu/host-backup.env` 或口令为空时，安装**在改动系统前失败**；`--without-backup-timer` 才跳过备份/月度演练。
- [ ] `/etc/jingyu/host-backup.env`、`/etc/jingyu/host-alert.env` 为 0600 root-only；curl 配置文件也为 0600。
- [ ] 备份密文包已复制到第二盘/对象存储并核对 `.sha256`；没有复制口令文件。
- [ ] 巡检每 5 分钟执行，健康时输出 `"status":"ok"`；停止 host 后 <=10 分钟收到一次告警，冷却窗口内不重复轰炸。
- [ ] 月度 drill 的 `PRAGMA integrity_check` 为 `ok`，正式 `/var/lib/jingyu-host` 未被修改；演练前后记录 `stat`/`find` 证据。
- [ ] 恢复负责人、目标 RTO、告警接收端和口令托管位置已写入验收记录。

## 11. 2C2G 资源注意

- Dart 以 JIT 方式运行 `dart run`，启动时编译脚本会短时吃 CPU/内存；2C2G 够用但不宽裕，务必配 swap。
- 常驻内存随装配模块、并发连接和消息量变化，用 `systemctl status jingyu-host`（Memory 行）与 `ps -o rss= -C dart` 观察；接近 2G 时升配或限制并发。默认 systemd 内存上限见第 4.1 节。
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

- 本文命令按 Linux systemd 发行版编写；本仓库的开发机是 Windows，**没有在真实阿里云实例上跑过**。Linux 包检查与宿主冒烟由 GitHub Actions `ubuntu-latest` 执行；真实部署、域名、备案、TLS、巡检告警投递与月度 drill 需按本文在服务器上验收。
- `tool/install_host_linux.sh`、`tool/systemd/*` 只做了 `bash -n`、模板渲染与静态审查；首次在服务器执行时请先 `--skip-service` 并逐条看输出。新单元 `jingyu-host-health.*`、`jingyu-host-alert.service`、`jingyu-host-drill.*` 没有在真实 systemd/云主机上执行过；`systemd-analyze verify`、真实定时器和外部 webhook/邮件接收端都需要在目标机另验。
- 内存上限 drop-in 只做过脚本语法检查与模板渲染；真实服务器尚未验证 cgroup v2 对子模型 worker 的实际计入方式、OOM-kill/restart 行为与合适容量。首次部署应先用 `--skip-service`，核对打印的 MemTotal/MemoryHigh/MemoryMax 后再启动。
- `tool/linux_host_smoke.sh` 在 Linux 上覆盖 SIGINT 与 SIGTERM 两条优雅停机断言（退出码 0、端口释放、重启后 inode/wrapped_dek 不变）；本机 Windows 只能演练脚本控制流，真实信号路径以 CI `linux-host` 结果为准。
- 备份/恢复 CLI 的 `export --online`、`verify` 与 `drill --package --work-dir` 已在 `apps/host/tool/host_migrate.dart` 确认；如果未来 CLI 改名，必须同步 `tool/systemd/jingyu-host-backup.sh` 和 `tool/systemd/jingyu-host-drill.sh`。告警投递依赖目标机的 `curl` 配置或 `msmtp` 配置；未配置时只会记录 WARN，不会崩溃重启。
- 月度 drill 的目录使用 `/var/lib/jingyu-host-drill/<UTC>`（systemd `StateDirectory` 下），而不是需要写 `/var/lib` 根目录的平级目录；这是为了坚持 `User=jingyu` 最小权限。演练目录含恢复数据明文，验收后应人工删除。
- Windows 专属的停机恢复工具 `apps/host/tool/age_sqlite_recovery.dart` 仍只支持 Windows；Linux 请使用 `host_migrate.dart`。
- 语音厂商（火山豆包）、本机小模型、Flutter 客户端的行为仍以各自文档为准；Linux 宿主不播放音频。
- 数据目录必须放在本机磁盘（不要 NFS/网络盘）：SQLite 的 WAL 与文件锁在网络文件系统上不可靠。

## 13. 参考

- Dart SDK 安装：<https://dart.dev/get-dart>
- 阿里云 ECS/轻量防火墙命令：<https://www.alibabacloud.com/help/en/ecs/user-guide/enable-or-disable-the-system-firewall-in-a-linux-instance>
- Caddy 文档：<https://caddyserver.com/docs/>
- 仓库内相关文档：[host-setup.md](host-setup.md)（Windows 本机与 tailnet）、[docs/testing/host-migration-tool.md](testing/host-migration-tool.md)（迁移/备份工具）、[docs/phase-one/backup-restore.md](phase-one/backup-restore.md)（历史备份审计）
