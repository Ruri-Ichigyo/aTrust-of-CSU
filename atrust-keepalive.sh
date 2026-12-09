#!/bin/bash
# atrust-keepalive.sh — 每 10 分钟刷新一次 aTrust 门户会话
#
# 服务端 30 分钟 noOperation 计时器挂在门户(browser)会话上，到期 allLoggedOut
# 会连隧道一起踢。这里用持久化 Chrome profile 定期打开门户页，给会话续期；
# 掉线本身交给 atrust-relogin.sh，本脚本只处理在线时的续期。
#
# 用法：
#   atrust-keepalive.sh           在线则刷新一次
#
# 环境变量沿用 atrust-relogin.sh：
#   ATRUST_RELOGIN_CONF / ATRUST_RELOGIN_USER / ATRUST_RELOGIN_PASS /
#   ATRUST_RELOGIN_TT_FILE / ATRUST_RELOGIN_BUN
#
# 退出码：0 刷新完成/跳过；2 配置错误；4 超时；其它同 atrust-login.mjs
set -u

CONF="${ATRUST_RELOGIN_CONF:-${XDG_CONFIG_HOME:-$HOME/.config}/atrust-relogin}"
DIR=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
BUN_CMD="${ATRUST_RELOGIN_BUN:-$(command -v bun || echo "$HOME/.bun/bin/bun")}"

log() { echo "$(date '+%F %T') $*"; }

# 掉线时不在这里重登，避免和定时重登抢同一个账号
st=$("$DIR/atrust-relogin.sh" --check 2>/dev/null) || true
if [ "$st" != online ]; then
  log "agent ${st:-unknown}, skip keepalive"
  exit 0
fi

USER_NAME="${ATRUST_RELOGIN_USER:-$(cat "$CONF/username" 2>/dev/null)}"
PASS_FILE="${ATRUST_RELOGIN_PASS:-$CONF/password}"
TT_FILE="${ATRUST_RELOGIN_TT_FILE:-$CONF/ttshitu}"

[ -n "$USER_NAME" ] || { log "missing username: $CONF/username"; exit 2; }
[ -r "$PASS_FILE" ] || { log "missing password file: $PASS_FILE"; exit 2; }
[ -x "$BUN_CMD" ] || { log "bun not found: $BUN_CMD"; exit 2; }

mkdir -p "$CONF" && chmod 700 "$CONF"
exec 9>"$CONF/.lock"
flock -n 9 || { log "another aTrust task is running"; exit 0; }

ATRUST_USER="$USER_NAME" \
ATRUST_PASS_FILE="$PASS_FILE" \
ATRUST_TT_FILE="$TT_FILE" \
ATRUST_KEEPALIVE=1 \
  "$BUN_CMD" "$DIR/atrust-login.mjs"
