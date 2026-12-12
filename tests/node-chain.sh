#!/usr/bin/env bash
# 真实合并、订阅锁和交互选择，只替换进程状态、内核校验及控制器。
set -euo pipefail
. "${BASH_SOURCE[0]%/*}/lib/common.sh"
export CLASHCTL_HOME="$WORK_DIR/home" CLASHCTL_KERNEL=mihomo CLASHCTL_COLOR=never
. "$REPO_DIR/scripts/lib/common.sh"
. "$REPO_DIR/scripts/lib/config.sh"
. "$REPO_DIR/scripts/lib/shell.sh"
. "$REPO_DIR/scripts/cmd/sub.sh"
. "$REPO_DIR/scripts/cmd/node.sh"
. "$REPO_DIR/scripts/cmd/node-chain.sh"
BIN_YQ=${TEST_YQ:-yq}
mkdir -p "$CLASH_DATA_DIR" "$CLASH_RESOURCES_DIR"
service_is_active() { [ "${ACTIVE:-1}" = 1 ]; }
_valid_config() { [ "${VALID:-1}" = 1 ]; }
_node_has_fzf() { return 1; }
_node_hint_fzf() { :; }
_node_curl() {
    [ "$1 $2" = 'PUT /configs' ] && [[ $* == *'-d {}'* ]] || return 1
    printf '%s\n' "$*" >>"$WORK_DIR/requests"
    if [ "${RELOAD:-}" = concurrent ]; then
        touch "$WORK_DIR/wait"
        printf 400
        return
    fi
    if [ "${RELOAD:-}" = fail ] && "$BIN_YQ" -e '.proxies.chain != null' "$CLASH_CONFIG_MIXIN" &>/dev/null; then
        printf 400
    else
        printf 204
    fi
}
cat >"$CLASH_CONFIG_BASE" <<'EOF'
mode: rule
proxies:
  - {name: "入口 A", type: http, server: a.example, port: 80}
  - {name: "HK*", type: http, server: b.example, port: 81, password: private}
  - {name: "HK1", type: http, server: c.example, port: 82}
  - {name: 手动, type: http, server: d.example, port: 83, dialer-proxy: "HK1"}
  - {name: GLOBAL, type: http, server: e.example, port: 84}
proxy-groups:
  - {name: 手选, type: select, proxies: ["HK*","HK1"]}
EOF
cat >"$CLASH_CONFIG_MIXIN" <<'EOF'
external-controller: 127.0.0.1:9090
proxies:
  patch:
    "HK*": {sni: example.test}
EOF
mkdir -p "$CLASH_PROFILES_DIR"
cat >"$CLASH_PROFILES_META" <<EOF
use: 主订阅
profiles:
  - {name: 主订阅, path: "$CLASH_PROFILES_DIR/one.yaml"}
  - {name: 备用, path: /two}
