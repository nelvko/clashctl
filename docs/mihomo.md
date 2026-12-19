# Mihomo 使用示例

## 服务与 TUN

只想让流量进入 TUN 时，执行 `clashctl tun on`。如果当前终端已经设置代理变量，再执行 `clashctl off` 清除它们。用 `clashctl tun` 查看 TUN 是否启用，用 `clashctl status` 查看内核和终端代理状态。进程数量和 `http_proxy` 的值都不能单独说明 TUN 是否工作。

| 命令 | 对当前终端和内核的影响 |
|---|---|
| `clashctl on` | 必要时启动内核，设置当前终端的代理变量。 |
| `clashctl off` | 清除当前终端的代理变量，保留内核和 TUN。 |
| `clashctl start` | 按保存的配置启动内核，不设置终端代理变量。 |
| `clashctl stop` | 停止内核，保留终端代理变量和保存的 TUN 设置。 |
| `clashctl off --stop` | 同时清除当前终端代理变量、停止内核。 |
| `clashctl tun off` | 清除保存的 TUN 设置。已运行的服务切回普通代理，已停机的系统服务与 nohup 保持停止。 |

普通用户请在自己的登录会话中运行安装器。首次安装默认使用 `--service auto`。用户级 systemd 可用时，交互安装可选择服务，默认选 `systemd-user`。不可用时自动使用 `nohup`。已有安装沿用保存的服务类型。

- `--service systemd-user` 需要可用的用户级 systemd。普通代理可随登录启动。启用 TUN 后，用户单元会跳过这份配置。系统重启后需要手动启动并授权特权进程，例如执行 `clashctl start`。
- `--service nohup` 支持后台运行，不提供开机自启和异常自动重启。

更新当前订阅会重新应用配置，保留 Mixin 里的 TUN 设置。开启 TUN 时，尚未安装的面板延迟到首次运行 `clashctl ui` 再下载，避免网络阻塞干扰内核退出和路由清理。

自定义面板请在 Mixin 中设置 `external-ui` 和 `external-ui-url`。使用可信的 HTTP(S) 来源，归档应为 ZIP 或 tar.gz，根目录或唯一一层子目录中应包含 `index.html`。安装目录位于 `resources` 下，不能经过符号链接。指定 `external-ui-name` 时会在其下使用同名子目录。安装只填充空目录，下载失败可重试。

### NAS 开启 TUN 后无法远程管理

先保留本地控制台或带外管理入口。登录后执行 `clashctl tun off`，即使先前已经执行了 `clashctl stop`，也要清除持久设置。检查 `ip -6 rule` 和 `ip -6 route get <客户端的 IPv6 地址>`。若回程显示 `unreachable`，单独开放防火墙端口无法恢复连接。

系统级 systemd 服务会等待 `network-online.target`。只有启用网络管理器对应的 wait-online 服务，系统才能按其配置等待地址就绪。Mihomo 启动 TUN 时，如果系统允许新网卡使用 IPv6，clashctl 还会避免因地址尚未分配而提前关闭 IPv6 支持。

已有的系统服务需要更新单元文件。`clashctl update` 只更新项目文件。请用原安装账户在原路径重新运行安装器，例如 `bash "$CLASHCTL_HOME/install.sh" --home "$CLASHCTL_HOME"`。安装器会更新匹配旧标准模板的系统单元并重新加载 systemd，保留手工定制的单元。新启动设置在下次服务启动时生效。

- 依赖 IPv6 管理时，先检查订阅中的 `ipv6`。需要双栈时在 Mixin 顶层设置 `ipv6: true`。在可识别的 IPv6 SSH 会话中，如果启用了 TUN 自动路由、严格路由且显式关闭 IPv6，clashctl 会拒绝应用配置。
- 在当前 SSH 会话中开启 TUN 时，clashctl 会把 SSH 对端和本机管理地址加入运行配置的排除列表，避免严格路由切断这条连接。其他管理地址或没有 SSH 会话时仍需手动配置。
- 如果管理地址固定但分配较晚，把 **NAS 自己的管理地址** 加到已有的 `tun.route-exclude-address` 列表，例如 `- 2001:db8:1::1/128`。替换为真实地址，每个地址单独一项。地址动态变化时可测试 `tun.auto-redirect: false`，并复核容器和转发流量。
- 保存后从另一台机器新建 SSH 连接并访问管理页。重启后再次检查。上述设置不会向 UFW 添加放行规则。

