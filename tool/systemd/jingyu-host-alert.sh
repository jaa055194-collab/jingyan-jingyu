#!/usr/bin/env bash
# 鲸言鲸语宿主巡检告警：由 jingyu-host-alert.service（health.service 的 OnFailure）
# 调用。告警接收端配置和凭据只从 root-only 文件读取，绝不出现在 argv、日志或 URL 中。
#
# /etc/jingyu/host-alert.env（0600，root-only）契约：
#   JINGYU_ALERT_METHOD=none|curl|msmtp      默认 none（只记录，不 crash-loop）
#   JINGYU_ALERT_COOLDOWN_SEC=3600           同一失败的最短提醒间隔
#   JINGYU_ALERT_CURL_CONFIG=/etc/jingyu/host-alert-curl.conf
#                                            curl --config 文件（0600）；URL、Authorization、
#                                            接收 token 只放这里，不放命令行
#   JINGYU_ALERT_MSMTP=/usr/bin/msmtp        msmtp 可执行文件
#   JINGYU_ALERT_MSMTP_CONFIG=/etc/msmtprc   msmtp 配置（0600 或 root-only；SMTP 凭据放这里）
#   JINGYU_ALERT_EMAIL=ops@example.invalid    邮件收件人（不是密钥）
#
# 未配置接收端时只记录一条告警并退出 0，避免 timer 每次失败都让 unit 进入失败状态；
# 配置了接收端但投递失败时退出 1，便于 journal/systemd 发现。
set -uo pipefail

HEALTH_CMD="${JINGYU_ALERT_HEALTH_CMD:-/opt/jingyu-host/bin/jingyu-host-health}"
STATE_DIR="${JINGYU_ALERT_STATE_DIR:-/var/lib/jingyu-host-alert-state}"
COOLDOWN_SEC="${JINGYU_ALERT_COOLDOWN_SEC:-3600}"
METHOD="${JINGYU_ALERT_METHOD:-none}"
HOST_NAME="$(hostname -f 2>/dev/null || hostname 2>/dev/null || printf 'unknown')"
NOW_EPOCH="$(date +%s)"
NOW_UTC="$(date -u +%Y-%m-%dT%H:%M:%SZ)"

log() { printf '[jingyu-alert] %s\n' "$*"; }
warn() { printf '[jingyu-alert][WARN] %s\n' "$*" >&2; }

case "$COOLDOWN_SEC" in
'' | *[!0-9]*) COOLDOWN_SEC=3600 ;;
esac

STATE_FILE=""
if install -d -m 0700 "$STATE_DIR" 2>/dev/null; then
  STATE_FILE="$STATE_DIR/last-attempt"
fi
last_attempt=0
if [ -n "$STATE_FILE" ] && [ -r "$STATE_FILE" ]; then
  last_attempt="$(cat "$STATE_FILE" 2>/dev/null || printf '0')"
  case "$last_attempt" in
  '' | *[!0-9]*) last_attempt=0 ;;
  esac
fi
if [ "$last_attempt" -gt 0 ] &&
  [ $((NOW_EPOCH - last_attempt)) -lt "$COOLDOWN_SEC" ]; then
  log "cooldown active (${COOLDOWN_SEC}s); suppressing duplicate alert"
  exit 0
fi

health_output="$("$HEALTH_CMD" 2>&1)"
health_rc=$?
if [ "$health_rc" -eq 0 ]; then
  log "health check now passes; no alert sent"
  exit 0
fi

reason="$(printf '%s\n' "$health_output" |
  sed -n 's/.*"reasons":"\([^"]*\)".*/\1/p' | head -1)"
if [ -z "$reason" ]; then
  reason="health_check_failed_exit_${health_rc}"
fi

# 记录本次尝试（即使接收端未配置也记录），以固定窗口抑制告警风暴。
if [ -n "$STATE_FILE" ]; then
  if ! printf '%s\n' "$NOW_EPOCH" > "$STATE_FILE.tmp" 2>/dev/null ||
    ! mv -f "$STATE_FILE.tmp" "$STATE_FILE" 2>/dev/null; then
    warn "cannot persist alert cooldown state under $STATE_DIR"
    rm -f "$STATE_FILE.tmp" 2>/dev/null || true
  fi
else
  warn "cannot create alert state directory $STATE_DIR; cooldown disabled"
fi

json_escape() {
  printf '%s' "$1" | sed 's/\\/\\\\/g; s/"/\\"/g'
}
body="$(printf '{"service":"jingyu-host","host":"%s","time":"%s","reason":"%s"}\n' \
  "$(json_escape "$HOST_NAME")" "$NOW_UTC" "$(json_escape "$reason")")"

case "$METHOD" in
none | '')
  warn "alert endpoint not configured (JINGYU_ALERT_METHOD=none); host=$HOST_NAME reason=$reason"
  exit 0
  ;;
curl)
  CURL_CONFIG="${JINGYU_ALERT_CURL_CONFIG:-/etc/jingyu/host-alert-curl.conf}"
  if ! command -v curl >/dev/null 2>&1 || [ ! -r "$CURL_CONFIG" ]; then
    warn "curl alert endpoint not configured (need curl and readable $CURL_CONFIG); host=$HOST_NAME reason=$reason"
    exit 0
  fi
  # URL 和认证 header 在 root-only --config 中；stdin 只传不含凭据的 JSON 告警体。
  if ! printf '%s' "$body" | curl --silent --show-error --fail --max-time 10 \
    --config "$CURL_CONFIG" \
    --header 'Content-Type: application/json' \
    --data-binary @- >/dev/null 2>&1; then
    warn "alert delivery via curl failed (receiver details suppressed); host=$HOST_NAME reason=$reason"
    exit 1
  fi
  log "alert sent via curl; host=$HOST_NAME reason=$reason"
  ;;
msmtp)
  MSMTP="${JINGYU_ALERT_MSMTP:-/usr/bin/msmtp}"
  MSMTP_CONFIG="${JINGYU_ALERT_MSMTP_CONFIG:-/etc/msmtprc}"
  EMAIL="${JINGYU_ALERT_EMAIL:-}"
  if [ -z "$EMAIL" ] || ! command -v "$MSMTP" >/dev/null 2>&1 ||
    [ ! -r "$MSMTP_CONFIG" ]; then
    warn "msmtp alert endpoint not configured (need JINGYU_ALERT_EMAIL, $MSMTP and readable $MSMTP_CONFIG); host=$HOST_NAME reason=$reason"
    exit 0
  fi
  text="Subject: [jingyu-host] health alert
Host: $HOST_NAME
Time: $NOW_UTC
Reason: $reason
Action: journalctl -u jingyu-host-health -u jingyu-host -n 100 --no-pager"
  if ! printf '%s\n' "$text" |
    "$MSMTP" --file "$MSMTP_CONFIG" "$EMAIL" >/dev/null 2>&1; then
    warn "alert delivery via msmtp failed; host=$HOST_NAME reason=$reason"
    exit 1
  fi
  log "alert sent via msmtp; host=$HOST_NAME reason=$reason"
  ;;
*)
  warn "unknown JINGYU_ALERT_METHOD=$METHOD; alert not sent; host=$HOST_NAME reason=$reason"
  exit 0
  ;;
esac
