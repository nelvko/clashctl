#!/usr/bin/env bash

_get_bind_addr() {
  local allow_lan bind_addr
  IFS='|' read -r bind_addr allow_lan < <(
    "$BIN_YQ" '[.bind-address // "*", .allow-lan // false] | join("|")' "$CLASH_CONFIG_RUNTIME"
  )

  case $allow_lan in
  true)
    [ "$bind_addr" = "*" ] && bind_addr=$(_get_local_ip)
    ;;
  false)
    bind_addr=127.0.0.1
    ;;
  esac
  printf '%s\n' "$bind_addr"
}

_resolve_proxy_port() {
  local port=${1:-0}
  [ "$port" != 0 ] || port=${2:-0}
  [[ $port =~ ^[0-9]+$ ]] && [ "${#port}" -le 5 ] || return 1
  ((10#$port > 0 && 10#$port <= 65535)) || return 1
  printf '%d\n' "$((10#$port))"
}

_proxy_urlencode() {
  local LC_ALL=C value=$1 encoded='' character code index
  for ((index = 0; index < ${#value}; index++)); do
    character=${value: index:1}
    case $character in
    [a-zA-Z0-9._~-]) encoded+=$character ;;
    *)
      printf -v code '%%%02X' "'$character"
      encoded+=$code
      ;;
    esac
  done
  printf '%s' "$encoded"
}

_proxy_auth_prefix() {
  [ -n "$1" ] || return 0
  local auth
  # 末尾哨兵保留凭据中的尾随换行。
  auth=$(printf '%s' "$1" | base64 -d 2>/dev/null && printf '.') || return 1
  auth=${auth%.}
  [ -n "$auth" ] || return 0
  if [[ $auth == *:* ]]; then
    _proxy_urlencode "${auth%%:*}"
    printf ':'
    auth=${auth#*:}
  fi
  _proxy_urlencode "$auth"
  printf '@'
}

_detect_proxy_port() {
  local mixed_port http_port socks_port
  IFS='|' read -r mixed_port http_port socks_port < <(
    "$BIN_YQ" '[.mixed-port // "", .port // "", .socks-port // ""] | join("|")' "$CLASH_CONFIG_RUNTIME"
  )

  [ -z "$mixed_port" ] && [ -z "$http_port" ] && [ -z "$socks_port" ] && mixed_port=7890

  local count=0
  local service_active=false
  service_is_active >&/dev/null && service_active=true

  local entries=(
    "mixed-port:$mixed_port"
    "port:$http_port"
    "socks-port:$socks_port"
  )

  local entry yaml_key port new_port
  for entry in "${entries[@]}"; do
    yaml_key=${entry%%:*}
    port=${entry#*:}

    [ -n "$port" ] && _is_port_used "$port" && [ "$service_active" != "true" ] && {
      new_port=$(_get_random_port) || return
      count=$((count + 1))
      _ui_warn "端口冲突：[$yaml_key] $port，随机分配 $new_port"
      "$BIN_YQ" -i ".${yaml_key} = $new_port" "$CLASH_CONFIG_MIXIN"
    }
  done

  if [ "$count" -gt 0 ] && ! _merge_config; then
    _errorcat '代理端口已调整，但运行配置更新失败'
    return 1
  fi
  return 0
}

_detect_ext_addr() {
  local ext_addr
  ext_addr=$("$BIN_YQ" '.external-controller // ""' "$CLASH_CONFIG_RUNTIME")

  local ext_ip=${ext_addr%%:*}
  local ext_port=${ext_addr##*:}

  EXT_IP=$ext_ip
  EXT_PORT=$ext_port
  [ "$ext_ip" = '0.0.0.0' ] && EXT_IP=$(_get_local_ip)

  local service_active=false
  service_is_active >&/dev/null && service_active=true

  _is_port_used "$EXT_PORT" && [ "$service_active" != "true" ] && {
    local new_port
    new_port=$(_get_random_port) || return
    _ui_warn "端口冲突：[external-controller] ${EXT_PORT}，随机分配 $new_port"
    EXT_PORT=$new_port
    EXT_ADDR="$ext_ip:$new_port" "$BIN_YQ" -i '.external-controller = env(EXT_ADDR)' "$CLASH_CONFIG_MIXIN"
    _merge_config
  }
  return 0
}

_get_secret() {
  "$BIN_YQ" '.secret // ""' "$CLASH_CONFIG_RUNTIME"
}

_valid_config() {
  local config="$1"
  [[ ! -e "$config" || "$(wc -l <"$config")" -lt 1 ]] && return 1

  local test_log
  # 校验须与服务同工作目录（resources/ 内含随仓库分发的 geodata）：
  # 配置已迁到 data/，若用 -d "$(dirname config)" 内核会在校验期现下载 geodata。
  test_log=$("$BIN_KERNEL" -d "$CLASH_RESOURCES_DIR" -f "$config" -t 2>&1) || {
    printf '%s\n' "$test_log" >&2
    grep -qs "unsupport proxy type" <<<"$test_log" && {
      local prefix="检测到订阅中包含不受支持的代理协议"
      if [ "$CLASHCTL_KERNEL" = "clash" ]; then
        _errorcat "${prefix}, 推荐安装使用 mihomo 内核"
      else
        _errorcat "${prefix}, 请检查并升级内核版本"
      fi
    }
    return 1
  }
}

# 主配置与订阅使用相同的节点结构约束：解析失败也必须拒绝。
_has_proxy_nodes() {
  [ -s "$1" ] && "$BIN_YQ" -e '
      ((.proxies | type) == "!!seq" and (.proxies | length) > 0) or
      ((.proxy-providers | type) == "!!map" and (.proxy-providers | length) > 0)
    ' "$1" >/dev/null 2>&1
}

# 未选择订阅时允许直连启动；已选订阅缺失或损坏仍须报错。
_require_base_config() {
  if [ "$BIN_YQ" = _missing_yq ]; then
    _missing_yq
    return 1
  fi
  if [ ! -s "$CLASH_CONFIG_BASE" ]; then
    local selected=''
    if [ -e "$CLASH_PROFILES_META" ]; then
      selected=$("$BIN_YQ" -e '
        select(type == "!!map") |
        select(.use == null or (.use | type) == "!!str") |
        .use // ""
      ' "$CLASH_PROFILES_META" 2>/dev/null) || {
        _ui_error '订阅记录无效，无法启动内核'
        _ui_detail '配置文件' "$CLASH_PROFILES_META"
        return 1
      }
    fi
    if [ -n "$selected" ]; then
      _ui_error '已选订阅的主配置缺失或为空，无法启动内核'
      _ui_detail '配置文件' "$CLASH_CONFIG_BASE"
      return 1
    fi
    return 0
  fi
  if ! _has_proxy_nodes "$CLASH_CONFIG_BASE"; then
    _ui_error '主配置无效或缺少代理节点，无法启动内核'
    _ui_detail '配置文件' "$CLASH_CONFIG_BASE"
    return 1
  fi
  local validation_log
  if validation_log=$(_valid_config "$CLASH_CONFIG_BASE" 2>&1); then
    return 0
  fi
  _ui_error '主配置校验失败，无法启动内核'
  _ui_detail '配置文件' "$CLASH_CONFIG_BASE"
  [ -z "$validation_log" ] || printf '%s\n' "$validation_log" >&2
  return 1
}

# UI 替换时会先移走旧 dist。面板安装与运行配置发布只在操作 dist 期间互斥。
_ui_lock_acquire() {
  if ! declare -F _directory_lock_acquire >/dev/null 2>&1; then
    # shellcheck source=operation-lock.sh
    . "${BASH_SOURCE[0]%/*}/operation-lock.sh" || return 1
  fi
  _directory_lock_acquire "$CLASHCTL_HOME/.ui.lock.d" 5 || {
    _errorcat '无法锁定面板目录，请稍后重试'
    _directory_lock_report "$CLASHCTL_HOME/.ui.lock.d"
    return 1
  }
}

_ui_lock_release() {
  [ -n "${_DIRECTORY_LOCK_PID:-}" ] || return 0
  _directory_lock_release "$CLASHCTL_HOME/.ui.lock.d" "$_DIRECTORY_LOCK_PID" "$_DIRECTORY_LOCK_TOKEN"
}

# 与 Mihomo 一致，external-ui-name 是下载目录的子路径。由调用者声明这四个局部变量。
_ui_config() {
  local values
  if [ ! -s "$1" ] || [ "${CLASHCTL_KERNEL:-mihomo}" != mihomo ]; then
    ui_dir="$CLASH_RESOURCES_DIR/dist" ui_name='' ui_default=true ui_tun=false
    return 0
  fi
  values=$("$BIN_YQ" -r '
    [.tun.enable // false,
     (.external-ui == "dist" and (.external-ui-name // "") == "" and
      .external-ui-url == "https://github.com/Zephyruso/zashboard/releases/latest/download/dist.zip"),
     .external-ui // "", .external-ui-name // ""] | @tsv
  ' "$1") || return 1
  IFS=$'\x1f' read -r ui_tun ui_default ui_dir ui_name <<<"${values//$'\t'/$'\x1f'}"
  [ -n "$ui_dir$ui_name" ] || return 0
  [ -n "$ui_dir" ] || { ui_dir=ui; ui_default=disabled; }
  [[ $ui_dir == /* ]] || ui_dir="$CLASH_RESOURCES_DIR/$ui_dir"
  if [ -n "$ui_name" ]; then
    [[ /$ui_name/ != */../* && $ui_name != /* ]] || return 1
    ui_name=$(realpath -ms -- "/$ui_name") || return 1
    ui_name=${ui_name#/}
  fi
  ui_dir=$(realpath -ms -- "$ui_dir${ui_name:+/$ui_name}") || return 1
}

_ui_safe_dir() {
  local dir=$1 root=$CLASH_RESOURCES_DIR
  [[ $dir == "$root/"* && $dir != *\\* && $dir != *[[:cntrl:]]* ]] || {
    _errorcat '面板目录必须位于 resources 下'
    return 1
  }
  while :; do
    if [ -e "$dir" ] || [ -L "$dir" ] || [ "$dir" = "$root" ]; then
      _managed_directory_is_safe "$dir" || {
        _errorcat '面板路径含符号链接、属主不符或其他用户可写的目录'
        return 1
      }
    fi
    [ "$dir" != "$root" ] || return 0
    dir=${dir%/*}
  done
}

_ui_route() {
  local name
  [ -n "$1" ] || { printf /ui; return; }
  name=$(_proxy_urlencode "${1%/}")
  printf '/ui/%s/' "${name//%2F//}"
}

_config_matches_snapshot() {
  [ -z "$1" ] || { [ ! -L "$2" ] && cmp -s -- "$1" "$2"; } ||
    { _errorcat "配置已被其他操作修改，未覆盖 $2"; return 1; }
}

# Mihomo 在 TUN 生效后同步下载空目录的 UI，下载结束前退出不会清理策略路由。
# 仅占用空目录，下载延迟到 clashctl ui。保留原 URL 和内核的 UI 路由。
_publish_runtime_config() (
  local candidate=$1 ui_dir='' ui_name ui_default ui_tun defer='' entry created=false
  if [ "${CLASHCTL_KERNEL:-mihomo}" = mihomo ]; then
    _ui_config "$candidate" || return 1
  fi
  local dir=$ui_dir
  if [ -n "$dir" ] && [ ! -f "$dir/index.html" ]; then
    trap 'trap "" HUP INT TERM; _ui_lock_release' EXIT
    trap 'exit 130' INT
    trap 'exit 143' TERM
    trap 'exit 129' HUP
    _ui_lock_acquire || return 1
    # 等锁时旧目录可能被恢复为符号链接，必须在锁内判断。
    if [ ! -f "$dir/index.html" ] && { [ "$ui_tun" = true ] || [ -d "$dir/.clashctl-pending" ]; }; then
      _ui_safe_dir "$dir" || return 1
      defer=$ui_tun
    fi
  fi

  # 仅影响发布子进程，避免改名成功后被中断，调用方却按失败回滚。
  trap '' INT TERM HUP
  if [ "$defer" = true ]; then
    (umask 022; mkdir -p -m 0755 -- "$dir") || return 1
    entry=$(find "$dir" -mindepth 1 -print -quit) || return 1
    if [ -z "$entry" ] && mkdir -m 0700 -- "$dir/.clashctl-pending"; then
      created=true
    elif [ -z "$entry" ] && [ ! -d "$dir/.clashctl-pending" ] && [ ! -f "$dir/index.html" ]; then
      return 1
    fi
  fi

  # 获取面板锁后再核对一次，防止等待期间有其他操作发布了新配置。
  if ! _config_matches_snapshot "${2:-}" "${CLASH_CONFIG_MIXIN:-}" ||
      ! _config_matches_snapshot "${3:-}" "$CLASH_CONFIG_RUNTIME" ||
      ! command mv -fT -- "$candidate" "$CLASH_CONFIG_RUNTIME"; then
    [ "$created" = false ] || rmdir -- "$dir/.clashctl-pending" 2>/dev/null || true
    return 1
  fi
  # 仅在非 TUN 配置发布成功后恢复内核的自动下载。
  if [ "$defer" = false ] && [ -d "$dir/.clashctl-pending" ]; then
    rmdir -- "$dir/.clashctl-pending" 2>/dev/null || true
  fi
)

# 提交前复核源文件。调用方只在这段短操作中忽略中断信号。
_publish_mixin_change() {
  local stage=$1
  # 运行配置发布可能等待面板锁。留一份独立快照以识别等待期间的编辑。
  cp -p -- "$stage/mixin" "$stage/expected" || return 1
  _config_matches_snapshot "$stage/before" "$CLASH_CONFIG_MIXIN" &&
    _config_matches_snapshot "${2:-}" "$CLASH_CONFIG_RUNTIME" || return 1
  command mv -fT -- "$stage/mixin" "$CLASH_CONFIG_MIXIN" || return 1
  if ! _publish_runtime_config "$stage/runtime" "$stage/expected" "${2:-}"; then
    if [ -L "$CLASH_CONFIG_MIXIN" ] || ! cmp -s -- "$stage/expected" "$CLASH_CONFIG_MIXIN" ||
        ! command mv -fT -- "$stage/before" "$CLASH_CONFIG_MIXIN"; then
      _errorcat "无法恢复原 Mixin，备份保留在 $stage/before"
      return 2
    fi
    return 1
  fi
}

_merge_config() {
  local candidate
  candidate=$(mktemp "${CLASH_CONFIG_RUNTIME}.XXXXXX") || return 1
  if ! _prepare_runtime_config "$candidate" || ! _publish_runtime_config "$candidate"; then
    command rm -f -- "$candidate"
    return 1
  fi
}

_prepare_runtime_config() {
  local candidate=$1 rc=0
  _require_base_config || return 1
  if [ -s "$CLASH_CONFIG_BASE" ]; then
    _build_runtime_config "$CLASH_CONFIG_BASE" >"$candidate" || rc=$?
  else
    # 仅作为合并输入，不写入订阅配置；Mixin 可覆盖默认直连模式。
    _build_runtime_config <(printf 'mode: direct\n') >"$candidate" || rc=$?
  fi
  if [ "$rc" -ne 0 ]; then
    _errorcat '配置合并失败：请检查主配置与 Mixin'
    return 1
  fi
  _protect_ssh_route "$candidate" || return 1
  if ! _valid_config "$candidate"; then
    _errorcat '验证失败：请检查 Mixin 配置'
    return 1
  fi
  # IPv6 SSH 不能依赖防火墙放行来绕过严格路由的 unreachable 规则。
  local ssh_peer=${SSH_CONNECTION:-${SSH_CLIENT:-}}
  if [[ ${ssh_peer%% *} == *:* ]] && [ "${CLASHCTL_KERNEL:-mihomo}" = mihomo ] &&
      "$BIN_YQ" -e '.tun.enable == true and (.tun.auto-route == false | not) and .tun.strict-route == true and
        (.ipv6 == false or ((.tun | has("inet6-address")) and (.tun.inet6-address | length) == 0))' "$candidate" &>/dev/null; then
    _errorcat '严格路由下禁用 IPv6 会切断当前 IPv6 SSH 连接，未应用配置。请检查 ipv6 和 tun.inet6-address，或从本地控制台操作'
    return 1
  fi
}

# 严格自动路由会把当前 SSH 对端也交给 TUN。把当前会话的管理地址留在物理路由，
# 既能保护 IPv4 SSH，也能在 IPv6 已启用时保护 IPv6 SSH。IPv6 禁用时仍由下方的
# guard 拒绝应用配置，避免只排除一个地址却留下错误的 IPv6 设置。
_protect_ssh_route() {
  local config=$1 source local_address address addresses
  if [ -n "${SSH_CONNECTION:-}" ]; then
    read -r source _ local_address _ <<<"$SSH_CONNECTION"
  else
    read -r source _ <<<"${SSH_CLIENT:-}"
  fi
  [ -n "$source" ] || return 0
  [ "${CLASHCTL_KERNEL:-mihomo}" = mihomo ] || return 0
  "$BIN_YQ" -e '.tun.enable == true and (.tun.auto-route == false | not) and .tun.strict-route == true' \
    "$config" &>/dev/null || return 0
  addresses=''
  for address in "$source" "$local_address"; do
    case "$address" in
      *:*) address=$address/128 ;;
      *.*) address=$address/32 ;;
      *) continue ;;
    esac
    addresses=${addresses:+$addresses,}$address
  done
  [ -n "$addresses" ] || return 0
  SSH_ROUTE_EXCLUDES=$addresses "$BIN_YQ" -i '
    .tun.route-exclude-address = ((.tun.route-exclude-address // []) + (strenv(SSH_ROUTE_EXCLUDES) | split(",")) | unique)
  ' "$config"
}

_build_runtime_config() {
  local profiles=${CLASH_PROFILES_META:-}
  [ -f "$profiles" ] || profiles=/dev/null
  # shellcheck disable=SC2016
  PROFILE_STORE=$profiles CLASHCTL_KERNEL=${CLASHCTL_KERNEL:-mihomo} "$BIN_YQ" eval-all '
      ########################################
      #              Load Files              #
      ########################################
      select(fileIndex==0) as $config |
      select(fileIndex==1) as $mixin |

      ########################################
      #              Deep Merge              #
      ########################################
      $mixin |= del(._custom) |
      (($config // {}) * $mixin) as $runtime |
      $runtime |

      ########################################
      #                 Tun                  #
      ########################################
      (((.tun.enable // false) == true)) as $tunOn |
      # 没拿到全局 IPv6 地址时，严格路由会拒绝发往链路本地地址的 DHCPv6 应答。
      with(select($tunOn and .tun.strict-route == true and strenv(CLASHCTL_KERNEL) == "mihomo" and
                  ((.tun.route-exclude-address // []) | any_c(. == "fe80::/10") | not));
        .tun.route-exclude-address += ["fe80::/10"]
      ) |
      # 仅在 Tun 开启且缺少 DNS 配置时补齐，避免劫持的查询收到 SERVFAIL。
      # allow-lan 不限制 DNS 监听，默认只在回环地址提供解析。
      (select($tunOn and ((.dns // {}) | keys | length) == 0) | .dns = {
        "enable": true,
        "listen": "127.0.0.1:1053",
        "enhanced-mode": "fake-ip",
        "nameserver": ["114.114.114.114", "8.8.8.8"]
      }) // . |

      ########################################
      #               Rules                  #
      ########################################
      .rules = (
        ($mixin.rules.prepend // []) +
        ($config.rules // []) +
        ($mixin.rules.append // [])
      ) |

      ########################################
      #                Proxies               #
      ########################################
      .proxies = (
        ($mixin.proxies.prepend // []) +
        (
          ($config.proxies // []) as $configList |
          ($mixin.proxies.override // []) as $overrideList |
          $configList | map(
            . as $configItem |
            (
              $overrideList[] | select((.name | tostring | @base64) == ($configItem.name | tostring | @base64))
            ) // $configItem
          )
        ) +
        ($mixin.proxies.append // [])
      ) |
      # 只修改命中的静态节点，避免订阅更新时把密码等字段固定在 Mixin 中。
      # yq 的字符串比较和动态键允许通配符，编码后精确匹配节点名。
      (($mixin.proxies.patch // {}) | with_entries(.key |= @base64)) as $patch |
      with(select(($patch | length) > 0);
        .proxies[] |= (
          (.name | tostring | @base64) as $name |
          with(select($patch | has($name)); . *= $patch[$name])
        )
      ) |
      # Hysteria2 的 QUIC 出站不能在 system 栈下绕过 Meta TUN，默认模板使用 gVisor。
      # 兼容常见分享链接的 auth 别名，同时避免 auth 与 password 并存导致认证失败。
      # 分享链接常用伪装 SNI 和自签证书，运行配置按项目约定跳过该节点的证书校验。
      with(select(strenv(CLASHCTL_KERNEL) == "mihomo");
        .proxies[] |= with(select(.type == "hysteria2");
          with(select((has("password") | not) and (.auth | tag) == "!!str" and .auth != "");
            .password = .auth
          ) |
          del(.auth) |
          .["skip-cert-verify"] = true
        )
      ) |

      # 仅为当前订阅中的两个静态节点设置两跳，丢失任一端时拒绝降级为直连出口。
      with(select($mixin.proxies.chain != null and strenv(CLASHCTL_KERNEL) == "mihomo");
        $mixin.proxies.chain as $chain |
        (load(strenv(PROFILE_STORE)) // {}) as $store |
        (($store.use // "") | tostring | @base64) as $current |
        [$store.profiles[] | select((.name | tostring | @base64) == $current)] as $selected |
        ($selected[0].path // "") as $profile |
        with(select(($current != "" and (($selected | length) != 1 or $profile == "")) or
                    ($chain.profile != "" and ($store | has("use") | not)));
          error("无法确认两跳代理所属订阅，请检查订阅记录或执行 clashctl node chain --off")) |
        with(select(($chain.profile | @base64) == ($profile | @base64));
          ($chain.entry | @base64) as $entry |
          ($chain.exit | @base64) as $exit |
          [.proxies[] | select(.name != "GLOBAL" and .server != null and (.dialer-proxy // "") == "") | .name | tostring | @base64] as $nodes |
          with(select($entry == $exit or ($nodes | map(select(. == $entry)) | length) != 1 or
                     ($nodes | map(select(. == $exit)) | length) != 1);
            error("两跳代理需要两个不同且未设置 dialer-proxy 的静态节点，请检查订阅或执行 clashctl node chain --off")) |
          .proxies[] |= with(select((.name | tostring | @base64) == $exit); .dialer-proxy = $chain.entry)
        )
      ) |

      ########################################
      #             ProxyGroups              #
      ########################################
      .proxy-groups = (
        ($mixin.proxy-groups.prepend // []) +
        (
          ($config.proxy-groups // []) as $configList |
          ($mixin.proxy-groups.override // []) as $overrideList |
          $configList | map(
            . as $configItem |
            (
              $overrideList[] | select((.name | tostring | @base64) == ($configItem.name | tostring | @base64))
            ) // $configItem
          )
        ) +
        ($mixin.proxy-groups.append // [])
      ) |

      ########################################
      #         ProxyGroups Inject           #
      ########################################
      (($mixin.proxy-groups.inject // {}) | with_entries(.key |= (tostring | @base64))) as $inj |
      .proxy-groups[] |= (
        (.name | tostring | @base64) as $id |
        ($inj | .[$id] // []) as $extra |
        # 只有 use 的组若未指定注入，保留原有的提供者配置。
        with(
          select((.proxies | type) == "!!seq" or ($extra | length) > 0);
          .proxies = ((.proxies // []) + $extra | unique)
        )
      )
    ' "$1" "$CLASH_CONFIG_MIXIN"
}
tunstatus() {
  _tun_is_active && {
    printf 'Tun 状态：启用\n'
    return 0
  }
  printf 'Tun 状态：关闭\n' >&2
  return 1
}
_is_tun_enabled() {
  "$BIN_YQ" -e '.tun.enable == true' "$CLASH_CONFIG_RUNTIME" >&/dev/null
}
_merge_config_restart() {
  local was_tun_active=false

  tunstatus >&/dev/null && was_tun_active=true
  # rc=1：合并/校验失败，runtime 保持旧配置。
  _merge_config || return 1

  if [ "${was_tun_active}" = true ]; then
    service_sudo_stop >/dev/null || return 2
    service_is_active >&/dev/null && {
      _errorcat "请先关闭 Tun 模式"
      return 2
    }
  else
    service_stop >&/dev/null || return 2
  fi

  sleep 0.1

  # rc=2：合并成功（runtime 已是新配置）但服务重启失败
  if _is_tun_enabled; then
    service_sudo_start >/dev/null || return 2
    sleep 1
    tunstatus >&/dev/null || {
      _errorcat "Tun 模式重启失败，请检查代理内核日志"
      return 2
    }
  else
    service_start >/dev/null || return 2
  fi
}
