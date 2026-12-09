#!/usr/bin/env bash
# tests/test-atrust-relogin.sh — atrust-relogin.sh 的可执行规格
#
# 纯 bash，无第三方依赖。本地 agent 由 curl shim 模拟，登录由 bun shim 模拟，
# 不联网、不启动浏览器、不碰真实 aTrust 状态。
#
# 用法:
#   bash tests/test-atrust-relogin.sh
#   SHUFFLE=1 bash tests/test-atrust-relogin.sh
#   SCRIPT_UNDER_TEST=/path/to/script bash tests/test-atrust-relogin.sh
set -uo pipefail

REPO_ROOT=$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)
SCRIPT_UNDER_TEST=${SCRIPT_UNDER_TEST:-$REPO_ROOT/atrust-relogin.sh}

PASS=0
FAIL=0

assert_eq() { local d=$1 w=$2 g=$3; [[ "$w" == "$g" ]] || { echo "    assert_eq FAIL [$d]: want=<$w> got=<$g>"; return 1; }; }
assert_rc() { local d=$1 w=$2 g=$3; [[ "$w" == "$g" ]] || { echo "    assert_rc FAIL [$d]: want=$w got=$g"; return 1; }; }
assert_contains() { local d=$1 n=$2 h=$3; [[ "$h" == *"$n"* ]] || { echo "    assert_contains FAIL [$d]: 缺 <$n>；实际 <$h>"; return 1; }; }

status_json() { printf '{"code":0,"message":"","data":{"status":"%s","data":{}}}\n' "$1"; }

sandbox_setup() {
    export SANDBOX
    mkdir -p "$SANDBOX/bin" "$SANDBOX/conf"
    export ATRUST_RELOGIN_CONF="$SANDBOX/conf"
    export ATRUST_RELOGIN_PORT=6553
    export BUN_LOG="$SANDBOX/bun.log"
    export STATUS_FILE="$SANDBOX/status.json"
    : > "$BUN_LOG"
    status_json logout > "$STATUS_FILE"
    printf '253112081\n' > "$ATRUST_RELOGIN_CONF/username"
    printf 'pw\n' > "$ATRUST_RELOGIN_CONF/password"
    chmod 600 "$ATRUST_RELOGIN_CONF/password"

    cat > "$SANDBOX/bin/curl" <<'SHIM'
#!/usr/bin/env bash
[[ "${STATUS_UNREACHABLE:-0}" == 1 ]] && exit 7
cat "$STATUS_FILE"
SHIM
    chmod +x "$SANDBOX/bin/curl"

    cat > "$SANDBOX/bin/bun" <<'SHIM'
#!/usr/bin/env bash
printf '%s\n' "$*" >> "$BUN_LOG"
[[ "${FAKE_BUN_RC:-0}" == 0 ]] || exit "$FAKE_BUN_RC"
if [[ "${FAKE_BUN_ONLINE:-0}" == 1 ]]; then printf '{"code":0,"message":"","data":{"status":"online","data":{}}}\n' > "$STATUS_FILE"; fi
exit 0
SHIM
    chmod +x "$SANDBOX/bin/bun"

    export PATH="$SANDBOX/bin:$PATH"
    command -v bun | grep -q "^$SANDBOX/bin/" || { echo "沙箱 PATH 未生效：bun"; return 1; }
    command -v curl | grep -q "^$SANDBOX/bin/" || { echo "沙箱 PATH 未生效：curl"; return 1; }
}

run() { bash "$SCRIPT_UNDER_TEST" "$@" 2>&1; }

# ── 场景 ──────────────────────────────────────────────
t01_check_online() {
    status_json online > "$STATUS_FILE"
    local out rc; out=$(run --check); rc=$?
    assert_rc "online rc" 0 "$rc" || return 1
    assert_contains "online 输出" "online" "$out"
}

t02_check_logout() {
    local out rc; out=$(run --check); rc=$?
    assert_rc "logout rc" 1 "$rc" || return 1
    assert_contains "logout 输出" "logout" "$out"
}

t03_agent_unreachable() {
    local out rc; out=$(STATUS_UNREACHABLE=1 run --check); rc=$?
    assert_rc "不可达 rc" 3 "$rc" || return 1
    assert_contains "不可达提示" "agent unreachable" "$out"
}

