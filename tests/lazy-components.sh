#!/usr/bin/env bash
# 首次使用 UI/订阅转换器走真实组件安装，只替换网络和运行中的服务。
set -euo pipefail
REPO_DIR=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/.." && pwd -P)
WORK_DIR=$(mktemp -d)
trap 'rm -rf -- "$WORK_DIR"' EXIT
fail() { printf 'FAIL: %s\n' "$*" >&2; exit 1; }
command -v zsh >/dev/null || fail 'zsh is required'
export COMPONENT_FIXTURES="$WORK_DIR/fixtures" COMPONENT_DOWNLOADS="$WORK_DIR/downloads"
mkdir -p "$COMPONENT_FIXTURES/subconverter" "$WORK_DIR/bin"
printf '#!/bin/sh\nexit 0\n' >"$COMPONENT_FIXTURES/subconverter/subconverter"
chmod 0755 "$COMPONENT_FIXTURES/subconverter/subconverter"
printf 'server:\n  port: 25500\n' >"$COMPONENT_FIXTURES/subconverter/pref.example.yml"
tar -czf "$COMPONENT_FIXTURES/converter.tar.gz" -C "$COMPONENT_FIXTURES" subconverter
python3 - "$COMPONENT_FIXTURES/ui.zip" <<'PY'
import sys, zipfile
with zipfile.ZipFile(sys.argv[1], 'w') as archive:
    archive.writestr('dist/index.html', '<html>fixture</html>')
PY
cat >"$WORK_DIR/bin/curl" <<'STUB'
#!/usr/bin/env bash
destination=''
while [ "$#" -gt 0 ]; do
    case "$1" in
    --output) destination=$2; shift ;;
    --config)
        IFS= read -r line
        [ "$line" = 'url = "https://example.invalid/ui.zip?key=private"' ] || exit 91
        echo called >>"$UI_REQUESTS"
        if [ "$FAIL_CUSTOM" = true ]; then echo private >&2; exit 22; fi
        [ "$FAIL_CUSTOM" != switch ] || printf '\n# changed\n' >>"$CLASHCTL_HOME/data/runtime.yaml"
        cp "$COMPONENT_FIXTURES/custom.zip" "$destination"
        exit ;;
    http://* | https://*) url=$1 ;;
    esac
    shift
done
case "$url" in
*/releases/latest) printf '{"tag_name":"v1.2.3"}' ;;
*/dist.zip | */subconverter_*.tar.gz)
    [ "${FAIL_DOWNLOAD:-0}" = 0 ] || exit 22
    case "$url" in
    */dist.zip) name=ui; file=ui.zip ;;
    *) name=subconverter; file=converter.tar.gz ;;
    esac
    printf '%s\n' "$name" >>"$COMPONENT_DOWNLOADS"
    cp "$COMPONENT_FIXTURES/$file" "$destination"
    ;;
http://localhost:25500/version) printf fixture ;;
https://api64.ipify.org) printf 127.0.0.1 ;;
*) printf 'unexpected URL: %s\n' "$url" >&2; exit 99 ;;
esac
STUB
chmod +x "$WORK_DIR/bin/curl"
cat >"$WORK_DIR/probe.sh" <<'PROBE'
. "$CLASHCTL_HOME/scripts/cmd/clashctl.sh" || exit 1
clashctl ui || exit 1
clashctl ui || exit 1
[ -f "$CLASH_RESOURCES_DIR/dist/index.html" ] || exit 1
[ ! -e "$CLASH_RESOURCES_DIR/dist/.clashctl-pending" ] || exit 1
[ "$(grep -c '^ui$' "$COMPONENT_DOWNLOADS")" = 1 ] || exit 1
_start_convert || exit 1
_start_convert || exit 1
[ -x "$BIN_SUBCONVERTER" ] && [ -f "$BIN_SUBCONVERTER_CONFIG" ] || exit 1
[ "$(grep -c '^subconverter$' "$COMPONENT_DOWNLOADS")" = 1 ] || exit 1
# 下载失败应阻止后续使用，保留原来的错误返回值。
rm -rf "$CLASH_RESOURCES_DIR/dist" "$BIN_SUBCONVERTER_DIR" "$CLASHCTL_HOME/archives"
rm "$CLASHCTL_HOME/service-queried"
export FAIL_DOWNLOAD=1
if clashctl ui; then exit 1; fi
[ ! -e "$CLASHCTL_HOME/service-queried" ] || exit 1
if _start_convert; then exit 1; fi
PROBE
for shell in bash zsh; do
    home_dir="$WORK_DIR/$shell"
    mkdir -p "$home_dir/bin" "$home_dir/resources" "$home_dir/data"
    [ "$shell" != bash ] || mkdir -p "$home_dir/resources/dist/.clashctl-pending"
    # Zsh 转发到 Bash 时会重新加载脚本，模拟函数也必须随之加载。
    cp -a "$REPO_DIR/scripts" "$home_dir/scripts"
    printf '1\n' >"$home_dir/.clashctl-format"
    cat >"$home_dir/scripts/cmd/zz-fixture.sh" <<'STUB'
