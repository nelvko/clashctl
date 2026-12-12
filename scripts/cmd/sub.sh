#!/usr/bin/env bash

# shellcheck disable=SC1091  # 独立 source（测试）时补载依赖；经 clashctl.sh 加载时已存在。
declare -F _clashctl_run_in_bash >/dev/null 2>&1 || . "${BASH_SOURCE[0]%/*}/../lib/shell.sh"

# ── 术语约定 ──────────────────────────────────────────────────
#   name    订阅名称：用户可见/输入的唯一键，允许中文/emoji/空格
#   path    该订阅在磁盘上的配置文件路径（权威来源，文件名已安全化）
#   use     顶层字段，记录当前生效订阅的 name
#   _sub_   本文件模块前缀
# ─────────────────────────────────────────────────────────────

clashsub() {
    case "${1:-}" in
    -h | --help)
        sub_help
        return 0
        ;;
    esac

    # 订阅命令使用 Bash 数组及文件描述符语法；交给 Bash 子进程执行。
    if ! _clashctl_in_bash; then
        _clashctl_run_in_bash clashsub "$@"
        return
    fi


    case "${1:-}" in
    add)
        shift
        sub_add "$@"
        ;;
    del | delete)
        shift
        _sub_del "$@"
        ;;
    list | ls)
        shift
        _sub_list "$@"
        ;;
    '')
        # 裸命令：交互终端直接进选择器（选中即切换），管道/脚本下输出表格
        if [ -t 0 ] && [ -t 1 ]; then
            _sub_use
        else
            _sub_list
        fi
        ;;
    use)
        shift
        _sub_use "$@"
        ;;
    update)
        shift
        _sub_update "$@"
        ;;
    rename)
        shift
        _sub_rename "$@"
        ;;
    log)
        shift
        _sub_log "$@"
        ;;
    *)
        sub_help
        ;;
    esac
}

########################################
#            元数据读取
########################################

# yq 的 == 把右侧的 ? 和 * 当作通配符。比较编码后的值，使名称和 URL 只匹配字面量。
_SUB_SELECT_PROFILE='select((.name | tostring | @base64) == (strenv(PROFILE_NAME) | @base64))'

# 订阅是否存在
_sub_has() {
    PROFILE_NAME=$1 "$BIN_YQ" -e ".profiles // [] | .[] | $_SUB_SELECT_PROFILE | .name" \
        "$CLASH_PROFILES_META" >/dev/null 2>&1
}

# 取某订阅的字段（field ∈ path|url|updated），不存在则输出空串
_sub_get() {
    PROFILE_NAME=$1 "$BIN_YQ" ".profiles // [] | .[] | $_SUB_SELECT_PROFILE | .$2 // \"\"" \
        "$CLASH_PROFILES_META" 2>/dev/null
}

# 逐行输出全部订阅名称（保持文件内顺序）
_sub_names() {
    "$BIN_YQ" '.profiles // [] | .[] | .name' "$CLASH_PROFILES_META" 2>/dev/null
}

# 一次性输出全部订阅字段（TSV：name<TAB>url<TAB>updated<TAB>userinfo，单次 yq）
_sub_rows() {
    "$BIN_YQ" '.profiles // [] | .[] | [.name, (.url // ""), (.updated // ""), (.userinfo // "")] | @tsv' \
        "$CLASH_PROFILES_META" 2>/dev/null
}

# 一次性载入全部订阅到全局并行数组（list/pick 共用，替代逐订阅×逐字段的 _sub_get）：
#   _SUB_NAMES/_SUB_URLS/_SUB_UPDS/_SUB_UIS   展示字段（分享链接隐藏凭据）
#   _SUB_TRAFFICS/_SUB_EXPIRES                 由 userinfo 派生的展示列
#   _SUB_CUR                                   当前生效订阅名
# 只取数不渲染，展示形态由调用方决定。
_sub_load() {
    _SUB_NAMES=() _SUB_URLS=() _SUB_UPDS=() _SUB_UIS=()
    _SUB_TRAFFICS=() _SUB_EXPIRES=()
    _SUB_CUR=$(_sub_current)

    local name url upd ui tf ex
    while IFS=$'\t' read -r name url upd ui; do
        [ -z "$name" ] && continue
        _SUB_NAMES+=("$name")
        if _sub_is_share "$url"; then url="${url%%:*}://[已隐藏]"; fi
        _SUB_URLS+=("$url")
        _SUB_UPDS+=("$upd")
        _SUB_UIS+=("$ui")
        IFS=$'\t' read -r tf ex < <(_userinfo_display "$ui")
        _SUB_TRAFFICS+=("$tf")
        _SUB_EXPIRES+=("$ex")
    done < <(_sub_rows)
}

# 当前生效订阅的 name
_sub_current() {
    "$BIN_YQ" '.use // "" | tostring' "$CLASH_PROFILES_META" 2>/dev/null
}

# url 是否已存在
_sub_url_exists() {
    PROFILE_URL=$1 "$BIN_YQ" -e '(.profiles // []) | any_c((.url | tostring | @base64) == (strenv(PROFILE_URL) | @base64))' \
        "$CLASH_PROFILES_META" >/dev/null 2>&1
}

_logging_sub() {
    printf '%s %s\n' "$(date +"%Y-%m-%d %H:%M:%S")" "$1" >>"$CLASH_PROFILES_LOG"
}

########################################
#            并发互斥
########################################
# 串行化所有订阅写操作（含 cron 自动更新）：交互与下载在锁外完成，
# 仅把“改元数据 + 落盘”的临界区放进锁内。加锁实现内部禁止再调用本函数
# （临界区之间改用 _xxx_locked 内层函数组合），以免自我死锁。
# 使用原子 mkdir 取得锁；独立子 shell 负责退出时清理，不改变调用方的 trap。
# .d 后缀避开旧版本可能保留的 profiles.lock 普通文件。
_with_profiles_lock() (
    if ! declare -F _directory_lock_acquire >/dev/null 2>&1; then
        local lock_lib_dir
        lock_lib_dir=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/../lib" && pwd -P) || return 1
        # shellcheck source=scripts/lib/operation-lock.sh
        . "$lock_lib_dir/operation-lock.sh" || return 1
    fi

    local lock_dir="${CLASH_PROFILES_LOCK}.d" lock_pid='' lock_token='' rc=0
    # 先设置清理：取锁过程收到信号时，由共享实现先完成所有者记录再退出。
    trap 'trap "" HUP INT TERM; _directory_lock_release "$lock_dir" "${lock_pid:-${_DIRECTORY_LOCK_PID:-}}" "${lock_token:-${_DIRECTORY_LOCK_TOKEN:-}}"' EXIT
    trap 'exit 130' INT
    trap 'exit 143' TERM
    trap 'exit 129' HUP
    _directory_lock_acquire "$lock_dir" 60 || rc=$?
    if [ "$rc" -ne 0 ]; then
        if [ "$rc" -eq 1 ]; then
            _errorcat "另一订阅操作正在进行（可能是定时更新），请稍后再试"
        else
            _errorcat "无法安全创建订阅操作锁，本次未修改订阅"
        fi
        _directory_lock_report "$lock_dir"
        return 1
    fi
    lock_pid=$_DIRECTORY_LOCK_PID
    lock_token=$_DIRECTORY_LOCK_TOKEN
    "$@"
)

