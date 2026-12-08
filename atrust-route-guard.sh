#!/bin/bash
# atrust-route-guard.sh — 让主机路由持续指向 aTrust 隧道设备
#
# 为什么不是开机一次性 `ip route add`：utun 设备只在 aTrust 持有会话时存在，
# 登出/重连会销毁，重启后名字不固定，隧道地址每次会话也不一样。所以设备名
# 和源地址必须每轮重新发现。
#
# 用法：
#   atrust-route-guard.sh           常驻，每 INTERVAL 秒同步一次
#   atrust-route-guard.sh --once    只跑一轮（调试/oneshot 单元）
#
# 环境变量：
#   ATRUST_ROUTE_GUARD_DEVS     设备前缀，默认 utun*（取其 `*` 前部分做匹配）
#   ATRUST_ROUTE_GUARD_DESTS    目标清单，默认 /etc/atrust-vpn/tunnel-routes.conf
#   ATRUST_ROUTE_GUARD_INTERVAL 轮询秒数，默认 5
#   ATRUST_ROUTE_GUARD_NET_DIR  网卡目录，默认 /sys/class/net
#   IP_CMD                      ip 命令，默认 ip
set -u

DEVS="${ATRUST_ROUTE_GUARD_DEVS:-utun*}"
DESTS="${ATRUST_ROUTE_GUARD_DESTS:-/etc/atrust-vpn/tunnel-routes.conf}"
INTERVAL="${ATRUST_ROUTE_GUARD_INTERVAL:-5}"
NET_DIR="${ATRUST_ROUTE_GUARD_NET_DIR:-/sys/class/net}"
IP_CMD="${IP_CMD:-ip}"

log() { echo "$(date '+%F %T') $*"; }

# 设备上的第一个 IPv4 地址；设备不存在或无地址时输出空。
device_ipv4() {
  $IP_CMD -4 -o addr show dev "$1" 2>/dev/null |
    awk '{print $4}' | cut -d/ -f1 | head -n1
}

# 把所有配置的目标装到第一个活着的隧道设备上。
sync_once() {
  local dev path ip dest prefix
  prefix="${DEVS%%\**}"
  [ -n "$prefix" ] || prefix="utun"

  for path in "$NET_DIR"/*; do
    dev=${path##*/}
    case "$dev" in
      "$prefix"*) ;;
      *) continue ;;
    esac

    ip=$(device_ipv4 "$dev")
    [ -n "$ip" ] || continue

    [ -r "$DESTS" ] || { log "missing $DESTS"; return 1; }

    while read -r dest _; do
      [ -n "${dest:-}" ] || continue
      case "$dest" in \#*) continue ;; esac
      if $IP_CMD route show "$dest/32" 2>/dev/null | grep -q "dev $dev"; then
        continue
      fi
      if $IP_CMD route replace "$dest/32" dev "$dev" 2>/dev/null; then
        log "installed $dest/32 dev $dev src $ip"
      else
        log "FAILED $dest/32 dev $dev"
      fi
    done < "$DESTS"

    # 只有承载隧道的那块设备需要这些路由。
    return 0
  done
  return 0
}

main() {
  case "${1:-}" in
    --once) sync_once; return $? ;;
    "") ;;
    *) echo "usage: $0 [--once]" >&2; return 2 ;;
  esac
  log "route guard starting (devs=$DEVS interval=${INTERVAL}s)"
  while true; do
    sync_once
    sleep "$INTERVAL"
  done
}

if [[ "${BASH_SOURCE[0]}" == "$0" ]]; then
  main "$@"
fi
