#!/usr/bin/env bash
# TUN 状态归属与同名网卡冲突；不调用宿主网络或服务。
set -euo pipefail
REPO_DIR=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/.." && pwd -P)
WORK_DIR=$(mktemp -d)
trap 'rm -rf -- "$WORK_DIR"' EXIT
export CLASHCTL_HOME="$WORK_DIR/home"
mkdir -p "$CLASHCTL_HOME/"{scripts,bin,data}
cp -r "$REPO_DIR/scripts/"{lib,cmd} "$CLASHCTL_HOME/scripts/"
printf '1\n' >"$CLASHCTL_HOME/.clashctl-format"
printf 'CLASHCTL_KERNEL=mihomo\nINIT_TYPE=nohup\n' >"$CLASHCTL_HOME/.env"
printf 'tun: {enable: false, device: ct-test}\n' >"$CLASHCTL_HOME/data/runtime.yaml"
cp "$CLASHCTL_HOME/data/runtime.yaml" "$CLASHCTL_HOME/data/mixin.yaml"
cat >"$CLASHCTL_HOME/scripts/lib/zz-test.sh" <<'EOF'
_operation_lock_base() { printf '%s\n' "$CLASHCTL_HOME/data"; }
_require_base_config() { :; }
_is_root() { [ ! -f "$CLASHCTL_HOME/regular-user" ]; }
service_is_active() { [ -f "$CLASHCTL_HOME/running" ]; }
service_main_pid() { [ ! -f "$CLASHCTL_HOME/no-main-pid" ] && service_is_active && printf '999\n'; }
_tun_api_state() {
    [ ! -f "$CLASHCTL_HOME/api-unavailable" ] || return 1
    if [ -f "$CLASHCTL_HOME/owned" ]; then printf 'true\tct-test\n'; else printf 'false\tct-test\n'; fi
}
_tun_pid_owns_device() {
    _is_root || return 2
    [ -f "$CLASHCTL_HOME/owned" ] && [ ! -f "$CLASHCTL_HOME/foreign-owner" ]
}
ip() {
    [ "$1" != -o ] || shift
    [ "$1 $2 $3 $4" = 'link show dev ct-test' ] || return 1
    [ -f "$CLASHCTL_HOME/device" ] || return 1
    if [ -f "$CLASHCTL_HOME/link-down" ]; then
        printf '7: ct-test: <POINTOPOINT> state DOWN\n'
    elif [ -f "$CLASHCTL_HOME/no-carrier" ]; then
        printf '7: ct-test: <NO-CARRIER,POINTOPOINT,UP> state DOWN\n'
    else
        printf '7: ct-test: <POINTOPOINT,UP,LOWER_UP> state UNKNOWN\n'
    fi
}
# 外部网卡冲突时应在修改配置和停止服务之前返回。
service_stop() { printf 'stop\n' >>"$CLASHCTL_HOME/calls"; return 1; }
_merge_config() { printf 'merge\n' >>"$CLASHCTL_HOME/calls"; return 1; }
service_sudo_start() { printf 'start\n' >>"$CLASHCTL_HOME/calls"; return 1; }
EOF
# shellcheck source=/dev/null
. "$CLASHCTL_HOME/scripts/cmd/clashctl.sh"
fail() { printf 'FAIL: %s\n' "$*" >&2; exit 1; }
expect_off() {
    local rc=0
    clashctl tun >"$WORK_DIR/output" 2>&1 || rc=$?
    [ "$rc" -eq 1 ] && grep -q 'Tun 状态：关闭' "$WORK_DIR/output" || fail "$1"
}

touch "$CLASHCTL_HOME/device"
expect_off 'stopped kernel accepted a foreign persistent interface'
clashctl tun on >"$WORK_DIR/output" 2>&1 && fail 'foreign interface enabled TUN'
grep -q 'Tun 网卡 ct-test 已存在' "$WORK_DIR/output" || fail 'foreign interface conflict was not reported'
[ ! -e "$CLASHCTL_HOME/calls" ] || fail 'foreign interface caused configuration or service changes'
touch "$CLASHCTL_HOME/running"
expect_off 'disabled running kernel accepted a foreign interface'
touch "$CLASHCTL_HOME/owned" "$CLASHCTL_HOME/foreign-owner"
expect_off 'kernel API overrode conflicting device ownership'
rm -- "$CLASHCTL_HOME/foreign-owner"
clashctl tun >/dev/null || fail 'owned interface was not active'
touch "$CLASHCTL_HOME/link-down"
expect_off 'DOWN interface was active'
rm -- "$CLASHCTL_HOME/link-down"
touch "$CLASHCTL_HOME/no-main-pid"
expect_off 'root accepted an interface without a verified process'
rm -- "$CLASHCTL_HOME/no-main-pid"
touch "$CLASHCTL_HOME/regular-user"
clashctl tun >/dev/null || fail 'unprivileged status did not use the kernel API'
touch "$CLASHCTL_HOME/no-carrier"
expect_off 'unprivileged status accepted an interface without carrier'
rm -- "$CLASHCTL_HOME/no-carrier"
touch "$CLASHCTL_HOME/api-unavailable"
expect_off 'unprivileged status accepted unavailable ownership and API'
rm -- "$CLASHCTL_HOME/regular-user"
printf 'tun: {enable: true, device: ct-test}\n' >"$CLASH_CONFIG_RUNTIME"
clashctl tun >/dev/null || fail 'verified root ownership required a working API'
rm -- "$CLASHCTL_HOME/api-unavailable"