_sub_is_share() {
    [[ ${1,,} =~ ^[[:space:]]*(vless|hy2|hysteria2)([+][[:alnum:].-]+)?: ]]
}

_sub_warn_insecure_share() {
    if _sub_is_share "$1" && "$BIN_YQ" -e '.proxies[0].skip-cert-verify == true' "$_SUB_DL_FILE" &>/dev/null; then
        _ui_warn '分享链接显式跳过了节点的证书校验'
    fi
}

# 下载并校验订阅到独立的临时工作文件（mktemp，避免固定路径的并发互踩）。
#   用法：_sub_download <url> <strategy(auto|raw|convert)>
#     auto    下载；原生且有效则直用，否则回退 subconverter 转换（默认）
#     raw     仅下载，绝不转换（校验失败即失败）
#     convert 始终经 subconverter 转换
#   返回：0 表示已下载且通过内核校验；非 0 表示失败。
# 成功后：_SUB_DL_FILE 指向校验过的工作文件。
# 失败后：产物落到 last-failed.*（供排障），
#   _SUB_DL_DEBUG_HINT 指向已保留调试产物的多行提示（供报错展示）
_sub_download() {
    local url=$1 strategy=${2:-auto}
    local work err_log rc line
    _SUB_DL_FILE=''
    _SUB_DL_DEBUG_HINT=''
    FETCH_USERINFO='' # 由 _download_raw_config 在成功时填充（机场流量信息）
    FETCH_FILENAME='' # 由 _download_raw_config 在成功时填充（content-disposition 文件名）

    # 分享链接即凭据，不能回退到下载器或转换器，也不保留失败产物。
    if _sub_is_share "$url"; then
        _sub_check_store || { _SUB_DL_DEBUG_HINT='请检查订阅目录和元数据文件'; return 1; }
        work=$(mktemp "${CLASH_DATA_DIR}/.fetch.XXXXXX") || { _SUB_DL_DEBUG_HINT='无法创建节点临时文件'; return 1; }
        if [ "${CLASHCTL_KERNEL:-mihomo}" != mihomo ] || [ "$strategy" = convert ]; then
            _SUB_DL_DEBUG_HINT='本地节点链接仅适用于 Mihomo，不能使用 --convert'
        elif _sub_share_config "$url" >"$work" 2>/dev/null &&
            _valid_config "$work" >/dev/null 2>&1 && _has_proxy_nodes "$work"; then
            _SUB_DL_FILE=$work
            return 0
        else
            _SUB_DL_DEBUG_HINT='节点分享链接无效或包含不支持的参数，请检查协议、地址、凭据和传输方式'
        fi
        /usr/bin/rm -f -- "$work"
        return 1
    fi
    work=$(mktemp "${CLASH_RESOURCES_DIR}/.fetch.XXXXXX") || {
        _errorcat "无法创建临时文件：$CLASH_RESOURCES_DIR"
        return 1
    }
    err_log=$(mktemp -- "$work.err.XXXXXX") || {
        /usr/bin/rm -f -- "$work"
        _errorcat '无法创建订阅下载日志'
        return 1
    }

    case $strategy in
    convert)
        {
            _download_convert_config "$work" "$url" &&
                _normalize_sub_config "$work" &&
                _valid_config "$work" &&
                _valid_sub_nodes "$work"
        } 2>"$err_log"
        ;;
    raw) _download_config "$work" "$url" false 2>"$err_log" ;;
    *) _download_config "$work" "$url" true 2>"$err_log" ;;
    esac
    rc=$?
    # 保留添加订阅时的诊断，不回显下载器或转换器打印的原始链接。
    while IFS= read -r line || [ -n "$line" ]; do
        printf '%s\n' "${line//"$url"/[订阅链接]}" >&2
    done <"$err_log"
    /usr/bin/rm -f "$err_log"

    [ "$rc" -eq 0 ] && {
        _SUB_DL_FILE=$work
        /usr/bin/rm -f "${work}.raw" # 转换成功遗留的原始订阅，无需保留
        return 0
    }

    # 失败：保留调试产物到稳定路径，并按实际存在的文件拼装提示
    local hint='' converted=false
    { [ "$strategy" = convert ] || [ -f "${work}.raw" ]; } && converted=true
    if [ -s "$work" ]; then
        /bin/mv -f "$work" "$CLASH_CONFIG_DEBUG"
        hint="待检配置：$CLASH_CONFIG_DEBUG"
    else
        /usr/bin/rm -f "$work"
    fi
    [ -f "${work}.raw" ] && {
        /bin/mv -f "${work}.raw" "$CLASH_CONFIG_DEBUG_RAW"
        hint="${hint:+$hint
}原始订阅：$CLASH_CONFIG_DEBUG_RAW"
    }
    [ "$converted" = true ] && hint="${hint:+$hint
}转换日志：$BIN_SUBCONVERTER_LOG"
    _SUB_DL_DEBUG_HINT=$hint
    return "$rc"
}

########################################
#            名称与文件工具
########################################