## 编辑 Mixin

以下示例使用 Mihomo v1.19.35 验证。执行 `clashctl mixin -e` 编辑持久配置，保存退出后会校验并重新应用。已有 `proxies`、`proxy-groups` 或 `rules` 等同名键时，把示例里的列表项并入现有的 `append` 或 `prepend`，每个键只保留一份。用 `clashctl mixin -r` 查看合并结果。

两份示例都使用规则模式。仅需按域名分流时，请保留 `mode: rule`，并检查前面是否已有会先命中的规则。示例地址和凭据均为占位值。

## HTTPS 握手失败与 Hysteria2

看到 `CONNECT 200` 后紧跟 `curl: (35)` 时，本地代理已接受请求，后续 TLS 握手仍可能失败。打开 `clashctl log`，在另一个终端重试原请求。再用 `clashctl node delay -p "我的节点" -u https://example.com/` 单独检查节点。测速和原请求可能走不同的规则，需要对照同一时间的日志。

- 控制器返回 HTTP 503 表示本次探测失败，HTTP 504 表示探测超时。前者也可能由目标站或网络故障引起。按组测速缺少单节点错误详情。
- 日志出现 `x509` 时，核对证书有效期、签发链和服务端域名。私有 CA 需先向管理员核实，再按系统规范配置信任并重启内核。不要全局关闭证书校验。
- 日志提示证书域名不匹配时，可在 Mixin 中按静态节点的完整名称修改 `sni`。下面假设服务端确认的域名为 `proxy.example`。

```yaml
proxies:
  patch:
    "我的节点":
      sni: proxy.example
```

`patch` 作用于合并后的静态节点，保留未指定的字段，不修改订阅原文。配置跨订阅生效，切换订阅时留意同名节点。删除相应条目即可撤销。由 `proxy-providers` 提供的节点请在来源处修正。

Hysteria2 出现 `authentication failed` 时，请核对服务端凭据。对 Mihomo 静态节点，若只有非空字符串 `auth`，clashctl 会在运行配置中补上 `password`。显式设置的 `password` 优先。

为兼容使用伪装 SNI 和自签证书的常见分享节点，运行配置会对 Hysteria2 节点设置 `skip-cert-verify: true`，并删除与 `password` 冲突的 `auth` 字段。这样不会修改订阅原文，但代表这些节点不再校验证书，请只使用可信的节点来源。

若普通代理正常而 TUN 失败，先确认请求确实命中了同一节点，再分别测试 `tun.stack: gvisor` 和 `tun.mtu: 1500`。每次只改一项，按实际链路调整 MTU。节点测速只测目标 URL，检查 UDP 还需要实际的 UDP 请求及对应的内核日志。

## 两跳代理

### 从现有节点中选择

使用 Mihomo 时，先运行 `clashctl node chain`，按提示选入口、出口并确认。也可以直接写出两个节点的完整名称。

```bash
clashctl node chain "接入节点" "链式出口"
clashctl node chain --show
clashctl node use "手选组" "链式出口"
clashctl node chain --off
```

配置两跳只改变出口的连接方式，不会代替你选择策略组。上例的“手选组”必须包含出口。已有规则直接指向出口时，可以跳过 `node use`。撤销后，指向该出口的流量会恢复原来的连接方式。

命令在 Mixin 的 `proxies.chain` 中保留一组节点名称和当前订阅文件的路径。订阅改名不影响链路，切到其他订阅时自动停用，切回后恢复。更新订阅时如果任一端消失，合并会失败，避免意外绕过入口。可以先用 `--off` 撤销，再更新并重新选择。停机时也可以撤销。

两端必须是不同的静态代理，不能已有 `dialer-proxy`，也不能直接选提供者或策略组。运行时通过本地控制器重新加载，失败会尝试还原文件并重新加载原配置。更复杂的配置可以手动编辑 Mixin。

### 用 Mixin 手动配置

