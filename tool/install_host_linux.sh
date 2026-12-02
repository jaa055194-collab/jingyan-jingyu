#!/usr/bin/env bash
# 鲸言鲸语宿主 Linux 安装脚本（幂等）。
#
# 适用于带 systemd 的发行版：Alibaba Cloud Linux 3（dnf）、Ubuntu 22.04/24.04（apt）等。
# 只做宿主端部署：程序目录、系统用户、数据目录、环境文件、systemd 服务与可选备份 timer。
# 不修改防火墙/安全组，不覆盖已有数据目录内容，不把密钥写进仓库或命令行。
#
# 用法（root）：
#   sudo bash tool/install_host_linux.sh [选项]
#
# 常用选项：
#   --prefix <dir>        程序目录，默认 /opt/jingyu-host
#   --data-dir <dir>      数据目录（0700），默认 /var/lib/jingyu-host
#   --cache-dir <dir>     运行时缓存/HOME（pub cache、.dart_tool），默认 /var/cache/jingyu-host
#   --backup-dir <dir>    备份输出目录（0700），默认 /var/backups/jingyu
#   --user <name>         运行用户，默认 jingyu
#   --group <name>        运行组，默认与 --user 相同
#   --bind <addr>         监听地址，默认 127.0.0.1（不要直接绑公网，见 docs/linux-deployment.md）
#   --port <port>         监听端口，默认 8787
#   --dart <path>         dart 可执行文件，默认取 PATH 中的 dart
#   --source <dir>        从哪个仓库目录安装，默认本脚本所在仓库根目录
#   --skip-service        只安装文件与配置，不 enable/start systemd 服务
#   --skip-pub-get        跳过 dart pub get（例如已离线准备好 .dart_tool）
#   --with-backup-timer   安装并启用 jingyu-host-backup.timer（需先配置 root-only 口令）
#   -h, --help            显示帮助
#
# 首次部署建议：先用 --skip-service 安装，按 docs/linux-deployment.md「首次初始化」
# 创建管理员后再 systemctl enable --now jingyu-host；迁移旧数据也用同样顺序。
#
# 退出码：0 成功；1 失败（脚本会打印诊断与回滚提示）；2 参数错误。
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
SOURCE_DIR="$(cd "$SCRIPT_DIR/.." && pwd)"

PREFIX=/opt/jingyu-host
DATA_DIR=/var/lib/jingyu-host
CACHE_DIR=/var/cache/jingyu-host
BACKUP_DIR=/var/backups/jingyu
SERVICE_USER=jingyu
SERVICE_GROUP=jingyu
BIND_ADDRESS=127.0.0.1
HOST_PORT=8787
DART_BIN=""
SKIP_SERVICE=0
SKIP_PUB_GET=0
WITH_BACKUP_TIMER=0
ENV_DIR=/etc/jingyu
ENV_FILE="$ENV_DIR/host.env"
BACKUP_ENV_FILE="$ENV_DIR/host-backup.env"
SYSTEMD_DIR=/etc/systemd/system
STEP="初始化"

log() { printf '[install] %s\n' "$*"; }
fail() {
  printf '[install][FAIL] %s\n' "$*" >&2
  exit 1
}

usage() {
  cat <<'USAGE'
鲸言鲸语宿主 Linux 安装脚本（需要 root + systemd）

用法：sudo bash tool/install_host_linux.sh [选项]

  --prefix <dir>        程序目录，默认 /opt/jingyu-host
  --data-dir <dir>      数据目录（0700），默认 /var/lib/jingyu-host
  --cache-dir <dir>     运行时缓存/HOME，默认 /var/cache/jingyu-host
  --backup-dir <dir>    备份输出目录（0700），默认 /var/backups/jingyu
  --user <name>         运行用户，默认 jingyu
  --group <name>        运行组，默认与 --user 相同
  --bind <addr>         监听地址，默认 127.0.0.1
  --port <port>         监听端口，默认 8787
  --dart <path>         dart 可执行文件，默认取 PATH 中的 dart
  --source <dir>        仓库目录，默认本脚本所在仓库根目录
  --skip-service        只安装文件与配置，不 enable/start 服务
  --skip-pub-get        跳过 dart pub get
  --with-backup-timer   启用 jingyu-host-backup.timer（需先配置 root-only 口令）
  -h, --help            显示本帮助

首次部署与数据迁移请同时阅读 docs/linux-deployment.md。
USAGE
}

