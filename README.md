<h1 align="center">
  clashctl
</h1>

<p align="center">
  Linux 上的 Mihomo / Clash 安装与管理工具<br />
  <sub>（原 <code>clash-for-linux-install</code>）</sub>
</p>

<p align="center">
  <a href="https://www.star-history.com/nelvko/clashctl">
    <picture>
      <source media="(prefers-color-scheme: dark)" srcset="https://api.star-history.com/badge?repo=nelvko/clashctl&type=rank&theme=dark" />
      <source media="(prefers-color-scheme: light)" srcset="https://api.star-history.com/badge?repo=nelvko/clashctl&type=rank" />
      <img alt="Star History Rank" src="https://api.star-history.com/badge?repo=nelvko/clashctl&type=rank" />
    </picture>
  </a>
</p>

<p align="center">
  <a href="https://github.com/nelvko/clashctl/actions/workflows/shell-tests.yml"><img alt="Shell tests" src="https://github.com/nelvko/clashctl/actions/workflows/shell-tests.yml/badge.svg" /></a>
  <img alt="Platform: Linux" src="https://img.shields.io/badge/platform-Linux-blue?logo=linux&amp;logoColor=white" />
  <a href="LICENSE"><img alt="License: MIT" src="https://img.shields.io/github/license/nelvko/clashctl" /></a>
  <img alt="Language: Shell" src="https://img.shields.io/github/languages/top/nelvko/clashctl" />
  <a href="https://github.com/nelvko/clashctl/stargazers"><img alt="GitHub stars" src="https://img.shields.io/github/stars/nelvko/clashctl" /></a>
  <a href="https://deepwiki.com/nelvko/clashctl"><img src="https://deepwiki.com/badge.svg" alt="Ask DeepWiki"></a>
</p>

<table>
  <tr>
    <td width="180" align="center" valign="middle">
      <a href="https://mtnapi.com/r/cvctl">
        <img width="100" alt="千山算力" src="https://github.com/user-attachments/assets/6c2ca4ff-0fe7-4c14-a3ac-fe8225fa6c49" />
      </a>
    </td>
    <td valign="middle">
      <b><a href="https://mtnapi.com/r/cvctl">千山算力</a></b> 是一家稳定、低价的 AI 服务中转商，GPT 模型最低倍率 0.07x，支持最新生图模型 GPT 2.6，生图价格低至 0.05/张。每周四推出限时活动，不定期开展福利活动，每日签到领鸡蛋，支持开票。欢迎广大用户接入，<a href="https://mtnapi.com/register?aff=78G6G6YTQSP4">注册免费申请额度</a>。
    </td>
  </tr>
  <tr>
    <td width="180" align="center" valign="middle">
      <a href="https://get.sushi3.cloud/#/home?code=aHno9F9G">
        <img width="80" alt="寿司云" src="https://github.com/user-attachments/assets/ef609476-caf8-49bf-981d-651b2875a3a0" />
      </a>
    </td>
    <td valign="middle">
      <b><a href="https://get.sushi3.cloud/#/home?code=aHno9F9G">寿司云</a></b> 是 AI 用途优先的 VPN，着重优化 GPT、Claude、Gemini 等海外 AI 的使用体验，提供家宽节点和中国三网优化线路。<a href="https://get.sushi3.cloud/#/home?code=aHno9F9G">注册免费体验 1 天</a>。
    </td>
  </tr>
  <tr>
    <td width="180" align="center" valign="middle">
      <a href="https://api.muteki.site/register?aff=nelvko&promo=nelvko">
        <img width="180" alt="MaruCode" src="https://github.com/user-attachments/assets/48680ff3-ffbb-492b-82ec-5e85e9502e62" />
      </a>
    </td>
    <td valign="middle">
      <b><a href="https://api.muteki.site/register?aff=nelvko&promo=nelvko">MaruCode</a></b> 是一家偶尔做做慈善的小破站 API，自营号池，主要提供 Codex、Claude Code、GPT Image 等主流模型，支持 WebSocket 协议，明码标价（Codex 0.25x, CC 1.5x），透明汇率（1:1）<a href="https://images-2.muteki.site">生图工作台🖼️</a>
    </td>
  </tr>
</table>

<p align="center">
  <img src="https://github.com/user-attachments/assets/471f3acb-faca-4610-a02e-5294e003301e" alt="preview" width="800" />
</p>

## ✨ 特性