# 从订阅链接派生默认名称（取 host；file:// → local）
_sub_default_name() {
    local url=$1 host
    if _sub_is_share "$url"; then
        printf '%s' "${url%%:*}"
        return
    fi
    case $url in
    file://*) host=local ;;
    *)
        host=${url#*://}
        host=${host%%/*}
        host=${host%%\?*}
        host=${host%%:*}
        ;;
    esac
    [ -z "$host" ] && host=sub
    printf '%s' "$host"
}

# 清洗 content-disposition 文件名为可用订阅名（保留中文等 Unicode）：
# 去扩展名、路径分隔符与控制字符、首尾空白；非法（空/以 - 开头）则输出空串
_sub_sanitize_name() {
    local s=$1
    s=${s%.*}      # 去最后一个扩展名，如 .yaml/.txt
    s=${s//\//_}   # 路径分隔符 → _
    s=$(printf '%s' "$s" | tr -d '\000-\037\177')
    s="${s#"${s%%[![:space:]]*}"}" # 去前导空白
    s="${s%"${s##*[![:space:]]}"}" # 去尾随空白
    case $s in -*) s='' ;; esac
    printf '%s' "$s"
}

# 基于 base 生成未占用的名称（冲突则追加 -2/-3…）
_sub_unique_name() {
    local base=$1 name=$1 n=1
    while _sub_has "$name"; do
        n=$((n + 1))
        name="${base}-${n}"
    done
    printf '%s' "$name"
}

# 校验用户提供的名称
_sub_validate_name() {
    local name=$1
    [ -z "$name" ] && {
        _errorcat "订阅名称不能为空"
        return 1
    }
    case $name in
    -*)
        _errorcat "订阅名称不能以 - 开头：$name"
        return 1
        ;;
    esac
    return 0
}

# 缓存可能被手动清理。只要记录还在，原路径就不能分配给另一条订阅。
_sub_other_paths() {
    PROFILE_NAME=$1 "$BIN_YQ" '
        .profiles // [] | .[] |
        select((.name | tostring | @base64) != (strenv(PROFILE_NAME) | @base64)) |
        .path // ""
    ' "$CLASH_PROFILES_META"
}

_sub_path_taken() {
    local path=$1 other
    while IFS= read -r other; do
        [ -n "$other" ] || continue
        if [ "$path" = "$other" ] || [ "$path" -ef "$other" ] ||
            { [ "${path##*/}" = "${other##*/}" ] && [ "${path%/*}" -ef "${other%/*}" ]; }; then
            return 0
        fi
    done <<<"$2"
    return 1
}

# 由名称派生安全的磁盘文件路径（非 [A-Za-z0-9._-] → _，冲突追加 -2/-3…）
_sub_filename() {
    local name=$1 safe path reserved chain_path n=1
    reserved=$(_sub_other_paths "$name") || return 1
    # 删除订阅后仍可能留有两跳设置，新建的同名订阅不能继承这条链路。
    if [ -s "${CLASH_CONFIG_MIXIN:-}" ]; then
        chain_path=$("$BIN_YQ" '.proxies.chain.profile // ""' "$CLASH_CONFIG_MIXIN") || return 1
        reserved+=$'\n'"$chain_path"
    fi
    safe=$(printf '%s' "$name" | tr -c 'A-Za-z0-9._-' '_')
    [ -z "$safe" ] && safe=sub
    path="${CLASH_PROFILES_DIR}/${safe}.yaml"
    while [ -e "$path" ] || [ -L "$path" ] || _sub_path_taken "$path" "$reserved"; do
        n=$((n + 1))
        path="${CLASH_PROFILES_DIR}/${safe}-${n}.yaml"
    done
    printf '%s' "$path"
}

########################################
#            交互式选择
########################################

_sub_has_fzf() {
    command -v fzf >&/dev/null && [ -t 0 ]
}

_sub_hint_fzf() {
    [ "${_SUB_FZF_HINT_SHOWN:-false}" = true ] && return 0
    [ -t 0 ] || return 0
    command -v fzf >&/dev/null && return 0

    _SUB_FZF_HINT_SHOWN=true
    _ui_info '未检测到 fzf，已使用编号选择；安装 fzf 可启用搜索式选择界面。'
}

# 交互选择一个订阅：选中的 name 输出到 stdout，菜单打到 stderr。
# fzf 可用则用 fzf（列表行内嵌流量/到期，链接在 preview），否则数字菜单回退。
_sub_pick() {
    local prompt=$1
    _sub_load

    [ ${#_SUB_NAMES[@]} -eq 0 ] && {
        _errorcat "当前无可用订阅，请先添加订阅"
        return 1
    }
    # 即使只有 1 个订阅也进入选择界面：use 会重启内核、del 为破坏性操作，
    # 需用户明确确认，不做隐式自动选择。

    local i w namew=0 trafw=0 expw=0
    for i in "${!_SUB_NAMES[@]}"; do
        w=$(_dispwidth "${_SUB_NAMES[$i]}")
        ((w > namew)) && namew=$w
        w=$(_dispwidth "${_SUB_TRAFFICS[$i]}")
        ((w > trafw)) && trafw=$w
        w=$(_dispwidth "${_SUB_EXPIRES[$i]}")
        ((w > expw)) && expw=$w
    done

    # 列标题行（与数据行同宽对齐），fzf 与编号菜单共用
    local col_header
    col_header="$(_pad '名称' "$namew")  $(_pad '流量' "$trafw")  到期"

    local marker
    if _sub_has_fzf; then
        local selected status preview_dir preview_args=()
        preview_dir=$(mktemp -d "${TMPDIR:-/tmp}/clashsub-preview.XXXXXX" 2>/dev/null)
        if [ -n "$preview_dir" ]; then
            # fzf 在其子 shell 中展开 {1} 与 $SUB_FZF_PREVIEW_DIR，故此处刻意用单引号
            # shellcheck disable=SC2016
            preview_args=(--preview 'cat "$SUB_FZF_PREVIEW_DIR"/{1}' --preview-window='right:45%:wrap')
            local now
            for i in "${!_SUB_NAMES[@]}"; do
                now=否
                [ "${_SUB_NAMES[$i]}" = "$_SUB_CUR" ] && now=是
                {
                    printf '订阅\n'
                    printf '  名称：%s\n' "${_SUB_NAMES[$i]}"
                    printf '  当前：%s\n' "$now"
                    printf '  更新：%s\n' "${_SUB_UPDS[$i]:-—}"
                    printf '  流量：%s\n' "${_SUB_TRAFFICS[$i]}"
                    printf '  到期：%s\n' "${_SUB_EXPIRES[$i]}"
                    printf '  链接：%s\n' "${_SUB_URLS[$i]}"
                } >"$preview_dir/$((i + 1))"
            done
        fi
        selected=$(
            for i in "${!_SUB_NAMES[@]}"; do
                marker=' '
                [ "${_SUB_NAMES[$i]}" = "$_SUB_CUR" ] && marker='*'
                printf '%s\t%s\t%s %s  %s  %s\n' \
                    "$((i + 1))" \
                    "${_SUB_NAMES[$i]}" \
                    "$marker" \
                    "$(_pad "${_SUB_NAMES[$i]}" "$namew")" \
                    "$(_pad "${_SUB_TRAFFICS[$i]}" "$trafw")" \
                    "${_SUB_EXPIRES[$i]}"
            done | SUB_FZF_PREVIEW_DIR=$preview_dir fzf \
                --height=80% \
                --layout=reverse \
                --border \
                --delimiter=$'\t' \
                --with-nth=3 \
                --prompt="$prompt" \
                --header="  $col_header
选择订阅，Enter 确认，Esc 退出" \
                "${preview_args[@]}"
        )
        status=$?
        [ -n "$preview_dir" ] && rm -rf -- "$preview_dir"
        [ "$status" -eq 0 ] || return 1
        [ -n "$selected" ] || return 1
        selected=${selected#*$'\t'}
        printf '%s\n' "${selected%%$'\t'*}"
        return 0
    fi

    _sub_hint_fzf

    local tok idxw=${#_SUB_NAMES[@]}
    idxw=${#idxw} # 序号位数
    # 序号列宽 + 标记列（空格偏移）后输出标题，与数据行对齐
    printf '  %*s   %s\n' "$((idxw + 2))" '' "$col_header" >&2
    for i in "${!_SUB_NAMES[@]}"; do
        marker=' '
        [ "${_SUB_NAMES[$i]}" = "$_SUB_CUR" ] && marker='*'
        tok="[$((i + 1))]"
        printf '  %-*s %s %s  %s  %s\n' \
            $((idxw + 2)) "$tok" \
            "$marker" \
            "$(_pad "${_SUB_NAMES[$i]}" "$namew")" \
            "$(_pad "${_SUB_TRAFFICS[$i]}" "$trafw")" \
            "${_SUB_EXPIRES[$i]}" >&2
    done
    local choice
    printf '%s' "$prompt" >&2
    read -r choice
    [[ "$choice" =~ ^[0-9]+$ ]] && [ "$choice" -ge 1 ] && [ "$choice" -le ${#_SUB_NAMES[@]} ] && {
        printf '%s\n' "${_SUB_NAMES[$((choice - 1))]}"
        return 0
    }
    _errorcat "无效选择：$choice"
    return 1
}

########################################
#            子命令
########################################

sub_add() {
    local use_after_add=false name='' url='' strategy=auto

    while [ $# -gt 0 ]; do
        case "$1" in
        -h | --help)
            cat <<EOF

Usage:
  clashctl sub add [选项] [URL]

下载并校验订阅，成功后保存；默认不启用。省略 URL 时交互输入。
默认直接校验下载内容，失败时尝试转换并重新校验。
也可输入单条 vless://、hy2:// 或 hysteria2:// 链接，在本机生成独立的 Mihomo 配置。
分享链接含有凭据，建议省略 URL 后从标准输入提供，不能与 --convert 同用。

Options:
  -n, --name <名称>   指定名称（默认取订阅文件名或链接域名）
  -u, --use           保存后立即启用
  --raw               不转换，直接校验下载内容
  --convert           强制转换后校验
  -t, --timeout <秒>  下载超时（默认 ${CLASHCTL_SUB_TIMEOUT:-20} 秒）
  --ua <UA>           请求 User-Agent（默认 ${CLASHCTL_SUB_UA:-clash-verge/v2.4.0}）

--raw 和 --convert 仅对本次添加生效，更新时需重新指定。
示例：clashctl sub add --use "<URL>"

EOF
            return 0
            ;;
        -u | --use)
            use_after_add=true
            ;;
        --convert)
            [ "$strategy" = raw ] && {
                _errorcat "--convert 与 --raw 互斥"
                return 1
            }
            strategy=convert
            ;;
        --raw)
            [ "$strategy" = convert ] && {
                _errorcat "--raw 与 --convert 互斥"
                return 1
            }
            strategy=raw
            ;;
        -n | --name)
            [ -n "${2-}" ] || {
                _errorcat "选项 $1 需要一个名称参数"
                return 1
            }
            name=$2
            shift
            ;;
        --name=*)
            name="${1#*=}"
            ;;
        -t | --timeout)
            [ -n "${2-}" ] || {
                _errorcat "选项 $1 需要一个超时参数（秒）"
                return 1
            }
            CLASHCTL_SUB_TIMEOUT=$2
            shift
            ;;
        --timeout=*)
            CLASHCTL_SUB_TIMEOUT="${1#*=}"
            ;;
        --ua)
            [ -n "${2-}" ] || {
                _errorcat "选项 $1 需要一个 UA 参数"
                return 1
            }
            # shellcheck disable=SC2034  # 供 scripts/lib/convert.sh 读取
            CLASHCTL_SUB_UA=$2
            shift
            ;;
        --ua=*)
            # shellcheck disable=SC2034  # 供 scripts/lib/convert.sh 读取
            CLASHCTL_SUB_UA="${1#*=}"
            [ -n "$CLASHCTL_SUB_UA" ] || {
                _errorcat "选项 $1 需要一个 UA 参数"
                return 1
            }
            ;;
        --)
            shift
            break
            ;;
        -*)
            _errorcat "未知选项：$1"
            return 1
            ;;
        *)
            [ -n "$url" ] && {
                _errorcat "仅支持一个订阅链接"
                return 1
            }
            url=$1
            ;;
        esac
        shift
    done

    [ -z "$url" ] && [ $# -gt 0 ] && url=$1
    [ -z "$url" ] && {
        _read_subscription_url url '请输入要添加的订阅链接：' || return 1
        [ -z "$url" ] && {
            _errorcat "订阅链接不能为空"
            return 1
        }
    }

    if [ -n "$name" ]; then
        _sub_validate_name "$name" || return 1
        _sub_has "$name" && {
            _errorcat "订阅名称已存在：$name"
            return 1
        }
    fi

    _sub_url_exists "$url" && {
        _errorcat '该订阅链接已存在'
        return 1
    }

    _sub_download "$url" "$strategy" || {
        _errorcat "订阅无效，请检查：
${_SUB_DL_DEBUG_HINT:-转换日志：$BIN_SUBCONVERTER_LOG}"
        return 1
    }

    _sub_warn_insecure_share "$url"
    local dl_file=$_SUB_DL_FILE rc=0
    _with_profiles_lock _sub_add_locked "$name" "$url" "$use_after_add" "$dl_file" "$FETCH_USERINFO" "$FETCH_FILENAME" || rc=$?
    [ "$rc" -eq 0 ] || /usr/bin/rm -f -- "$dl_file"
    return "$rc"
}