on_error() {
  local line="$1"
  printf '\n[install][FAIL] 安装失败（第 %s 行，最近步骤：%s）\n' "$line" "$STEP" >&2
  cat >&2 <<EOF
诊断：
  systemctl status jingyu-host --no-pager -l
  journalctl -u jingyu-host -n 100 --no-pager
  ${DART_BIN:-dart} --version
  ls -ld "$PREFIX" "$DATA_DIR" "$CACHE_DIR" "$ENV_DIR" 2>/dev/null

回滚（按需执行，不要误删真实数据）：
  systemctl disable --now jingyu-host.service 2>/dev/null || true
  systemctl disable --now jingyu-host-backup.timer 2>/dev/null || true
  rm -f "$SYSTEMD_DIR/jingyu-host.service" "$SYSTEMD_DIR/jingyu-host-backup.service" "$SYSTEMD_DIR/jingyu-host-backup.timer"
  systemctl daemon-reload
  # 程序目录 $PREFIX、缓存目录 $CACHE_DIR、数据目录 $DATA_DIR、用户 $SERVICE_USER 按需保留或删除。
  # 数据目录可能已有真实数据，删除前必须先备份（见 docs/linux-deployment.md）。
EOF
}
trap 'on_error "$LINENO"' ERR

while [ "$#" -gt 0 ]; do
  case "$1" in
  --prefix)
    [ "$#" -ge 2 ] || fail "--prefix 需要一个目录参数"
    PREFIX="$2"
    shift 2
    ;;
  --data-dir)
    [ "$#" -ge 2 ] || fail "--data-dir 需要一个目录参数"
    DATA_DIR="$2"
    shift 2
    ;;
  --cache-dir)
    [ "$#" -ge 2 ] || fail "--cache-dir 需要一个目录参数"
    CACHE_DIR="$2"
    shift 2
    ;;
  --backup-dir)
    [ "$#" -ge 2 ] || fail "--backup-dir 需要一个目录参数"
    BACKUP_DIR="$2"
    shift 2
    ;;
  --user)
    [ "$#" -ge 2 ] || fail "--user 需要一个用户名"
    SERVICE_USER="$2"
    SERVICE_GROUP="$2"
    shift 2
    ;;
  --group)
    [ "$#" -ge 2 ] || fail "--group 需要一个组名"
    SERVICE_GROUP="$2"
    shift 2
    ;;
  --bind)
    [ "$#" -ge 2 ] || fail "--bind 需要一个地址"
    BIND_ADDRESS="$2"
    shift 2
    ;;
  --port)
    [ "$#" -ge 2 ] || fail "--port 需要一个端口号"
    HOST_PORT="$2"
    shift 2
    ;;
  --dart)
    [ "$#" -ge 2 ] || fail "--dart 需要一个可执行文件路径"
    DART_BIN="$2"
    shift 2
    ;;
  --source)
    [ "$#" -ge 2 ] || fail "--source 需要一个仓库目录"
    SOURCE_DIR="$2"
    shift 2
    ;;
  --skip-service)
    SKIP_SERVICE=1
    shift
    ;;
  --skip-pub-get)
    SKIP_PUB_GET=1
    shift
    ;;
  --with-backup-timer)
    WITH_BACKUP_TIMER=1
    shift
    ;;
  -h | --help)
    usage
    exit 0
    ;;
  *)
    fail "未知参数：$1（--help 查看用法）"
    ;;
  esac
done

# ---- 参数校验 ----
[ "$(id -u)" -eq 0 ] || fail "请用 root 运行：sudo bash tool/install_host_linux.sh ..."
command -v systemctl >/dev/null 2>&1 ||
  fail "需要 systemd（找不到 systemctl）；本脚本不支持非 systemd 发行版"

