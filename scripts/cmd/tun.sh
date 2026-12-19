#!/usr/bin/env bash

# shellcheck disable=SC1091  # 独立 source（测试）时补载依赖；经 clashctl.sh 加载时已存在。
declare -F _clashctl_run_in_bash >/dev/null 2>&1 || . "${BASH_SOURCE[0]%/*}/../lib/shell.sh"

clashtun() {
    case "${1:-}" in
    -h | --help)
        tun_help
        return 0
        ;;
    esac
    if ! _clashctl_in_bash; then
        _clashctl_run_in_bash clashtun "$@"
        return
    fi
    [ "$#" -le 1 ] || { _ui_error '用法: clashctl tun [on|off]'; return 1; }
    case "${1:-}" in
    on)
        tunon
        ;;
    off)
        tunoff
        ;;
    '')
        tunstatus
        ;;
    *) _ui_error '用法: clashctl tun [on|off]'; return 1 ;;
    esac
}

tunoff() {
    local restart=true
    detect_service_manager
    if ! tunstatus &>/dev/null; then
        # 即使内核已停，也要清除下次启动会读取的设置。用户单元原本因 TUN 被跳过。
        _is_tun_enabled || "$BIN_YQ" -e '.tun.enable == true' "$CLASH_CONFIG_MIXIN" &>/dev/null || return 0
        [ "$service_manager" = systemd-user ] || service_is_active &>/dev/null || restart=false
    fi
    service_stop_checked >/dev/null || return 1
    "$BIN_YQ" -i '.tun.enable = false' "$CLASH_CONFIG_MIXIN" || return 1
    _merge_config || return 1
    if [ "$restart" = true ]; then
        service_start || return 1
        if tunstatus &>/dev/null; then
            _failcat "Tun 模式关闭失败"
            return 1
        fi
    fi
    _okcat "Tun 模式已关闭"
}

# 使用临时 Mixin 校验，避免在 SSH 保护或配置校验失败前停掉原服务。
_tun_prepare_start() (
    local stage
    umask 077
    [ -f "$CLASH_CONFIG_MIXIN" ] && [ ! -L "$CLASH_CONFIG_MIXIN" ] || {
        _errorcat '请检查 Mixin 文件，不能写入符号链接'
        return 1
    }
    stage=$(mktemp -d "${CLASH_CONFIG_MIXIN}.XXXXXX") || return 1
    trap 'command rm -rf -- "$stage"' EXIT
    trap 'exit 130' INT
    trap 'exit 143' TERM
    trap 'exit 129' HUP
    cp -p -- "$CLASH_CONFIG_MIXIN" "$stage/before" || return 1
    "$BIN_YQ" '.tun.enable = true' "$stage/before" >"$stage/mixin" || return 1
    _protect_ssh_route "$stage/mixin" || return 1
    CLASH_CONFIG_MIXIN=$stage/mixin _prepare_runtime_config "$stage/runtime" || return 1
    service_stop &>/dev/null || return 1
    trap '' INT TERM HUP
    _publish_mixin_change "$stage" || {
        [ "$?" -ne 2 ] || trap - EXIT
        return 1
    }
)

# 网卡和控制器可能晚于进程就绪，不能因一次探测失败就永久关闭自动重定向。
_tun_wait_active() {
    local delay
    for delay in 1 0.3 0.6 1; do
        sleep "$delay"
        tunstatus &>/dev/null && return 0
    done
    return 1
}

tunon() {
    tunstatus 2>/dev/null && return 0
    _tun_check_device_available || return 1
    _tun_prepare_start || return 1
    service_sudo_start || { _errorcat 'Tun 模式开启失败'; return 1; }
    if ! _tun_wait_active; then
        if [ "$CLASHCTL_KERNEL" != mihomo ] || ! "$BIN_YQ" -e '.tun.auto-redirect == true' "$CLASH_CONFIG_RUNTIME" &>/dev/null; then
            _errorcat 'Tun 模式开启失败，请检查代理内核日志'
            return 1
        fi
        "$BIN_YQ" -i '.tun.auto-redirect = false' "$CLASH_CONFIG_MIXIN" || return 1
        _merge_config || return 1
        service_sudo_stop || return 1
        service_sudo_start || return 1
        _tun_wait_active || { _errorcat 'Tun 模式开启失败，请检查代理内核日志'; return 1; }
        _ui_warn '已关闭 tun.auto-redirect 后重试成功'
    fi
    _okcat "Tun 模式已开启"
}

tun_help() {
    cat <<EOF

- 查看 Tun 状态
  clashctl tun

- 开启 Tun 模式
  clashctl tun on

- 关闭 Tun 模式
  clashctl tun off

EOF
}
