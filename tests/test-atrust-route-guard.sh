#!/usr/bin/env bash
# tests/test-atrust-route-guard.sh — atrust-route-guard.sh 的可执行规格
#
# 纯 bash 测试，无第三方依赖。所有场景只跑 `--once`，常驻循环不被触发。
# 进程内拔掉真实网络：`ip` 由 PATH shim 模拟，设备清单目录指向临时沙箱，
# 因此不会对真实系统添加任何路由。
# 用法:
#   bash tests/test-atrust-route-guard.sh            # 正常顺序
#   SHUFFLE=1 bash tests/test-atrust-route-guard.sh  # 洗牌顺序（suite health）
#   SCRIPT_UNDER_TEST=/path/to/script ...            # 变异测试用
set -uo pipefail

REPO_ROOT=$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)
SCRIPT_UNDER_TEST=${SCRIPT_UNDER_TEST:-$REPO_ROOT/atrust-route-guard.sh}

PASS=0
FAIL=0
FAILED_NAMES=()

# ── 断言 ──────────────────────────────────────────────
assert_eq() {
    local desc=$1 want=$2 got=$3
    [[ "$want" == "$got" ]] || { echo "    assert_eq FAIL [$desc]: want=<$want> got=<$got>"; return 1; }
}
assert_rc() {
    local desc=$1 want=$2 got=$3
    [[ "$want" == "$got" ]] || { echo "    assert_rc FAIL [$desc]: want=$want got=$got"; return 1; }
}
assert_contains() {
    local desc=$1 needle=$2 hay=$3
    [[ "$hay" == *"$needle"* ]] || { echo "    assert_contains FAIL [$desc]: 缺 <$needle>；实际 <$hay>"; return 1; }
}
assert_not_contains() {
    local desc=$1 needle=$2 hay=$3
    [[ "$hay" != *"$needle"* ]] || { echo "    assert_not_contains FAIL [$desc]: 不该有 <$needle>；实际 <$hay>"; return 1; }
}

# ── 沙箱 ──────────────────────────────────────────────
# 设备清单 = 沙箱内的普通目录；`ip` shim 从 DEV_IP_FILE 读「设备→地址」。
sandbox_setup() {
    export SANDBOX MOCK_LOG
    MOCK_LOG=$SANDBOX/ip.log
    : > "$MOCK_LOG"
    mkdir -p "$SANDBOX/bin" "$SANDBOX/net"
    : > "$SANDBOX/dev_ip"
    : > "$SANDBOX/installed"

    cat > "$SANDBOX/bin/ip" <<'SHIM'
#!/usr/bin/env bash
printf 'ip %s\n' "$*" >> "$MOCK_LOG"
# 丢掉只影响输出格式的开关，只看子命令
args=()
for a in "$@"; do
    case "$a" in
        -4|-o|-oneline|-br) continue ;;
    esac
    args+=("$a")
done
set -- "${args[@]}"
case "${1:-}" in
    addr)
        # ip addr show dev <dev>
        dev=${4:-}
        addr=$(awk -v d="$dev" '$1 == d {print $2; exit}' "$SANDBOX/dev_ip")
        [[ -n "$addr" ]] || exit 1
        printf '2: %s    inet %s scope global %s\n' "$dev" "$addr" "$dev"
        exit 0;;
    route)
        if [ "${2:-}" = "show" ]; then
            target=${3:-}
            if [[ -s "$SANDBOX/installed" ]] && grep -qxF "$target" "$SANDBOX/installed"; then
                echo "$target dev $(head -n1 "$SANDBOX/dev_ip" | cut -d' ' -f1)"
                exit 0
            fi
            exit 1
        fi
        if [ "${2:-}" = "replace" ]; then
            [[ "${MOCK_REPLACE_FAIL:-0}" == 1 ]] && exit 2
            target=${3:-}
            grep -qxF "$target" "$SANDBOX/installed" || echo "$target" >> "$SANDBOX/installed"
            exit 0
        fi
        exit 1;;
