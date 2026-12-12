#!/usr/bin/env bash
set -euo pipefail

REPO_DIR=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/.." && pwd -P)
WORK_DIR=$(mktemp -d)
trap 'rm -rf -- "$WORK_DIR"' EXIT

CLASH_RESOURCES_DIR="$WORK_DIR/resources"
CLASH_CONFIG_DEBUG="$WORK_DIR/last-failed.yaml"
CLASH_CONFIG_DEBUG_RAW="$WORK_DIR/last-failed.raw"
BIN_SUBCONVERTER_LOG="$WORK_DIR/converter.log"
mkdir -p "$CLASH_RESOURCES_DIR"

# shellcheck source=../scripts/cmd/sub.sh
. "$REPO_DIR/scripts/cmd/sub.sh"

_download_convert_config() { cp "$WORK_DIR/input" "$1"; }
_normalize_sub_config() { [ -s "$1" ]; }
_valid_config() { grep -q '^config: valid$' "$1"; }
_valid_sub_nodes() { grep -q '^nodes: present$' "$1"; }

assert_rejected() {
    rm -f "$CLASH_CONFIG_DEBUG"
    if _sub_download 'https://example.com/sub' convert >"$WORK_DIR/out" 2>&1; then
        printf 'invalid converted subscription was accepted\n' >&2
        exit 1
    fi
    [ -z "$_SUB_DL_FILE" ] || exit 1
    if [ -s "$WORK_DIR/input" ]; then
        cmp -s "$WORK_DIR/input" "$CLASH_CONFIG_DEBUG" || exit 1
    else
        [ ! -e "$CLASH_CONFIG_DEBUG" ] || exit 1
    fi
}

printf 'config: invalid\nnodes: present\n' >"$WORK_DIR/input"
assert_rejected

printf 'config: valid\nnodes: absent\n' >"$WORK_DIR/input"
assert_rejected

: >"$WORK_DIR/input"
assert_rejected

printf 'config: valid\nnodes: present\n' >"$WORK_DIR/input"
if ! _sub_download 'https://example.com/sub' convert >"$WORK_DIR/out" 2>&1; then
    cat "$WORK_DIR/out" >&2
    exit 1
fi
[ -s "$_SUB_DL_FILE" ] || exit 1
cmp -s "$WORK_DIR/input" "$_SUB_DL_FILE" || exit 1

# 宽松 umask 下也不能放宽转码文件、原始订阅和下载诊断的权限。
(
    . "$REPO_DIR/scripts/lib/convert.sh"
    umask 000
    BIN_YQ=${TEST_YQ:-yq}
    _ui_emit_fd() { :; }
    _ui_warn() { :; }
    _okcat() { :; }
    _valid_config() { return 1; }
    _download_raw_config() {
        stat -Lc %a /proc/self/fd/2 >"$WORK_DIR/error-mode"
        # iconv 是可选依赖。可转码时走 GBK，其余环境仍检查原文和诊断文件。
        printf 'proxies: [{name: 节点}]\n' | iconv -f UTF-8 -t GBK >"$1" 2>/dev/null ||
            printf 'proxies: [{name: 节点}]\n' >"$1"
    }
    _download_convert_config() {
        stat -c %a "$1" "$1.raw" >"$WORK_DIR/source-modes"
        return 1
    }
    if _sub_download https://example.invalid/sub auto; then exit 1; fi
    [ "$(<"$WORK_DIR/error-mode")" = 600 ] || { echo 'download diagnostics are not private' >&2; exit 1; }
    [ "$(<"$WORK_DIR/source-modes")" = $'600\n600' ] || { echo 'conversion files are not private' >&2; exit 1; }
    for artifact in "$CLASH_CONFIG_DEBUG" "$CLASH_CONFIG_DEBUG_RAW"; do
        [ "$(stat -c %a "$artifact")" = 600 ] && grep -q '节点' "$artifact" || exit 1
    done
    [ "$(umask)" = 0000 ] || exit 1
)

printf 'sub-convert-validation: ok\n'
