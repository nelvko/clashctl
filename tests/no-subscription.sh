#!/usr/bin/env bash
# 无订阅时能用默认直连配置运行；订阅、Mixin 错误不能覆盖有效运行配置。
set -euo pipefail

REPO_DIR=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/.." && pwd -P)
WORK_DIR=$(mktemp -d)
trap 'command rm -rf -- "$WORK_DIR"' EXIT
fail() { printf 'FAIL: %s\n' "$*" >&2; exit 1; }

# 测试不下载依赖；CI 安装固定版本，本地可通过 TEST_YQ 指定 MikeFarah yq v4。
TEST_YQ=${TEST_YQ:-$(command -v yq || true)}
if [ -z "$TEST_YQ" ] || [ ! -x "$TEST_YQ" ]; then
    fail 'MikeFarah yq v4 is required; set TEST_YQ to its executable'
fi
case $("$TEST_YQ" --version 2>&1) in
*mikefarah*v4.*) ;;
*) fail 'TEST_YQ must be MikeFarah yq v4' ;;
esac
export TEST_YQ
export CLASHCTL_HOME="$WORK_DIR/home" CLASHCTL_KERNEL=mihomo CLASHCTL_COLOR=never TERM=dumb
unset SSH_CLIENT SSH_CONNECTION
mkdir -p -- "$CLASHCTL_HOME/data" "$CLASHCTL_HOME/resources"
# shellcheck source=../scripts/lib/common.sh
. "$REPO_DIR/scripts/lib/common.sh"
# shellcheck source=../scripts/lib/config.sh
. "$REPO_DIR/scripts/lib/config.sh"
# shellcheck source=../scripts/lib/convert.sh
. "$REPO_DIR/scripts/lib/convert.sh"
# shellcheck source=../scripts/cmd/start.sh
. "$REPO_DIR/scripts/cmd/start.sh"
# shellcheck source=../scripts/cmd/on.sh
. "$REPO_DIR/scripts/cmd/on.sh"
# shellcheck source=../scripts/cmd/sub.sh
. "$REPO_DIR/scripts/cmd/sub.sh"
BIN_YQ=$TEST_YQ
BIN_KERNEL="$WORK_DIR/kernel"
cat >"$BIN_KERNEL" <<'EOF'
#!/usr/bin/env bash
set -euo pipefail
config=''
while [ "$#" -gt 0 ]; do
    case $1 in
    -f) config=$2; shift 2 ;;
    -d) shift 2 ;;
    -t) shift ;;
    *) exit 1 ;;
    esac