esac
exit 1
SHIM
    chmod +x "$SANDBOX/bin/ip"

    export PATH="$SANDBOX/bin:$PATH"
    export ATRUST_ROUTE_GUARD_NET_DIR="$SANDBOX/net"
    export ATRUST_ROUTE_GUARD_DESTS="$SANDBOX/dests.conf"
    export IP_CMD="$SANDBOX/bin/ip"
    printf '198.51.100.7\n' > "$SANDBOX/dests.conf"

    command -v ip | grep -q "^$SANDBOX/bin/" || { echo "沙箱 PATH 未生效：ip"; return 1; }
}

add_dev() { # <name> <ipv4|空>
    : > "$SANDBOX/net/$1"
    printf '%s %s\n' "$1" "${2:-}" >> "$SANDBOX/dev_ip"
}

run_once() {
    bash "$SCRIPT_UNDER_TEST" --once 2>&1
}

# ── 场景 ──────────────────────────────────────────────
t01_no_device_is_noop() {
    local out rc
    out=$(run_once); rc=$?
    assert_rc "无设备" 0 "$rc" || return 1
    assert_eq "无设备不碰 ip" "" "$(cat "$SANDBOX/ip.log")"
}

t02_device_without_ipv4_skipped() {
    add_dev utun7 ""
    local out rc
    out=$(run_once); rc=$?
    assert_rc "无地址" 0 "$rc" || return 1
    assert_not_contains "无地址时不装路由" "replace" "$(cat "$SANDBOX/ip.log")"
}

t03_installs_route_on_live_device() {
    add_dev utun7 "192.0.2.10/24"
    local out rc
    out=$(run_once); rc=$?
    assert_rc "正常装置" 0 "$rc" || return 1
    assert_contains "装路由" "route replace 198.51.100.7/32 dev utun7" "$(cat "$SANDBOX/ip.log")" || return 1
    assert_contains "记录日志" "installed 198.51.100.7/32 dev utun7 src 192.0.2.10" "$out"
}

t04_existing_route_not_replaced() {
    add_dev utun7 "192.0.2.10/24"
    printf '198.51.100.7/32\n' > "$SANDBOX/installed"
    run_once >/dev/null
    assert_not_contains "已存在不重复 replace" "replace" "$(cat "$SANDBOX/ip.log")"
}

t05_missing_dests_file_fails() {
    add_dev utun7 "192.0.2.10/24"
    rm -f "$SANDBOX/dests.conf"
    local out rc
    out=$(run_once); rc=$?
    assert_rc "缺清单退出 1" 1 "$rc" || return 1
    assert_contains "缺清单日志" "missing $SANDBOX/dests.conf" "$out"
}

t06_comments_and_blank_lines_skipped() {
    add_dev utun7 "192.0.2.10/24"
    printf '# comment\n\n198.51.100.7\n   \n' > "$SANDBOX/dests.conf"
    local out rc
    out=$(run_once); rc=$?
    assert_rc "跳过注释" 0 "$rc" || return 1
    assert_not_contains "注释不进路由" "replace" "$(grep replace "$SANDBOX/ip.log" | grep '#' || true)" || return 1
    assert_eq "只装一条" "1" "$(grep -c '198.51.100.7/32' "$SANDBOX/installed")"
}

t07_multiple_dests() {
    add_dev utun7 "192.0.2.10/24"
    printf '198.51.100.7\n198.51.100.8\n' > "$SANDBOX/dests.conf"
    run_once >/dev/null
    assert_eq "两次 replace" "2" "$(grep -c 'route replace' "$SANDBOX/ip.log")" || return 1
    assert_eq "两条都装" "2" "$(wc -l < "$SANDBOX/installed" | tr -d ' ')"
}

t08_custom_prefix_matches() {
    add_dev tun5 "10.8.0.2/24"
    local out rc
    out=$(ATRUST_ROUTE_GUARD_DEVS='tun*' run_once); rc=$?
    assert_rc "自定义前缀" 0 "$rc" || return 1
    assert_contains "命中 tun5" "dev tun5" "$(cat "$SANDBOX/ip.log")"
}

