#!/usr/bin/env bash

clashon() {
    local _CLASHCTL_START_FROM_ON=1
    [ "$#" -le 1 ] || { _ui_fail '用法: clashctl on [--help]'; return 1; }
    case "${1:-}" in
    -h | --help)
        on_help
        return
        ;;
    '') clashstart || return ;;
    *) _ui_fail '用法: clashctl on [--help]'; return 1 ;;
    esac
    set_system_proxy || return 1
    _ui_ok_out "当前终端代理已启用"
}

on_help() {
    cat <<EOF

clashctl on - 启用当前终端代理，内核未运行时自动启动

Usage:
  clashctl on [OPTIONS]

Options:
  -h, --help  显示帮助信息

EOF
}

set_system_proxy() {
    local mixed_port http_port socks_port auth_base64 auth_prefix proxy_values
    proxy_values=$(
        "$BIN_YQ" \
            '[.mixed-port // "", .port // "", .socks-port // "", (.authentication[0] // "" | @base64)] | join("|")' \
            "$CLASH_CONFIG_RUNTIME"
    ) || {
        _ui_error '无法读取运行配置中的代理连接信息'
        return 1
    }
    IFS='|' read -r mixed_port http_port socks_port auth_base64 <<<"$proxy_values"
    auth_prefix=$(_proxy_auth_prefix "$auth_base64") || {
        _ui_error '无法读取运行配置中的代理认证信息'
        return 1
    }

    local bind_addr
    bind_addr=$(_get_bind_addr) || return 1
    if ! http_port=$(_resolve_proxy_port "$http_port" "$mixed_port") ||
        ! socks_port=$(_resolve_proxy_port "$socks_port" "$mixed_port"); then
        _ui_error '运行配置缺少可用的 HTTP 或 SOCKS 代理端口'
        return 1
    fi
    local http_proxy_addr="http://${auth_prefix}${bind_addr}:$http_port"
    local socks_proxy_addr="socks5h://${auth_prefix}${bind_addr}:$socks_port"
    local no_proxy_addr="localhost,127.0.0.1,::1"

    export http_proxy=$http_proxy_addr
    export HTTP_PROXY=$http_proxy

    export https_proxy=$http_proxy
    export HTTPS_PROXY=$https_proxy

    export all_proxy=$socks_proxy_addr
    export ALL_PROXY=$all_proxy

    export no_proxy=$no_proxy_addr
    export NO_PROXY=$no_proxy
    return 0
}

_dump_proxy_env_fish() {
    local v val
    for v in http_proxy HTTP_PROXY https_proxy HTTPS_PROXY all_proxy ALL_PROXY no_proxy NO_PROXY; do
        val=${!v}
        [ -z "$val" ] && continue
        val=${val//\\/\\\\}
        val=${val//\'/\\\'}
        printf "set -gx %s '%s'\n" "$v" "$val"
    done
}