require_absolute() {
  local name="$1" value="$2"
  case "$value" in
  /*) ;;
  *) fail "$name 必须是绝对路径：$value" ;;
  esac
}
validate_target_dir() {
  local name="$1" value="$2"
  require_absolute "$name" "$value"
  [ "$value" != "/" ] || fail "$name 不能是根目录 /"
  case "$value/" in
  /home/* | /root/* | /tmp/* | /var/tmp/*)
    fail "$name 不能位于 /home、/root 或临时目录（systemd ProtectHome=yes 会隐藏这些路径）：$value"
    ;;
  esac
  case "$value" in
  *'#'* | *'&'* | *'\'*)
    fail "$name 不能包含 #、& 或反斜杠（systemd 模板替换需要）：$value"
    ;;
  esac
}
validate_target_dir "--prefix" "$PREFIX"
validate_target_dir "--data-dir" "$DATA_DIR"
validate_target_dir "--cache-dir" "$CACHE_DIR"
validate_target_dir "--backup-dir" "$BACKUP_DIR"
require_absolute "--source" "$SOURCE_DIR"

[[ "$SERVICE_USER" =~ ^[a-z_][a-z0-9_-]{0,31}$ ]] ||
  fail "--user 不是合法用户名：$SERVICE_USER"
[[ "$SERVICE_GROUP" =~ ^[a-z_][a-z0-9_-]{0,31}$ ]] ||
  fail "--group 不是合法组名：$SERVICE_GROUP"
case "$HOST_PORT" in
'' | *[!0-9]*) fail "--port 必须是整数：$HOST_PORT" ;;
esac
if [ "$HOST_PORT" -lt 1 ] || [ "$HOST_PORT" -gt 65535 ]; then
  fail "--port 必须在 1-65535：$HOST_PORT"
fi
[ -f "$SOURCE_DIR/apps/host/bin/server.dart" ] ||
  fail "未找到宿主源码：$SOURCE_DIR/apps/host/bin/server.dart（用 --source 指定仓库目录）"
[ -f "$SOURCE_DIR/tool/systemd/jingyu-host.service" ] ||
  fail "未找到 systemd 模板：$SOURCE_DIR/tool/systemd/"

# ---- dart ----
STEP="检查 dart"
resolve_dart() {
  local candidate
  if [ -n "$DART_BIN" ]; then
    [ -x "$DART_BIN" ] || fail "--dart 不可执行：$DART_BIN"
    candidate="$DART_BIN"
  else
    candidate="$(command -v dart || true)"
    [ -n "$candidate" ] ||
      fail "未找到 dart：请先按 docs/linux-deployment.md 安装 Dart SDK，或用 --dart 指定绝对路径"
  fi
  if command -v readlink >/dev/null 2>&1; then
    candidate="$(readlink -f "$candidate")"
  fi
  case "$candidate" in
  /*) ;;
  *) candidate="$(cd "$(dirname "$candidate")" && pwd)/$(basename "$candidate")" ;;
  esac
  printf '%s' "$candidate"
}
DART_BIN="$(resolve_dart)"
DART_VERSION="$("$DART_BIN" --version 2>&1 || true)"
log "dart: $DART_BIN（$DART_VERSION）"
DART_MAJOR_MINOR="$(printf '%s' "$DART_VERSION" |
  sed -n 's/.*version: \([0-9][0-9]*\)\.\([0-9][0-9]*\).*/\1 \2/p')"
[ -n "$DART_MAJOR_MINOR" ] || fail "无法解析 dart 版本：$DART_VERSION"
DART_MAJOR="${DART_MAJOR_MINOR%% *}"
DART_MINOR="${DART_MAJOR_MINOR##* }"
if [ "$DART_MAJOR" -lt 3 ] ||
  { [ "$DART_MAJOR" -eq 3 ] && [ "$DART_MINOR" -lt 9 ]; }; then
  fail "Dart SDK 需要 >= 3.9（pubspec 约束 ^3.9.0），当前：$DART_VERSION"
fi

STEP="检查 libsqlite3"
check_sqlite_runtime() {
  if command -v ldconfig >/dev/null 2>&1; then
    if ldconfig -p 2>/dev/null | grep -q 'libsqlite3\.so'; then
      return 0
    fi
  fi
  local candidate
  for candidate in \
    /usr/lib64/libsqlite3.so.0 \
    /usr/lib/x86_64-linux-gnu/libsqlite3.so.0 \
    /usr/lib/libsqlite3.so.0; do
    [ -e "$candidate" ] && return 0
  done
  fail "缺少 libsqlite3（宿主通过 sqlite3 Dart 包加载系统库）。
  Alibaba Cloud Linux 3: sudo dnf install -y sqlite-libs
  Ubuntu/Debian:        sudo apt-get install -y libsqlite3-0"
}
check_sqlite_runtime

# ---- 用户与组 ----
group_exists() {
  if command -v getent >/dev/null 2>&1; then
    getent group "$SERVICE_GROUP" >/dev/null 2>&1
  else
    awk -F: -v g="$SERVICE_GROUP" '$1 == g { found = 1 } END { exit !found }' /etc/group
  fi
}
user_exists() {
  if command -v getent >/dev/null 2>&1; then
    getent passwd "$SERVICE_USER" >/dev/null 2>&1
  else
    awk -F: -v u="$SERVICE_USER" '$1 == u { found = 1 } END { exit !found }' /etc/passwd
  fi
}
run_as_user() {
  if command -v runuser >/dev/null 2>&1; then
    runuser -u "$SERVICE_USER" -- "$@"
  elif command -v sudo >/dev/null 2>&1; then
    sudo -u "$SERVICE_USER" -- "$@"
  else
    su -s /bin/sh "$SERVICE_USER" -c "$(printf '%q ' "$@")"
  fi
}

STEP="创建系统用户/组"
if group_exists; then
  log "用户组已存在：$SERVICE_GROUP"
else
  groupadd --system "$SERVICE_GROUP" || fail "创建用户组失败：$SERVICE_GROUP"
  log "已创建用户组：$SERVICE_GROUP"
fi
if user_exists; then
  log "系统用户已存在：$SERVICE_USER"
else
  useradd --system --gid "$SERVICE_GROUP" --home-dir "$DATA_DIR" \
    --no-create-home --shell /usr/sbin/nologin "$SERVICE_USER" ||
    fail "创建系统用户失败：$SERVICE_USER"
  log "已创建系统用户：$SERVICE_USER"
fi

# ---- 目录 ----
STEP="创建目录"
install -d -m 0755 -o root -g root "$PREFIX"
install -d -m 0755 -o root -g root "$PREFIX/bin"
install -d -m 0700 -o "$SERVICE_USER" -g "$SERVICE_GROUP" "$DATA_DIR"
install -d -m 0755 -o "$SERVICE_USER" -g "$SERVICE_GROUP" "$CACHE_DIR"
install -d -m 0755 -o "$SERVICE_USER" -g "$SERVICE_GROUP" "$CACHE_DIR/pub"
install -d -m 0700 -o "$SERVICE_USER" -g "$SERVICE_GROUP" "$BACKUP_DIR"
install -d -m 0750 -o root -g root "$ENV_DIR"

STEP="校验运行用户可执行 dart"
if ! run_as_user env HOME="$CACHE_DIR" "$DART_BIN" --version >/dev/null 2>&1; then
  fail "运行用户 $SERVICE_USER 无法执行 $DART_BIN。
  请把 Dart SDK 安装到系统路径（如 /usr/lib/dart-sdk，755）或用 --dart 指定该用户可执行的绝对路径。"
fi
log "运行用户可执行 dart：$DART_BIN"

# ---- 复制程序 ----
STEP="复制宿主程序"
copy_tree() {
  local src="$1" dst="$2"
  install -d -m 0755 "$dst"
  if command -v rsync >/dev/null 2>&1; then
    rsync -a --delete \
      --exclude '.dart_tool/' --exclude 'build/' --exclude 'test/' \
      "$src/" "$dst/"
  else
    rm -rf "$dst"
    install -d -m 0755 "$dst"
    cp -a "$src/." "$dst/"
    rm -rf "$dst/.dart_tool" "$dst/build" "$dst/test"
  fi
}

# 从 apps/host 开始，递归收集 pubspec.yaml 里的 path 依赖（本仓库都位于 packages/）。
collect_copy_dirs() {
  local queue=("apps/host") dir dep
  local -A seen=()
  while [ "${#queue[@]}" -gt 0 ]; do
    dir="${queue[0]}"
    queue=("${queue[@]:1}")
    [ -n "${seen[$dir]:-}" ] && continue
    seen[$dir]=1
    printf '%s\n' "$dir"
    while IFS= read -r dep; do
      [ -n "$dep" ] || continue
      queue+=("packages/$dep")
    done < <(awk '/path:[[:space:]]*\.\./ { print $2 }' \
      "$SOURCE_DIR/$dir/pubspec.yaml" 2>/dev/null | sed 's#.*/##' | sort -u)
  done
}

mapfile -t COPY_DIRS < <(collect_copy_dirs)
for rel in "${COPY_DIRS[@]}"; do
  case "$rel" in
  apps/host | packages/*) ;;
  *) fail "无法识别的路径依赖：$rel（只支持 apps/host 与 packages/*）" ;;
  esac
  log "复制 $rel"
  copy_tree "$SOURCE_DIR/$rel" "$PREFIX/$rel"
done
chmod -R go-w "$PREFIX"
chmod -R a+rX "$PREFIX"
install -m 0755 -o root -g root "$SOURCE_DIR/tool/systemd/jingyu-host-backup.sh" \
  "$PREFIX/bin/jingyu-host-backup"

# ---- dart pub get ----
# pub get 以 root 执行：apps/host 程序目录 root 所有（运行用户不应改写自己的代码），
# 但 pub 缓存放在运行用户可读的 $CACHE_DIR/pub，package_config.json 指向的路径运行时可读。
install -d -m 0755 -o root -g root "$PREFIX/apps/host/.dart_tool"
if [ "$SKIP_PUB_GET" -eq 1 ]; then
  log "跳过 dart pub get（--skip-pub-get）"
else
  STEP="dart pub get"
  log "解析依赖（PUB_CACHE=$CACHE_DIR/pub）"
  (
    cd "$PREFIX/apps/host"
    # 以 root 执行：程序目录 root 所有；HOME 用 root 家目录，避免把 Dart 遥测配置写进运行用户缓存。
    HOME=/root PUB_CACHE="$CACHE_DIR/pub" "$DART_BIN" pub get
  ) || fail "dart pub get 失败（检查网络/pub.dev 访问，或先 --skip-pub-get 后手动执行）"
  chown -R "$SERVICE_USER:$SERVICE_GROUP" "$PREFIX/apps/host/.dart_tool"
  chmod -R u+rwX "$PREFIX/apps/host/.dart_tool"
  if [ -f "$PREFIX/apps/host/pubspec.lock" ]; then
    chmod 0644 "$PREFIX/apps/host/pubspec.lock"
  fi
  # 关闭运行用户的 Dart 遥测（写入其 HOME=$CACHE_DIR），避免服务在只读系统路径下尝试写配置。
  if run_as_user env HOME="$CACHE_DIR" "$DART_BIN" --disable-analytics \
    >/dev/null 2>&1; then
    log "已为运行用户关闭 Dart 遥测（$CACHE_DIR）"
  else
    log "警告：dart --disable-analytics 失败（不影响宿主运行）"
  fi
fi

# ---- 环境文件 ----
STEP="写入环境文件"
if [ -f "$ENV_FILE" ]; then
  log "保留已有 $ENV_FILE（如需改绑定地址/端口请编辑后重启服务）"
else
  (
    umask 077
    cat >"$ENV_FILE" <<EOF
# 由 tool/install_host_linux.sh 生成。systemd 通过 EnvironmentFile 读取；
# 宿主进程只读环境变量，不会自动加载本文件。
JINGYU_DATA_DIR=$DATA_DIR
JINGYU_BIND=$BIND_ADDRESS
JINGYU_PORT=$HOST_PORT
EOF
  )
  chown root:root "$ENV_FILE"
  chmod 0600 "$ENV_FILE"
  log "已写入 $ENV_FILE（0600）"
fi
if [ ! -f "$BACKUP_ENV_FILE" ]; then
  log "备份口令文件尚不存在：$BACKUP_ENV_FILE（启用备份 timer 前必须创建，见 docs/linux-deployment.md）"
fi

# ---- systemd 单元 ----
STEP="安装 systemd 单元"
render_unit() {
  local src="$1" dst="$2" tmp
  [ -f "$src" ] || fail "缺少 systemd 模板：$src"
  tmp="$(mktemp "${TMPDIR:-/tmp}/jingyu-unit.XXXXXX")"
  sed \
    -e "s#@USER@#$SERVICE_USER#g" \
    -e "s#@GROUP@#$SERVICE_GROUP#g" \
    -e "s#@PREFIX@#$PREFIX#g" \
    -e "s#@DATA_DIR@#$DATA_DIR#g" \
    -e "s#@CACHE_DIR@#$CACHE_DIR#g" \
    -e "s#@BACKUP_DIR@#$BACKUP_DIR#g" \
    -e "s#@DART@#$DART_BIN#g" \
    -e "s#@ENV_FILE@#$ENV_FILE#g" \
    -e "s#@BACKUP_ENV_FILE@#$BACKUP_ENV_FILE#g" \
    "$src" >"$tmp"
  if grep -q '@[A-Z_][A-Z_]*@' "$tmp"; then
    rm -f "$tmp"
    fail "systemd 单元仍有未替换的占位符：$src"
  fi
  install -m 0644 -o root -g root "$tmp" "$dst"
  rm -f "$tmp"
  log "已安装 $dst"
}

render_unit "$SOURCE_DIR/tool/systemd/jingyu-host.service" \
  "$SYSTEMD_DIR/jingyu-host.service"
render_unit "$SOURCE_DIR/tool/systemd/jingyu-host-backup.service" \
  "$SYSTEMD_DIR/jingyu-host-backup.service"
render_unit "$SOURCE_DIR/tool/systemd/jingyu-host-backup.timer" \
  "$SYSTEMD_DIR/jingyu-host-backup.timer"
systemctl daemon-reload || fail "systemctl daemon-reload 失败"

if [ "$SKIP_SERVICE" -eq 1 ]; then
  log "已跳过服务启用（--skip-service）"
  cat <<EOF

下一步（首次初始化或迁移旧数据前，请保持服务未启动）：
  1) 初始化管理员（全新数据目录；口令不要留在 shell 历史，交互式读取）：
       read -rsp '管理员口令（至少 12 位）: ' ADMIN_PASSWORD; echo
       sudo -u $SERVICE_USER env HOME=$CACHE_DIR JINGYU_DATA_DIR=$DATA_DIR \\
         JINGYU_ADMIN_NAME='Root' JINGYU_ADMIN_PASSWORD="\$ADMIN_PASSWORD" \\
         $DART_BIN run $PREFIX/apps/host/bin/init_accounts.dart
       unset ADMIN_PASSWORD
  2) 迁移旧数据：见 docs/linux-deployment.md「从 Windows 迁移」。
  3) 启动并设为开机自启：sudo systemctl enable --now jingyu-host.service
  4) 健康检查：curl -fsS http://127.0.0.1:$HOST_PORT/api/v1/health
EOF
  exit 0
fi

if [ ! -f "$DATA_DIR/host.sqlite" ]; then
  log "警告：$DATA_DIR 还没有 host.sqlite（全新数据目录）。
  服务会先启动但还没有管理员账号；请按 docs/linux-deployment.md「首次初始化」执行
  （需先 stop 服务），或用 --skip-service 重新安装后先初始化再启动。"
fi

STEP="启用并启动 jingyu-host.service"
log "启用并启动 jingyu-host.service"
if ! systemctl enable --now jingyu-host.service; then
  systemctl status jingyu-host.service --no-pager -l || true
  journalctl -u jingyu-host.service -n 50 --no-pager || true
  fail "启用/启动 jingyu-host.service 失败"
fi
sleep 1
if ! systemctl is-active --quiet jingyu-host.service; then
  systemctl status jingyu-host.service --no-pager -l || true
  journalctl -u jingyu-host.service -n 50 --no-pager || true
  fail "jingyu-host.service 未处于 active 状态"
fi
log "jingyu-host.service 已启动"

STEP="健康检查"
if command -v curl >/dev/null 2>&1; then
  HEALTH_HOST=127.0.0.1
  case "$BIND_ADDRESS" in
  0.0.0.0 | :: | '[::]') HEALTH_HOST=127.0.0.1 ;;
  *) HEALTH_HOST="$BIND_ADDRESS" ;;
  esac
  log "等待健康检查：http://$HEALTH_HOST:$HOST_PORT/api/v1/health"
  HEALTH_OK=0
  deadline=$(($(date +%s) + 60))
  while [ "$(date +%s)" -lt "$deadline" ]; do
    if curl -fsS --max-time 2 \
      "http://$HEALTH_HOST:$HOST_PORT/api/v1/health" 2>/dev/null |
      grep -Eq '"status"[[:space:]]*:[[:space:]]*"ok"'; then
      HEALTH_OK=1
      break
    fi
    sleep 1
  done
  if [ "$HEALTH_OK" -ne 1 ]; then
    systemctl status jingyu-host.service --no-pager -l || true
    journalctl -u jingyu-host.service -n 100 --no-pager || true
    fail "宿主 60s 内未通过健康检查（检查端口/绑定地址、journalctl 日志与 Linux 兼容性）"
  fi
  log "健康检查通过"
else
  log "警告：未安装 curl，跳过健康检查；可手动访问 http://127.0.0.1:$HOST_PORT/api/v1/health"
fi

STEP="可选备份 timer"
if [ "$WITH_BACKUP_TIMER" -eq 1 ]; then
  if [ -f "$BACKUP_ENV_FILE" ] &&
    grep -Eq '^(JINGYU_MIGRATION_PASSPHRASE|JINGYU_BACKUP_PASSPHRASE_FILE)=' "$BACKUP_ENV_FILE"; then
    systemctl enable --now jingyu-host-backup.timer || fail "启用备份 timer 失败"
    log "已启用 jingyu-host-backup.timer（每天 03:30，默认保留 14 天）"
  else
    log "跳过备份 timer：$BACKUP_ENV_FILE 不存在或未配置口令。
  配置后执行：sudo systemctl enable --now jingyu-host-backup.timer"
  fi
fi

# ---- 汇总 ----
cat <<EOF

[install] 安装完成
  程序目录     : $PREFIX
  数据目录     : $DATA_DIR（0700，$SERVICE_USER）
  缓存目录     : $CACHE_DIR
  环境文件     : $ENV_FILE（0600，JINGYU_DATA_DIR/JINGYU_BIND/JINGYU_PORT）
  备份目录     : $BACKUP_DIR（0700，默认不启用 timer）
  systemd 单元 : $SYSTEMD_DIR/jingyu-host.service
  运行用户     : $SERVICE_USER

常用命令：
  systemctl status jingyu-host --no-pager
  journalctl -u jingyu-host -f
  curl -fsS http://127.0.0.1:$HOST_PORT/api/v1/health
  sudo systemctl restart jingyu-host

防火墙/安全组不会自动修改：只放行 SSH；宿主应保持 127.0.0.1，并经由同机受信 HTTPS 反代
（Caddy）或 tailnet 暴露。默认数据目录为空时还没有管理员账号，首次初始化见
docs/linux-deployment.md「首次初始化」。真实上线前请完成该文档的验收清单。
EOF