# 受管目录不得经符号链接把含凭据的文件写入其他位置，例如面板目录。
_sub_check_store() {
    if [ -L "$CLASH_DATA_DIR" ] || [ -L "$CLASH_PROFILES_DIR" ] ||
        [ -L "$CLASH_PROFILES_META" ] || [ ! -f "$CLASH_PROFILES_META" ]; then
        _errorcat '请检查订阅目录和元数据文件，不能使用符号链接'
        return 1
    fi
}

# 仅在持锁子进程的发布阶段延迟中断，先完成提交或回滚。
_sub_defer_interrupt() {
    if [ "${_DIRECTORY_LOCK_PID:-}" = "$BASHPID" ]; then
        trap 'interrupted=130' INT
        trap 'interrupted=143' TERM
        trap 'interrupted=129' HUP
    fi
}

# 临界区：确定唯一名称/路径、落盘、写入元数据（可选立即启用）
_sub_add_locked() {
    local name=$1 url=$2 use_after_add=$3 dl_file=$4 userinfo=$5 filename=$6
    _sub_check_store || return 1

    # 下载期间可能已有并发操作占用了同名/同链接，锁内再权威校验一次
    if [ -n "$name" ]; then
        _sub_has "$name" && {
            /usr/bin/rm -f "$dl_file"
            _errorcat "订阅名称已存在：$name"
            return 1
        }
    else
        # 默认名优先取 content-disposition 文件名（多为机场名），否则回退链接 host
        local base
        base=$(_sub_sanitize_name "$filename")
        [ -z "$base" ] && base=$(_sub_default_name "$url")
        name=$(_sub_unique_name "$base")
    fi
    _sub_url_exists "$url" && {
        /usr/bin/rm -f "$dl_file"
        _errorcat '该订阅链接已存在'
        return 1
    }

    /bin/mkdir -p "$CLASH_PROFILES_DIR" || return 1
    local profile_path now next_meta interrupted=0
    profile_path=$(_sub_filename "$name") || return 1
    _sub_defer_interrupt
    next_meta=$(mktemp -- "${CLASH_PROFILES_META}.update.XXXXXX") || return 1
    now=$(date +"%Y-%m-%d %H:%M:%S")
    if ! PROFILE_NAME=$name PROFILE_PATH=$profile_path PROFILE_URL=$url PROFILE_UPDATED=$now PROFILE_USERINFO=$userinfo \
        "$BIN_YQ" '
            .profiles = (.profiles // []) +
            [{
              "name": strenv(PROFILE_NAME),
              "path": strenv(PROFILE_PATH),
              "url": strenv(PROFILE_URL),
              "updated": strenv(PROFILE_UPDATED),
              "userinfo": strenv(PROFILE_USERINFO)
            }]
        ' "$CLASH_PROFILES_META" >"$next_meta" || [ ! -s "$next_meta" ] || ! _sub_check_store ||
        [ "$interrupted" -ne 0 ] || ! command mv -T -- "$dl_file" "$profile_path"; then
        /usr/bin/rm -f -- "$next_meta"
        [ "$interrupted" -eq 0 ] || return "$interrupted"
        _errorcat "无法暂存订阅：$name"
        return 1
    fi
    if [ "$interrupted" -ne 0 ] || ! command mv -fT -- "$next_meta" "$CLASH_PROFILES_META"; then
        /usr/bin/rm -f -- "$next_meta" "$profile_path"
        [ "$interrupted" -eq 0 ] || return "$interrupted"
        _errorcat "无法写入订阅记录：$name"
        return 1
    fi
    [ "$interrupted" -eq 0 ] || return "$interrupted"

    _logging_sub "➕ 已添加订阅：[$name]"
    _okcat '🎉' "订阅已添加：[$name]"
    if [ "$use_after_add" = true ]; then
        _sub_use_locked "$name"
    fi
}

_sub_del() {
    case "${1:-}" in
    -h | --help)
        cat <<EOF

Usage:
  clashctl sub del [名称]

删除订阅；省略名称时交互选择。正在使用的订阅需先切换。

EOF
        return 0
        ;;
    esac

    local name=$1
    [ -z "$name" ] && {
        name=$(_sub_pick "请选择要删除的订阅：") || return 1
    }

    _sub_has "$name" || {
        _errorcat "订阅不存在：$name"
        return 1
    }

    _with_profiles_lock _sub_del_locked "$name"
}

