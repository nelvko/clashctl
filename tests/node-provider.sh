#!/usr/bin/env bash
# 文件订阅的成员可以在组内切换，但不一定出现在 /proxies。
set -euo pipefail

. "${BASH_SOURCE[0]%/*}/lib/common.sh"
export CLASHCTL_HOME="$WORK_DIR/home" CLASHCTL_COLOR=never
. "$REPO_DIR/scripts/lib/common.sh"
. "$REPO_DIR/scripts/cmd/node.sh"
[ -x "$BIN_YQ" ] || fail 'mikefarah yq v4 is required'

requests=$WORK_DIR/requests
output=$WORK_DIR/output
providers=$WORK_DIR/providers
cat >"$providers" <<'JSON'
{"providers":{
  "default":{"vehicleType":"Compatible","proxies":[{"name":"直连","type":"Direct"}]},
  "文件 A/1":{"vehicleType":"File","proxies":[
    {"name":"节点 ?*/#","type":"Vless"},{"name":"同名","type":"Http"},
    {"name":"原有","type":"Hysteria2"},{"name":"组","type":"Http"},
    {"name":"HK*","type":"Vless"},{"name":"HK?","type":"Vless"}]},
  "remote":{"vehicleType":"HTTP","proxies":[{"name":"同名","type":"Vless"}]}
}}
JSON

_node_curl() {
    printf '%s %s\n' "$1" "$2" >>"$requests"
    case $2 in
    /proxies) printf '%s' '{"proxies":{"原有":{"type":"Http"},"组":{"all":["原有"],"type":"Selector"},"仅组":{"all":["原有"],"type":"Selector"},"HK1":{"type":"Http"}}}' ;;
    /providers/proxies) cat "$providers" ;;
    /providers/proxies/*/healthcheck\?* | /proxies/*/delay\?*)
        case ${HEALTH_STATUS:-200} in
        200)
            if [[ $2 = /providers/* ]]; then printf '{"delay":19}'; else printf '{"delay":31}'; fi ;;
        invalid) printf '{}\n200'; return ;;
        text) printf '{"delay":"private diagnostic"}\n200'; return ;;
        offline) return 7 ;;
        *) printf '{"message":"private diagnostic"}' ;;
        esac
        [ "${3:-}" != -w ] || printf '\n%s' "${HEALTH_STATUS:-200}" ;;
    /group/*/delay\?*) printf '{"原有":41}\n%s' "${GROUP_STATUS:-200}" ;;
    /proxies/*) printf '{"all":["原有"]}' ;;
    *) return 1 ;;
    esac
}

# 组名和成员类型须来自同一次查询。按名称查询的旧接口可能返回已移除的组。
_node_list '组' >"$output"
assert_contains "$output" '原有  [Http]' 'member type from the group snapshot'
assert_eq 'GET /proxies' "$(cat "$requests")" 'one request per group listing'
if _node_list '*组' >"$output" 2>&1; then fail 'wildcard selected a different group'; fi
assert_contains "$output" '不存在' 'missing literal group'

check_delay() {
    local want=$1 text=$2 rc=0
    shift 2
    : >"$requests"
    _node_delay "$@" >"$output" 2>&1 || rc=$?
    assert_eq "$want" "$rc" "node delay $*"
    assert_contains "$output" "$text" "node delay $*"
}

check_delay 0 19ms -p '节点 ?*/#' -t 730 -u 'https://example.org/?a=b&c=d'
assert_contains "$requests" 'GET /providers/proxies/%E6%96%87%E4%BB%B6%20A%2F1/%E8%8A%82%E7%82%B9%20%3F%2A%2F%23/healthcheck?timeout=730&url=https%3A%2F%2Fexample.org%2F%3Fa%3Db%26c%3Dd' 'provider, node and URL encoding'
check_delay 0 19ms '节点 ?*/#'
check_delay 0 19ms -p <<<3
check_delay 0 19ms -p 'HK*'
check_delay 0 19ms 'HK?'
check_delay 1 '不存在' -p 'H*'
(
    # 默认 Bash 不开启 pipefail。接口错误也必须让整个命令失败。
    set +o pipefail
    HEALTH_STATUS=404 check_delay 1 '404' -p '节点 ?*/#'
    assert_not_contains "$output" '超时' 'unsupported API reported as a timeout'
    assert_not_contains "$output" 'private diagnostic' 'API diagnostics exposed'
    HEALTH_STATUS=401 check_delay 1 '401' '节点 ?*/#'
    HEALTH_STATUS=invalid check_delay 1 '响应无效' -p '节点 ?*/#'
    HEALTH_STATUS=offline check_delay 1 '请求失败' -p '节点 ?*/#'
    HEALTH_STATUS=504 check_delay 0 '超时' -p '节点 ?*/#'
    for node in 原有 '节点 ?*/#'; do
        HEALTH_STATUS=503 check_delay 1 'HTTP 503' -p "$node"
        assert_not_contains "$output" '超时' 'TLS failure reported as timeout'
        assert_not_contains "$output" 'private diagnostic' 'controller body leaked'
        HEALTH_STATUS=text check_delay 1 '响应无效' -p "$node"
        assert_not_contains "$output" 'private diagnostic' 'invalid delay leaked'
    done
    HEALTH_STATUS=401 check_delay 1 'HTTP 401' 原有
    HEALTH_STATUS=404 check_delay 1 'HTTP 404' -p 原有
    HEALTH_STATUS=offline check_delay 1 '请求失败' -p 原有
    HEALTH_STATUS=504 check_delay 0 '超时' -p 原有
    GROUP_STATUS=404 HEALTH_STATUS=503 check_delay 0 '失败' -g 组
    assert_contains "$output" '原有' 'old group API lost a failed node'
    assert_not_contains "$output" '超时' 'old group API reported a failed node as timeout'
)
check_delay 0 31ms -p 原有
assert_not_contains "$requests" /providers/ 'top-level node takes precedence'
check_delay 0 41ms 组
assert_not_contains "$requests" /providers/ 'group takes precedence'
check_delay 0 19ms -p 组
check_delay 1 '节点 [仅组] 不存在' -p 仅组
check_delay 1 '同名' -p 同名
assert_contains "$output" '按组测速' 'ambiguous provider name'
assert_not_contains "$requests" healthcheck 'must not guess between providers'
check_delay 1 '未找到策略组或节点' 直连
check_delay 1 '不存在' -p '节点 ?*'
printf '404 page not found' >"$providers"
check_delay 1 '不存在' -p 未知
check_delay 0 31ms -p <<<1
printf 'node-provider: ok\n'
