#!/usr/bin/env bash

# ── 术语约定（内部命名）───────────────────────────────────────
#   group   策略组：含 .all 成员列表的项（Selector/URLTest…）；用户可见称“策略组”
#   proxy   节点：无 .all 的叶子代理，可单独测速；用户可见称“节点”
#   member  组内节点：某策略组 .all 里的成员（本质仍是一个 proxy）
#   _node_  仅是本文件的模块前缀，不单独表示上述任何概念
# ─────────────────────────────────────────────────────────────

clashnode() {
    # node 使用 Bash 数组和关联数组；交给 Bash 子进程执行。
    if ! _clashctl_in_bash; then
        _clashctl_run_in_bash clashnode "$@"
        return
    fi

    case "${1:-}" in
    -h | --help | help)
        node_help
        return 0
        ;;
    esac

    # 停机时仍允许撤销失效的两跳配置。
    if [ "${1:-}" = chain ]; then
        shift
        _node_chain "$@"
        return
    fi

    service_is_active >&/dev/null || {
        _failcat "$CLASHCTL_KERNEL 未运行，请先执行 clashctl on"
        return 1
    }

    case "${1:-}" in
    ls | list)
        shift
        _node_list "$@"
        ;;
    delay)
        shift
        _node_delay "$@"
        ;;
    use)
        shift
        _node_use "$@"
        ;;
    -* | '')
        # 省略子命令或直接带选项 → 交互式切换；选项由 _node_use 自行解析
        _node_use "$@"
        ;;
    *)
        _errorcat "未知 node 子命令：$1"
        node_help
        return 1
        ;;
    esac
}

########################################
#            API 调用
########################################