t04_missing_username() {
    rm -f "$ATRUST_RELOGIN_CONF/username"
    local out rc; out=$(run); rc=$?
    assert_rc "缺用户名 rc" 2 "$rc" || return 1
    assert_contains "缺用户名提示" "missing username" "$out"
}

t05_missing_password() {
    rm -f "$ATRUST_RELOGIN_CONF/password"
    local out rc; out=$(run); rc=$?
    assert_rc "缺密码 rc" 2 "$rc" || return 1
    assert_contains "缺密码提示" "missing password" "$out"
}

t06_dry_run_ok() {
    local out rc; out=$(run --dry-run); rc=$?
    assert_rc "dry-run rc" 0 "$rc" || return 1
    assert_eq "dry-run 不登录" "" "$(cat "$BUN_LOG")"
}

t07_backoff_locked() {
    printf 'fails=3\nlast=0\n' > "$ATRUST_RELOGIN_CONF/.state"
    local out rc; out=$(run); rc=$?
    assert_rc "锁定 rc" 0 "$rc" || return 1
    assert_contains "锁定提示" "locked" "$out"
    assert_eq "锁定不登录" "" "$(cat "$BUN_LOG")"
}

t08_cooldown_skips() {
    printf 'fails=1\nlast=%s\n' "$(date +%s)" > "$ATRUST_RELOGIN_CONF/.state"
    local out rc; out=$(run); rc=$?
    assert_rc "退避 rc" 0 "$rc" || return 1
    assert_contains "退避提示" "backoff" "$out"
    assert_eq "退避不登录" "" "$(cat "$BUN_LOG")"
}

t09_relogin_success() {
    local out rc; out=$(FAKE_BUN_ONLINE=1 run); rc=$?
    assert_rc "重登成功 rc" 0 "$rc" || return 1
    assert_contains "重登成功提示" "re-login ok" "$out"
    [[ $(wc -l < "$BUN_LOG") -eq 1 ]] || { echo "    bun 调用次数不对: $(cat "$BUN_LOG")"; return 1; }
    [[ ! -e "$ATRUST_RELOGIN_CONF/.state" ]] || { echo "    成功后应清 .state"; return 1; }
}

t10_relogin_failure() {
    local out rc; out=$(FAKE_BUN_RC=1 run); rc=$?
    assert_rc "重登失败 rc" 1 "$rc" || return 1
    assert_contains "失败提示" "login failed" "$out"
    assert_contains "失败计数" "fails=1" "$(cat "$ATRUST_RELOGIN_CONF/.state")"
}

t12_transient_failure_not_counted() {
    local out rc; out=$(FAKE_BUN_RC=2 run); rc=$?
    assert_rc "打码失败 rc" 1 "$rc" || return 1
    assert_contains "提示不计密码失败" "not counted" "$out"
    assert_contains "fails 保持 0" "fails=0" "$(cat "$ATRUST_RELOGIN_CONF/.state")"
}

t11_usage_error() {
    local out rc; out=$(run --bogus); rc=$?
    assert_rc "坏参数 rc" 2 "$rc" || return 1
    assert_contains "用法提示" "usage:" "$out"
}

run_test() {
    local name=$1 fn=$2 sb
    sb=$(mktemp -d) || return 1
    if ( SANDBOX="$sb"; sandbox_setup; "$fn" ) >"$sb/out.txt" 2>&1; then
        PASS=$((PASS + 1)); printf 'ok   %s\n' "$name"; rm -rf "$sb"
    else
        FAIL=$((FAIL + 1)); printf 'FAIL %s\n' "$name"; sed 's/^/      /' "$sb/out.txt"; rm -rf "$sb"
    fi
}

main() {
    local tests=(
        t01_check_online
        t02_check_logout
        t03_agent_unreachable
        t04_missing_username
        t05_missing_password
        t06_dry_run_ok
        t07_backoff_locked
        t08_cooldown_skips
        t09_relogin_success
        t10_relogin_failure
        t11_usage_error
        t12_transient_failure_not_counted
    )
    if [[ "${SHUFFLE:-0}" == 1 ]]; then
        mapfile -t tests < <(printf '%s\n' "${tests[@]}" | shuf)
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
