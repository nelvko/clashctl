#!/usr/bin/env bash

# 提供者和策略组的成员由内核动态决定。这里只列出可按原名写回的静态代理。
_node_chain_rows() {
    OMIT=$1 "$BIN_YQ" '
        .proxies[] | select(.name != "GLOBAL" and .server != null and (.dialer-proxy // "") == "" and
          (.name | tostring | @base64) != (strenv(OMIT) | @base64)) |
        [.name, .type] | @tsv' "$CLASH_CONFIG_RUNTIME"
}

_node_chain_profile() {
    local current path
    [ -f "$CLASH_PROFILES_META" ] || return 0
    current=$(_sub_current) || return 1
    [ -n "$current" ] || return 0
    path=$(_sub_get "$current" path) && [ -n "$path" ] || return 1
    printf '%s' "$path"
}

_node_chain() {
    local entry exit_node profile answer
    case "${1:-}" in
    -h | --help)
        cat <<'EOF'
clashctl node chain [入口 出口]
clashctl node chain --show
clashctl node chain --off

在同一订阅中依次选择两个静态节点，访问出口的连接会先经过入口。
只改变出口的拨号路径，不改变规则和策略组的选择。每次保留一条链路。
EOF
        return 0 ;;
    --show)
        [ "$#" -eq 1 ] || return 1
        profile=$(_node_chain_profile) || return 1
        PROFILE=$profile "$BIN_YQ" '
            .proxies.chain |
            with(select(. != null);
                .label = .entry + " → " + .exit |
                with(select((.profile | @base64) != (strenv(PROFILE) | @base64)); .label += "（其他订阅）")
            ) | .label // "尚未配置两跳代理"' "$CLASH_CONFIG_MIXIN"
        return ;;
    --off)
        [ "$#" -eq 1 ] || return 1
        _with_profiles_lock _node_chain_apply '' '' ''
        return ;;
    --) shift ;;
    esac
    [ "$CLASHCTL_KERNEL" = mihomo ] || { _errorcat '两跳代理需要 Mihomo'; return 1; }
    service_is_active &>/dev/null || { _errorcat '请先执行 clashctl on'; return 1; }
    profile=$(_node_chain_profile) || return 1
    case $# in
    0)
        entry=$(_node_pick_proxy '选择入口节点：' chain) || return 1
        exit_node=$(_node_pick_proxy '选择出口节点：' chain "$entry") || return 1
        printf '应用两跳代理 [%s → %s]？[y/N] ' "$entry" "$exit_node" >&2
        read -r answer && [[ $answer == [Yy] ]] || return 1
        ;;
    2) entry=$1 exit_node=$2 ;;
    *) _errorcat '用法：clashctl node chain [入口 出口]'; return 1 ;;
    esac
    if [ -z "$entry" ] || [ -z "$exit_node" ] || [ "$entry" = "$exit_node" ] ||
        [[ $entry$exit_node == *[[:cntrl:]]* ]]; then
        _errorcat '请选择两个不同的静态节点'
        return 1
    fi
    _with_profiles_lock _node_chain_apply "$entry" "$exit_node" "$profile"
}

# 用空对象让内核重读启动时指定的运行文件，不把配置内容或凭据发给控制器。
_node_chain_reload() {
    local code
    code=$(_node_curl PUT /configs -H 'Content-Type: application/json' -d '{}' -o /dev/null -w '%{http_code}') &&
        [ "$code" = 204 ]
}

_node_chain_apply() (
    local entry=$1 exit_node=$2 profile=$3 stage active=false rc=0 current present previous=''
    umask 077
    [ -f "$CLASH_CONFIG_MIXIN" ] && [ ! -L "$CLASH_CONFIG_MIXIN" ] &&
        [ ! -L "$CLASH_CONFIG_RUNTIME" ] || { _errorcat '请检查 Mixin 和运行配置文件'; return 1; }
    stage=$(mktemp -d "${CLASH_CONFIG_MIXIN}.XXXXXX") || return 1
    trap 'command rm -rf -- "$stage"' EXIT
    trap 'exit 130' INT
    trap 'exit 143' TERM
    trap 'exit 129' HUP
    cp -p -- "$CLASH_CONFIG_MIXIN" "$stage/before" || return 1
    if service_is_active &>/dev/null; then
        active=true
        previous=$stage/restore/runtime
        mkdir "$stage/restore" && cp -p -- "$CLASH_CONFIG_RUNTIME" "$previous" || return 1
    fi
    if [ -n "$entry" ]; then
        current=$(_node_chain_profile) && [ "$current" = "$profile" ] && [ "$active" = true ] ||
            { _errorcat '订阅或服务已变更，请重新选择'; return 1; }
        ENTRY=$entry OUT=$exit_node PROFILE=$profile "$BIN_YQ" '
            .proxies.chain = {"entry":strenv(ENTRY),"exit":strenv(OUT),"profile":strenv(PROFILE)}
        ' "$stage/before" >"$stage/mixin" || return 1
    else
        present=$("$BIN_YQ" '.proxies.chain != null' "$stage/before") || return 1
        [ "$present" = true ] ||
            { _ui_info '尚未配置两跳代理'; return 0; }
        "$BIN_YQ" 'del(.proxies.chain)' "$stage/before" >"$stage/mixin" || return 1
    fi
    CLASH_CONFIG_MIXIN=$stage/mixin _prepare_runtime_config "$stage/runtime" || return 1
    if [ "$active" = true ]; then
        cp -p -- "$stage/mixin" "$stage/restore/before" &&
            cp -p -- "$stage/before" "$stage/restore/mixin" &&
            cp -p -- "$stage/runtime" "$stage/next" || return 1
    fi
    trap '' INT TERM HUP
    _publish_mixin_change "$stage" "$previous" || rc=$?
    [ "$rc" -ne 2 ] || trap - EXIT
    [ "$rc" -eq 0 ] || return 1
    if [ "$active" = true ] && ! CLASH_CONFIG_RUNTIME=$previous _node_chain_reload; then
        if ! _publish_mixin_change "$stage/restore" "$stage/next"; then
            trap - EXIT
            _errorcat "重载失败，未能还原配置。请检查备份 $stage"
        elif _node_chain_reload; then
            _errorcat '重载失败，已恢复原配置'
        else
            _errorcat '已还原文件，无法确认内核状态，请检查服务后重新启动'
        fi
        return 1
    fi
    if [ -n "$entry" ]; then
        _okcat "已设置 [$entry → $exit_node]，请确认规则或策略组选中出口"
    else
        _okcat '已撤销两跳代理'
    fi
)
