<div align="center">

# RelayStudio

**面向 ChatGPT · Gemini · Claude 桌面端与网页端的本地长程开发接力工作台**

[![Release](https://img.shields.io/badge/Release-v1.5.0%20MSI-2563EB?style=flat-square)](https://github.com/yuan88964/RelayStudio/releases/tag/v1.5.0)
[![Platform](https://img.shields.io/badge/Target-Windows%20x64-0078D6?style=flat-square)](#快速开始quickstart)
[![Architecture](https://img.shields.io/badge/Engine-Loopback%20MCP%20%2B%20OAuth2.1%20%2B%20MV3-16A34A?style=flat-square)](docs/architecture.md)
[![License](https://img.shields.io/badge/License-MIT-F59E0B?style=flat-square)](LICENSE)
[![LINUX DO](https://img.shields.io/badge/Community-LINUX%20DO-0F172A?style=flat-square)](https://linux.do/)

[设计背景](#设计背景与核心机制) · [长程工作流](#规格驱动的长程开发工作流) · [双宿主接入](#双宿主工作模式) · [快速开始](#快速开始quickstart) · [从源码构建](#从源码构建build-from-source) · [工程指南](docs/long-horizon-workflow.md) · [系统架构](docs/architecture.md) · [友链](#友链与致谢)

**[下载 Windows x64 安装包](https://github.com/yuan88964/RelayStudio/releases/download/v1.5.0/RelayStudio-1.5.0-windows-x64.msi)** · [发行说明与校验文件](https://github.com/yuan88964/RelayStudio/releases/tag/v1.5.0)

</div>

---

![RelayStudio 浅色单栏任务工作台](docs/assets/hero-task-workspace.png)

<p align="center">
  <img src="docs/assets/workspace-dark-split.png" width="100%" alt="RelayStudio 深色双分栏并发监控工作台" />
</p>

**RelayStudio** 是运行在 Windows 本地的智能体任务接力与会话守护工作台。它将本机仅监听回环地址的 **`:8766` MCP 网关（保留既有连接授权，支持 Cloudflare 与 Tailscale Funnel 隧道）**、**单步自动结单账本（`tsk_*.json`）**、**多平台双宿主桥接层（ChatGPT 桌面端 CDP + 支持 ChatGPT / Gemini / Claude 的浏览器 MV3 扩展）** 以及 **16 个内置工程与图解深模块技能包（`builtin-skills/`）** 整合在同一套多栏工作区中，用来解决云端思考模型（如 `ChatGPT Thinking / Pro`、`Gemini 2.5 Pro`、`Claude Opus / Sonnet`）在跨数小时开发任务中面临的回合停顿、单窗口上下文衰减与局部死循环问题。

---

## 设计背景与核心机制

直接在网页或客户端中挂载常规 MCP 工具运行长周期工程任务时，通常会遇到四类结构性阻碍：写操作频繁触发人工确认弹窗、模型完成局部修改后习惯性停下等待确认、单会话长上下文积累试错噪声后推理质量下降，以及慢速测试跨越网页端 60～120 秒流式超时后引发盲目重复执行。

RelayStudio 将**会话窗口视为随时可替换的临时执行器，将本地磁盘上的规格书（`SPEC.md`）、Git 提交历史与任务账本（`tsk_*.json`）作为唯一持久状态**，通过以下核心机制构成闭环：

<p align="center">
  <img src="docs/assets/diagram-c2-containers.png" width="96%" alt="RelayStudio C4 Level 2 容器边界与多平台软路由架构图" />
</p>

| 模块维度 | 常规 MCP 挂载模式 | RelayStudio 工作台机制（v1.4.0） |
| :--- | :--- | :--- |
| **本地网关与多隧道授权访问** | 不同平台连接器要求 OAuth 2.1 认证，或各自重复搭设隧道 | **单回环网关（`127.0.0.1:8766`）+ 统一公网隧道池与内置 OAuth 2.1**：内置免费临时隧道（随包自带 `cloudflared.exe` 开箱即连）、Tailscale Funnel 固定域名、Cloudflare 专线 Key 及外部公网隧道统一管理，支持多条公网隧道并行运行与跨平台自由共用/分流；公网入口强制校验 OAuth 2.1 令牌并按授权过滤工具。保留工具的真实描述与注释，可写及混合动作工具不声明为只读；工具注释不代替服务端授权，也不保证平台免确认。 |
| **原生单步任务账本**<br>（Spec v4.6） | 缺少持久化步骤状态，或受制于繁琐的多步复盘结单校验 | **`:8766` 原生 `task_manage` 引擎**：精简为 `create / update / checkpoint / list / get / block / resume` 7 个动作，支持 `pending`、`in_progress`（含 `two_strike_stop` 净室接力中间态）、`completed`、`quarantined`；所有步骤进入终态后一步自动结单并关停催工 |
| **解耦式停顿守护与五维自愈**<br>（Spec v4.7） | 超时后需人工输入“继续”、后台标签页遭 Chrome 5 分钟休眠断流，或因盲目定时重发打断慢测试与深度思考 | **独立停顿时长 × 重试上限 + 五维生命体征自愈**：支持按任务配置停顿阈值与重试上限；内置 DOM 报错雷达与后台保活信号、全工具在途冻结计时，并在任务卡片直观展示「网关 · 宿主 · 页面 · 模型 · 步进」五维状态，遇流式断流或连接异常自动先原窗唤醒再升级接力 |
| **跨窗口交接与档位继承** | 上下文膨胀后需手动整理进度重开会话，易丢失当前模型与思考力度 | **两阶段账本交接与旧窗归档**：自动提取本地 `tsk_*.json` 进度与规格指针拉起新会话；默认 `inherit` 模式在原窗唤醒时不触碰模型设置，升级新窗交接时自动快照并还原原窗口的模型与思考强度，随后对旧窗口执行停止生成与归档 |
| **多栏工作区与三态主题** | 命令行滚动原始 JSON 日志，多任务并行时难以直观追踪进度与提交 | **Edge WebView2 硬件加速 4 分栏工作台 + SSE 实时推送**：复用 Windows 10/11 内置 Edge WebView2 合成渲染管线与 `:8766` SSE 增量推送（托盘隐藏自动挂起零 GPU 占用，亦保留 `--legacy` 传统界面回退）；内置 `跟随系统 / 浅色 / 深色` 三态主题记忆（支持顶栏 `☀/🌙` 一键切换、`Ctrl+Shift+D` 快捷键，右键恢复跟随系统） |
| **全局规则与可选技能库** | 网页端需要复用本地规则和技能，但不应把技能库当作连接条件 | 全局规则和技能分开处理。完整发行包预置技能，也可指定外部目录。只有读取或管理技能时才打开技能库；目录缺失不影响 MCP 连接、工具列表和普通文件读取。 |

---

## 规格驱动的长程开发工作流

除底层连接与守护外，RelayStudio 在 [`builtin-skills/`](builtin-skills) 中随附了默认全局规则 [`AGENTS.md`](builtin-skills/AGENTS.md) 与 16 个工程及图解技能包，支持从需求澄清到集成回归的分阶段自动化推进（完整流程见 [`docs/long-horizon-workflow.md`](docs/long-horizon-workflow.md)）：

<p align="center">
  <img src="docs/assets/diagram-long-horizon-workflow.png" width="92%" alt="RelayStudio × AgentVault 长程开发深模块工作流图" />
</p>

1. **前置规格对齐（`grilling` → `to-spec` → `to-tickets`）**
   在编码前先通过结构化追问澄清边界条件，将模块接口契约、测试接缝与修订账本固化至仓库 `SPEC.md`，再拆解为带前置依赖边（`Blocked by`）的垂直切片工单，并映射为本地 `task_manage` 步骤账本。
2. **主从上下文隔离与并发实施（`develop` × `tdd` × `code-review`）**
   唯一开发入口 `develop` 按改动规模自动分流单切片流与多工单 DAG 流；主会话仅持有工单图的可推进前沿（Frontier）与文件路径指针，实施工作可并发委派给宿主原生云端子代理或本地 ACP 子代理（Codex / Claude），完成测试与双轴审查后仅回传六行交接单（`Status / Pointers / Verified / Error / Route / ResidualRisk`）。
3. **两轮止损回滚与局部隔离（`two_strike_stop` → `quarantined`）**
   同一根因连续 2 次修复未果时，立即执行 `git reset` 回退至最近绿灯提交并写入 `Attempt Log` 避坑记录，以 `two_strike_stop` 触发限次净室接力；升级接力仍阻塞或触及规格边界时，将该步骤标为 `quarantined` 隔离绕行，主会话继续推进其余无阻塞工单并在收尾时自动完成账本结算。
4. **分层测试与慢测防踩踏（`develop/testing.md`）**
   编码期仅运行单测试文件，转绿后运行变更波及面（Blast Radius）测试，集成分支收尾时执行单次全量回归；遇到网页端流式超时先核对本地 `run.json` 持久化收据与单实例锁防止重复拉起，并可按需启用耗时倒序多进程并发、`copytree` 只读母版与 `manifest.json` 外部切片提速。

---

## 双宿主工作模式

每个任务分栏底部的操作舱均可独立绑定目标宿主，支持桌面客户端与多浏览器账号并行运行：

| 接入模式 | 适用场景 | 运行机制 | 前置要求 |
| :--- | :--- | :--- | :--- |
| **Windows 桌面客户端模式**<br>（`ChatGPT 桌面端`，默认） | 偏好原生桌面应用、不希望安装浏览器扩展 | 通过本机回环 CDP（`127.0.0.1:9222`）直连官方桌面客户端，自动扫描多抽屉容器（`<Activity>`）并将临时草稿号平滑转正为云端会话 UUID | 安装 Microsoft Store 官方 **ChatGPT 桌面版** |
| **浏览器扩展网桥模式**<br>（`Chrome / Edge · Profile`） | 多平台（ChatGPT / Gemini / Claude）与多账号并行开发、习惯在后台标签页静默运行任务 | 通过仓库内置 `browser-bridge` MV3 扩展按 2 秒心跳聚合同步标签页状态，自动识别平台模型档位并在后台静默完成提示词投递与旧会话归档，不抢占前台焦点 | 在 Chrome 或 Edge 开发者模式加载 `browser-bridge` 目录 |

<p align="center">
  <img src="docs/assets/launchpad-zero-task.png" width="49%" alt="零任务状态下的新建任务发射台" />
  <img src="docs/assets/task-detail-modal.png" width="49%" alt="任务阶段进度与最近 Git 提交详情弹窗" />
</p>

---

## 快速开始（Quickstart）

> **Windows x64 正式版：** [下载 RelayStudio 1.5.0 MSI](https://github.com/yuan88964/RelayStudio/releases/download/v1.5.0/RelayStudio-1.5.0-windows-x64.msi)，或在[发行页](https://github.com/yuan88964/RelayStudio/releases/tag/v1.5.0)取得 SHA-256 校验文件。普通用户不需要下载源码或安装 Python、Node、Go。首次安装与配置见[独立安装版说明](docs/windows-installer.md)。
>
> **验证状态：** 已离线核对安装包内容；尚未在干净 Windows 桌面实测安装、升级、卸载或三个平台分别保存配置后重开。真实平台端到端连接不在本次验证范围内。


### 1. 旧版 v1.4.0 便携包的环境要求（不适用于新版 MSI）

- **操作系统**：Windows 10 / 11 x64（内置 Windows PowerShell 5.1 与 .NET Framework 4.8）。
- **基础依赖**：
  - **Python 3.11+**（必需，用于运行本地 `:8766` 桥接中枢 `McpReadOnlyShield.py`，仅依赖标准库）。
  - **Node.js 20+**（可选，仅在本地调用 `@agentclientprotocol/codex-acp` 或 `@agentclientprotocol/claude-agent-acp` 子代理时需要）。
- **下载解压（提供「完整内置版」与「纯净路由版」双版本，无需本地编译）**：
  前往 [**GitHub Releases（旧版 v1.4.0）**](https://github.com/yuan88964/RelayStudio/releases/tag/v1.4.0) 按需选择其一下载解压即可双击 `RelayStudio.exe` 运行（附带 [`SHA256SUMS.txt`](https://github.com/yuan88964/RelayStudio/releases/download/v1.4.0/SHA256SUMS.txt) 校验单）：
  1. **完整内置版（推荐开箱即用）**：[**`RelayStudio-v1.4.0-win-x64-portable.zip`**](https://github.com/yuan88964/RelayStudio/releases/download/v1.4.0/RelayStudio-v1.4.0-win-x64-portable.zip) — 已内含编译好的 `RelayStudio.exe`、`bin/relaystudio-core.exe`、`bin/cloudflared.exe`、`bin/tunnel-client.exe`、WebView2 组件、浏览器扩展，以及预挂载至 `engine-data/` 的默认全局规则 [`AGENTS.md`](builtin-skills/AGENTS.md) 与 16 项工程及图解技能包（[`builtin-skills/`](builtin-skills)）。
  2. **纯净路由版**：[RelayStudio-v1.4.0-win-x64-pure-portable.zip](https://github.com/yuan88964/RelayStudio/releases/download/v1.4.0/RelayStudio-v1.4.0-win-x64-pure-portable.zip)。不内置预设规则或技能。使用本仓新版核心时，可按[本地扩展配置](docs/architecture.md)指定外部技能目录，不必为 MCP 手动创建目录链接。

### 2. 配置隧道连接与外观主题

1. 双击运行根目录下的 **`RelayStudio.exe`**（或通过 PowerShell 执行 `Launch-ConnectionManager.ps1`）。
2. **配置公网隧道（供 Gemini · Claude 等网页端调用）**：
   点击左上角 **`⚙`（设置）→「隧道与连接」**，在这里统一创建、启停并查看所有通道状态：
   - **免费临时隧道（默认内置，零配置开箱即用）**：绿色包已内置 `cloudflared.exe`，直接点击 **「启动」** 即可自动生成公网 HTTPS `/mcp` 地址（注意重启电脑后地址会轮换）。
   - **Tailscale 固定域名（推荐长期固定使用）**：安装并登录 [Tailscale](https://tailscale.com/) 并在其网页后台开启 HTTPS 与 Funnel 权限，新建隧道点击「填入本机 Tailscale」保存并启动即可获得形如 `https://<设备名>.<tailnet>.ts.net/mcp` 的永久免费地址。（*注：若本机代理软件开启了 TUN 虚拟网卡 Fake-IP 模式，请将 `+.tailscale.com`、`+.tailscale.io`、`+.ts.net` 加入 `fake-ip-filter` 绕过列表*。）
   - **Cloudflare 固定域名或其他公网隧道**：新建隧道填入你的公网域名与启动凭证 Key（如 Cloudflare Tunnel Token；若为外部已自行启动的公网映射则留空 Key），保存后点击启动即可，支持多条公网隧道同时在线。
   - 配置并启动后，点击顶栏胶囊的 **`＋`** 添加 **`Gemini`** 或 **`Claude`** 分栏，在分栏面板中选择并 **「切换隧道」** 即可调用（多平台可共用同一条公网隧道，也可各自绑定不同隧道）。
3. **配置 ChatGPT 专属隧道**：点击顶栏 **`ChatGPT`** 胶囊，通过面板入口前往 [OpenAI Tunnels](https://platform.openai.com/settings/organization/tunnels) 获取隧道编号（`tunnel_...`）与 [API Key](https://platform.openai.com/settings/organization/api-keys)，保存后点击连接（密钥经 Windows DPAPI 加密存储于本机 `data/*.dpapi`）。
4. 你可以在左上角 `☀/🌙` 按钮、`⚙ → 常规设置` 或按 `Ctrl+Shift+D` 随时切换 **跟随系统 / 浅色 / 深色** 主题。

### 3. 关联对话宿主与网页端 MCP 工具

- **使用 Chrome / Edge 浏览器（支持 ChatGPT · Gemini · Claude）**：打开 `chrome://extensions` 或 `edge://extensions` 开启「开发者模式」，点击「加载已解压的扩展程序」并选择解压目录内的 **`browser-bridge`** 文件夹（或下载独立扩展包 [`relaystudio-browser-bridge-v1.4.0.zip`](https://github.com/yuan88964/RelayStudio/releases/download/v1.4.0/relaystudio-browser-bridge-v1.4.0.zip) 解压加载），随后刷新 [`chatgpt.com`](https://chatgpt.com/)、[`gemini.google.com`](https://gemini.google.com/) 或 [`claude.ai`](https://claude.ai/) 页面即可在宿主下拉列表中看到对应浏览器配置。
- **使用 ChatGPT 桌面端（Windows 官方客户端）**：无需额外插件，首次点击「打开宿主窗口」或发起任务时，RelayStudio 会通过桌面包身份自动携带调试端口拉起客户端。
- **在网页端启用 MCP 工具**：点击各平台胶囊底部的 **「配置 MCP 工具 ↗」**（直达 ChatGPT `Settings → Connectors`、Gemini 开发者模式 `gemini.google.com/devmode` 或 Claude `claude.ai/settings/connectors`），粘贴复制好的公网隧道 `/mcp` 地址，按平台提示及本机已有的授权流程完成连接，并在聊天输入框工具菜单中启用。

### 4. 启动长程任务

在右侧发射台输入任务目标（例如：`读取仓库 SPEC.md，按 develop 建立工单账本并推进实施`），按需选择宿主、模型档位及底部自动重发策略（默认 `停顿 3 分钟` · `重试 1 次`），按 `Enter` 或点击 **「🚀 在网页发起新任务 ↗」** 即可建立本地 `tsk_xxx` 账本并进入自动接力流程。

---

## 从源码构建（Build from Source）

为保持 Git 仓库 100% 纯文本源码可审阅（不向版本库提交编译产物 `.exe`），如果你选择直接 `git clone` 本源码仓而非下载预打包便携包，可按以下三步在本地完整构建并复现发行包：

```powershell
# 1. 克隆纯源码仓库
git clone https://github.com/yuan88964/RelayStudio.git
cd RelayStudio

# 2. 构建 WebView2 前端静态工作台资源（ui-src -> ui，便携包用户无需此步）
Push-Location .\ui-src; npm install; npm run build; Pop-Location

# 3. 编译 RelayStudio.exe（若本地缺少 bin\webview2\*.dll，脚本会自动从 NuGet 拉取并调用系统自带 .NET Framework csc.exe 编译）
powershell -ExecutionPolicy Bypass -File .\scripts\build-launcher.ps1

# 4. 准备运行时二进制组件至 .\bin\ 目录（直接从最新 GitHub Release 便携包提取，或按需下载编译）：
#    - bin\cloudflared.exe      : 官方开源 cloudflare/cloudflared (cloudflared-windows-amd64.exe 重命名为 cloudflared.exe，用于公网隧道)
#    - bin\tunnel-client.exe    : OpenAI MCP 专属隧道客户端（用于 ChatGPT 专属隧道）
#    - bin\relaystudio-core.exe : 使用与本源码配套的核心；构建命令见下方。不要用旧版发行包的核心代替。

# 以包含 v0.9.2 的上游 agentdock Git 仓库和 Go 1.26.5 从源码构建。
# 以下路径仅为示例；构建目录必须是新的，候选通过断链测试后再投入使用。
python .\scripts\build-native-core.py --source-repo ..\agentdock --work-dir .\.scratch\native-build --go (Get-Command go).Source --output .\.scratch\relaystudio-core.exe
python .\tests\test_optional_skill_mcp.py --exe .\.scratch\relaystudio-core.exe
# 测试通过后，将候选核心放入 bin\relaystudio-core.exe。

# （可选）一键生成与官方一致的便携发行包与 SHA256SUMS.txt
powershell -ExecutionPolicy Bypass -File .\scripts\build-release.ps1 -Version "1.4.0"
```

---

## 文档导航

| 文档路径 | 说明 |
| :--- | :--- |
| **[`docs/long-horizon-workflow.md`](docs/long-horizon-workflow.md)** | 长程开发工作流手册：`AGENTS.md + MCP + Skill` 协同机制、单步 `task_manage` 终态契约、两轮止损隔离与慢测提速方案 |
| **[`docs/architecture.md`](docs/architecture.md)** | 系统架构与模块契约：C2 容器边界图、跨窗口交接时序图、各深模块职责与 `data/settings.json` 软路由字段说明 |
| **[`docs/troubleshooting.md`](docs/troubleshooting.md)** | 故障排查手册：端口与回环健康自检、桌面端 CDP 重连、编码规范检查与离线隔离回归测试命令 |
| **[`GLOSSARY.md`](GLOSSARY.md)** | 领域术语表：会话绑定簿、两阶段交接过户、多抽屉转正、全工具在途门禁等统一术语定义 |
| **[`SPEC.md`](SPEC.md) & [`docs/specs/`](docs/specs/)** | 系统演进规格书与架构决策记录（ADR），涵盖至 Spec v4.7 五维生命体征与通用异常自愈协议 |

---

## 友链与致谢

本项目积极参与并认可 **[LINUX DO 社区](https://linux.do)**（友链：https://linux.do ）。感谢社区佬友在 AI 工程化实践、MCP 工具链与长程智能体工作流上的持续讨论与经验分享。

- **社区友链**：[LINUX DO - 新的理想型社区 (https://linux.do)](https://linux.do)
- **[`uvwt/agentdock`](https://github.com/uvwt/agentdock)（Apache-2.0）**：上游本地执行内核与云端隧道桥接底座参考并基于该项目（Apache License 2.0）演进构建，特此致谢。
- **[`mattpocock/skills`](https://github.com/mattpocock/skills)**：启发了 `grilling`、`to-spec`、`to-tickets`、`tdd` 等规格化软件开发技能结构。
- **[Model Context Protocol (MCP)](https://modelcontextprotocol.io/)** & **[Agent Client Protocol (ACP)](https://agentclientprotocol.com/)**：提供跨宿主工具通信与本地子代理协作协议标准。

本仓库自身代码与文档采用 [MIT License](LICENSE) 开源；欢迎通过 Issue 或 Pull Request 参与改进（详见 [`CONTRIBUTING.md`](CONTRIBUTING.md)）。