假设希望先连接“接入节点”，再通过它连接“链式出口”，最后由出口访问目标网站。把 `dialer-proxy` 写到第二个节点上，让规则选择第二个节点。

```yaml
mode: rule
proxies:
  append:
    - name: 接入节点
      type: http
      server: 127.0.0.1
      port: 18080
    - name: 链式出口
      type: http
      server: 127.0.0.1
      port: 18081
      dialer-proxy: 接入节点
rules:
  prepend:
    - DOMAIN,chain.example,链式出口
```

上例假设两台 HTTP 代理都在本机。实际使用时，第一跳必须能访问第二跳的地址。若第一跳位于远程服务器，第二跳的 `127.0.0.1` 指向那台服务器。把 `chain.example` 换成目标域名，按实际节点填写协议、地址、端口及认证参数。

已有接入节点时，可省略第一项，把 `dialer-proxy` 改为其名称，也可以填写一个手选组的名称。该组不能选回“链式出口”，否则会形成循环。用 `clashctl log` 确认请求命中了目标规则，再结合接入节点的连接记录核对第二跳。

## 本地节点链接

### 直接添加单个节点

使用 Mihomo 时，运行下面的命令后粘贴一条 `vless://`、`hysteria2://` 或 `hy2://` 链接。这样链接不会保存在命令历史里。示例会切换当前订阅，省略 `--use` 可以只保存。

```bash
clashctl sub add --name 自建 --use
clashctl node ls "自建节点"
clashctl sub update 自建 --url -
```

每条链接会在本机生成一份独立配置，含一个节点和一个“自建节点”选择组。`MATCH` 规则把流量交给该组。已有 Mixin 仍然生效。更新时重新解析已保存的链接，换节点时用 `--url -`。列表隐藏分享链接，原链接和生成的配置仍含凭据，请勿公开数据目录。

支持 VLESS 的 TCP、WebSocket、gRPC 传输及 TLS 或 REALITY 参数，以及 Hysteria2 的单端口、SNI 和 salamander 混淆。默认校验证书。链接显式要求跳过校验时会给出提醒。无法解析的参数和 `--convert` 会直接报错，不把链接发给下载器或转换器。

### 与现有订阅一起使用

Mihomo 可以从本地 `file` 类型的代理提供者读取节点分享链接。适合把自建节点和现有订阅一起使用，无需把分享链接交给第三方转换器。

先准备私有文件，用编辑器将链接一行一个写入。链接通常包含访问凭据，请勿放进公开仓库、截图或问题报告。

```bash
mkdir -p "$CLASHCTL_HOME/resources/proxies"
touch "$CLASHCTL_HOME/resources/proxies/self.txt"
chmod 600 "$CLASHCTL_HOME/resources/proxies/self.txt"
vi "$CLASHCTL_HOME/resources/proxies/self.txt"
```

文件内容示例

```text
vless://a90b7868-bc9e-470c-8888-aed1aed1f22a@192.0.2.11:443?type=tcp&security=tls&sni=one.example#Example-VLESS
hy2://demo-only@192.0.2.12:443?sni=two.example#Example-HY2
```

在 Mixin 中添加下面的配置。`path` 相对于内核的工作目录 `$CLASHCTL_HOME/resources`。示例把 `example.com` 交给“自建节点”组。

```yaml
mode: rule
proxy-providers:
  self:
    type: file
    path: ./proxies/self.txt
proxy-groups:
  append:
    - name: 自建节点
      type: select
      use: [self]
rules:
  prepend:
    - DOMAIN,example.com,自建节点
```

保存后查看并切换节点。替换示例链接后，请使用实际列出的节点名。

```bash
clashctl node ls "自建节点"
clashctl node use "自建节点" "Example-HY2"
clashctl node delay -p "Example-HY2"
```

单节点测速优先使用主配置里的同名节点。若多个提供者都有同名节点，请用 `clashctl node delay -g "自建节点"` 按组测速。示例地址仅作演示，实际连接取决于服务器、传输参数和证书。

修改 `self.txt` 后可以用 `clashctl stop`、`clashctl start` 重新加载，期间代理会短暂中断。这种写法由 Mihomo 读取本地文件，不需要为每一行建立订阅。
