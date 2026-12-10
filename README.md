<div align="center">

<img src="docs/icon.png" width="96" alt="">

# kawari

**替わり** — 菜单栏里的 Claude Code / Codex / Antigravity 账号切换器

轻量，开源，用起来不烧心。

macOS 14+　·　不到 1 MB　·　原生 AppKit　·　零后台轮询

[![Release](https://img.shields.io/github/v/release/dogxii/kawari?style=flat-square&color=5856D6)](https://github.com/dogxii/kawari/releases/latest)
[![Downloads](https://img.shields.io/github/downloads/dogxii/kawari/total?style=flat-square&color=5856D6)](https://github.com/dogxii/kawari/releases)
[![Stars](https://img.shields.io/github/stars/dogxii/kawari?style=flat-square&color=5856D6)](https://github.com/dogxii/kawari/stargazers)
[![License](https://img.shields.io/github/license/dogxii/kawari?style=flat-square&color=5856D6)](LICENSE)

[English](README.en.md)

<img src="docs/sheet.png" alt="kawari 面板：未接入、已接入、悬停切换，浅色与深色">

</div>

## 安装

从 [Releases](https://github.com/dogxii/kawari/releases) 下载，拖进「应用程序」。尚未公证：首次打开请在访达中右键 → 打开。

第一次打开后点面板顶部的「接入」，额度就会开始同步。

## 命令行

右键菜单里打开「命令行工具」，终端里就能用 `kawari`，或者短名 `kwr`：

```
kwr [codex|agy]                 列出账号与额度（默认 Claude）
kwr [codex|agy] use B           切换账号：字母、序号或邮箱开头
kwr [codex|agy] run B           用 B 启动 claude / codex / agy；后面的参数原样传递
kwr [codex|agy] status          当前账号与 5 小时用量，适合放进提示符或 tmux
```

## 它是怎么做的

用官方自带的命令和配置，不调用任何非公开接口。点击面板右上角的工具图标可在 Claude Code、Codex、Antigravity 之间轮切（右键直选）。

- **多账号**：
  - **Claude Code**：主账号是 `~/.claude`，副账号各占 `~/.claude-accounts/<n>`，靠官方 `CLAUDE_CONFIG_DIR` 隔离登录，登录走 `claude auth login`。
  - **Codex**：主账号是 `~/.codex`，副账号各占 `~/.codex-accounts/<n>`，靠官方 `CODEX_HOME` 隔离 `auth.json`，共用 `sessions` 与 `skills`，登录走 `codex login`。
  - **Antigravity (AGY)**：凭证备份保存在 `~/Library/Application Support/kawari/agy/`（`0700` 目录 / `0600` 文件），切换时通过系统 `/usr/bin/security` 替换官方钥匙串活跃槽位（`gemini/antigravity`），按邮箱保护槽位不被外部进程刷新串槽。
- **共用数据**：Claude / Codex 副账号目录里除账号配置与凭证外全部软链接到主目录，会话记录、`--resume`、设置、skills、插件都是同一份；Claude 的 MCP 服务器以主账号为准同步过去。
- **登录用的浏览器**（可选，默认跟随系统）：在菜单里选 Chrome 或 Edge 后，kawari 只在登录脚本里设置 `BROWSER`，让官方登录页在这个账号专用的数据目录（`~/Library/Application Support/kawari/Browsers/`）里打开。登录由你在浏览器里亲自完成，状态由浏览器自己保存；kawari 不读取 Cookie 或令牌，也没有自动操作。
  - 它只让重新登录更省事，不会减少掉登录的次数。
  - 会话内的 `/login` 不经过 kawari，仍用默认浏览器。
  - 官方文档只在 WSL2 部分提到 `BROWSER`，以后行为可能变化；打不开时终端里仍有可复制的登录链接。
  - 受企业策略管理的浏览器可能不使用独立目录。
- **切换**：把选中的目录写进 `~/.config/kawari/current`（Codex 为 `current-codex`）。`~/.zshrc` 里的一小段在每条命令前读取它，已打开的终端也会跟着换；同时 `launchctl setenv`，之后打开的 App（如 VS Code）也会使用它。正在运行的会话不受影响。
- **额度与刷新**：
  - **Claude Code**：由官方 `rate_limits` 经 status line 写入 `~/.config/kawari/usage/`，再原样转给你原来的 status line。
  - **Codex**：打开面板时增量扫描 `~/.codex/sessions/` 的最新 `rate_limits` 与 14 天 token 用量，不发网络请求。
  - **Antigravity**：按需调用官方 `agy usage --json` 展示 Gemini 与 Claude / GPT 额度；设置里支持调整自动刷新间隔（`2 / 5 / 15 / 30 分钟` 或 `仅手动`），无后台定时轮询。
  - 支持在设置里切换 **额度显示**（已用额度 / 剩余额度），同步作用于菜单栏、面板、悬浮卡与命令行。
- **用量**：增量读取 `~/.claude/projects` 与 `~/.codex/sessions` 下最近 14 天的会话记录，统计 token（含缓存读写）。
- **检查更新**：仅在打开面板时惰性检查，每 7 天最多向 GitHub `/releases/latest` 发 1 次不跟随跳转的 `HEAD` 请求（无 Cookie、无响应体），也可随时在菜单里手动检查。

「接入 Claude Code」只改动 `~/.claude/settings.json` 的 `statusLine` 和 `~/.zshrc` 里带标记的一段；在菜单里关掉即完整还原。

## 构建

```sh
./scripts/build.sh              # build/kawari.app（Apple Silicon）
./scripts/build.sh --universal  # 同时支持 Intel
./scripts/build.sh --dmg        # 额外生成 DMG
swift test                      # 账号、接入、钩子脚本、用量统计
./scripts/snapshot.sh           # 渲染面板对照图到 build/snapshots/
./scripts/icon.sh               # 重新生成 App 图标
```

## Star History

<a href="https://star-history.com/#dogxii/kawari&Date">
  <picture>
    <source media="(prefers-color-scheme: dark)" srcset="https://api.star-history.com/svg?repos=dogxii/kawari&type=Date&theme=dark">
    <img alt="Star History" src="https://api.star-history.com/svg?repos=dogxii/kawari&type=Date" width="600">
  </picture>
</a>

## 许可证

[MIT](LICENSE)
