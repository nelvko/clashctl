#!/usr/bin/env bash
# 在同一端口监听两个不同的回环地址，只有配置的地址应收到请求。
set -euo pipefail
. "${BASH_SOURCE[0]%/*}/lib/common.sh"
export CLASHCTL_HOME="$WORK_DIR/home" CLASHCTL_KERNEL=mihomo
. "$REPO_DIR/scripts/lib/common.sh"
. "$REPO_DIR/scripts/lib/config.sh"
. "$REPO_DIR/scripts/cmd/node.sh"
BIN_YQ=${TEST_YQ:-yq}
mkdir -p "$CLASH_DATA_DIR"
check_base() {
    printf 'external-controller: "%s"\n' "$1" >"$CLASH_CONFIG_RUNTIME"
    local base
    base=$(_node_api_base) || fail "controller rejected $1"
    assert_eq "$2" "$base" 'controller URL'
}
check_base 127.0.0.2:9090 http://127.0.0.2:9090
check_base 0.0.0.0:9090 http://127.0.0.1:9090
check_base :9090 http://127.0.0.1:9090
check_base '[::1]:9090' 'http://[::1]:9090'
check_base '[::]:9090' 'http://[::1]:9090'
for invalid in '' '127.0.0.1:' '127.0.0.1:0' '127.0.0.1:65536' '127.0.0.1:9090@other.test:80' \
    '127.256.0.1:80' 'other.test:9090' '9090'; do
    printf 'external-controller: "%s"\n' "$invalid" >"$CLASH_CONFIG_RUNTIME"
    (curl() { touch "$WORK_DIR/request"; }; ! _node_curl GET /version >/dev/null 2>&1) || fail "bad address accepted: $invalid"
    assert_absent "$WORK_DIR/request" 'invalid address reached curl'
done
export REPO_DIR BIN_YQ
python3 - <<'PY'
from http.server import BaseHTTPRequestHandler, HTTPServer
from pathlib import Path
import os, subprocess, threading

hits = []
class API(BaseHTTPRequestHandler):
    def do_PUT(self):
        hits.append((self.client_address[0], self.server.server_address[0], self.path,
                     self.headers.get("Authorization") == "Bearer test-key"))
        self.send_response(204)
        self.end_headers()
    def log_message(self, *args):
        pass

with HTTPServer(("127.0.0.2", 0), API) as target:
    port = target.server_port
    with HTTPServer(("127.0.0.1", port), API) as unrelated:
        for server in [target, unrelated]:
            threading.Thread(target=server.serve_forever, daemon=True).start()
        runtime = Path(os.environ["CLASHCTL_HOME"]) / "data/runtime.yaml"
        runtime.write_text(f"external-controller: 127.0.0.2:{port}\nsecret: test-key\n")
        command = """
        set -eu
        . scripts/lib/common.sh
        . scripts/lib/config.sh
        . scripts/cmd/node.sh
        BIN_YQ=${TEST_YQ:-yq}
        service_is_active() { return 0; }
        _node_curl PUT /configs -d '{}'
        """
        subprocess.run(["bash", "-c", command], cwd=os.environ["REPO_DIR"], check=True, timeout=8)
        assert [row[1:] for row in hits] == [("127.0.0.2", "/configs", True)], hits
PY
printf 'node-controller: ok\n'