_node_api_base() {
    # 只读已生效的监听地址。同一端口在不同回环地址上可属于不同进程。
    local addr host port part
    addr=$("$BIN_YQ" '.external-controller // ""' "$CLASH_CONFIG_RUNTIME") || return 1
    host=${addr%:*}
    port=${addr##*:}
    [[ $addr == *:* ]] && _valid_port "$port" || return 1
    case $host in
    '' | 0.0.0.0 | localhost) host=127.0.0.1 ;;
    '[::]' | '[::1]') host='[::1]' ;;
    *)
        [[ $host =~ ^127\.([0-9]{1,3})\.([0-9]{1,3})\.([0-9]{1,3})$ ]] || return 1
        for part in "${BASH_REMATCH[@]:1}"; do
            ((10#$part <= 255)) && [ "$part" = "$((10#$part))" ] || return 1
        done
        ;;
    esac
    printf 'http://%s:%s' "$host" "$((10#$port))"
}

# 统一 curl 封装：--noproxy '*' 避免走系统代理；secret 非空时带 Bearer
# 用法：_node_curl <METHOD> <PATH> [额外 curl 参数...]
_node_curl() {
    local method=$1 path=$2
    shift 2
    local secret base auth=()
    base=$(_node_api_base) || { _errorcat '请检查 external-controller 的本地监听地址和端口'; return 1; }
    secret=$(_get_secret) || return 1
    [ -n "$secret" ] && auth=(-H "Authorization: Bearer $secret")
    curl -q -s --noproxy '*' --max-time "${CLASHCTL_API_TIMEOUT:-10}" \
        -X "$method" "${auth[@]}" "${base}${path}" "$@"
}

_node_require_arg() {
    local opt=$1 value=${2-}
    [ -n "$value" ] || {
        _errorcat "选项 $opt 需要参数"
        return 1
    }
}

_node_default_delay_url() {
    printf '%s' "${CLASHCTL_NODE_DELAY_URL:-http://www.gstatic.com/generate_204}"
}

_node_default_delay_timeout() {
    printf '%s' "${CLASHCTL_NODE_DELAY_TIMEOUT:-5000}"
}

_node_validate_delay_url() {
    [ -n "$1" ] || {
        _errorcat "测速 URL 不能为空"
        return 1
    }
    [[ $1 =~ ^https?:// ]] || {
        _errorcat "测速 URL 需以 http:// 或 https:// 开头：$1"
        return 1
    }
}

_node_validate_delay_timeout() {
    [[ $1 =~ ^[1-9][0-9]*$ ]] || {
        _errorcat "测速超时时间必须为正整数毫秒：$1"
        return 1
    }
}

########################################
#            数据读取
########################################

# 列出所有"策略组"（含 .all 成员列表的项）：name <TAB> type <TAB> now
_node_groups() {
    _node_curl GET /proxies | "$BIN_YQ" -p json '
        .proxies | to_entries | .[]
        | select(.value.all != null)
        | [.key, .value.type, (.value.now // "")] | @tsv' 2>/dev/null
}

_node_proxy_rows() {
    "$BIN_YQ" -p json '
        .proxies | to_entries | .[]
        | select(.value.all == null)
        | [.key, .value.type] | @tsv' 2>/dev/null
}

# Mihomo 不把 provider 的成员放入 /proxies。Compatible 只映射已有节点和组。
_node_provider_proxies() {
    _node_curl GET /providers/proxies | "$BIN_YQ" -p json '
        .providers | to_entries | .[]
        | select(.value.vehicleType != "Compatible") | .key as $provider
        | .value.proxies[] | select(.all == null)
        | [.name, (.type // "—"), $provider] | @tsv' 2>/dev/null
}

# yq 的动态键也支持通配符，节点名里的 * 和 ? 必须按字面量匹配。
_node_item() {
    NODE_NAME=$1 "$BIN_YQ" -p json -o json -I=0 '
        (strenv(NODE_NAME) | @base64) as $id |
        .proxies | to_entries | .[] | select((.key | @base64) == $id) | .value' 2>/dev/null
}

_node_classify() {
    local item
    item=$(_node_curl GET /proxies | _node_item "$1")
    if [ -z "$item" ] || [ "$item" = null ]; then
        printf 'none'
    elif "$BIN_YQ" -p json -e '.all != null' <<<"$item" >/dev/null 2>&1; then
        printf 'group'
    else
        printf 'proxy'
    fi
}

# 某组的成员节点列表（每行一个）
_node_members() {
    _node_curl GET "/proxies/$(_urlencode "$1")" | "$BIN_YQ" -p json '.all // [] | .[]' 2>/dev/null
}

# 从一份组详情里读取当前节点和成员，写入调用方的 now 与 members。
_node_group() {
    local json=$1 name
    now='' members=()
    while IFS= read -r name; do
        [ -n "$name" ] && members+=("$name")
    done < <("$BIN_YQ" -p json '.all // [] | .[]' <<<"$json" 2>/dev/null)
    now=$("$BIN_YQ" -p json '.now // ""' <<<"$json" 2>/dev/null)
    # 没有成员时再区分空组和非策略组
    [ ${#members[@]} -gt 0 ] || "$BIN_YQ" -p json -e '.all' <<<"$json" >/dev/null 2>&1
}

# 读取策略组到调用方的 names、types、nows 数组，并算出列宽 namew、noww。
# nows 保留原始值，显示时再把空值换成 —。$1=selector 时只保留可手动切换的组。
_node_load_groups() {
    local filter=${1:-all} name type now shown=()
    names=() types=() nows=()
    while IFS=$'\t' read -r name type now; do
        [ "$filter" = selector ] && [ "$type" != Selector ] && continue
        names+=("$name")
        types+=("$type")
        nows+=("$now")
        shown+=("${now:-—}")
    done < <(_node_groups)
    namew=$(_max_width "${names[@]}")
    noww=$(_max_width "${shown[@]}")
}

# 一行 "组 → 当前节点  [类型]"，按列宽补齐；数据来自 _node_load_groups
_node_group_line() {
    printf '%s → %s  [%s]' \
        "$(_pad "${names[$1]}" "$namew")" \
        "$(_pad "${nows[$1]:-—}" "$noww")" \
        "${types[$1]}"
}

########################################
#            切换
########################################

# PUT /proxies/:group  body {"name":"<member>"}；204=成功 400=不可切换 404=组不存在
_node_apply() {
    local group=$1 member=$2 enc body code rc
    enc=$(_urlencode "$group")
    body=$(NODE=$member "$BIN_YQ" -n -o=json '{"name": strenv(NODE)}') # 安全构造 JSON，免手动转义
    code=$(_node_curl PUT "/proxies/$enc" \
        -H 'Content-Type: application/json' --data-binary "$body" \
        -o /dev/null -w '%{http_code}') || {
        rc=$?
        _failcat "切换失败：控制器请求失败（curl 退出码：$rc）"
        return 1
    }
    case $code in
    204) _okcat "已切换 [$group] → $member" ;;
    400) _failcat "切换失败：节点 [$member] 不在策略组 [$group] 内，或该组不可手动切换" ;;
    404) _failcat "切换失败：策略组 [$group] 不存在" ;;
    *) _failcat "切换失败：控制器返回 $code（检查内核是否运行 / secret 是否正确）" ;;
    esac
}

# 用调用方的局部变量接收公共参数，use 另设 with_delay，delay 另设 mode。
_node_parse_opts() {
    local cmd=$1
    shift
    url=$(_node_default_delay_url)
    timeout=$(_node_default_delay_timeout)
    args=()

    while [ $# -gt 0 ]; do
        case "$cmd:$1" in
        use:-g | use:--group | use:-p | use:--proxy | delay:-d | delay:--delay)
            _errorcat "未知选项：$1"
            return 1
            ;;
        esac
        case "$1" in
        -h | --help)
            help=true
            return 0
            ;;
        -d | --delay)
            with_delay=true
            ;;
        -g | --group)
            [ "$mode" = proxy ] && {
                _errorcat "-g/--group 与 -p/--proxy 不能同时使用"
                return 1
            }
            mode=group
            ;;
        -p | --proxy)
            [ "$mode" = group ] && {
                _errorcat "-g/--group 与 -p/--proxy 不能同时使用"
                return 1
            }
            mode=proxy
            ;;
        -u | --url)
            _node_require_arg "$1" "${2-}" || return 1
            url=$2
            shift
            ;;
        --url=*)
            url="${1#*=}"
            ;;
        -t | --timeout)
            _node_require_arg "$1" "${2-}" || return 1
            timeout=$2
            shift
            ;;
        --timeout=*)
            timeout="${1#*=}"
            ;;
        --)
            shift
            args+=("$@")
            break
            ;;
        -*)
            _errorcat "未知选项：$1"
            return 1
            ;;
        *)
            args+=("$1")
            ;;
        esac
        shift
    done
}