done
if ! "$TEST_YQ" -e 'tag == "!!map" and
    ((.mode // "rule") == "rule" or (.mode // "rule") == "direct" or (.mode // "rule") == "global")' \
    "$config" >/dev/null 2>&1; then
    printf 'kernel: invalid configuration\n' >&2
    exit 1
fi
EOF
chmod +x "$BIN_KERNEL"
cp -- "$REPO_DIR/resources/mixin.yaml.example" "$CLASH_CONFIG_MIXIN"
cp -- "$REPO_DIR/resources/profiles.yaml" "$CLASH_PROFILES_META"
cp -- "$CLASH_PROFILES_META" "$WORK_DIR/metadata.before"

# 服务替身只记录生命周期，不访问宿主服务、不监听端口。
KERNEL_RUNNING=false STARTUP_ENABLED=false
service_is_active() { [ "$KERNEL_RUNNING" = true ]; }
service_start() { _require_base_config && _valid_config "$CLASH_CONFIG_RUNTIME" && KERNEL_RUNNING=true; }
service_stop() { KERNEL_RUNNING=false; }
service_enable() { STARTUP_ENABLED=true; }
_tun_is_active() { return 1; }
_is_port_used() { return 1; }
_get_local_ip() { printf '127.0.0.1\n'; }

assert_runtime() {
    "$TEST_YQ" -e "$1" "$CLASH_CONFIG_RUNTIME" >/dev/null || fail "$2"
}
assert_preserved() {
    if _merge_config >"$WORK_DIR/result" 2>&1; then
        fail "$1 was accepted"
    fi
    cmp -s -- "$WORK_DIR/runtime.before" "$CLASH_CONFIG_RUNTIME" || fail "$1 replaced the working runtime"
    [ -s "$WORK_DIR/result" ] || fail "$1 omitted its diagnostic"
}

# 缺失主配置也可启动、设置自启和启用终端代理，无需虚构订阅文件或记录。
clashon >"$WORK_DIR/result" 2>&1 || { cat "$WORK_DIR/result" >&2; fail 'fresh direct startup failed'; }
[ "$KERNEL_RUNNING" = true ] || fail 'direct startup did not start its service'
[ "$STARTUP_ENABLED" = true ] || fail 'direct startup did not enable its service'
[ "${http_proxy:-}" = http://127.0.0.1:7890 ] || fail 'direct startup did not expose the local proxy'
[ ! -e "$CLASH_CONFIG_BASE" ] || fail 'direct startup wrote a fake base configuration'
cmp -s -- "$WORK_DIR/metadata.before" "$CLASH_PROFILES_META" || fail 'direct startup selected a fake subscription'
assert_runtime '.mode == "direct" and .mixed-port == 7890 and .tun.enable == false' 'default direct runtime is incomplete'
assert_runtime '(.proxies | length) == 0 and (.proxy-groups | length) == 0' 'default direct runtime contains fake nodes'
assert_runtime 'has("dns") | not' 'direct mode received an unsolicited DNS listener'
[ ! -e "$CLASH_RESOURCES_DIR/dist" ] || fail 'direct startup changed the UI directory'

# Mihomo 会在安装退出信号处理器前同步下载空目录的 UI。默认 TUN 需延迟到 clashctl ui。
(
    export CLASH_CONFIG_MIXIN="$WORK_DIR/ui-mixin.yaml" CLASH_CONFIG_RUNTIME="$WORK_DIR/ui-runtime.yaml"
    "$TEST_YQ" '.tun.enable = true' "$REPO_DIR/resources/mixin.yaml.example" >"$CLASH_CONFIG_MIXIN"
    ui_dir="$CLASH_RESOURCES_DIR/dist"
    (umask 000; _merge_config)
    assert_runtime '.external-ui == "dist"' 'the UI route was disabled'
    [ -d "$ui_dir/.clashctl-pending" ] && [ ! -e "$ui_dir/index.html" ] || fail 'TUN did not defer the initial UI download'
    [ "$(stat -c %a "$ui_dir")" = 755 ] && [ "$(stat -c %a "$ui_dir/.clashctl-pending")" = 700 ] ||
        fail 'UI marker permissions depend on umask'
    _merge_config
    "$TEST_YQ" -i '.external-ui-url = "https://example.invalid/panel.zip"' "$CLASH_CONFIG_MIXIN"
    mkdir "$WORK_DIR/fail-mv"
    printf '#!/bin/sh\nexit 1\n' >"$WORK_DIR/fail-mv/mv"
    chmod +x "$WORK_DIR/fail-mv/mv"
    if PATH="$WORK_DIR/fail-mv:$PATH" _merge_config 2>/dev/null; then
        fail 'failed runtime replacement was ignored'
    fi
    [ -d "$ui_dir/.clashctl-pending" ] || fail 'failed runtime replacement removed the previous TUN marker'
    _merge_config
    [ -d "$ui_dir/.clashctl-pending" ] || fail 'custom URL started a blocking TUN download'
    assert_runtime '.external-ui-url == "https://example.invalid/panel.zip"' 'custom UI URL changed'
    "$TEST_YQ" -i '.tun.enable = false' "$CLASH_CONFIG_MIXIN"
    _merge_config
    [ -z "$(find "$ui_dir" -mindepth 1 -print -quit)" ] || fail 'non-TUN UI download was blocked'
    "$TEST_YQ" '.tun.enable = true' "$REPO_DIR/resources/mixin.yaml.example" >"$CLASH_CONFIG_MIXIN"
    if PATH="$WORK_DIR/fail-mv:$PATH" _merge_config 2>/dev/null; then
        fail 'failed TUN publication was ignored'
    fi
    [ ! -e "$ui_dir/.clashctl-pending" ] || fail 'failed TUN publication left a UI marker'
    _merge_config
    [ -d "$ui_dir/.clashctl-pending" ] || fail 'empty UI directory was not handled'
    "$TEST_YQ" -i '.tun.enable = false' "$CLASH_CONFIG_MIXIN"
    _merge_config
    rmdir "$ui_dir" || fail 'TUN marker survived a return to normal startup'
    "$TEST_YQ" -i '.tun.enable = true | .external-ui = "custom"' "$CLASH_CONFIG_MIXIN"
    _merge_config
    [ ! -e "$ui_dir" ] && [ -d "$CLASH_RESOURCES_DIR/custom/.clashctl-pending" ] ||
        fail 'custom UI path was not deferred'
    "$TEST_YQ" -i '.external-ui = "./custom/" | .external-ui-name = "web dashboard/"' "$CLASH_CONFIG_MIXIN"
    chmod 0777 "$CLASH_RESOURCES_DIR/custom"
    if _merge_config 2>/dev/null; then fail 'trusted a writable parent directory'; fi
    [ ! -e "$CLASH_RESOURCES_DIR/custom/web dashboard" ] || fail 'created UI under unsafe parent'
    chmod 0755 "$CLASH_RESOURCES_DIR/custom"
    _merge_config
    [ -d "$CLASH_RESOURCES_DIR/custom/web dashboard/.clashctl-pending" ] || fail 'named UI was not deferred'
    "$TEST_YQ" -i 'del(.external-ui-name) | .external-ui = "../outside"' "$CLASH_CONFIG_MIXIN"
    if _merge_config 2>/dev/null; then fail 'UI path escaped resources'; fi
    [ ! -e "$CLASHCTL_HOME/outside" ] || fail 'created UI path outside resources'
    "$TEST_YQ" -i '.external-ui = "dist"' "$CLASH_CONFIG_MIXIN"
    mkdir "$WORK_DIR/outside"
    ln -s "$WORK_DIR/outside" "$ui_dir"
    if _merge_config 2>/dev/null; then fail 'accepted an empty UI symlink'; fi
    [ -z "$(find "$WORK_DIR/outside" -mindepth 1 -print -quit)" ] || fail 'UI preparation followed a symlink'
    rm -- "$ui_dir"
    # 等锁时安装失败，恢复的旧 dist 可能是链接。持锁后必须重新判断。
    (
        real_lock=$(declare -f _ui_lock_acquire)
        eval "${real_lock/_ui_lock_acquire/_original_ui_lock}"
        _ui_lock_acquire() { _original_ui_lock && ln -s "$WORK_DIR/outside" "$ui_dir"; }
        if _merge_config 2>/dev/null; then fail 'accepted a symlink restored while waiting'; fi
    )
    [ -L "$ui_dir" ] && [ -z "$(find "$WORK_DIR/outside" -mindepth 1 -print -quit)" ] ||
        fail 'UI preparation followed a symlink restored while waiting for the lock'
    rm -- "$ui_dir"
    mkdir "$ui_dir"
    printf installed >"$ui_dir/index.html"
    _merge_config
    [ ! -e "$ui_dir/.clashctl-pending" ] && [ "$(<"$ui_dir/index.html")" = installed ] || fail 'existing UI changed'
)

# 老安装原有的 Mixin 不需要改写；严格 TUN 保留用户排除项，并放行链路本地地址。
(
    CLASH_CONFIG_MIXIN="$WORK_DIR/tun-mixin.yaml"
    CLASH_CONFIG_RUNTIME="$WORK_DIR/tun-runtime.yaml"
    cp -- "$REPO_DIR/resources/mixin.yaml.example" "$CLASH_CONFIG_MIXIN"
    "$TEST_YQ" -i '.tun.enable = true' "$CLASH_CONFIG_MIXIN"
    _merge_config
    assert_runtime '.dns.enable == true and .dns.listen == "127.0.0.1:1053"' 'fallback DNS is not local to this host'
    assert_runtime '.tun.strict-route == true and .tun.stack == "gvisor" and .tun.mtu == 1500 and (.tun.route-exclude-address | join(",")) == "fe80::/10"' 'strict TUN defaults changed'
    "$TEST_YQ" -i '.tun.route-exclude-address = ["10.0.0.0/8"]' "$CLASH_CONFIG_MIXIN"
    _merge_config
    assert_runtime '(.tun.route-exclude-address | join(",")) == "10.0.0.0/8,fe80::/10"' 'custom exclusions changed'
    "$TEST_YQ" -i '.tun.route-exclude-address += ["fe80::/10"]' "$CLASH_CONFIG_MIXIN"
    _merge_config
    assert_runtime '(.tun.route-exclude-address | length) == 2' 'duplicate DHCPv6 exclusion'
    "$TEST_YQ" -i '.tun.strict-route = false | del(.tun.route-exclude-address)' "$CLASH_CONFIG_MIXIN"
    _merge_config
    assert_runtime '(.tun | has("route-exclude-address") | not)' 'non-strict TUN received a route exclusion'

    # 共享代理端口不等于共享 DNS，用户显式设置的 DNS 则原样保留。
    "$TEST_YQ" -i '.allow-lan = true | .dns = {}' "$CLASH_CONFIG_MIXIN"
    _merge_config
    assert_runtime '.dns.listen == "127.0.0.1:1053"' 'allow-lan unexpectedly exposed fallback DNS'
    "$TEST_YQ" -i '.dns = {"enable": true, "listen": "192.0.2.1:5353"}' "$CLASH_CONFIG_MIXIN"
    _merge_config
    assert_runtime '.dns.listen == "192.0.2.1:5353" and (.dns | length) == 2' 'custom DNS settings changed'
    "$TEST_YQ" -i '.dns = {"enable": false}' "$CLASH_CONFIG_MIXIN"
    _merge_config
    assert_runtime '.dns.enable == false and (.dns | has("listen") | not)' 'explicitly disabled DNS was overridden'

    CLASH_CONFIG_BASE="$WORK_DIR/with-dns.yaml"
    "$TEST_YQ" -i 'del(.dns)' "$CLASH_CONFIG_MIXIN"
    printf 'proxies: [{name: example}]\ndns: {enable: true, listen: "[::1]:5353"}\n' >"$CLASH_CONFIG_BASE"
    _merge_config
    assert_runtime '.dns.listen == "[::1]:5353" and (.dns | length) == 2' 'subscription DNS settings changed'
)

# 独立端口为 0 表示关闭；仅回退该协议。缺少可用端口时保留当前终端代理。
(
    CLASH_CONFIG_RUNTIME="$WORK_DIR/ports.yaml"
    for row in '0 0 7890 7890' '0 7892 7890 7892' '7891 0 7891 7890'; do
        read -r http socks expected_http expected_socks <<<"$row"
        printf 'port: %s\nsocks-port: %s\nmixed-port: 7890\n' "$http" "$socks" >"$CLASH_CONFIG_RUNTIME"
        clashon || fail "on rejected independent ports $http/$socks"
        [ "$http_proxy" = "http://127.0.0.1:$expected_http" ] && [ "$https_proxy" = "$http_proxy" ] &&
            [ "$all_proxy" = "socks5h://127.0.0.1:$expected_socks" ] || fail "wrong exports for $http/$socks"
    done
    prior_http=$http_proxy prior_all=$all_proxy
    printf 'port: 0\nsocks-port: 0\nmixed-port: 0\n' >"$CLASH_CONFIG_RUNTIME"
    if clashon >"$WORK_DIR/result" 2>&1; then fail 'on accepted three disabled ports'; fi
    [ "$http_proxy" = "$prior_http" ] && [ "$all_proxy" = "$prior_all" ] || fail 'failed on changed proxy variables'
)

: >"$CLASH_CONFIG_BASE"
_merge_config >"$WORK_DIR/result" 2>&1 || fail 'empty base could not generate a direct runtime'
[ ! -s "$CLASH_CONFIG_BASE" ] || fail 'direct merge modified an empty base'
cmp -s -- "$WORK_DIR/metadata.before" "$CLASH_PROFILES_META" || fail 'direct merge changed subscription metadata'

# Mixin 的显式规则模式、自定义节点和端口仍优先，不被默认直连配置覆盖。
"$TEST_YQ" -i '.mode = "rule" | .mixed-port = 18080 | .secret = "local-secret" |
    .proxies.append = [{"name": "custom", "type": "http", "server": "127.0.0.1", "port": 18081}]' "$CLASH_CONFIG_MIXIN"
_merge_config >"$WORK_DIR/result" 2>&1 || fail 'custom Mixin could not run without a subscription'
assert_runtime '.mode == "rule" and .mixed-port == 18080 and .secret == "local-secret"' 'direct fallback overrode Mixin settings'
assert_runtime '(.proxies | length) == 1 and .proxies[0].name == "custom"' 'direct fallback dropped custom Mixin nodes'

# 从直连切换到真实订阅时，由订阅提供的模式、节点接管默认基础配置。
cp -- "$REPO_DIR/resources/mixin.yaml.example" "$CLASH_CONFIG_MIXIN"
_merge_config >"$WORK_DIR/result" 2>&1 || fail 'could not restore direct runtime before adding a subscription'
rm -f -- "$CLASH_CONFIG_BASE"
cp -- "$CLASH_CONFIG_RUNTIME" "$WORK_DIR/direct.before"
mkdir -p -- "$CLASH_PROFILES_DIR"
profile="$CLASH_PROFILES_DIR/example.yaml"
cat >"$profile" <<'EOF'
proxies:
  - name: example-node
    type: http
    server: 127.0.0.1
    port: 18082
proxy-groups:
  - name: example-group
    type: select
    proxies: [example-node]
rules:
  - MATCH,example-group
EOF
PROFILE_PATH=$profile "$TEST_YQ" -i '.profiles = [{"name": "example", "path": strenv(PROFILE_PATH), "url": "file://example"}]' "$CLASH_PROFILES_META"

# 原主配置不存在时，订阅应用失败也不能遗留主配置或破坏直连运行配置。
"$TEST_YQ" -i '.mode = "invalid"' "$CLASH_CONFIG_MIXIN"
if _sub_use_locked example >"$WORK_DIR/result" 2>&1; then
    fail 'subscription with an invalid Mixin was accepted'
fi
[ ! -e "$CLASH_CONFIG_BASE" ] || fail 'failed subscription created a base configuration'
cmp -s -- "$WORK_DIR/direct.before" "$CLASH_CONFIG_RUNTIME" || fail 'failed subscription replaced direct runtime'
[ -z "$("$TEST_YQ" '.use // ""' "$CLASH_PROFILES_META")" ] || fail 'failed subscription was selected'
cp -- "$REPO_DIR/resources/mixin.yaml.example" "$CLASH_CONFIG_MIXIN"

# 写入主配置失败时不能把直连回退当作订阅应用成功。
(
    cat() {
        [ "$*" != "$profile" ] || return 1
        command cat "$@"
    }
    if _sub_use_locked example >"$WORK_DIR/result" 2>&1; then
        fail 'subscription write failure was reported as success'
    fi
)
[ ! -e "$CLASH_CONFIG_BASE" ] || fail 'subscription write failure left a base configuration'
cmp -s -- "$WORK_DIR/direct.before" "$CLASH_CONFIG_RUNTIME" || fail 'subscription write failure replaced direct runtime'
[ -z "$("$TEST_YQ" '.use // ""' "$CLASH_PROFILES_META")" ] || fail 'unwritten subscription was selected'
_sub_use_locked example >"$WORK_DIR/result" 2>&1 || { cat "$WORK_DIR/result" >&2; fail 'valid subscription could not replace direct mode'; }
assert_runtime '.mode != "direct" and .proxies[0].name == "example-node"' 'subscription inherited the fallback direct mode'
[ "$("$TEST_YQ" '.use' "$CLASH_PROFILES_META")" = example ] || fail 'valid subscription was not selected'
cmp -s -- "$profile" "$CLASH_CONFIG_BASE" || fail 'valid subscription was not installed as the base'
cp -- "$CLASH_CONFIG_RUNTIME" "$WORK_DIR/runtime.before"
cp -- "$CLASH_CONFIG_MIXIN" "$WORK_DIR/mixin.before"

# 有已选订阅时丢失主配置、无效配置和错误元数据都不能悄悄变为直连。
rm -- "$CLASH_CONFIG_BASE"
assert_preserved 'selected subscription with a missing base'
: >"$CLASH_CONFIG_BASE"
assert_preserved 'selected subscription with an empty base'
printf '{}\n' >"$CLASH_CONFIG_BASE"
assert_preserved 'base without proxy nodes'
cp -- "$profile" "$CLASH_CONFIG_BASE"
"$TEST_YQ" -i '.mode = "invalid"' "$CLASH_CONFIG_BASE"
assert_preserved 'base rejected by the kernel'
rm -- "$CLASH_CONFIG_BASE"
for metadata in 'use: [' '[example]' 'use: {unexpected: object}'; do
    printf '%s\n' "$metadata" >"$CLASH_PROFILES_META"
    assert_preserved 'invalid subscription metadata'
done

# 合并器报错或内核拒绝合并结果时，原有效 runtime 完整保留。
cp -- "$WORK_DIR/metadata.before" "$CLASH_PROFILES_META"
printf 'rules: [\n' >"$CLASH_CONFIG_MIXIN"
assert_preserved 'malformed Mixin'
cp -- "$WORK_DIR/mixin.before" "$CLASH_CONFIG_MIXIN"
"$TEST_YQ" -i '.mode = "invalid"' "$CLASH_CONFIG_MIXIN"
assert_preserved 'merged configuration rejected by the kernel'
cp -- "$WORK_DIR/mixin.before" "$CLASH_CONFIG_MIXIN"
failing_yq() {
    if [ "${1:-}" = eval-all ]; then
        printf 'mode: direct\n'
        return 1
    fi
    "$TEST_YQ" "$@"
}
export BIN_YQ=failing_yq
assert_preserved 'merge command with valid partial output and a failure status'

printf 'no-subscription: ok\n'