_sub_del_locked() {
    local name=$1 current
    _sub_has "$name" || {
        _errorcat "订阅不存在：$name"
        return 1
    }

    current=$(_sub_current) || return 1
    [ "$current" = "$name" ] && {
        _errorcat "删除失败：订阅 [$name] 正在使用中，请先切换订阅"
        return 1
    }

    local path
    path=$(_sub_get "$name" path) || return 1
    _sub_check_profile_path "$name" "$path" || return 1
    PROFILE_NAME=$name "$BIN_YQ" -i "del(.profiles[] | $_SUB_SELECT_PROFILE)" "$CLASH_PROFILES_META" || return 1
    /usr/bin/rm -f -- "$path" || {
        _errorcat "订阅记录已删除，但未能清理配置文件：$path"
        return 1
    }
    _logging_sub "➖ 已删除订阅：[$name]"
    _okcat '🎉' "订阅已删除：[$name]"
}

# 字节数转人类可读（B/KB/MB/GB/...）
_fmt_bytes() {
    awk -v b="${1:-0}" 'BEGIN{
        if (b <= 0) { print "0B"; exit }
        split("B KB MB GB TB PB", u, " ");
        i = 1; while (b >= 1024 && i < 6) { b /= 1024; i++ }
        if (i == 1) printf "%d%s", b, u[i]; else printf "%.2f%s", b, u[i];
    }'
}

# 解析 subscription-userinfo 原始串，输出：used<TAB>total<TAB>expire（bytes / epoch）
_userinfo_fields() {
    local s=${1//;/ } kv k v upload=0 download=0 total=0 expire=0
    for kv in $s; do
        k=${kv%%=*}
        v=${kv#*=}
        [[ $v =~ ^[0-9]+$ ]] || continue
        case $k in
        upload) upload=$v ;;
        download) download=$v ;;
        total) total=$v ;;
        expire) expire=$v ;;
        esac
    done
    printf '%s\t%s\t%s' "$((upload + download))" "$total" "$expire"
}

# 由 userinfo 原始串生成展示用「流量」「到期」两字段（无信息为 —），以 TAB 分隔
_userinfo_display() {
    local raw=$1 used total expire traffic exp
    [ -z "$raw" ] && {
        printf '%s\t%s' '—' '—'
        return
    }
    IFS=$'\t' read -r used total expire < <(_userinfo_fields "$raw")
    if [ "${total:-0}" -gt 0 ] 2>/dev/null; then
        traffic="$(_fmt_bytes "$used")/$(_fmt_bytes "$total")"
    elif [ "${used:-0}" -gt 0 ] 2>/dev/null; then
        traffic=$(_fmt_bytes "$used")
    else
        traffic='—'
    fi
    if [ "${expire:-0}" -gt 0 ] 2>/dev/null; then
        exp=$(date -d "@$expire" +%Y-%m-%d 2>/dev/null || printf '—')
    else
        exp='—'
    fi
    printf '%s\t%s' "$traffic" "$exp"
}

_sub_list() {
    case "${1:-}" in
    -h | --help)
        cat <<EOF

Usage:
  clashctl sub ls

列出全部订阅，不进入交互选择。当前订阅以 * 标记。
显示名称、更新时间、流量、到期时间和链接。

