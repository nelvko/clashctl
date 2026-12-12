#!/usr/bin/env bash
# 真实订阅操作和 yq；分享链接不得进入下载器、转换器或诊断。
set -euo pipefail
. "${BASH_SOURCE[0]%/*}/lib/common.sh"
export CLASHCTL_HOME="$WORK_DIR/home" CLASHCTL_KERNEL=mihomo CLASHCTL_COLOR=never
. "$REPO_DIR/scripts/lib/common.sh"
. "$REPO_DIR/scripts/lib/config.sh"
. "$REPO_DIR/scripts/lib/convert.sh"
. "$REPO_DIR/scripts/lib/share.sh"
. "$REPO_DIR/scripts/lib/shell.sh"
. "$REPO_DIR/scripts/cmd/sub.sh"
BIN_YQ=${TEST_YQ:-yq}
mkdir -p "$CLASH_PROFILES_DIR" "$CLASH_RESOURCES_DIR"
cp "$REPO_DIR/resources/profiles.yaml" "$CLASH_PROFILES_META"
chmod 0644 "$CLASH_PROFILES_META"
printf 'mixed-port: 7890\n' >"$CLASH_CONFIG_MIXIN"
_download_raw_config() { touch "$WORK_DIR/network"; return 1; }
_download_convert_config() { touch "$WORK_DIR/converter"; return 1; }
_valid_config() {
    [ "${REJECT_NODE:-0}" = 0 ] || { echo 'redacted-test-secret' >&2; return 1; }
    "$BIN_YQ" -e '.proxies[0].server != null' "$1" >/dev/null
}
_tun_is_active() { return 1; }
service_stop() { :; }
service_start() { :; }
run() { clashsub "$@" >>"$WORK_DIR/output" 2>&1; }
reject() { if run "$@"; then fail 'bad share input accepted'; fi; }
check() { "$BIN_YQ" -e "$1" "$CLASH_CONFIG_RUNTIME" >/dev/null || fail "$2"; }
uuid=a90b7868-bc9e-470c-8888-aed1aed1f22a
vless="vless://$uuid@[2001:db8::5]:8443?security=tls&type=ws&host=host.example&path=%2Fa%3Fb%3Dc&sni=one.test#%E9%A6%99%E6%B8%AF%20VLESS"
hy2='hy2://user:secret%40pass%2B2+1@two.test/?sni=two.test&obfs=salamander&obfs-password=secret%3D%26#HY2'
run add --use --name first "$vless" || fail 'VLESS add and use failed'
check '.proxies[0].name == "香港 VLESS" and .proxies[0].server == "2001:db8::5" and .proxies[0].port == 8443' 'VLESS authority or label'
check '.proxies[0] | (.type == "vless" and .tls == true and .servername == "one.test" and (.ws-opts.path | @base64) == ("/a?b=c" | @base64) and .ws-opts.headers.Host == "host.example")' 'VLESS websocket settings'
check '.mode == "rule" and .rules[0] == "MATCH,自建节点" and .proxy-groups[0].proxies[0] == "香港 VLESS"' 'no selected outbound'
reject add "$vless"
# 同一个解析器覆盖 REALITY 空 short-id、gRPC 及带 + 的片段。
_sub_share_config "VLESS://$uuid@one.test:443?security=reality&fp=chrome&pbk=example&sid=&type=grpc&serviceName=echo#A+B" >"$WORK_DIR/node" || fail 'REALITY gRPC import failed'
"$BIN_YQ" -e '.proxies[0] | (.name == "A+B" and .reality-opts.public-key == "example" and .reality-opts.short-id == "" and .grpc-opts.grpc-service-name == "echo" and .client-fingerprint == "chrome")' "$WORK_DIR/node" >/dev/null || fail 'REALITY gRPC options'
_sub_share_config "vless://$uuid@one.test:443" >"$WORK_DIR/node" || fail 'VLESS without query failed'
"$BIN_YQ" -e '.proxies[0] | (.tls == false and .network == "tcp" and .name == "vless")' "$WORK_DIR/node" >/dev/null || fail 'plain VLESS defaults'
run add --raw <<<"$hy2" || fail 'Hysteria2 stdin import failed'
second=$("$BIN_YQ" '.profiles[1].name' "$CLASH_PROFILES_META")
[[ -n $second && $second != *secret* ]] || fail 'credential in default subscription name'
run use "$second" || fail 'HY2 use failed'
check '.proxies[0] | (.type == "hysteria2" and .password == "user:secret@pass+2+1" and .obfs-password == "secret=&" and .port == 443 and .skip-cert-verify == null)' 'HY2 parameters'
run update "$second" --url - <<<'hysteria2://secret@other.test:8444?sni=other.test#next' || fail 'HY2 replace failed'
check '.proxies[0].name == "next" and .proxies[0].port == 8444' 'replacement did not apply'
run update --all || fail 'share refresh failed'
run ls || fail 'subscription listing failed'
cp "$CLASH_CONFIG_RUNTIME" "$WORK_DIR/before"
cp "$CLASH_PROFILES_META" "$WORK_DIR/meta"
reject update "$second" --url "vless://$uuid@one.test:443?type=unknown"
reject add --convert 'hy2://secret@one.test'
reject add 'hy2://secret@server.test:99999'
reject add 'hy2://secret@server.test?obfs-password=bad%5'
reject add 'hysteria2://secret@server.test?bad=1'
reject add 'hy2://secret@server.test?insecure=0&insecure=1'
reject add 'hy2://secret@server.test#name%0Ainjection'
reject add 'hy2:secret@invalid.test'
reject add 'hy2+realm://secret@invalid.test/path'
reject add 'Hy2://secret@invalid.test?insecure=0&allowInsecure=1'
reject add 'hy2://secret@invalid.test?obfs=unknown'
reject add '  hy2://secret@invalid.test'
reject add "vless://$uuid@one.test:443?security=none&allowInsecure=true"
reject add "vless://$uuid@one.test:443?security=tls&pbk=wrong"
reject add "vless://$uuid@one.test:443?security=tls&type=tcp&path=%2F"
reject add "vless://bad@one.test:443"
reject add "vless://$uuid@one.test:443?security=reality"
reject add "vless://$uuid@one.test:443?security=unsupported"
CLASHCTL_KERNEL=clash reject add 'hy2://secret@wrong.test'
REJECT_NODE=1 reject add 'hy2://secret@invalid.test'
# 元数据尚未准备好就中断，不能留下含凭据的配置文件或临时副本。
(
    original_yq=$BIN_YQ
    interrupt_yq() {
        if [ "${PROFILE_NAME:-}" = interrupted ] && [ -n "${PROFILE_USERINFO+x}" ]; then kill -TERM "$BASHPID"; fi
        "$original_yq" "$@"
    }
    BIN_YQ=interrupt_yq
    rc=0
    run add -n interrupted 'hy2://secret@interrupt.test' || rc=$?
    assert_eq 143 "$rc" 'interrupted add status'
    assert_absent "$CLASH_PROFILES_DIR/interrupted.yaml" 'orphaned profile'
    [ -z "$(find "$CLASH_DATA_DIR" -name '*.update.*' -print -quit)" ] || fail 'temporary metadata left behind'
)
# 不跟随指向面板的目录链接，也不覆盖已有订阅。
mv "$CLASH_PROFILES_DIR" "$WORK_DIR/dist"
ln -s "$WORK_DIR/dist" "$CLASH_PROFILES_DIR"
reject add -n exposed 'hy2://secret@panel.test'
assert_absent "$WORK_DIR/dist/exposed.yaml" 'share profile in panel'
reject update "$second" --url 'hy2://secret@panel.test'
rm "$CLASH_PROFILES_DIR"
mv "$WORK_DIR/dist" "$CLASH_PROFILES_DIR"
reject add 'hy2://secret@invalid.test?unknown/sni=bad'
_sub_share_config 'hy2://demo@one.test#自建节点' >"$WORK_DIR/node" || fail 'same-name group'
"$BIN_YQ" -e '(.proxies[0].name != .proxy-groups[0].name) and (.proxies[0].name == .proxy-groups[0].proxies[0])' "$WORK_DIR/node" >/dev/null || fail 'ambiguous group name'
cmp "$WORK_DIR/before" "$CLASH_CONFIG_RUNTIME" || fail 'rejected input changed active runtime'
cmp "$WORK_DIR/meta" "$CLASH_PROFILES_META" || fail 'rejected input changed metadata'
for private in "$CLASH_PROFILES_META" "$CLASH_CONFIG_BASE" "$CLASH_CONFIG_RUNTIME" "$CLASH_PROFILES_DIR"/*; do
    assert_eq 600 "$(stat -c %a "$private")" 'share file permissions'
done
for item in "$WORK_DIR/network" "$WORK_DIR/converter" "$CLASH_CONFIG_DEBUG" "$CLASH_CONFIG_DEBUG_RAW"; do
    assert_absent "$item" 'share link escaped the local parser'
done
for item in "$WORK_DIR/output" "$CLASH_PROFILES_LOG"; do
    assert_not_contains "$item" 'secret' 'password disclosed'
    assert_not_contains "$item" "$uuid" 'uuid disclosed'
done
[ -z "$(find "$CLASHCTL_HOME" -name '.fetch.*' -print -quit)" ] || fail 'private work files left behind'
run add --name extra 'hy2://private@one.test?insecure=1' || fail 'explicit insecure flag'
assert_contains "$WORK_DIR/output" '跳过' 'missing insecure notice'
: >"$WORK_DIR/output"
run update extra --url - <<<'hysteria2://private@one.test?insecure=1' || fail 'insecure link update failed'
assert_contains "$WORK_DIR/output" '跳过' 'missing update notice'
assert_not_contains "$WORK_DIR/output" 'private' 'credential leaked on warning'
run del first || fail 'share deletion failed'
printf 'sub-share: ok\n'
