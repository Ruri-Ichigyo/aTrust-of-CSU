#!/bin/bash
# atrust-relogin.sh — aTrust 掉线后自动重登
#
# 背景：aTrust 服务端的 30 分钟 noOperation 计时器挂在门户(browser)会话上，
# 到期会 allLoggedOut=true 把隧道一起踢掉。客户端本身不保存密码，所以掉线后
# 只能重新走一遍门户登录。本脚本复用门户登录页（#/login），用无头 Chrome 填表，
# 登录页自己把 sidTicket 交给本地 agent(/v1/service/start) 拉起隧道。
#
# 用法：
#   atrust-relogin.sh            状态检查，掉线则重登
#   atrust-relogin.sh --check    只检查：0=online，1=logout/未知，3=agent 不可达
#   atrust-relogin.sh --force    忽略失败退避，手动重试
#   atrust-relogin.sh --dry-run  只检查配置，不登录
#
# 环境变量：
#   ATRUST_RELOGIN_CONF           配置目录，默认 ${XDG_CONFIG_HOME:-$HOME/.config}/atrust-relogin
#   ATRUST_RELOGIN_USER           用户名；缺省读 $CONF/username
#   ATRUST_RELOGIN_PASS           密码文件，默认 $CONF/password（要求 600）
#   ATRUST_RELOGIN_PORT           本地 agent 端口，默认 54631
#   ATRUST_RELOGIN_URL            登录页，默认 https://vpn.csu.edu.cn/portal/#/login
#   ATRUST_RELOGIN_TIMEOUT        单次登录等待秒数，默认 90
#   ATRUST_RELOGIN_TT_FILE        打码服务凭据，默认 $CONF/ttshitu（第 1 行账号，第 2 行密码）
#   ATRUST_RELOGIN_CAPTCHA_TRIES  验证码最多尝试次数，默认 3
#   ATRUST_RELOGIN_COOLDOWN       失败后退避秒数，默认 1800
#   ATRUST_RELOGIN_MAX_FAILS      连续失败上限（达到后停手），默认 3
#   ATRUST_RELOGIN_BUN            bun 路径，默认 PATH 里的 bun，否则 ~/.bun/bin/bun
#   ATRUST_RELOGIN_CURL           curl 路径，默认 PATH 里的 curl
#
# 退出码：0 在线/重登成功/按退避跳过；1 重登失败；2 用法或配置错误；3 agent 不可达
# 登录脚本退出码映射：1=密码被拒（计入失败）；2=打码凭据/服务不可用（不计密码失败）；
# 3=验证码未解出（不计密码失败）；4=超时；5=页面结构变化
set -u

CONF="${ATRUST_RELOGIN_CONF:-${XDG_CONFIG_HOME:-$HOME/.config}/atrust-relogin}"
USER_NAME="${ATRUST_RELOGIN_USER:-$(cat "$CONF/username" 2>/dev/null)}"
PASS_FILE="${ATRUST_RELOGIN_PASS:-$CONF/password}"
PORT="${ATRUST_RELOGIN_PORT:-54631}"
URL="${ATRUST_RELOGIN_URL:-https://vpn.csu.edu.cn/portal/#/login}"
TIMEOUT="${ATRUST_RELOGIN_TIMEOUT:-90}"
TT_FILE="${ATRUST_RELOGIN_TT_FILE:-$CONF/ttshitu}"
CAPTCHA_TRIES="${ATRUST_RELOGIN_CAPTCHA_TRIES:-3}"
COOLDOWN="${ATRUST_RELOGIN_COOLDOWN:-1800}"
MAX_FAILS="${ATRUST_RELOGIN_MAX_FAILS:-3}"
CURL_CMD="${ATRUST_RELOGIN_CURL:-curl}"
BUN_CMD="${ATRUST_RELOGIN_BUN:-$(command -v bun || echo "$HOME/.bun/bin/bun")}"
DIR=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
STATE="$CONF/.state"

log() { echo "$(date '+%F %T') $*"; }

usage() {
  echo "usage: $0 [--check|--force|--dry-run]" >&2
  return 2
}

# 本地 agent 的在线状态：online / logout / 空（不可达）
agent_status() {
  local raw
  raw=$("$CURL_CMD" -sk --noproxy '*' --max-time 5 \
    "https://127.0.0.1:$PORT/v1/service/status" \
    -H 'Content-Type: application/json' \
    -d '{"type":"cs","lang":"zh-CN","guid":"","addr":"","token":"","sdpTraceId":"relogin","data":{}}' \
    2>/dev/null) || return 1
  printf '%s' "$raw" |
    python3 -c 'import sys,json;print(json.load(sys.stdin).get("data",{}).get("status",""))' \
      2>/dev/null
}