EOF
        return 0
        ;;
    esac

    _sub_load

    [ ${#_SUB_NAMES[@]} -eq 0 ] && {
        _ui_emit_fd 1 info '暂无订阅，使用 clashctl sub add <url> 添加'
        return 0
    }

    local NAME_H='名称' UPD_H='更新时间' TRAF_H='流量' EXP_H='到期'
    local namew updw trafw expw w i upd
    namew=$(_dispwidth "$NAME_H")
    updw=$(_dispwidth "$UPD_H")
    trafw=$(_dispwidth "$TRAF_H")
    expw=$(_dispwidth "$EXP_H")
    for i in "${!_SUB_NAMES[@]}"; do
        w=$(_dispwidth "${_SUB_NAMES[$i]}")
        ((w > namew)) && namew=$w
        w=$(_dispwidth "${_SUB_UPDS[$i]:-—}")
        ((w > updw)) && updw=$w
        w=$(_dispwidth "${_SUB_TRAFFICS[$i]}")
        ((w > trafw)) && trafw=$w
        w=$(_dispwidth "${_SUB_EXPIRES[$i]}")
        ((w > expw)) && expw=$w
    done

    printf '  %s %s  %s  %s  %s  %s\n' \
        ' ' \
        "$(_pad "$NAME_H" "$namew")" \
        "$(_pad "$UPD_H" "$updw")" \
        "$(_pad "$TRAF_H" "$trafw")" \
        "$(_pad "$EXP_H" "$expw")" \
        '链接'

    local marker
    for i in "${!_SUB_NAMES[@]}"; do
        marker=' '
        [ "${_SUB_NAMES[$i]}" = "$_SUB_CUR" ] && marker='*'
        upd=${_SUB_UPDS[$i]:-—}
        printf '  %s %s  %s  %s  %s  %s\n' \
            "$marker" \
            "$(_pad "${_SUB_NAMES[$i]}" "$namew")" \
            "$(_pad "$upd" "$updw")" \
            "$(_pad "${_SUB_TRAFFICS[$i]}" "$trafw")" \
            "$(_pad "${_SUB_EXPIRES[$i]}" "$expw")" \
            "${_SUB_URLS[$i]}"
    done
    return 0
}

_sub_use() {
    case "${1:-}" in
    -h | --help)
        cat <<EOF

Usage:
  clashctl sub use [名称]

切换并启用订阅；省略名称时交互选择。
启用前会校验订阅与 Mixin 合并后的配置。

EOF
        return 0
        ;;
    esac

    local name=$1
    [ -z "$name" ] && {
        name=$(_sub_pick "请选择要使用的订阅：") || return 1
    }

    _sub_has "$name" || {
        _errorcat "订阅不存在：$name"
        return 1
    }

    _with_profiles_lock _sub_use_locked "$name"
}

_sub_use_locked() {
    local name=$1
    _sub_has "$name" || {
        _errorcat "订阅不存在：$name"
        return 1
    }

    local path
    path=$(_sub_get "$name" path)

    [ -f "$path" ] && [ -s "$path" ] || {
        _errorcat "订阅配置文件缺失或为空：$path"
        return 1
    }
    _valid_sub_nodes "$path" || return 1
    _sub_commit_profile "$name" "$path" "$name"
}

_sub_activation_result() {
    # rc=2：配置本身已切换成功（BASE/runtime 均为新配置），仅服务重启失败
    if [ "$1" -eq 2 ]; then
        _failcat '🍂' "配置已切换，但服务重启失败，请检查代理内核日志"
        return 1
    fi
    _okcat '🔥' '订阅已生效'
}

_sub_update() {
    case "${1:-}" in
    -h | --help)
        cat <<EOF

Usage:
  clashctl sub update [名称] [选项]

重新下载并校验订阅；更新当前订阅后会重新应用配置。
省略名称时更新当前订阅；没有当前订阅时，仅交互终端可选择。
默认直接校验下载内容，失败时尝试转换并重新校验。

Options:
  --all               更新全部订阅
  --url <新链接>      校验后更换单个订阅的链接，保留名称和选中状态
                      使用 --url - 从标准输入读取，不能与 --all 同用
  --raw               不转换，直接校验下载内容
  --convert           强制转换后校验
  -t, --timeout <秒>  下载超时（默认 ${CLASHCTL_SUB_TIMEOUT:-20} 秒）
  --ua <UA>           请求 User-Agent（默认 ${CLASHCTL_SUB_UA:-clash-verge/v2.4.0}）

--raw 和 --convert 仅对本次更新生效。
示例：clashctl sub update --all
      clashctl sub update "订阅 A" --url -

EOF
        return 0
        ;;
    esac

    local strategy=auto name='' all=false replacement=''
    while [ $# -gt 0 ]; do
        case "$1" in
        --all)
            all=true
            ;;
        --url | --url=*)
            [ -z "$replacement" ] || { _errorcat '只能指定一次 --url'; return 1; }
            if [ "$1" = --url ]; then
                shift
                replacement=${1:-}
            else
                replacement=${1#*=}
            fi
            [ -n "$replacement" ] || { _errorcat '--url 需要一个新链接或 -'; return 1; }
            ;;
        --convert)
            [ "$strategy" = raw ] && {
                _errorcat "--convert 与 --raw 互斥"
                return 1
            }
            strategy=convert
            ;;
        --raw)
            [ "$strategy" = convert ] && {
                _errorcat "--raw 与 --convert 互斥"
                return 1
            }
            strategy=raw
            ;;
        -t | --timeout)
            [ -n "${2-}" ] || {
                _errorcat "选项 $1 需要一个超时参数（秒）"
                return 1
            }
            CLASHCTL_SUB_TIMEOUT=$2
            shift
            ;;
        --timeout=*)
            CLASHCTL_SUB_TIMEOUT="${1#*=}"
            ;;
        --ua)
            [ -n "${2-}" ] || {
                _errorcat "选项 $1 需要一个 UA 参数"
                return 1
            }
            # shellcheck disable=SC2034  # 供 scripts/lib/convert.sh 读取
            CLASHCTL_SUB_UA=$2
            shift
            ;;
        --ua=*)
            # shellcheck disable=SC2034  # 供 scripts/lib/convert.sh 读取
            CLASHCTL_SUB_UA="${1#*=}"
            [ -n "$CLASHCTL_SUB_UA" ] || {
                _errorcat "选项 $1 需要一个 UA 参数"
                return 1
            }
            ;;
        --)
            shift
            break
            ;;
        -*)
            _errorcat "未知选项：$1"
            return 1
            ;;
        *)
            [ -z "$name" ] || { _errorcat '只能指定一个订阅名称'; return 1; }
            name=$1
            ;;
        esac
        shift
    done

    if [ "$#" -gt 0 ]; then
        [ -z "$name" ] && [ "$#" -eq 1 ] || { _errorcat '只能指定一个订阅名称'; return 1; }
        name=$1
    fi
    [ "$all" = true ] && {
        [ -z "$replacement" ] || { _errorcat '--all 不能与 --url 同用'; return 1; }
        [ -n "$name" ] && {
            _errorcat "--all 不能与订阅名同时指定"
            return 1
        }
        local names=() n rc=0
        while IFS= read -r n; do
            [ -n "$n" ] && names+=("$n")
        done < <(_sub_names)
        [ ${#names[@]} -eq 0 ] && {
            _errorcat "当前无可用订阅，请先添加订阅"
            return 1
        }
        for n in "${names[@]}"; do
            _sub_update_one "$n" "$strategy" || rc=1
        done
        return "$rc"
    }

    local selected=''
    if [ -z "$name" ]; then
        selected=$(_sub_current) || return 1
        name=$selected
    fi
    [ -z "$name" ] && {
        # 无当前订阅：交互终端回退选择，非交互环境保持可脚本的明确报错
        if [ -t 0 ] && [ -t 1 ]; then
            name=$(_sub_pick "请选择要更新的订阅：") || return 1
        else
            _errorcat "当前无使用中的订阅，请指定订阅名称或使用 --all"
            return 1
        fi
    }
    if [ -n "$replacement" ]; then
        if [ "$replacement" = - ]; then
            _read_subscription_url replacement '请输入新订阅链接：' || return 1
        fi
        if [[ $replacement == -* || $replacement == *[[:cntrl:]]* || $replacement != *[![:space:]]* ]]; then
            _errorcat '订阅链接无效'
            return 1
        fi
    fi
    _sub_update_one "$name" "$strategy" "$replacement" "$selected"
}

