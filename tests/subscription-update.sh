#!/usr/bin/env bash
# 真实 yq、订阅锁、配置合并和落盘，仅替换下载、内核校验及服务操作。
set -euo pipefail
REPO_DIR=$(cd -- "$(dirname -- "$0")/.." && pwd -P)
WORK_DIR=$(mktemp -d)
trap 'rm -rf -- "$WORK_DIR"' EXIT
fail() { printf 'FAIL: %s\n' "$*" >&2; exit 1; }
export CLASHCTL_HOME="$WORK_DIR/home" CLASHCTL_KERNEL=mihomo CLASHCTL_COLOR=never
. "$REPO_DIR/scripts/lib/common.sh"
. "$REPO_DIR/scripts/lib/config.sh"
. "$REPO_DIR/scripts/lib/convert.sh"
. "$REPO_DIR/scripts/lib/shell.sh"
. "$REPO_DIR/scripts/cmd/sub.sh"
BIN_YQ=${TEST_YQ:-yq}
mkdir -p "$CLASH_PROFILES_DIR" "$CLASH_RESOURCES_DIR"
primary="$CLASH_PROFILES_DIR/primary.yaml"
secondary="$CLASH_PROFILES_DIR/secondary.yaml"
old='https://example.invalid/old'
new='https://example.invalid/new?token=private%20token&name=a:b#1'
other='https://example.invalid/other'
cat >"$CLASH_PROFILES_META" <<EOF
use: 订阅 A
profiles:
  - {name: 订阅 A, url: "$old", path: "$primary", userinfo: "total=120", updated: old}
  - {name: 备用, url: "$other", path: "$secondary", userinfo: "total=80", updated: old}
EOF
printf 'proxies: [{name: old}]\n' >"$primary"
cp "$primary" "$secondary"
cp "$primary" "$CLASH_CONFIG_BASE"
printf 'mode: rule\n' >"$CLASH_CONFIG_MIXIN"
_valid_config() { "$BIN_YQ" -e '(.mode // "rule") != "invalid"' "$1" >/dev/null; }
_tun_is_active() { return 1; }
service_stop() { printf 'stop\n' >>"$WORK_DIR/service"; }
service_start() { printf 'start\n' >>"$WORK_DIR/service"; return "${FAIL_START:-0}"; }
_download_raw_config() {
    [ ! -d "$CLASH_PROFILES_LOCK.d" ] || fail 'download inside lock'
    printf '%s\n' "$2" >>"$WORK_DIR/requests"
    case $2 in
    */fail*) printf 'private diagnostic %s\n' "$2" >&2; return 1 ;;
    */invalid) printf 'proxies: []\n' >"$1"; return ;;
    */other) FETCH_USERINFO='total=200' ;;
    esac
    printf 'proxies: [{name: new}]\n' >"$1"
    if [ -n "${CONCURRENT_EDIT:-}" ]; then
        "$BIN_YQ" -i "$CONCURRENT_EDIT" "$CLASH_PROFILES_META"
    fi
}
out="$WORK_DIR/output"
: >"$CLASH_PROFILES_LOG"
update() { clashsub update "$@" >"$out" 2>&1; }
reject() { if update "$@"; then fail 'update unexpectedly succeeded'; fi; }
assert_clean() {
    [ ! -e "$CLASH_PROFILES_LOCK.d" ] || fail 'lock leaked'
    [ -z "$(find "$CLASHCTL_HOME" \( -name '.fetch.*' -o -name '*.update.*' -o -name '*.bak' \) -print -quit)" ] ||
        fail 'temporary files leaked'
}
assert_unchanged() {
    for item in profiles.yaml profiles/primary.yaml profiles/secondary.yaml config.yaml runtime.yaml; do
        cmp "$CLASH_DATA_DIR/$item" "$WORK_DIR/before/$item" || fail "$item changed after rejection"
    done
    [ ! -e "$WORK_DIR/service" ] || fail 'unexpected service restart'
    assert_clean
}
_merge_config
cp -a "$CLASH_DATA_DIR" "$WORK_DIR/before"
reject --all --url "$new"
reject --url
reject --url ''
reject --url=--help
reject --url $'https://example.invalid/a\nb'
reject --url "$new" --url "$other"
reject --url "$other"
reject 备用 --url "$old"
reject --raw --convert --url "$new"
reject 不存在 --url "$new"
reject '订阅 ?' --url "$new"
reject '订阅 *' --url "$new"
if _sub_url_exists 'https://example.invalid/ol?'; then fail 'URL wildcard matched a different link'; fi
[ ! -e "$WORK_DIR/requests" ] || fail 'bad input or duplicate triggered a download'
reject --raw --url 'https://example.invalid/fail?private-token'
[ -s "$WORK_DIR/requests" ] || fail 'new URL did not reach the downloader'
if grep -q 'private-token' "$out" "$CLASH_PROFILES_LOG"; then fail 'failed replacement exposed the URL'; fi
if clashsub add --raw 'https://example.invalid/fail?private-token' >"$out" 2>&1; then fail 'failed download accepted'; fi
grep -q 'private diagnostic' "$out" || fail 'add lost the download diagnostic'
if grep -q 'private-token' "$out"; then fail 'add diagnostic exposed the URL'; fi
reject --raw --url 'https://example.invalid/invalid'
printf 'mode: invalid\n' >"$CLASH_CONFIG_MIXIN"
reject --url "$new"
assert_unchanged
printf 'mode: rule\n' >"$CLASH_CONFIG_MIXIN"