_node_use() {
    local with_delay=false url timeout args help=false
    _node_parse_opts use "$@" || return 1
    if [ "$help" = true ]; then
        cat <<EOF

Usage:
  clashctl node use [OPTIONS] [组] [节点]

切换策略组所选节点（名称需与 clashctl node ls / 组内节点一致）：
  - 不带参数：交互选择策略组与节点，默认不测速
  - 仅指定组：在该组内交互选择节点，默认不测速
  - 同时指定组与节点：直接切换

Options:
  -d, --delay              交互选择节点时显示实时延迟
  -u, --url <URL>          测速目标 URL（仅配合 -d 使用，默认: $(_node_default_delay_url)）
  -t, --timeout <毫秒>     单节点测速超时（仅配合 -d 使用，默认: $(_node_default_delay_timeout)）
  -h, --help               显示帮助信息

Examples:
  clashctl node use
  clashctl node use -d proxy
  clashctl node use proxy "香港 01"

EOF
        return 0
    fi

    set -- "${args[@]}"
    if [ "$with_delay" = true ]; then
        _node_validate_delay_url "$url" || return 1
        _node_validate_delay_timeout "$timeout" || return 1
    fi

    local group member
    case $# in
    0)
        group=$(_node_pick_group "请选择要切换的策略组：" selector) || return 1
        member=$(_node_pick_member "$group" "$with_delay" "$url" "$timeout") || return 1
        ;;
    1)
        group=$1
        member=$(_node_pick_member "$group" "$with_delay" "$url" "$timeout") || return 1
        ;;
    2)
        group=$1
        member=$2
        ;;
    *)
        _errorcat "用法：clashctl node use [-d] [-u URL] [-t 毫秒] [组] [节点]"
        return 1
        ;;
    esac
    _node_apply "$group" "$member"
}

########################################
#            列表
########################################

_node_list() {
    case "${1:-}" in
    -h | --help)
        cat <<EOF

Usage:
  clashctl node ls [组]

不带参数：列出所有策略组、类型与当前选中节点。
指定组名：列出该组的成员节点（* 为当前选中）。