_detect_ext_addr() { EXT_IP=127.0.0.1; EXT_PORT=9090; }
service_is_active() { touch "$CLASHCTL_HOME/service-queried"; }
STUB
    # 模拟失效时应明确失败，不能借用宿主机上已运行的 systemd 服务。
    printf 'CLASHCTL_KERNEL=mihomo\nINIT_TYPE=nohup\nGH_PROXY=\n' >"$home_dir/.env"
    : >"$COMPONENT_DOWNLOADS"
    shell_args=()
    [ "$shell" != zsh ] || shell_args=(-f)
    PATH="$WORK_DIR/bin:$PATH" CLASHCTL_HOME="$home_dir" "$shell" "${shell_args[@]}" "$WORK_DIR/probe.sh" \
        >"$WORK_DIR/output" 2>&1 || { cat "$WORK_DIR/output"; fail "$shell lazy component installation failed"; }
done
# 自定义来源只允许替换仍为空的占位目录，不能要求运行中的内核清空目录。
(
    export CLASHCTL_HOME="$WORK_DIR/bash" PATH="$WORK_DIR/bin:$PATH"
    . "$CLASHCTL_HOME/scripts/cmd/clashctl.sh"
    ui_path="$CLASH_RESOURCES_DIR/panel/site a"
    mkdir -p "$ui_path/.clashctl-pending"
    cat >"$CLASH_CONFIG_RUNTIME" <<'YAML'
tun: {enable: true}
external-ui: panel
external-ui-name: site a
external-ui-url: https://example.invalid/ui.zip?key=private
YAML
    export UI_REQUESTS="$WORK_DIR/ui-requests" FAIL_CUSTOM=true
    python3 - "$COMPONENT_FIXTURES/custom.zip" <<'PY'
import sys, zipfile
with zipfile.ZipFile(sys.argv[1], 'w') as archive:
    archive.writestr('site/index.html', 'custom page')
PY
    _node_curl() { fail 'used running kernel to overwrite UI'; }
    chmod 0777 "$CLASH_RESOURCES_DIR/panel"
    if clashctl ui >/dev/null 2>&1; then fail 'accepted writable UI ancestor'; fi
    [ ! -e "$UI_REQUESTS" ] || fail 'attempted to download into unsafe directory'
    chmod 0755 "$CLASH_RESOURCES_DIR/panel"
    if clashctl ui >"$WORK_DIR/error" 2>&1; then fail 'custom UI failure ignored'; fi
    ! grep -q private "$WORK_DIR/error" || fail 'custom URL leaked'
    [ -d "$ui_path/.clashctl-pending" ] && [ ! -e "$CLASHCTL_HOME/.ui.lock.d" ] || fail 'failed UI left a lock'
    touch "$ui_path/keep"
    if clashctl ui >/dev/null 2>&1; then fail 'accepted nonempty pending UI'; fi
    [ -f "$ui_path/keep" ] && [ "$(wc -l <"$WORK_DIR/ui-requests")" = 1 ] || fail 'overwrote custom UI data'
    rm -- "$ui_path/keep"
    FAIL_CUSTOM=switch
    if clashctl ui >/dev/null 2>&1; then fail 'published after concurrent config change'; fi
    [ -d "$ui_path/.clashctl-pending" ] || fail 'lost pending state on concurrent change'
    FAIL_CUSTOM=false
    clashctl ui >"$WORK_DIR/ui-output"
    grep -Fq '/ui/site%20a/' "$WORK_DIR/ui-output" || fail 'missing named UI path'
    grep -Fq 'custom page' "$ui_path/index.html" || fail 'wrong UI installed'
    clashctl ui >/dev/null
    [ "$(wc -l <"$WORK_DIR/ui-requests")" = 3 ] || fail 'downloaded installed UI again'
    mkdir -p "$CLASH_RESOURCES_DIR/dist/site"
    touch "$CLASH_RESOURCES_DIR/dist/site/keep"
    cp "$REPO_DIR/resources/mixin.yaml.example" "$CLASH_CONFIG_RUNTIME"
    if clashctl ui >/dev/null 2>&1; then fail 'replaced custom child on default UI install'; fi
    [ -f "$CLASH_RESOURCES_DIR/dist/site/keep" ] || fail 'lost custom child UI'
)
printf 'lazy-components: ok\n'