# 选择订阅名写入失败时不能切换服务，写入空间不足也不能截断原主配置。
(
    fail_selection() {
        [[ "$*" != *'.use = strenv(PROFILE_NAME)'* ]] || return 1
        "${TEST_YQ:-yq}" "$@"
    }
    if BIN_YQ=fail_selection clashsub use 备用 >"$out" 2>&1; then fail 'selection write failed silently'; fi
    assert_unchanged
)
(
    cat() {
        case ${1:-} in
        "$secondary"|*/.profile.update.*/next|*.bak) printf partial; return 1 ;;
        esac
        command cat "$@"
    }
    if clashsub use 备用 >"$out" 2>&1; then fail 'partial base write accepted'; fi
    assert_unchanged
    reject --url "$new"
    assert_unchanged
)

# 切换 BASE 后中断，仍须完成回滚并释放锁。
(
    _merge_config_restart() { kill -TERM "$BASHPID"; return 1; }
    rc=0
    update --url "$new" || rc=$?
    [ "$rc" = 143 ] || fail 'interrupt status lost'
    assert_unchanged
    rc=0
    clashsub use 备用 >"$out" 2>&1 || rc=$?
    [ "$rc" = 143 ] || fail 'selection lost interrupt status'
    assert_unchanged
)
# 删除操作读取当前订阅时被中断，不能把读取失败当作未选中。
(
    _sub_current() { kill -TERM "$_DIRECTORY_LOCK_PID"; return 1; }
    rc=0
    clashsub del '订阅 A' >"$out" 2>&1 || rc=$?
    [ "$rc" = 143 ] || fail 'deletion lost interrupt status'
    assert_unchanged
)
# 旧订阅的缓存即使缺失，仍须保留路径。重名的本地文件不能抢占该路径。
rm -- "$primary"
clashsub add --raw --name primary "$new" >"$out" 2>&1 || fail 'could not add a colliding profile'
[ "$(_sub_get primary path)" = "$CLASH_PROFILES_DIR/primary-2.yaml" ] || fail 'missing cache path reused'
[ ! -e "$primary" ] || fail 'addition replaced the missing cache of a different profile'
clashsub del primary >"$out" 2>&1 || fail 'could not delete new profile'
cp "$WORK_DIR/before/profiles.yaml" "$CLASH_PROFILES_META"
cp "$WORK_DIR/before/profiles/primary.yaml" "$primary"
assert_unchanged