# Bash/Zsh/Fish 的公开入口都应报告本次安装的网卡。
for shell in bash zsh fish; do
    case $shell in
    zsh) args=(-f -c); probe='. "$CLASHCTL_HOME/scripts/cmd/clashctl.sh"; clashctl tun' ;;
    fish) args=(--no-config -c); probe='source "$CLASHCTL_HOME/scripts/cmd/clashctl.fish"; clashctl tun' ;;
    *) args=(-c); probe='. "$CLASHCTL_HOME/scripts/cmd/clashctl.sh"; clashctl tun' ;;
    esac
    "$shell" "${args[@]}" "$probe" >/dev/null || fail "$shell status entry failed"
done

# 内核已经停止，不能因为网卡不在而保留下次启动的 TUN 配置。
(
    probes=0
    tunstatus() { probes=$((probes+1)); [ "$probes" -ge 3 ]; }
    _tun_check_device_available() { :; }
    _tun_prepare_start() { :; }
    service_sudo_start() { :; }
    service_sudo_stop() { fail 'restarted TUN while the controller was still coming up'; }
    sleep() { :; }
    "$BIN_YQ" -i '.tun.auto-redirect = true' "$CLASH_CONFIG_MIXIN"
    tunon >/dev/null || fail 'transient readiness failure was fatal'
    "$BIN_YQ" -e '.tun.auto-redirect == true' "$CLASH_CONFIG_MIXIN" >/dev/null || fail 'transient delay disabled auto-redirect'
)
(
    rm -f "$CLASHCTL_HOME/owned" "$CLASHCTL_HOME/device"
    printf 'tun: {enable: false, strict-route: true}\nipv6: false\n' >"$CLASH_CONFIG_MIXIN"
    cp "$CLASH_CONFIG_MIXIN" "$CLASH_CONFIG_RUNTIME"
    . "$REPO_DIR/scripts/lib/config.sh"
    _valid_config() { :; }
    export SSH_CONNECTION='2001:db8::1 55555 2001:db8::2 22'
    clashctl tun on >"$WORK_DIR/output" 2>&1 && fail 'unsafe IPv6 SSH activation succeeded'
    grep -q 'IPv6 SSH' "$WORK_DIR/output" || fail 'missing IPv6 SSH warning'
    [ ! -e "$CLASHCTL_HOME/calls" ] || fail 'IPv6 SSH guard stopped the service'
    for file in "$CLASH_CONFIG_MIXIN" "$CLASH_CONFIG_RUNTIME"; do
        "$BIN_YQ" -e '.tun.enable == false' "$file" >/dev/null || fail 'rejected TUN config persisted'
    done
    "$BIN_YQ" -i '.tun.enable = true' "$CLASH_CONFIG_MIXIN"
    if _merge_config >"$WORK_DIR/output" 2>&1; then fail 'update bypassed IPv6 SSH protection'; fi
    "$BIN_YQ" -e '.tun.enable == false' "$CLASH_CONFIG_RUNTIME" >/dev/null || fail 'unsafe runtime published'
    SSH_CONNECTION='192.0.2.1 55555 192.0.2.2 22' _merge_config || fail 'IPv4 SSH was blocked'
    "$BIN_YQ" -e '.ipv6 == false' "$CLASH_CONFIG_RUNTIME" >/dev/null || fail 'explicit IPv6 setting lost'
    "$BIN_YQ" -e '.tun.route-exclude-address | any_c(. == "192.0.2.1/32")' "$CLASH_CONFIG_RUNTIME" >/dev/null || fail 'IPv4 SSH peer was not excluded from TUN'
    "$BIN_YQ" -e '.tun.route-exclude-address | any_c(. == "192.0.2.2/32")' "$CLASH_CONFIG_RUNTIME" >/dev/null || fail 'IPv4 SSH management address was not excluded from TUN'
    "$BIN_YQ" -i '.tun.auto-route = false' "$CLASH_CONFIG_MIXIN"
    _merge_config || fail 'manual routing was blocked'
    "$BIN_YQ" -i '.tun.auto-route = true | .ipv6 = true | .tun.inet6-address = []' "$CLASH_CONFIG_MIXIN"
    if _merge_config >"$WORK_DIR/output" 2>&1; then fail 'empty TUN IPv6 prefix bypassed SSH protection'; fi
    "$BIN_YQ" -i '.tun.strict-route = false' "$CLASH_CONFIG_MIXIN"
    _merge_config || fail 'non-strict TUN was blocked'
)
(
    . "$REPO_DIR/scripts/lib/config.sh"
    _valid_config() { :; }
    unset SSH_CLIENT SSH_CONNECTION
    printf 'tun: {enable: false}\n' >"$CLASH_CONFIG_MIXIN"
    cp "$CLASH_CONFIG_MIXIN" "$CLASH_CONFIG_RUNTIME"
    cp "$CLASH_CONFIG_RUNTIME" "$WORK_DIR/saved"
    service_stop() {
        cmp -s "$CLASH_CONFIG_RUNTIME" "$WORK_DIR/saved" || touch "$WORK_DIR/premature"
        printf 'mixed-port: 8999\n' >>"$CLASH_CONFIG_MIXIN"
    }
    if _tun_prepare_start >"$WORK_DIR/output" 2>&1; then fail 'overwrote simultaneous Mixin edit'; fi
    [ ! -e "$WORK_DIR/premature" ] || fail 'published TUN runtime before service stopped'
    grep -q '8999' "$CLASH_CONFIG_MIXIN" || fail 'lost concurrent edit'
    service_stop() { kill -TERM "$BASHPID"; }
    if _tun_prepare_start >"$WORK_DIR/output" 2>&1; then fail 'interrupted prepare succeeded'; fi
    cmp -s "$CLASH_CONFIG_RUNTIME" "$WORK_DIR/saved" || fail 'interruption left TUN runtime enabled'
    service_stop() { :; }
    _publish_runtime_config() { return 1; }
    cp "$CLASH_CONFIG_MIXIN" "$WORK_DIR/saved-mixin"
    if _tun_prepare_start >"$WORK_DIR/output" 2>&1; then fail 'publication failure was ignored'; fi
    cmp -s "$CLASH_CONFIG_MIXIN" "$WORK_DIR/saved-mixin" || fail 'failed runtime publication changed Mixin'
    _publish_runtime_config() {
        printf 'secret: changed-by-another-editor\n' >>"$CLASH_CONFIG_MIXIN"
        return 1
    }
    if _tun_prepare_start >"$WORK_DIR/output" 2>&1; then fail 'concurrent edit was ignored'; fi
    grep -q changed-by-another-editor "$CLASH_CONFIG_MIXIN" || fail 'rollback lost a concurrent edit'
    backup=$(find "$CLASHCTL_HOME/data" -name before -print -quit)
    [ -n "$backup" ] && cmp -s "$backup" "$WORK_DIR/saved-mixin" || fail 'missing rollback backup'
    grep -Fq "$backup" "$WORK_DIR/output" || fail 'rollback omitted backup location'
    cmp -s "$CLASH_CONFIG_RUNTIME" "$WORK_DIR/saved" || fail 'failed change published a new runtime'
)
rm -f "$CLASHCTL_HOME/running" "$CLASHCTL_HOME/owned"
service_start() { printf 'start\n' >>"$CLASHCTL_HOME/calls"; return 1; }
service_sudo_stop() { printf 'sudo-stop\n' >>"$CLASHCTL_HOME/calls"; return 1; }
_merge_config() { cp "$CLASH_CONFIG_MIXIN" "$CLASH_CONFIG_RUNTIME"; }
detect_service_manager() { service_manager=$backend; }
for backend in systemd nohup; do
    printf 'tun: {enable: true, device: ct-test}\n' >"$CLASH_CONFIG_MIXIN"
    cp "$CLASH_CONFIG_MIXIN" "$CLASH_CONFIG_RUNTIME"
    clashctl tun off >"$WORK_DIR/output" 2>&1 || fail "$backend could not clear saved TUN"
    for saved in "$CLASH_CONFIG_MIXIN" "$CLASH_CONFIG_RUNTIME"; do
        "$BIN_YQ" -e '.tun.enable == false and .tun.device == "ct-test"' "$saved" >/dev/null ||
            fail "$backend left TUN enabled in $saved"
    done
    "$BIN_YQ" -i '.tun.enable = true' "$CLASH_CONFIG_MIXIN"
    clashctl tun off >"$WORK_DIR/output" 2>&1 || fail "$backend could not clear pending TUN"
    "$BIN_YQ" -e '.tun.enable == false' "$CLASH_CONFIG_MIXIN" >/dev/null || fail "$backend left pending TUN enabled"
    [ ! -e "$CLASHCTL_HOME/calls" ] || fail "$backend changed a stopped service"
done
printf 'tun-status: ok\n'