- **开箱即用**：一键部署 `mihomo` 内核、Web 面板及运行依赖。
- **广泛兼容**：支持 `root` 与普通用户，适配主流 Linux 发行版及容器环境。兼容 systemd、OpenRC 等服务方式，提供 Bash、Zsh 和 Fish 命令集成。
- **功能丰富**：涵盖代理开关、内核启停、状态查看、日志追踪等常用操作，支持 Web 面板、TUN 模式、内核升级及 `Mixin` 配置。
- **订阅管理**：支持多订阅添加、切换与更新，集成 [subconverter](https://github.com/asdlokj1qpi233/subconverter) 实现订阅格式转换。

## 📦 安装

首次安装或从旧版升级，执行以下命令（已加速）：

```bash
GH_PROXY=https://gh-proxy.org/
curl -fsSL "${GH_PROXY}https://raw.githubusercontent.com/nelvko/clashctl/HEAD/install.sh" | \
  bash -s -- --gh-proxy "$GH_PROXY"
```

- `GH_PROXY`：[GitHub 下载加速代理](https://gh-proxy.org/)，失效时可更换[其他可用地址](https://ghproxy.link/)。
- 普通用户首次安装时，默认优先使用用户级 systemd，不可用时使用 nohup。可在安装参数后追加 `--service systemd-user` 或 `--service nohup`，详见[服务与 TUN](docs/mihomo.md#服务与-tun)。
- 没有订阅？[click me](https://get.sushi3.cloud/#/home?code=aHno9F9G)

## 🚀 快速上手

添加并启用订阅（可选）：

```bash
clashctl sub add --use "<订阅链接>"
```

使用 Mihomo 时，也可以执行 `clashctl sub add --name 自建 --use` 后粘贴一条 [VLESS 或 Hysteria2 分享链接](docs/mihomo.md#本地节点链接)，在本机生成独立订阅。

更换订阅链接时可以保留名称和选中状态。用 `--url -` 按提示输入链接，避免将它写入命令历史。

```bash
clashctl sub update --url -              # 更换当前订阅的链接
clashctl sub update "备用" --url "<新链接>"  # 更换指定订阅的链接
```

下载或校验失败时保留原配置。更换当前订阅的链接会重新应用配置。若提示配置已切换但服务重启失败，请用 `clashctl log` 检查内核日志。批量更新 `--all` 不能与 `--url` 同用。

开启当前终端代理：

```bash
# 自动启动内核，并开启当前终端代理
clashctl on

# 测试连通性
curl -I https://www.google.com
```

## ⌨️ 命令一览

```text
Usage:
  clashctl COMMAND [OPTIONS]

Commands:
  on                    启用当前终端代理，自动启动内核
  off                   关闭当前终端代理，默认保留内核运行
  start                 仅启动内核
  stop                  仅停止内核
  status                内核、终端代理状态及代理地址
  ui                    面板地址
  sub                   订阅管理
  node                  节点切换
  tun                   Tun 模式
  mixin                 Mixin 配置
  secret                Web 密钥
  log                   查看日志
  upgrade               升级内核
  update                更新 clashctl
  version               脚本和内核版本

Global Options:
  -h, --help            显示帮助信息
  -v, --version         显示版本信息
```

使用示例与进阶配置，详见 [Wiki](https://github.com/nelvko/clashctl/wiki)。

## 🔄 更新

```bash
# 更新 clashctl 上游版本
clashctl update

# 升级代理内核
clashctl upgrade
```

## 🗑️ 卸载

```bash
# 清理当前 Shell 的代理环境变量（卸载脚本无法清理）
clashctl off

# 执行卸载脚本
bash "$CLASHCTL_HOME/uninstall.sh"
```

卸载会删除安装目录及其数据，需要保留的内容请提前备份。`.clashctl-backups/` 中的恢复资料会保留，确认无需回退后可手动清理。

## 📖 文档

- [终端代理与 TUN、两跳代理、本地 VLESS 和 Hysteria2 节点](docs/mihomo.md)
- [Wiki](https://github.com/nelvko/clashctl/wiki)
- [常见问题](https://github.com/nelvko/clashctl/wiki/FAQ)

## ⭐ Star History

<a href="https://www.star-history.com/?repos=nelvko%2Fclashctl&type=date&legend=top-left">
 <picture>
   <source media="(prefers-color-scheme: dark)" srcset="https://api.star-history.com/chart?repos=nelvko/clashctl&type=date&theme=dark&legend=top-left" />
   <source media="(prefers-color-scheme: light)" srcset="https://api.star-history.com/chart?repos=nelvko/clashctl&type=date&legend=top-left" />
   <img alt="Star History Chart" src="https://api.star-history.com/chart?repos=nelvko/clashctl&type=date&legend=top-left" />
 </picture>
</a>

## ⚠️ 特别声明

- 编写本项目主要是为了学习和研究 `Shell` 编程，不得将项目内容用于违反适用法律法规及相关规定的活动。
- 本项目保留对本声明进行补充或修改的权利。使用本项目前，请阅读并遵守本声明。