t09_default_prefix_ignores_other_devices() {
    add_dev tun5 "10.8.0.2/24"
    add_dev utun7 "192.0.2.10/24"
    run_once >/dev/null
    assert_not_contains "默认不碰 tun5" "dev tun5" "$(cat "$SANDBOX/ip.log")" || return 1
    assert_contains "默认命中 utun7" "dev utun7" "$(cat "$SANDBOX/ip.log")"
}

t10_replace_failure_logged() {
    add_dev utun7 "192.0.2.10/24"
    local out rc
    out=$(MOCK_REPLACE_FAIL=1 run_once); rc=$?
    assert_rc "失败仍继续" 0 "$rc" || return 1
    assert_contains "失败记录" "FAILED 198.51.100.7/32 dev utun7" "$out"
}

t11_only_first_live_device_used() {
    add_dev utun3 "192.0.2.11/24"
    add_dev utun7 "192.0.2.10/24"
    run_once >/dev/null
    assert_eq "只用一个设备" "1" "$(grep -c 'route replace' "$SANDBOX/ip.log")"
}

t12_bad_flag_exits_2() {
    local out rc
    out=$(bash "$SCRIPT_UNDER_TEST" --bogus 2>&1); rc=$?
    assert_rc "未知参数" 2 "$rc" || return 1
    assert_contains "用法提示" "usage:" "$out"
}

t13_does_not_loop_in_once_mode() {
    add_dev utun7 "192.0.2.10/24"
    local rc
    # 常驻模式不会自己返回；--once 必须在 timeout 杀掉它之前退出。
    timeout 10 bash "$SCRIPT_UNDER_TEST" --once >/dev/null 2>&1; rc=$?
    assert_rc "--once 立即返回" "0" "$rc"
}

t14_missing_net_dir_is_noop() {
    export ATRUST_ROUTE_GUARD_NET_DIR="$SANDBOX/nope"
    local out rc
    out=$(run_once); rc=$?
    assert_rc "网卡目录缺失" 0 "$rc"
}

t15_interval_loop_uses_env() {
    add_dev utun7 "192.0.2.10/24"
    local before
    before=$(grep -c 'route replace' "$SANDBOX/ip.log" || true)
    ATRUST_ROUTE_GUARD_INTERVAL=1 timeout 2 bash "$SCRIPT_UNDER_TEST" >/dev/null 2>&1
    [[ "$(grep -c 'route replace' "$SANDBOX/ip.log" || true)" -gt "$before" ]] \
        || { echo "    FAIL 循环模式未装路由"; return 1; }
}

# ── 运行器 ────────────────────────────────────────────
run_test() {
    local name=$1 fn=$2 sb
    sb=$(mktemp -d) || return 1
    if ( SANDBOX="$sb"; sandbox_setup; "$fn" ) >"$sb/out.txt" 2>&1; then
        PASS=$((PASS + 1))
        printf 'ok   %s\n' "$name"
        rm -rf "$sb"
    else
        FAIL=$((FAIL + 1))
        FAILED_NAMES+=("$name")
        printf 'FAIL %s\n' "$name"
        sed 's/^/      /' "$sb/out.txt"
        rm -rf "$sb"
    fi
}

main() {
    local tests=(
        t01_no_device_is_noop
        t02_device_without_ipv4_skipped
        t03_installs_route_on_live_device
        t04_existing_route_not_replaced
        t05_missing_dests_file_fails
        t06_comments_and_blank_lines_skipped
        t07_multiple_dests
        t08_custom_prefix_matches
        t09_default_prefix_ignores_other_devices
        t10_replace_failure_logged
        t11_only_first_live_device_used
        t12_bad_flag_exits_2
        t13_does_not_loop_in_once_mode
        t14_missing_net_dir_is_noop
        t15_interval_loop_uses_env
    )
    if [[ "${SHUFFLE:-0}" == 1 ]]; then
        local shuffled
        mapfile -t shuffled < <(printf '%s\n' "${tests[@]}" | shuf)
        tests=("${shuffled[@]}")
        echo "== 洗牌顺序 =="
        printf '  %s\n' "${tests[@]}"
    fi
    local t
    for t in "${tests[@]}"; do
        run_test "$t" "$t"
    done
    echo
    echo "通过 $PASS / 失败 $FAIL"
    (( FAIL == 0 ))
}

main "$@"