EOF
_merge_config
cp "$CLASH_CONFIG_BASE" "$WORK_DIR/base"
chain() { clashnode chain "$@" >>"$WORK_DIR/out" 2>&1; }
reject() { if chain "$@"; then fail "unexpected success $*"; fi; }
enabled() {
    "$BIN_YQ" -e '.proxies[1].dialer-proxy == "入口 A" and .proxies[1].sni == "example.test" and
      .proxies[1].password == "private" and .proxies[2].dialer-proxy == null and
      .proxies[3].dialer-proxy == "HK1"' "$CLASH_CONFIG_RUNTIME" >/dev/null || fail 'wrong chain'
}
disabled() {
    "$BIN_YQ" -e '.proxies[1].dialer-proxy == null and .proxies[3].dialer-proxy == "HK1"' "$CLASH_CONFIG_RUNTIME" >/dev/null || fail 'unexpected chain'
}
cp "$CLASH_CONFIG_MIXIN" "$WORK_DIR/mix"
cp "$CLASH_CONFIG_RUNTIME" "$WORK_DIR/runtime"
reject '入口 A' '入口 A'
reject '入口 A' 提供者
reject 手动 'HK*'
reject 'HK1' 手动
reject GLOBAL 'HK*'
reject '入口 A' GLOBAL
reject '入口 A' 手选
reject <<<'1'
reject <<<$'1\n1\n'
VALID=0 reject '入口 A' 'HK*'
CLASHCTL_KERNEL=clash reject '入口 A' 'HK*'
assert_absent "$WORK_DIR/requests" 'reloaded invalid input'
RELOAD=fail reject '入口 A' 'HK*'
cmp "$CLASH_CONFIG_MIXIN" "$WORK_DIR/mix" && cmp "$CLASH_CONFIG_RUNTIME" "$WORK_DIR/runtime" || fail 'failed reload was not rolled back'
assert_eq 2 "$(wc -l <"$WORK_DIR/requests")" 'missing recovery reload'
chain '入口 A' 'HK*' || fail 'chain rejected'
enabled
assert_eq '入口 A → HK*' "$(clashnode chain --show)" 'wrong current pair'
assert_not_contains "$CLASH_CONFIG_MIXIN" private 'copied credentials'
assert_not_contains "$WORK_DIR/requests" private 'sent credentials'
cp "$CLASH_CONFIG_MIXIN" "$WORK_DIR/working"
printf 'broken: [\n' >>"$CLASH_CONFIG_MIXIN"
reject --off
cp "$WORK_DIR/working" "$CLASH_CONFIG_MIXIN"
cp "$CLASH_PROFILES_META" "$WORK_DIR/meta"
rm "$CLASH_PROFILES_META"
if _merge_config &>/dev/null; then fail 'missing metadata silently disabled chain'; fi
printf 'use: 主订阅\nprofiles: []\n' >"$CLASH_PROFILES_META"
if _merge_config &>/dev/null; then fail 'missing selected record silently disabled chain'; fi
enabled
cp "$WORK_DIR/meta" "$CLASH_PROFILES_META"
echo '  - {name: 主订阅, path: /duplicate}' >>"$CLASH_PROFILES_META"
if _merge_config &>/dev/null; then fail 'ambiguous profile bypassed'; fi
cp "$WORK_DIR/meta" "$CLASH_PROFILES_META"
"$BIN_YQ" -i '.use = "新订阅" | .profiles[0].name = "新订阅"' "$CLASH_PROFILES_META"
_merge_config
enabled
"$BIN_YQ" -i '.use = "备用"' "$CLASH_PROFILES_META"
_merge_config
disabled
assert_eq '入口 A → HK*（其他订阅）' "$(clashnode chain --show)" 'inactive chain'
(
    "$BIN_YQ" -i 'del(.profiles[0])' "$CLASH_PROFILES_META"
    assert_eq "$CLASH_PROFILES_DIR/one-2.yaml" "$(_sub_filename one)" 'new profile inherited old chain'
)
cp "$WORK_DIR/meta" "$CLASH_PROFILES_META"
"$BIN_YQ" -i '.use = "主订阅"' "$CLASH_PROFILES_META"
_merge_config
enabled
"$BIN_YQ" -i 'del(.proxies[0])' "$CLASH_CONFIG_BASE"
if _merge_config &>/dev/null; then fail 'missing entry silently bypassed'; fi
enabled
cp "$WORK_DIR/base" "$CLASH_CONFIG_BASE"
ACTIVE=0 chain --off || fail 'offline disable'
disabled
assert_eq '尚未配置两跳代理' "$(clashnode chain --show)" 'status after removal'
chain <<<$'1\n1\ny' || fail 'interactive chain rejected'
enabled
chain --off || fail 'off failed'
disabled
(
    _node_has_fzf() { return 0; }
    fzf() { cat >/dev/null; return 130; }
    reject
    disabled
    fzf() { sed -n '1p'; }
    chain <<<'y' || fail 'fzf selection failed'
    enabled
    chain --off || fail 'failed to remove fzf chain'
)
# 控制器请求失败后，回滚在面板锁中等待。其他会话发布的新配置必须保留。
(
    _ui_config() { if [ -f "$WORK_DIR/wait" ]; then ui_dir="$WORK_DIR/ui"; ui_tun=false; fi; }
    _ui_lock_acquire() {
        printf 'mode: rule\n# concurrent\n' >"$CLASH_CONFIG_RUNTIME"
        printf '# concurrent\n' >>"$CLASH_CONFIG_MIXIN"
    }
    _ui_lock_release() { :; }
    RELOAD=concurrent reject '入口 A' 'HK*'
    assert_contains "$CLASH_CONFIG_RUNTIME" concurrent 'concurrent runtime lost'
    assert_contains "$CLASH_CONFIG_MIXIN" concurrent 'concurrent Mixin lost'
    assert_contains "$WORK_DIR/out" 备份 'missing recovery instructions'
)
cmp "$WORK_DIR/base" "$CLASH_CONFIG_BASE" || fail 'subscription changed'
assert_absent "$CLASH_PROFILES_LOCK.d" 'subscription lock left behind'
printf 'node-chain: ok\n'
