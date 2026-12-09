#!/usr/bin/env bash
# tests/test-atrust-keepalive.sh — atrust-keepalive.sh 的可执行规格
#
# 纯 bash，无第三方依赖。agent 状态由 curl shim 模拟，登录由 bun shim 模拟，
# 不联网、不启动浏览器。
#
# 用法:
#   bash tests/test-atrust-keepalive.sh
#   SHUFFLE=1 bash tests/test-atrust-keepalive.sh
set -uo pipefail

REPO_ROOT=$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)
SCRIPT_UNDER_TEST=${SCRIPT_UNDER_TEST:-$REPO_ROOT/atrust-keepalive.sh}

PASS=0
FAIL=0

assert_eq() { local d=$1 w=$2 g=$3; [[ "$w" == "$g" ]] || { echo "    assert_eq FAIL [$d]: want=<$w> got=<$g>"; return 1; }; }
assert_rc() { local d=$1 w=$2 g=$3; [[ "$w" == "$g" ]] || { echo "    assert_rc FAIL [$d]: want=$w got=$g"; return 1; }; }
assert_contains() { local d=$1 n=$2 h=$3; [[ "$h" == *"$n"* ]] || { echo "    assert_contains FAIL [$d]: 缺 <$n>；实际 <$h>"; return 1; }; }

sandbox_setup() {
    export SANDBOX
    mkdir -p "$SANDBOX/bin" "$SANDBOX/conf"
    export ATRUST_RELOGIN_CONF="$SANDBOX/conf"
    export ATRUST_RELOGIN_PORT=6553
    export BUN_LOG="$SANDBOX/bun.log"
    export STATUS_FILE="$SANDBOX/status.json"
    : > "$BUN_LOG"
    printf '{"code":0,"message":"","data":{"status":"online","data":{}}}\n' > "$STATUS_FILE"
    printf '200012345\n' > "$ATRUST_RELOGIN_CONF/username"
    printf 'pw\n' > "$ATRUST_RELOGIN_CONF/password"

    cat > "$SANDBOX/bin/curl" <<'SHIM'
#!/usr/bin/env bash
[[ "${STATUS_UNREACHABLE:-0}" == 1 ]] && exit 7
cat "$STATUS_FILE"
SHIM
    chmod +x "$SANDBOX/bin/curl"

    cat > "$SANDBOX/bin/bun" <<'SHIM'
#!/usr/bin/env bash
printf 'keepalive=%s args=%s\n' "${ATRUST_KEEPALIVE:-0}" "$*" >> "$BUN_LOG"
exit "${FAKE_BUN_RC:-0}"
SHIM
    chmod +x "$SANDBOX/bin/bun"

    export PATH="$SANDBOX/bin:$PATH"
    command -v bun | grep -q "^$SANDBOX/bin/" || { echo "沙箱 PATH 未生效：bun"; return 1; }
}

run() { bash "$SCRIPT_UNDER_TEST" 2>&1; }

t01_offline_skips() {
    printf '{"code":0,"message":"","data":{"status":"logout","data":{}}}\n' > "$STATUS_FILE"
    local out rc; out=$(run); rc=$?
    assert_rc "掉线跳过 rc" 0 "$rc" || return 1
    assert_contains "掉线提示" "skip keepalive" "$out"
    assert_eq "掉线不启动 bun" "" "$(cat "$BUN_LOG")"
}

t02_missing_password() {
    rm -f "$ATRUST_RELOGIN_CONF/password"
    local out rc; out=$(run); rc=$?
    assert_rc "缺密码 rc" 2 "$rc" || return 1
    assert_contains "缺密码提示" "missing password" "$out"
}

t03_online_runs_keepalive() {
    local out rc; out=$(run); rc=$?
    assert_rc "保活 rc" 0 "$rc" || return 1
    assert_contains "带 KEEPALIVE=1" "keepalive=1" "$(cat "$BUN_LOG")"
}

t04_bun_failure_propagates() {
    local out rc; out=$(FAKE_BUN_RC=5 run); rc=$?
    assert_rc "bun 失败透传 rc" 5 "$rc" || return 1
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
    local tests=(t01_offline_skips t02_missing_password t03_online_runs_keepalive t04_bun_failure_propagates)
    if [[ "${SHUFFLE:-0}" == 1 ]]; then
        mapfile -t tests < <(printf '%s\n' "${tests[@]}" | shuf)
        echo "== 洗牌顺序 =="
        printf '  %s\n' "${tests[@]}"
    fi
    local t
    for t in "${tests[@]}"; do run_test "$t" "$t"; done
    echo
    echo "通过 $PASS / 失败 $FAIL"
    (( FAIL == 0 ))
}

main "$@"