# 更新单个订阅：下载/校验在锁外，提交在锁内（供单个与 --all 复用）
_sub_update_one() {
    local name=$1 strategy=$2 replacement=${3:-} selected=${4:-}
    _sub_has "$name" || {
        _errorcat "订阅不存在：$name"
        return 1
    }

    local url path old_url rc=0
    old_url=$(_sub_get "$name" url) || return 1
    path=$(_sub_get "$name" path) || return 1
    url=${replacement:-$old_url}
    _sub_check_replacement "$old_url" "$url" || return 1
    if [ -n "$replacement" ]; then
        _ui_emit_fd 1 step "更换订阅链接：[$name]"
    else
        _ui_emit_fd 1 step "更新订阅：[$name]"
    fi
    # 下载器和转换器诊断可能包含完整链接。只展示调试文件位置。
    if ! _sub_download "$url" "$strategy" 2>/dev/null; then
        _logging_sub "❌ 订阅更新失败：[$name]"
        _errorcat "订阅更新失败：[$name]，请检查链接和下载内容${_SUB_DL_DEBUG_HINT:+
$_SUB_DL_DEBUG_HINT}"
        return 1
    fi

    _sub_warn_insecure_share "$url"
    local dl_file=$_SUB_DL_FILE
    _with_profiles_lock _sub_update_locked "$name" "$url" "$path" "$dl_file" "$FETCH_USERINFO" "$old_url" "$selected" || rc=$?
    [ "$rc" -eq 0 ] || /usr/bin/rm -f -- "$dl_file"
    return "$rc"
}

_sub_check_replacement() {
    [ "$1" = "$2" ] || ! _sub_url_exists "$2" || _errorcat '该订阅链接已存在'
}

# 仅在链接不变且未取得新流量信息时保留原值。
_sub_updated_metadata() {
    local name=$1 url=$2 userinfo=$3 old_url=$4 refresh=true now
    [ "$url" != "$old_url" ] || [ -n "$userinfo" ] || refresh=false
    now=$(date +"%Y-%m-%d %H:%M:%S") || return 1
    PROFILE_NAME=$name PROFILE_URL=$url PROFILE_UPDATED=$now PROFILE_USERINFO=$userinfo REFRESH=$refresh \
        "$BIN_YQ" -e "(.profiles[] | $_SUB_SELECT_PROFILE)"' |= (
            .url = strenv(PROFILE_URL) |
            .updated = strenv(PROFILE_UPDATED) |
            with(select(strenv(REFRESH) == "true"); .userinfo = strenv(PROFILE_USERINFO))
          )
        ' "$CLASH_PROFILES_META"
}

_sub_check_profile_path() {
    local name=$1 path=$2 reserved
    _sub_check_store || return 1
    reserved=$(_sub_other_paths "$name") || return 1
    reserved+=$(printf '\n%s' "$CLASH_PROFILES_META" "$CLASH_CONFIG_BASE" "$CLASH_CONFIG_BASE.bak" \
        "$CLASH_CONFIG_RUNTIME" "$CLASH_CONFIG_MIXIN" "$CLASH_PROFILES_LOG" "$CLASH_CONFIG_DEBUG" "$CLASH_CONFIG_DEBUG_RAW")
    if [ -z "$path" ] || [ -L "$path" ] || { [ -e "$path" ] && [ ! -f "$path" ]; } ||
        _sub_path_taken "$path" "$reserved"; then
        _errorcat "订阅配置路径无效或已被占用：$name"
        return 1
    fi
}

# next 位于目标文件所在文件系统的私有暂存目录中。先写好所有新文件和备份，再逐个改名。
_sub_prepare_file() {
    local next=$1 target=$2
    [ ! -L "$target" ] && chmod 0600 -- "$next" || return 1
    [ ! -e "$target" ] || { [ -f "$target" ] && cp -p -- "$target" "$next.previous"; }
}

_sub_restore_file() {
    local next=$1 target=$2
    # 仅已成功改名的文件需要恢复。没有备份表示原文件不存在。
    [ ! -e "$next" ] || return 0
    if [ -f "$next.previous" ]; then
        command mv -fT -- "$next.previous" "$target"
    else
        command rm -f -- "$target"
    fi
}

_sub_update_locked() {
    local name=$1 url=$2 path=$3 dl_file=$4 userinfo=$5 old_url=$6 selected=${7:-} current
    # 无参更新可能读到了另一次切换尚未提交的选中记录。
    current=$(_sub_current) || return 1
    if [ -n "$selected" ] && [ "$selected" != "$current" ]; then
        _errorcat '下载期间已切换订阅，请重新更新'
        return 1
    fi
    # 普通更新也要复核链接，防止定时任务用旧下载覆盖刚换好的订阅。
    if ! _sub_has "$name" || [ "$(_sub_get "$name" url)" != "$old_url" ] ||
        [ "$(_sub_get "$name" path)" != "$path" ]; then
        _errorcat "下载期间订阅已变更，请重新更新：$name"
        return 1
    fi
    _sub_check_replacement "$old_url" "$url" || return 1
    _sub_check_profile_path "$name" "$path" || return 1
    _sub_commit_profile "$name" "$path" "$current" "$dl_file" "$url" "$userinfo" "$old_url"
}

