#!/usr/bin/env bash
set -euo pipefail

. "${BASH_SOURCE[0]%/*}/lib/common.sh"
export CLASHCTL_HOME="$WORK_DIR/home" CLASHCTL_KERNEL=mihomo
. "$REPO_DIR/scripts/lib/common.sh"
. "$REPO_DIR/scripts/lib/config.sh"
mkdir -p "$CLASHCTL_HOME/data"
cat >"$CLASH_CONFIG_BASE" <<'YAML'
proxies:
  - {name: HK1, type: hysteria2, server: one.test, auth: "0123", sni: wrong.test, udp: true}
  - {name: "HK*", type: hysteria2, server: two.test, auth: other, password: keep}
  - {name: old, type: hysteria, auth: keep}
  - {name: empty, type: hysteria2, auth: ""}
  - {name: custom, type: hysteria2, auth: {token: ignore}}
  - {name: replaced, type: hysteria2, auth: removed}
  - {name: explicit, type: hysteria2, auth: unused, password: ""}
  - {name: "other*", type: http, server: safe.test}
proxy-groups:
  - {name: "组*", type: select, proxies: [DIRECT]}
  - {name: "组?", type: select, proxies: [DIRECT]}
  - {name: 组1, type: select, proxies: [DIRECT]}
  - {name: "JP?", type: select, proxies: [DIRECT]}
  - {name: JP1, type: select, proxies: [DIRECT]}
  - {name: provider, type: select, use: [source]}
  - {name: with-extra, type: select, use: [source]}
YAML
cat >"$CLASH_CONFIG_MIXIN" <<'YAML'
proxies:
  patch:
    "HK*": {sni: literal.test}
    HK1: {sni: correct.test, alpn: [h3]}
    absent: {sni: ignored.test}
  override:
    - {name: replaced, type: http, server: proxy.test}
    - {name: other1, type: http, server: unintended.test, password: one-only}
  append:
    - {name: local, type: hysteria2, auth: local-secret}
proxy-groups:
  override:
    - {name: JP1, type: select, proxies: [REJECT]}
  inject:
    组1: [REJECT, DIRECT, REJECT]
    "组?": [local]
    with-extra: [local]
YAML
cp "$CLASH_CONFIG_BASE" "$WORK_DIR/before"
_build_runtime_config "$CLASH_CONFIG_BASE" >"$CLASH_CONFIG_RUNTIME"
cmp "$CLASH_CONFIG_BASE" "$WORK_DIR/before" || fail 'subscription was changed'
check() {
    "$BIN_YQ" -e "$1" "$CLASH_CONFIG_RUNTIME" >/dev/null || fail "$2"
}
check '.proxies[0].password == "0123" and .proxies[0].auth == null and .proxies[0].skip-cert-verify == true' 'auth-only HY2 node was not normalized'
check '.proxies[0].sni == "correct.test" and .proxies[0].server == "one.test" and .proxies[0].udp == true' 'patch dropped connection options'
check '.proxies[1].sni == "literal.test" and .proxies[1].password == "keep" and .proxies[1].auth == null and .proxies[1].skip-cert-verify == true and .proxies[1].alpn == null' 'literal name or existing password changed'
check '.proxies[2].password == null and .proxies[3].password == null and .proxies[4].password == null' 'unrelated auth was copied'
check '.proxies[5].type == "http" and .proxies[5].auth == null and .proxies[6].password == "" and .proxies[6].auth == null and .proxies[6].skip-cert-verify == true' 'explicit settings overwritten'
check '.proxies[7].server == "safe.test" and .proxies[7].password == null' 'override used a wildcard in the subscription'
check '(.proxies | length) == 9 and .proxies[8].password == "local-secret" and .proxies[8].auth == null and .proxies[8].skip-cert-verify == true' 'unexpected list changes'
check '[.proxies[] | select(.type == "hysteria2" and (.skip-cert-verify != true or has("auth")))] | length == 0' 'Hysteria2 compatibility fields were not normalized'
# 用文本比较组名与成员顺序，避免断言本身把 * 和 ? 当作通配符。
"$BIN_YQ" -r '.proxy-groups[] | .name + ": " + ((.proxies // .use) | join(","))' "$CLASH_CONFIG_RUNTIME" >"$WORK_DIR/groups"
diff -u - "$WORK_DIR/groups" <<'GROUPS' || fail 'group override or injection did not match the exact name'
组*: DIRECT
组?: DIRECT,local
组1: DIRECT,REJECT
JP?: DIRECT
JP1: REJECT
provider: source
with-extra: local
GROUPS
check '.proxy-groups[5] | has("proxies") | not' 'unrelated provider group gained a proxies field'
check '.proxy-groups[6].use[0] == "source"' 'injection removed the provider'
CLASHCTL_KERNEL=clash _build_runtime_config "$CLASH_CONFIG_BASE" >"$CLASH_CONFIG_RUNTIME"
check '.proxies[0].password == null' 'other kernels should keep their authentication schema'
printf 'node-config: ok\n'