# 记录写入失败时，不留下无主缓存，也不删除已有缓存。
(
    fail_edit() {
        [ "$1" != -i ] && [ -z "${PROFILE_PATH+x}" ] || return 1
        "${TEST_YQ:-yq}" "$@"
    }
    if BIN_YQ=fail_edit clashsub add --raw --name third "$new" >"$out" 2>&1; then fail 'add ignored metadata error'; fi
    [ ! -e "$CLASH_PROFILES_DIR/third.yaml" ] || fail 'failed addition left an orphan'
    if BIN_YQ=fail_edit clashsub del 备用 >"$out" 2>&1; then fail 'delete ignored metadata error'; fi
    assert_unchanged
)

# 损坏的订阅路径不能覆盖或删除运行文件、其他订阅，硬链接也必须拒绝。
ln "$CLASH_CONFIG_RUNTIME" "$WORK_DIR/alias"
ln "$primary" "$WORK_DIR/shared"
for alias in "$CLASH_PROFILES_META" "$CLASH_CONFIG_BASE" "$CLASH_CONFIG_RUNTIME" "$CLASH_CONFIG_MIXIN" \
    "$WORK_DIR/alias" "$primary" "$WORK_DIR/shared" "$CLASH_PROFILES_DIR/./primary.yaml"; do
    ALIAS_PATH=$alias "$BIN_YQ" -i '.profiles[1].path = strenv(ALIAS_PATH)' "$CLASH_PROFILES_META"
    cp "$CLASH_PROFILES_META" "$WORK_DIR/aliased"
    reject 备用 --url "$new"
    if clashsub del 备用 >"$out" 2>&1; then fail 'unsafe deletion succeeded'; fi
    cmp "$WORK_DIR/aliased" "$CLASH_PROFILES_META" || fail 'unsafe operation changed metadata'
    [ -f "$alias" ] || fail 'deletion removed shared file'
    cp "$WORK_DIR/before/profiles.yaml" "$CLASH_PROFILES_META"
    assert_unchanged
done

# 模拟跨盘复制中途失败、订阅文件替换失败、元数据和 runtime 发布失败。
mkdir "$WORK_DIR/fail"
cat >"$WORK_DIR/fail/mv" <<'EOF'
#!/usr/bin/env bash
dst=${!#}
case "$dst" in
    "$FAIL_AT") exit 1 ;;
    */.profile.update.*/next)
        if [ "$FAIL_AT" = copy ]; then printf partial >"$dst"; exit 1; fi ;;
esac
exec /bin/mv "$@"
EOF
chmod +x "$WORK_DIR/fail/mv"
for target in copy "$primary" "$CLASH_PROFILES_META" "$CLASH_CONFIG_BASE" "$CLASH_CONFIG_RUNTIME"; do
    PATH="$WORK_DIR/fail:$PATH" FAIL_AT=$target reject --url "$new"
    assert_unchanged
done
for target in "$CLASH_PROFILES_META" "$CLASH_CONFIG_BASE" "$CLASH_CONFIG_RUNTIME"; do
    if PATH="$WORK_DIR/fail:$PATH" FAIL_AT=$target clashsub use 备用 >"$out" 2>&1; then fail "switched despite failure at $target"; fi
    assert_unchanged
done

# 普通更新和换链接都不能覆盖下载期间的并发操作。
CONCURRENT_EDIT='.use = "备用"' reject --url "$new"
[ "$(_sub_current)" = 备用 ] && [ "$(_sub_get '订阅 A' url)" = "$old" ] || fail 'implicit update followed a stale selection'
cp "$WORK_DIR/before/profiles.yaml" "$CLASH_PROFILES_META"
assert_unchanged
for expression in '.profiles[0].url = "file:///changed"' '.profiles[0].path = "/changed"' \
    '.profiles[1].url = strenv(NEW_URL)' 'del(.profiles[0])'; do
    NEW_URL=$new CONCURRENT_EDIT=$expression reject '订阅 A' --url "$new"
    NEW_URL=$new "$BIN_YQ" "$expression" "$WORK_DIR/before/profiles.yaml" >"$WORK_DIR/expected"
    cmp "$WORK_DIR/expected" "$CLASH_PROFILES_META" || fail 'concurrent metadata overwritten'
    cp "$WORK_DIR/before/profiles.yaml" "$CLASH_PROFILES_META"
    assert_unchanged