# sub use 只切换选中记录。sub update 还替换下载文件，且仅在更新当前订阅时重启。
_sub_commit_profile() {
    local name=$1 path=$2 current=$3 dl_file=${4:-}
    local source=$2 stage profile_dir='' rc=0 failed=false interrupted=0
    _sub_defer_interrupt
    stage=$(mktemp -d -- "${CLASH_PROFILES_META}.update.XXXXXX") || return 1
    if [ -n "$dl_file" ]; then
        # 历史订阅可能位于其他挂载点，下载文件在目标旁单独暂存。
        profile_dir=$(mktemp -d -- "$(dirname -- "$path")/.profile.update.XXXXXX") || {
            rmdir -- "$stage"
            return 1
        }
        source=$profile_dir/next
        _sub_updated_metadata "$name" "$5" "$6" "$7" >"$stage/meta" &&
            command mv -fT -- "$dl_file" "$source" &&
            _sub_prepare_file "$source" "$path" || rc=1
    else
        PROFILE_NAME=$name "$BIN_YQ" -e '.use = strenv(PROFILE_NAME)' "$CLASH_PROFILES_META" >"$stage/meta" || rc=1
    fi
    if [ "$rc" -eq 0 ] && [ "$current" = "$name" ]; then
        cat "$source" >"$stage/base" && _sub_prepare_file "$stage/base" "$CLASH_CONFIG_BASE" || rc=1
    fi

    if [ "$rc" -ne 0 ] || ! _sub_prepare_file "$stage/meta" "$CLASH_PROFILES_META"; then
        _errorcat "无法暂存订阅：$name"
        rc=1
    else
        if [ "$interrupted" -ne 0 ] ||
            { [ -n "$profile_dir" ] && ! command mv -fT -- "$source" "$path"; } ||
            ! command mv -fT -- "$stage/meta" "$CLASH_PROFILES_META" ||
            { [ "$current" = "$name" ] && ! command mv -fT -- "$stage/base" "$CLASH_CONFIG_BASE"; }; then
            _errorcat "无法写入订阅：$name"
            rc=1
        elif [ "$current" = "$name" ]; then
            _merge_config_restart || rc=$?
        fi
        # rc=2 时 BASE/runtime 已经更新，保留关联的选中记录、链接和订阅文件。
        if [ "$rc" -eq 1 ]; then
            [ "$current" != "$name" ] || _sub_restore_file "$stage/base" "$CLASH_CONFIG_BASE" || failed=true
            _sub_restore_file "$stage/meta" "$CLASH_PROFILES_META" || failed=true
            [ -z "$profile_dir" ] || _sub_restore_file "$source" "$path" || failed=true
            if [ "$failed" = true ]; then
                _errorcat "订阅回滚失败，请检查备份：$stage $profile_dir"
                return 1
            fi
            _errorcat "订阅 [$name] 未生效，已回滚"
        fi
    fi
    command rm -rf -- "$stage" ${profile_dir:+"$profile_dir"}
    [ "$interrupted" -eq 0 ] || return "$interrupted"
    [ "$rc" -ne 1 ] || return 1
    if [ -z "$dl_file" ]; then
        _logging_sub "🔥 订阅已切换为：[$name]"
    else
        _logging_sub "✅ 订阅已更新：[$name]"
    fi
    if [ "$current" = "$name" ]; then
        _sub_activation_result "$rc"
    else
        _okcat '订阅已更新'
    fi
}

_sub_rename() {
    case "${1:-}" in
    -h | --help)
        cat <<EOF

Usage:
  clashctl sub rename [旧名称] [新名称]

重命名订阅；省略旧名称时交互选择，省略新名称时提示输入。

EOF
        return 0
        ;;
    esac

    local old=$1 new=$2

    [ -z "$old" ] && {
        old=$(_sub_pick "请选择要重命名的订阅：") || return 1
    }
    _sub_has "$old" || {
        _errorcat "订阅不存在：$old"
        return 1
    }

    [ -z "$new" ] && {
        printf '%s' "请输入 [$old] 的新名称："
        read -r new
    }
    _sub_validate_name "$new" || return 1
    [ "$new" = "$old" ] && {
        _ui_emit_fd 1 info "名称未变化：$old"
        return 0
    }
    _sub_has "$new" && {
        _errorcat "订阅名称已存在：$new"
        return 1
    }

    _with_profiles_lock _sub_rename_locked "$old" "$new"
}

_sub_rename_locked() {
    local old=$1 new=$2
    _sub_has "$old" || {
        _errorcat "订阅不存在：$old"
        return 1
    }
    _sub_has "$new" && {
        _errorcat "订阅名称已存在：$new"
        return 1
    }

    PROFILE_NAME=$old NEW_NAME=$new "$BIN_YQ" -i \
        "(.profiles[] | $_SUB_SELECT_PROFILE | .name) = strenv(NEW_NAME)" \
        "$CLASH_PROFILES_META"
    [ "$(_sub_current)" = "$old" ] && {
        NEW_NAME=$new "$BIN_YQ" -i '.use = strenv(NEW_NAME)' "$CLASH_PROFILES_META"
    }

    _logging_sub "✏️ 订阅重命名：[$old] → [$new]"
    _okcat '✏️' "订阅已重命名：[$old] → [$new]"
}

_sub_log() {
    case "${1:-}" in
    -h | --help)
        cat <<EOF

Usage:
  clashctl sub log [-n 行数] [-f]

查看订阅操作日志；默认显示末尾 10 行。选项传给 tail。

Options:
  -n <行数>  显示末尾指定行数
  -f         持续显示新日志

EOF
        return 0
        ;;
    esac

    [ $# -gt 0 ] && {
        tail "$@" "$CLASH_PROFILES_LOG"
        return
    }
    tail "$CLASH_PROFILES_LOG"
}

sub_help() {
    cat <<EOF

clashctl sub - 订阅管理

Usage:
  clashctl sub [命令] [选项]

省略命令时：交互终端选择并启用订阅；非交互环境列出订阅。

Commands:
  add [URL]             添加并校验订阅（--use 添加后立即启用）
  ls                    列出订阅（别名 list）
  use [名称]            切换并启用订阅
  del [名称]            删除订阅（别名 delete）
  update [名称]         更新订阅（--all 更新全部，--url 更换链接）
  rename [旧名称] [新名称]  重命名订阅
  log                   查看订阅操作日志

查看子命令选项，例如：clashctl sub add -h

EOF
}
