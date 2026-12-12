#!/usr/bin/env bash

# 只在本机解析分享链接。字段名由白名单约束，值通过环境传给 yq，不能成为 YAML 表达式。
_sub_share_config() {
    local uri=$1 kind=${1%%:*} auth server port name query item key
    [[ $uri == "$kind://"* && $uri != *[[:cntrl:]]* ]] || return 1
    case ${kind,,} in
    hy2 | hysteria2) kind=hysteria2 ;;
    vless) kind=vless ;;
    *) return 1 ;;
    esac
    local pattern='^([^@/?#]+)@(\[[0-9a-fA-F:.]+\]|[a-zA-Z0-9._-]+)(:([0-9]{1,5}))?/?(\?([^#]*))?(#(.*))?$'
    [[ ${uri#*://} =~ $pattern ]] || return 1
    auth=${BASH_REMATCH[1]}
    server=${BASH_REMATCH[2]}
    server=${server#\[}
    server=${server%\]}
    port=${BASH_REMATCH[4]}
    query=${BASH_REMATCH[6]}
    name=${BASH_REMATCH[8]:-$kind}
    if [ "$kind" = vless ]; then
        [[ $auth =~ ^[[:xdigit:]]{8}-[[:xdigit:]]{4}-[[:xdigit:]]{4}-[[:xdigit:]]{4}-[[:xdigit:]]{12}$ ]] && [ -n "$port" ] || return 1
    fi
    port=${port:-443}
    _valid_port "$port" || return 1
    port=$((10#$port))
    local -a parts=()
    local -A seen=()
    IFS='&' read -r -a parts <<<"$query"
    for item in "${parts[@]}"; do
        [ -n "$item" ] || continue
        [[ $item == *=* ]] || return 1
        key=${item%%=*}
        [[ $key =~ ^[a-zA-Z][a-zA-Z0-9-]*$ ]] || return 1
        case $kind/$key in
        */sni | */alpn | */insecure | */allowInsecure) ;;
        hysteria2/obfs | hysteria2/obfs-password | hysteria2/pinSHA256 | hysteria2/up | hysteria2/down) ;;
        vless/type | vless/security | vless/encryption | vless/flow | vless/fp | vless/pbk | vless/sid | vless/host | vless/path | vless/serviceName | vless/headerType | vless/mode) ;;
        *) return 1 ;;
        esac
        [ -z "${seen[$key]:-}" ] || return 1
        seen[$key]=1
    done
    [[ -z ${seen[insecure]:-} || -z ${seen[allowInsecure]:-} ]] || return 1
    KIND=$kind AUTH=$auth SERVER=$server PORT=$port LABEL=$name QUERY=$query "$BIN_YQ" -n -e '
      (strenv(QUERY) | split("&") | map(select(length > 0) |
        capture("^(?P<key>[^=]+)=(?P<value>.*)$") | .value |= @urid) | from_entries) as $q |
      (strenv(AUTH) | sub("\\+"; "%2B") | @urid) as $auth |
      (strenv(LABEL) | sub("\\+"; "%2B") | @urid | sub("^自建节点$"; "自建节点-1")) as $name |
      ($q.insecure // $q.allowInsecure // "0") as $insecure |
      with(select((($insecure | test("^(0|false|1|true)$")) | not) or
        ([$auth, $name] + [$q[]] | any_c(test("[[:cntrl:]]")))); error("invalid share parameters")) |
      {"name": $name, "type": strenv(KIND), "server": strenv(SERVER), "port": env(PORT), "udp": true} |
      with(select($q.alpn != null); .alpn = ($q.alpn | split(","))) |
      with(select($insecure == "true" or $insecure == "1"); .skip-cert-verify = true) |
      with(select(.type == "hysteria2" and (
        (($q.obfs == null and $q.obfs-password == null) or
        ($q.obfs == "salamander" and ($q.obfs-password | length) > 0)) | not)); error("invalid obfs")) |
      with(select(.type == "hysteria2");
        .password = $auth |
        . *= ($q | pick(["sni", "obfs", "obfs-password", "up", "down"])) |
        with(select($q.pinSHA256 != null); .fingerprint = $q.pinSHA256)
      ) |
      with(select(.type == "vless");
        .uuid = $auth |
        .network = ($q.type // "tcp") |
        with(select(.network == "raw"); .network = "tcp") |
        .tls = ($q.security == "tls" or $q.security == "reality") |
        with(select($q.sni != null); .servername = $q.sni) |
        with(select($q.fp != null); .client-fingerprint = $q.fp) |
        with(select($q.flow != null); .flow = $q.flow) |
        with(select($q.security == "reality"); .reality-opts = {"public-key": $q.pbk, "short-id": ($q.sid // "")}) |
        with(select(.network == "ws");
          .ws-opts.path = ($q.path // "/") |
          with(select($q.host != null); .ws-opts.headers.Host = $q.host)
        ) |
        with(select(.network == "grpc"); .grpc-opts.grpc-service-name = ($q.serviceName // ""))
      ) |
      with(select(.type == "vless" and ((
        (.network | test("^(tcp|ws|grpc)$")) and (($q.security // "none") | test("^(none|tls|reality)$")) and
        (.tls or ($q.sni == null and $q.alpn == null and $q.fp == null and $q.flow == null and .skip-cert-verify == null)) and
        ($q.security == "reality" or ($q.pbk == null and $q.sid == null)) and
        ($q.security != "reality" or ($q.pbk | length) > 0) and
        (.network == "ws" or ($q.host == null and $q.path == null)) and
        (.network == "grpc" or ($q.serviceName == null and $q.mode == null)) and
        ($q.encryption // "none") == "none" and ($q.headerType // "none") == "none" and ($q.mode // "gun") == "gun"
      ) | not)); error("invalid VLESS options")) |
      {"mode": "rule", "proxies": [.], "proxy-groups": [{"name":"自建节点","type":"select","proxies":[$name]}], "rules":["MATCH,自建节点"]}
    '
}