done
CONCURRENT_EDIT='.profiles[0].url = "file:///changed"' reject --raw
[ "$(_sub_get '订阅 A' url)" = file:///changed ] || fail 'stale update reverted a new URL'
cp "$WORK_DIR/before/profiles.yaml" "$CLASH_PROFILES_META"
assert_unchanged

update --url="$new" --raw || { cat "$out"; fail 'current replacement failed'; }
[ "$(_sub_current)" = '订阅 A' ] && [ "$(_sub_get '订阅 A' url)" = "$new" ] || fail 'selected profile changed'
[ "$(_sub_get '订阅 A' path)" = "$primary" ] && [ "$(_sub_get '订阅 A' updated)" != old ] || fail 'wrong path or timestamp'
[ -z "$(_sub_get '订阅 A' userinfo)" ] || fail 'new URL inherited the old allowance'
if grep -Fq 'private%20token' "$out" "$CLASH_PROFILES_LOG"; then fail 'replacement exposed the URL'; fi
if clashsub add "$new" >"$out" 2>&1; then fail 'duplicate added'; fi
if grep -Fq 'private%20token' "$out"; then fail 'duplicate error exposed the URL'; fi
cmp "$primary" "$CLASH_CONFIG_BASE" || fail 'new profile was not activated'
"$BIN_YQ" -e '.proxies[0].name == "new"' "$CLASH_CONFIG_RUNTIME" >/dev/null
[ "$(<"$WORK_DIR/service")" = $'stop\nstart' ] || fail 'wrong restart count'
cp "$CLASH_CONFIG_RUNTIME" "$WORK_DIR/current"
rm "$WORK_DIR/service"

update 备用 --url - <<<"$old" || fail 'stdin replacement failed'
[ "$(_sub_get 备用 url)" = "$old" ] && [ "$(_sub_get 备用 path)" = "$secondary" ] || fail 'wrong inactive profile'
[ "$(_sub_current)" = '订阅 A' ] && [ ! -e "$WORK_DIR/service" ] || fail 'inactive update affected active service'
cmp "$CLASH_CONFIG_RUNTIME" "$WORK_DIR/current" || fail 'inactive update changed runtime'
update 备用 --url "$other" || fail 'userinfo replacement failed'
[ "$(_sub_get 备用 userinfo)" = 'total=200' ] || fail 'new allowance missing'
update --all --raw || fail 'regular batch update failed'
tail -2 "$WORK_DIR/requests" | grep -Fqx "$new" || fail 'batch update used the old URL'
if grep -Fq 'private%20token' "$out" "$CLASH_PROFILES_LOG"; then fail 'batch update exposed the new URL'; fi

# 服务重启失败时，新的 BASE 和 runtime 已发布，元数据必须与之保持一致。
FAIL_START=1 reject --url "$old"
grep -q '服务重启失败' "$out" || fail 'service failure not explained'
[ "$(_sub_get '订阅 A' url)" = "$old" ] || fail 'service failure reverted metadata only'
if FAIL_START=1 clashsub use 备用 >"$out" 2>&1; then fail 'restart failure lost during selection'; fi
[ "$(_sub_current)" = 备用 ] && cmp "$secondary" "$CLASH_CONFIG_BASE" || fail 'selection changed after failed restart'
clashsub use '订阅 A' >"$out" 2>&1 || fail 'could not reselect original subscription'

# 订阅名允许字面量问号、星号，不能改到同前缀的另一条记录。
_sub_rename_locked 备用 '订阅 *' >/dev/null
update '订阅 *' --url "$new" || fail 'literal profile name was not accepted'
[ "$(_sub_get '订阅 *' url)" = "$new" ] && [ "$(_sub_get '订阅 A' url)" = "$old" ] || fail 'wildcard update changed a sibling profile'
_sub_del_locked '订阅 *' >/dev/null
_sub_has '订阅 A' || fail 'wildcard deletion removed the selected profile'
if grep -Fq 'private%20token' "$CLASH_PROFILES_LOG"; then fail 'profile log exposed private link'; fi
assert_clean
printf 'subscription-update: ok\n'
