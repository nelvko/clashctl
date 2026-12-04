#!/usr/bin/env bash
# 首组认证应分别编码用户名、密码，并在调用 on 的 Shell 中导出可用的 URL。
set -euo pipefail

REPO_DIR=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/.." && pwd -P)
WORK_DIR=$(mktemp -d)
trap 'rm -rf -- "$WORK_DIR"' EXIT
TEST_YQ=${TEST_YQ:-$(command -v yq || true)}
[ -x "$TEST_YQ" ] || { printf 'Set TEST_YQ to a MikeFarah yq v4 executable\n' >&2; exit 1; }
export CLASHCTL_HOME="$WORK_DIR/home" XDG_CACHE_HOME="$WORK_DIR/cache" CLASHCTL_KERNEL=mihomo
mkdir -p "$CLASHCTL_HOME/bin" "$CLASHCTL_HOME/data"
cp -R "$REPO_DIR/scripts" "$CLASHCTL_HOME/"
printf '1\n' >"$CLASHCTL_HOME/.clashctl-format"
printf 'service_is_active() { return 0; }\n' >"$CLASHCTL_HOME/scripts/lib/zz-test.sh"
ln -s -- "$(realpath -- "$TEST_YQ")" "$CLASHCTL_HOME/bin/yq"

check_auth() {
    local credential=$1 authority="$2@127.0.0.1:7890" shell entry
    local -a args
    cat >"$CLASHCTL_HOME/data/runtime.yaml" <<YAML
mixed-port: 7890
authentication:
  - "$credential"
  - "other:unused"
YAML

    for shell in bash zsh fish; do
        case $shell in
        bash) args=(--noprofile --norc); entry=clashctl.sh ;;
        zsh) args=(-f); entry=clashctl.sh ;;
        fish) args=(--no-config); entry=clashctl.fish ;;
        esac
        # shellcheck disable=SC2016  # CLASHCTL_ENTRY 由被测 Shell 展开。
        CLASHCTL_ENTRY="$CLASHCTL_HOME/scripts/cmd/$entry" "$shell" "${args[@]}" -c '
            source "$CLASHCTL_ENTRY" && clashctl on >&2 &&
                printenv http_proxy HTTP_PROXY https_proxy HTTPS_PROXY all_proxy ALL_PROXY
        ' >"$WORK_DIR/actual"
        printf '%s\n' "http://$authority" "http://$authority" "http://$authority" "http://$authority" \
            "socks5h://$authority" "socks5h://$authority" | diff -u - "$WORK_DIR/actual"
    done
}

check_auth 'u:p|' 'u:p%7C'
check_auth 'u@名:p# /|%:\n' 'u%40%E5%90%8D:p%23%20%2F%7C%25%3A%0A'