EOF
        return 0
        ;;
    esac
    [ $# -gt 1 ] && {
        _errorcat "用法：clashctl node ls [组]"
        return 1
    }
    [ $# -eq 1 ] && {
        _node_list_members "$1"
        return
    }

    local names=() types=() nows=() namew noww i
    _node_load_groups
    [ ${#names[@]} -eq 0 ] && {
        _failcat "未获取到策略组（内核是否运行？）"
        return 1
    }
    for i in "${!names[@]}"; do
        printf '  %s\n' "$(_node_group_line "$i")"
    done
    return 0
}

# 列出某策略组的成员节点（* 标当前选中）；成员类型仅叶子节点可知，否则显示 —
_node_list_members() {
    local group=$1 now members=() name type proxies
    # 策略组、当前选择和节点类型都取自同一份控制器快照。
    proxies=$(_node_curl GET /proxies)
    _node_group "$(_node_item "$group" <<<"$proxies")" || {
        _failcat "策略组 [$group] 不存在"
        return 1
    }
    [ ${#members[@]} -eq 0 ] && {
        _failcat "策略组 [$group] 无可用节点"
        return 1
    }

    declare -A member_types=()
    while IFS=$'\t' read -r name type; do
        [ -n "$name" ] && member_types["$name"]=$type
    done < <(_node_proxy_rows <<<"$proxies")

    local i namew marker
    namew=$(_max_width "${members[@]}")
    for i in "${!members[@]}"; do
        marker=' '
        [ "${members[$i]}" = "$now" ] && marker='*'
        printf '  %s %s  [%s]\n' \
            "$marker" \
            "$(_pad "${members[$i]}" "$namew")" \
            "${member_types[${members[$i]}]:-—}"
    done
    return 0
}

########################################
#            交互式选择
########################################

# 交互选组，选中的组名输出到 stdout，菜单打到 stderr
# $1: 提示语  $2: 过滤（selector=仅可切换组 / all=全部，默认 all）
_node_pick_group() {
    local prompt=$1 filter=${2:-all}
    local names=() types=() nows=() namew noww i
    _node_load_groups "$filter"

    [ ${#names[@]} -eq 0 ] && {
        if [ "$filter" = selector ]; then
            _errorcat "无可手动切换的策略组（Selector）"
        else
            _errorcat "未获取到策略组（内核是否运行？）"
        fi
        return 1
    }
    # 仅一个组时自动选中
    [ ${#names[@]} -eq 1 ] && {
        printf '%s\n' "${names[0]}"
        return 0
    }

    if _has_fzf; then
        local preview_dir member count
        preview_dir=$(_pick_preview_dir)
        if [ -n "$preview_dir" ]; then
            for i in "${!names[@]}"; do
                {
                    printf '策略组\n'
                    printf '  名称：%s\n' "${names[$i]}"
                    printf '  类型：%s\n' "${types[$i]}"
                    printf '  当前：%s\n' "${nows[$i]:-—}"
                    printf '\n节点\n'
                    count=0
                    while IFS= read -r member; do
                        [ -z "$member" ] && continue
                        ((count += 1))
                        if [ "$member" = "${nows[$i]}" ]; then
                            printf '  * %s\n' "$member"
                        else
                            printf '    %s\n' "$member"
                        fi
                        [ "$count" -ge 60 ] && {
                            printf '    ...\n'
                            break
                        }
                    done < <(_node_members "${names[$i]}")
                    [ "$count" -gt 0 ] || printf '  —\n'
                } >"$preview_dir/$((i + 1))"
            done
        fi
        for i in "${!names[@]}"; do
            printf '%s\t%s\t%s\n' "$((i + 1))" "${names[$i]}" "$(_node_group_line "$i")"
        done | _pick_fzf "$prompt" '选择策略组，Enter 确认，Esc 退出' "$preview_dir"
        return
    fi

    _hint_fzf

    # 与 ls 一致：[序号] 名字 → 当前节点 [type]，按显示宽度对齐
    local idxw=${#names[@]}
    idxw=${#idxw} # 序号位数；[n] 整体左对齐补齐到 idxw+2
    for i in "${!names[@]}"; do
        printf '  %-*s %s\n' $((idxw + 2)) "[$((i + 1))]" "$(_node_group_line "$i")" >&2
    done
    _pick_read "$prompt" "${names[@]}"
}

_node_pick_proxy() {
    local prompt=$1
    local names=() types=() name type i
    declare -A seen=()
    while IFS=$'\t' read -r name type _; do
        [ -n "$name" ] && [ -z "${seen[$name]:-}" ] || continue
        seen["$name"]=1
        names+=("$name")
        types+=("$type")
    done < <(
        if [ "${2:-}" = chain ]; then
            _node_chain_rows "${3:-}"
        else
            _node_curl GET /proxies | _node_proxy_rows
            _node_provider_proxies
        fi
    )

    [ ${#names[@]} -eq 0 ] && {
        if [ "${2:-}" = chain ]; then
            _errorcat '没有可选的静态节点，请检查订阅或先撤销已有链路'
        else
            _errorcat "未获取到可测速的节点"
        fi
        return 1
    }

    if _has_fzf; then
        local preview_dir namew
        namew=$(_max_width "${names[@]}")
        preview_dir=$(_pick_preview_dir)
        if [ -n "$preview_dir" ]; then
            for i in "${!names[@]}"; do
                {
                    printf '节点\n'
                    printf '  名称：%s\n' "${names[$i]}"
                    printf '  类型：%s\n' "${types[$i]}"
                } >"$preview_dir/$((i + 1))"
            done
        fi
        for i in "${!names[@]}"; do
            printf '%s\t%s\t%s  [%s]\n' \
                "$((i + 1))" \
                "${names[$i]}" \
                "$(_pad "${names[$i]}" "$namew")" \
                "${types[$i]}"
        done | _pick_fzf "$prompt" '选择节点，Enter 确认，Esc 退出' "$preview_dir"
        return
    fi

    _hint_fzf

    local idxw=${#names[@]}
    idxw=${#idxw}
    for i in "${!names[@]}"; do
        printf '  %-*s %s  [%s]\n' $((idxw + 2)) "[$((i + 1))]" "${names[$i]}" "${types[$i]}" >&2
    done
    _pick_read "$prompt" "${names[@]}"
}

# 交互选组内节点，选中的节点名输出到 stdout，菜单打到 stderr（* 标记当前）
_node_pick_member() {
    local group=$1 with_delay=$2 url=$3 timeout=$4
    local json now members=() labels=() name type delay i marker namew=0 delayw=0
    json=$(_node_curl GET "/proxies/$(_urlencode "$group")")
    if ! _node_group "$json" || [ ${#members[@]} -eq 0 ]; then
        _errorcat "策略组 [$group] 无可用节点"
        return 1
    fi

    if [ "$with_delay" = true ]; then
        _ui_step "正在测速 [$group]（可能需要数秒）..."
        declare -A delays=()
        while IFS=$'\t' read -r name delay; do
            [ -n "$name" ] && delays["$name"]=$delay
        done < <(_node_delay_rows "$group" "$url" "$timeout" "${members[@]}")
        for i in "${!members[@]}"; do
            labels+=("$(_node_delay_label "${delays[${members[$i]}]:-}")")
        done
        namew=$(_max_width "${members[@]}")
        delayw=$(_max_width "${labels[@]}")
    fi

    if _has_fzf; then
        declare -A proxy_types=()
        while IFS=$'\t' read -r name type; do
            [ -n "$name" ] && proxy_types["$name"]=$type
        done < <(_node_curl GET /proxies | _node_proxy_rows)

        local preview_dir
        preview_dir=$(_pick_preview_dir)
        if [ -n "$preview_dir" ]; then
            for i in "${!members[@]}"; do
                {
                    printf '节点\n'
                    printf '  名称：%s\n' "${members[$i]}"
                    printf '  策略组：%s\n' "$group"
                    printf '  类型：%s\n' "${proxy_types[${members[$i]}]:-—}"
                    if [ "${members[$i]}" = "$now" ]; then
                        printf '  状态：当前选中\n'
                    else
                        printf '  状态：可切换\n'
                    fi
                    if [ "$with_delay" = true ]; then
                        printf '  延迟：%s\n' "${labels[$i]}"
                    fi
                } >"$preview_dir/$((i + 1))"
            done
        fi

        for i in "${!members[@]}"; do
            marker=' '
            [ "${members[$i]}" = "$now" ] && marker='*'
            printf '%s\t%s\t%s %s\n' "$((i + 1))" "${members[$i]}" "$marker" "$(_node_member_cell "$i")"
        done | _pick_fzf "${group} > " '* 表示当前节点；Enter 切换，Esc 退出' "$preview_dir" --ansi
        return
    fi

    _hint_fzf

    local idxw=${#members[@]}
    idxw=${#idxw} # 序号位数；[n] 整体左对齐补齐到 idxw+2，使括号紧凑且名字列对齐
    for i in "${!members[@]}"; do
        marker=' '
        [ "${members[$i]}" = "$now" ] && marker='*'
        printf '%s %-*s %s\n' "$marker" $((idxw + 2)) "[$((i + 1))]" "$(_node_member_cell "$i")" >&2
    done
    _pick_read '请选择要切换到的节点（* 为当前）：' "${members[@]}"
}

# 交互菜单里的节点列，可选显示右对齐的延迟。
_node_member_cell() {
    local i=$1
    if [ "$with_delay" = true ]; then
        printf '%s  %*s%s' \
            "$(_pad "${members[$i]}" "$namew")" \
            $((delayw - $(_dispwidth "${labels[$i]}"))) '' \
            "$(_node_delay_color "${labels[$i]}")"
    else
        printf '%s' "${members[$i]}"
    fi
}

########################################
#            延迟测速
########################################

# 读取 stdin 的 "name<TAB>delay" 行，按延迟升序着色输出（超时排末尾）
_node_print_delays() {
    local name delay
    while IFS=$'\t' read -r name delay; do
        if [[ "$delay" =~ ^[0-9]+$ ]] && [ "$delay" -gt 0 ]; then
            printf '%010d\t%s\t%s\n' "$delay" "$name" "$delay"
        else
            printf '%010d\t%s\t%s\n' 9999999999 "$name" "$(_node_delay_label "$delay")"
        fi
    done | sort -n | {
        local disp text
        while IFS=$'\t' read -r _ name disp; do
            if [ "$disp" = failed ]; then
                text=$(printf '  ✗ %-26s 失败' "$name")
            elif [ "$disp" = timeout ]; then
                text=$(printf '  ✗ %-26s 超时' "$name")
            else
                text=$(printf '  ● %-26s %sms' "$name" "$disp")
            fi
            # fd1 会随调用方重定向，因此按实际输出目标判定颜色。
            if _ui_color_enabled 1; then
                printf '\033[38;2;%sm%s\033[0m\n' "$(_node_delay_rgb "$disp")" "$text"
            else
                printf '%s\n' "$text"
            fi
        done
    }
}

_node_delay_label() {
    local delay=$1
    if [[ "$delay" =~ ^[0-9]+$ ]] && [ "$delay" -gt 0 ]; then
        printf '%sms' "$delay"
    elif [ "$delay" = failed ]; then
        printf 'failed'
    else
        printf 'timeout'
    fi
}

_node_delay_rgb() {
    local delay=$1
    if ! [[ "$delay" =~ ^[0-9]+$ ]] || [ "$delay" -le 0 ]; then
        printf '249;47;96'
    elif [ "$delay" -lt 200 ]; then
        printf '38;222;129'
    elif [ "$delay" -lt 500 ]; then
        printf '254;211;48'
    else
        printf '253;121;168'
    fi
}

_node_delay_color() {
    printf '\033[38;2;%sm%s\033[0m' "$(_node_delay_rgb "${1%ms}")" "$1"
}

# 主路径：GET /group/:name/delay 返回 {name:ms}；按组成员补全超时项
_node_delay_primary() {
    local group=$1 body=$2
    local name delay
    declare -A delays=()
    while IFS=$'\t' read -r name delay; do
        delays["$name"]=$delay
    done < <("$BIN_YQ" -p json 'to_entries | .[] | [.key, .value] | @tsv' <<<"$body" 2>/dev/null)

    {
        while IFS= read -r name; do
            [ -z "$name" ] && continue
            printf '%s\t%s\n' "$name" "${delays[$name]:-}"
        done < <(_node_members "$group")
    } | _node_print_delays
}

_node_delay_one() {
    local name=$1 qs=$2 provider=${3:-} enc endpoint resp code delay
    enc=$(_urlencode "$name")
    endpoint="/proxies/$enc/delay"
    if [ -n "$provider" ]; then
        endpoint="/providers/proxies/$(_urlencode "$provider")/$enc/healthcheck"
    fi
    resp=$(_node_curl GET "$endpoint?$qs" -w $'\n%{http_code}') || {
        _errorcat '节点测速请求失败，请检查内核控制器'
        return 1
    }
    code=${resp##*$'\n'}
    case $code in
    200)
        delay=$("$BIN_YQ" -e -p json '.delay | select(tag == "!!int" and . > 0)' <<<"${resp%$'\n'*}" 2>/dev/null) || {
            _errorcat '节点测速响应无效'
            return 1
        }
        ;;
    504) delay='' ;;
    404) _errorcat '节点或测速接口不存在（HTTP 404），请尝试按组测速'; return 1 ;;
    503) _errorcat '节点测速失败（HTTP 503），请用 clashctl log 核对连接、认证和 TLS 握手错误'; return 1 ;;
    [0-9][0-9][0-9]) _errorcat "节点测速失败（HTTP $code），请检查内核日志"; return 1 ;;
    *) _errorcat '节点测速响应无效'; return 1 ;;
    esac
    printf '%s\t%s\n' "$name" "$delay"
}

_node_delay_member_rows() {
    local url=$1 timeout=$2
    shift 2
    local members=("$@") name
    local qs concurrency active=0
    qs="timeout=${timeout}&url=$(_urlencode "$url")"
    concurrency=${CLASHCTL_NODE_DELAY_CONCURRENCY:-8}
    [[ "$concurrency" =~ ^[0-9]+$ ]] || concurrency=8
    ((concurrency < 1)) && concurrency=1

    {
        for name in "${members[@]}"; do
            { _node_delay_one "$name" "$qs" 2>/dev/null || printf '%s\tfailed\n' "$name"; } &
            ((active += 1))
            if ((active >= concurrency)); then
                wait
                active=0
            fi
        done
        wait
    }
}

_node_delay_rows() {
    local group=$1 url=$2 timeout=$3
    shift 3
    local members=("$@")
    local enc qs resp code body name delay
    enc=$(_urlencode "$group")
    qs="timeout=${timeout}&url=$(_urlencode "$url")"
    resp=$(_node_curl GET "/group/$enc/delay?$qs" -w $'\n%{http_code}')
    code=${resp##*$'\n'}
    body=${resp%$'\n'*}

    if [ "$code" = 200 ]; then
        declare -A delays=()
        while IFS=$'\t' read -r name delay; do
            [ -n "$name" ] && delays["$name"]=$delay
        done < <("$BIN_YQ" -p json 'to_entries | .[] | [.key, .value] | @tsv' <<<"$body" 2>/dev/null)

        for name in "${members[@]}"; do
            printf '%s\t%s\n' "$name" "${delays[$name]:-}"
        done
        return 0
    fi

    _node_delay_member_rows "$url" "$timeout" "${members[@]}"
}

# 回退路径：并发 GET /proxies/:proxy/delay（旧内核无 /group 端点时）
_node_delay_fallback() {
    local group=$1 url=$2 timeout=$3
    local members=() name
    while IFS= read -r name; do
        [ -n "$name" ] && members+=("$name")
    done < <(_node_members "$group")

    [ ${#members[@]} -eq 0 ] && {
        _failcat "策略组 [$group] 无节点或不存在"
        return 1
    }

    _node_delay_member_rows "$url" "$timeout" "${members[@]}" | _node_print_delays
}

_node_delay_group() {
    local group=$1 url=$2 timeout=$3
    local enc qs resp code body
    enc=$(_urlencode "$group")
    qs="timeout=${timeout}&url=$(_urlencode "$url")"

    _ui_emit_fd 1 step "正在测速策略组 [$group]（可能需要数秒）..."
    resp=$(_node_curl GET "/group/$enc/delay?$qs" -w $'\n%{http_code}')
    code=${resp##*$'\n'}
    body=${resp%$'\n'*}

    case "$code" in
    200) _node_delay_primary "$group" "$body" ;;
    *) _node_delay_fallback "$group" "$url" "$timeout" ;; # 旧内核无 /group 端点：回退逐节点
    esac
}

_node_delay() {
    local url timeout args mode=auto help=false
    _node_parse_opts delay "$@" || return 1
    if [ "$help" = true ]; then
        cat <<EOF

Usage:
  clashctl node delay [OPTIONS] [名称]

对策略组或单个节点做延迟测速（单位 ms）：
  - 不指定名称：交互选择策略组并测速
  - 裸名称：优先按策略组测速，找不到策略组时按节点测速
  - -g, --group：强制按策略组测速
  - -p, --proxy：强制按节点测速

Options:
  -g, --group               强制把名称当策略组测速
  -p, --proxy               强制把名称当单个节点测速
  -u, --url <URL>           测速目标 URL（默认: $(_node_default_delay_url)）
  -t, --timeout <毫秒>      单节点测速超时（默认: $(_node_default_delay_timeout)）
  -h, --help                显示帮助信息

Examples:
  clashctl node delay
  clashctl node delay -p "香港 01"
  clashctl node delay -t 8000 -g PROXY

可选环境变量（.env）：
  CLASHCTL_NODE_DELAY_URL      测速目标 URL（默认 http://www.gstatic.com/generate_204）
  CLASHCTL_NODE_DELAY_TIMEOUT  单节点超时毫秒（默认 5000）
  CLASHCTL_NODE_DELAY_CONCURRENCY  旧内核 fallback 并发数（默认 8）

EOF
        return 0
    fi

    _node_validate_delay_url "$url" || return 1
    _node_validate_delay_timeout "$timeout" || return 1

    set -- "${args[@]}"
    local target=${1:-}
    [ $# -gt 1 ] && {
        _errorcat "用法：clashctl node delay [-g|-p] [-u URL] [-t 毫秒] [名称]"
        return 1
    }

    if [ -z "$target" ]; then
        if [ "$mode" = proxy ]; then
            target=$(_node_pick_proxy "请选择要测速的节点：") || return 1
        else
            target=$(_node_pick_group "请选择要测速的策略组：" all) || return 1
            mode=group
        fi
    fi

    local kind=$mode name source provider=''
    [ "$mode" = group ] || kind=$(_node_classify "$target")
    if [ "$kind" = group ] && [ "$mode" != proxy ]; then
        _node_delay_group "$target" "$url" "$timeout"
        return
    fi
    # 裸名称优先匹配组；-p 允许指定与策略组同名的 provider 节点。
    if [ "$kind" != proxy ]; then
        while IFS=$'\t' read -r name _ source; do
            [ "$name" = "$target" ] && [ -n "$source" ] || continue
            if [ -n "$provider" ]; then
                _errorcat "多个代理提供者包含同名节点 [$target]，请用 clashctl node delay -g <组名> 按组测速"
                return 1
            fi
            provider=$source
        done < <(_node_provider_proxies)
        if [ -z "$provider" ]; then
            if [ "$mode" = proxy ]; then
                _failcat "节点 [$target] 不存在"
            else
                _errorcat "未找到策略组或节点：$target"
            fi
            return 1
        fi
    fi
    _ui_emit_fd 1 step "正在测速节点 [$target]..."
    local row
    row=$(_node_delay_one "$target" "timeout=${timeout}&url=$(_urlencode "$url")" "$provider") || return 1
    _node_print_delays <<<"$row"
}

########################################
#            帮助
########################################

node_help() {
    cat <<EOF

clashctl node - 节点切换与延迟测速

Usage:
  clashctl node [use 选项...]
  clashctl node COMMAND [选项...]

不指定 COMMAND 时进入交互式节点切换（等价于 node use）。
选项由各子命令自行解析，需写在子命令之后。

Commands:
  use                     交互/直接切换节点（默认命令）
  chain [入口 出口]       配置两跳代理，--off 撤销，--show 查看
  list, ls [组]           不带参数列出策略组；带组名列出该组成员
  delay                   延迟测速

Options:
  -h, --help              显示帮助信息

Help:
  clashctl node COMMAND -h    查看各子命令选项（-d/-u/-t/-g/-p 等）

EOF
}