fail_state() { # 输出 "fails last"
  local n=0 t=0
  if [ -r "$STATE" ]; then
    n=$(sed -n 's/^fails=//p' "$STATE" 2>/dev/null)
    t=$(sed -n 's/^last=//p' "$STATE" 2>/dev/null)
  fi
  echo "${n:-0} ${t:-0}"
}

set_fail_state() { # $1=fails $2=last
  printf 'fails=%s\nlast=%s\n' "$1" "$2" >"$STATE"
}

clear_fail_state() { rm -f "$STATE"; }

main() {
  local force=0 dry=0
  case "${1:-}" in
    --check)
      local st
      st=$(agent_status) || { echo "agent unreachable"; return 3; }
      echo "${st:-unknown}"
      [ "$st" = online ] && return 0
      return 1
      ;;
    --force) force=1 ;;
    --dry-run) dry=1 ;;
    "") ;;
    *) usage; return 2 ;;
  esac

  local st
  if ! st=$(agent_status); then
    log "agent unreachable on 127.0.0.1:$PORT"
    return 3
  fi

  if [ "$st" = online ]; then
    log "online, nothing to do"
    clear_fail_state
    return 0
  fi

  log "status=${st:-unknown}; re-login as ${USER_NAME:-<unset>}"

  [ -n "$USER_NAME" ] || { log "missing username: $CONF/username"; return 2; }
  [ -r "$PASS_FILE" ] || { log "missing password file: $PASS_FILE"; return 2; }

  local mode
  mode=$(stat -c %a "$PASS_FILE" 2>/dev/null || echo '?')
  [ "$mode" = 600 ] || log "WARN: $PASS_FILE mode $mode (want 600)"

  if [ "$dry" = 1 ]; then
    [ -r "$TT_FILE" ] || log "WARN: no captcha-solver credentials ($TT_FILE); only works when the server does not ask for a captcha"
    log "dry-run: config ok (port=$PORT url=$URL)"
    return 0
  fi

  # 失败退避：避免拿错密码每分钟重试把账号打到锁定
  local fails last now
  read -r fails last < <(fail_state)
  now=$(date +%s)
  if [ "$force" = 0 ]; then
    if [ "$fails" -ge "$MAX_FAILS" ]; then
      log "locked after $fails failed attempts; fix credentials then run --force"
      return 0
    fi
    if [ "${last:-0}" -gt 0 ] && [ $((now - last)) -lt "$COOLDOWN" ]; then
      log "backoff: last attempt $((now - last))s ago (cooldown ${COOLDOWN}s)"
      return 0
    fi
  else
    clear_fail_state
    fails=0
  fi

  [ -x "$BUN_CMD" ] || { log "bun not found: $BUN_CMD"; return 2; }

  # 同一时间只允许一次登录
  mkdir -p "$CONF" && chmod 700 "$CONF"
  exec 9>"$CONF/.lock"
  flock -n 9 || { log "another re-login is running"; return 0; }

  local rc
  ATRUST_USER="$USER_NAME" \
  ATRUST_PASS_FILE="$PASS_FILE" \
  ATRUST_TT_FILE="$TT_FILE" \
  ATRUST_CAPTCHA_TRIES="$CAPTCHA_TRIES" \
  ATRUST_URL="$URL" \
  ATRUST_TIMEOUT="$TIMEOUT" \
    "$BUN_CMD" "$DIR/atrust-login.mjs"
  rc=$?

  if [ "$rc" -ne 0 ]; then
    if [ "$rc" -eq 1 ]; then
      fails=$((fails + 1))
      set_fail_state "$fails" "$now"
      log "login failed: password rejected (attempt $fails/$MAX_FAILS)"
    else
      set_fail_state "$fails" "$now"
      log "login failed rc=$rc (not counted as password failure); cooldown ${COOLDOWN}s"
    fi
    return 1
  fi

  # 登录页返回成功后，隧道可能还要几秒
  local st2
  for _ in {1..20}; do
    st2=$(agent_status) || st2=""
    if [ "$st2" = online ]; then
      clear_fail_state
      log "re-login ok, tunnel online"
      return 0
    fi
    sleep 1
  done

  set_fail_state "$fails" "$now"
  log "re-login finished but status=${st2:-unknown} (not counted as password failure)"
  return 1
}

if [[ "${BASH_SOURCE[0]}" == "$0" ]]; then
  main "$@"
fi
