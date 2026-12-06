# RelayStudio 网页端 Gemini 稳健增强与直发对话规格书

- **日期**：2026-12-06
- **状态**：`ready-for-codex`
- **实施范围**：思路 A（克制增强现有 MV3 浏览器扩展链路，不对接官方已封禁 CDP 的 `Gemini.exe`，不做脆弱的网页下拉菜单点击切模型）
- **参考基线**：[SPEC.md](../../SPEC.md)、[architecture.md](../architecture.md)、[2026-11-05-vital-signs-and-universal-error-recovery-spec.md](./2026-11-05-vital-signs-and-universal-error-recovery-spec.md)

---

## 一、背景与已确认决策

### 1. 前置实证结论
1. **官方 Windows 桌面端 `Gemini.exe`（v1.24.1）不支持 CDP**：在隔离临时目录实测携带 `--remote-debugging-port` 启动时，主进程直接以退出码 `1` 拒绝启动（`[security] Gemini: refusing to start — a debugging, network-override, or local script/asset injection switch is present on the command line`）。因此桌面端直连不可行，全部能力聚焦于浏览器 MV3 扩展网桥（`browser-bridge/`）。
2. **实时已登录页面 DOM 复核发现的四处隐患**：
   - `rich-textarea [contenteditable="true"]` 命中 2 个节点（第 1 个是可见的 `.ql-editor`，第 2 个是隐藏节点）；
   - 输入框为空时 `button.send-button` 不在 DOM 中（由语音按钮占位）；
   - 非中英文账号界面下（例如西班牙语 `hl=es_419`），按钮 `aria-label` 完全本地化，固定词库易漏判；
   - [bridge-content.js](../../browser-bridge/bridge-content.js) 的填字兜底分支存在 `el.innerHTML = ""`，在开启 CSP Trusted Types 的页面上会直接抛异常。
3. **跨平台切换与无 MCP 场景的使用断层**：
   - 已有任务从 ChatGPT 切换到 Gemini 时清空了 `conv_uuid`，但投递模式仍停留在 `follow_window`，导致原地唤醒空等；
   - 发射台新建任务默认强制拼接 `task_manage` 建卡契约，且面板无法显示网页端回复内容，在未挂通自定义 MCP 或仅需直发消息时体验割裂。

### 2. 已定产品决策小结
1. **发射台模式切换与平台默认值**：增加「直发原文（`direct`） / MCP 任务（`mcp_task`）」切换；选择 `ChatGPT` 默认 `mcp_task`，选择 `Gemini` 默认 `direct`（并默认关闭自动重发，避免无 MCP 回调时误催），用户随时可手动切换并按平台记忆。
2. **Gemini 入口前缀轻量化配置**：仅在选中 `Gemini` 时提供可选的轻量入口输入框，留空默认使用 `https://gemini.google.com/app`，填入 `/u/1/app` 或 `https://gemini.google.com/gem/<slug>`（含完整链接）即归一化保存并用于新建对话与交接。
3. **运行中进程保护**：完成编码、前端构建与测试验证后，**不强停或重启当前本机正在运行的 `RelayStudio.exe` / `McpReadOnlyShield.py` 进程**，由用户自行择机重启并在浏览器扩展页刷新加载。

---

## 二、整体架构与跨层透传数据流

```mermaid
flowchart TB
    classDef hook fill:#EBF8FF,stroke:#2B6CB0,stroke-width:1.5px,color:#1A202C
    classDef probe fill:#FEFCE8,stroke:#B7791F,stroke-width:1.5px,color:#1A202C
    classDef hub fill:#DCFCE7,stroke:#16A34A,stroke-width:1.5px,color:#14532D
    classDef ui fill:#FAF5FF,stroke:#7C3AED,stroke-width:1.5px,color:#4C1D95

    subgraph Ext ["浏览器 MV3 扩展 (browser-bridge/)"]
        GH["gemini-page-hook.js (MAIN, 只读)<br/>拦截 fetch/XHR 生成流生命周期<br/>写入 dataset: relaySseActive / relayDispatchStatus /<br/>relayStreamIncomplete / relayTurnSeq"]:::hook
        CS["bridge-content.js (ISOLATED)<br/>1. 精准 .ql-editor + 无 innerHTML 填字<br/>2. 多语言与结构化发送/停止探测<br/>3. 非生成态只读提取末轮 model-response 摘要"]:::probe
        BG["background.js (Service Worker)<br/>1. 按 provider 分发 MAIN 钩子注入<br/>2. 双白名单透传 last_reply_preview / last_reply_turn_seq"]:::probe
        GH -->|"documentElement.dataset"| CS
        CS -->|"RELAY_TAB_STATE_REPORT / RELAY_COLLECT_TAB_STATE"| BG
    end

    subgraph Hub ["本地桥接中枢 (McpReadOnlyShield.py :8766)"]
        WB["web-bridge 状态与签名引擎<br/>落盘 last_reply_* 并纳入 substantive/logical 签名"]:::hub
        ACT["studio/action & enqueue<br/>1. 切平台清 conv_uuid 自动转 new_window<br/>2. prompt_mode=direct 原文直发建卡<br/>3. 显式设置/清空 project_prefix"]:::hub
        SNAP["build_studio_snapshot & SSE<br/>透传 PromptMode / ProjectPrefix / WebLastReply*"]:::hub
        WB --> SNAP
        ACT --> WB
    end

    subgraph UI ["前台工作台 (ui-src/ -> ui/)"]
        COMP["TaskComposer.tsx<br/>直发/MCP 切换 · 切平台乐观转新窗 · Gemini 可选入口"]:::ui
        PANE["TaskPane.tsx<br/>无 MCP 里程碑时展示最新网页回复摘要卡片"]:::ui
    end

    BG -->|"POST /web-bridge/poll & ack-deliver"| WB
    SNAP -->|"SSE /studio/events & /studio/snapshot"| PANE
    COMP -->|"POST /studio/action"| ACT
```

---

## 三、模块行为契约

### 模块 1：Gemini 专属只读网络流探针
- **涉及文件**：新增 `browser-bridge/gemini-page-hook.js`，更新 `browser-bridge/manifest.json`、`browser-bridge/background.js`。
- **绝对边界**：
  - 严禁修改 `browser-bridge/bridge-page-hook.js` 对 ChatGPT 的任何拦截逻辑；
  - `gemini-page-hook.js` **严格只读**，严禁修改任何 outgoing 请求的 URL、Header 或 Body，仅观测请求与响应流状态。
- **行为契约**：
  1. 域名守卫：仅当 `location.hostname === "gemini.google.com"` 时激活，使用独立幂等标记 `window.__RELAYSTUDIO_GEMINI_PAGE_HOOK_INSTALLED__`。
  2. 生成接口识别（抽为独立辅助函数 `isGeminiGenerateRequest(url, method, body)`）：
     - 仅匹配 `POST` 请求；
     - 命中 `/_/BardChatUi/data/assistant.lamda.BardFrontendService/StreamGenerate`（或包含 `/BardFrontendService/StreamGenerate`、`StreamGenerate` 的同源路径），忽略遥测、日志、列表查询等非生成请求。
  3. 同时观测 `window.fetch` 与 `XMLHttpRequest.prototype`（`open` / `send`）：
     - 请求发出时：`activeStreamCount += 1`，置 `dataset.relaySseActive = "1"`；若存在活跃 `dataset.relayDispatchId`，将其 `dataset.relayDispatchStatus` 置为 `"inflight"` 并清空 `relayStreamIncomplete` / `relayTurnIncomplete`。
     - `fetch` 收到响应后：
       - 若非 2xx（`!response || !response.ok`）或网络异常：递减计数、同步 `relaySseActive`、标记 `relayStreamIncomplete = "1"` 与 `relayTurnIncomplete = "1"`，并将活跃 `relayDispatchStatus` 置为 `"failed"`。
       - 若为 2xx：标记 `acceptedPostSeq += 1`（`dataset.relayAcceptedPostSeq`），将活跃 `relayDispatchStatus` 置为 `"accepted"`；若可 `clone().body.getReader()`，异步只读消费克隆流直至 `done`（不缓存全文），流正常结束时递增 `completedTurnSeq`（`dataset.relayTurnSeq`）并记录 `relayLastTurnDoneAt`，流读取抛错时置 `relayStreamIncomplete = "1"` 与 `relayTurnIncomplete = "1"`。
     - `XMLHttpRequest`：在 `readyState === 2`（headers received）判断 HTTP 状态码（2xx 标记 `accepted` + `acceptedPostSeq += 1`，非 2xx 标记 `failed` + incomplete），在 `loadend` / `error` / `abort` / `timeout` 闭合计数与状态。
  4. `manifest.json`：为 `https://gemini.google.com/*` 新增 `content_scripts` 条目，加载 `["gemini-page-hook.js"]`、`run_at: "document_start"`、`world: "MAIN"`。
  5. `background.js`：`ensureTabScriptsInjected(tabId, url)` 根据 `providerFromUrl(url)` 选择 MAIN world 脚本（`chatgpt` 注入 `bridge-page-hook.js`，`gemini` 注入 `gemini-page-hook.js`，`claude` 不注入 MAIN world 钩子），并继续注入 `bridge-content.js`。

### 模块 2：网页探针加固、多语言兼容、Trusted Types 安全与末轮回复提取
- **涉及文件**：`browser-bridge/bridge-content.js`、`browser-bridge/background.js`。
- **行为契约**：
  1. **精准输入框匹配**：
     - `SITE.gemini.composer` 更新为优先匹配 `rich-textarea .ql-editor[contenteditable="true"]`，其次 `rich-textarea [role="textbox"][contenteditable="true"]`，最后回退 `rich-textarea [contenteditable="true"]`；继续保留 `isVisibleDomElement` 可见性校验，绝不命中隐藏次节点。
  2. **Trusted Types 安全填字**：
     - `setInputText` 兜底分支严禁写入 `el.innerHTML = ""`；改为通过纯 DOM 节点清空（如 `while (el.firstChild) el.removeChild(el.firstChild)`），再逐行 `document.createElement("p")` + `p.textContent = line || "\u200B"` 追加节点并派发 `InputEvent`。
  3. **多语言兼容的发送与停止按钮探测**：
     - **停止按钮**：`SITE.gemini.stop` 在保留既有中英文选择器基础上，补充常见多语言文案（如西班牙语 `Detener`）以及语言无关的结构化选择器（`button.stop-button`、`button.send-button.stop`、以及在输入区容器 `input-area-v2, .input-area-container, .input-area` 内查找包含停止图标 `mat-icon[fonticon="stop"], mat-icon[data-mat-icon-name="stop"], .stop-icon` 的可见按钮）；同时 `isGeneratingState()` 保持与网络层 `isSseActive()` 并集生效。
     - **发送按钮**：在 `findSendButton()` 中补充常见多语言 `aria-label`（如 `Enviar`）及 Gemini 输入区尾部容器 `.trailing-actions-wrapper` 内带发送图标（`mat-icon[fonticon="send"], mat-icon[data-mat-icon-name="send"]`）且非语音、非停止的可用按钮。
     - **发送回执双保险（兼容退路）**：在 `fillAndSendMessage` 中对 Gemini 保留现有“新增匹配 `<user-query>` 气泡 + 输入框清空 + 等待最多 3.5s 获取 `conv_uuid`”的核心确认；同时若 `dataset.relayDispatchId === dispatchId && dataset.relayDispatchStatus === "failed"` 则提前判失败不再傻等 25 秒；若网络探针未命中（例如接口路径变化），完全依赖既有 DOM 气泡逻辑正常确认，绝不阻断发送。
  4. **末轮回复摘要只读提取**：
     - 新增 `extractLastReplyPreview()`：仅当 `!isSseActive() && !isGeneratingState() && !isBusySending` 时读取最后一个可见回复节点（Gemini 查 `model-response`，优先内部 `message-content, .markdown, .model-response-text`；ChatGPT/Claude 可顺带兼容或保持安全空回退）。
     - 提取前克隆节点，移除 `mat-icon, .mat-icon, .google-symbols, button, [aria-hidden="true"], .cdk-visually-hidden` 等 UI 噪声元素；保留段落换行并压缩多余空行，截断上限 **600 字符**（超长末尾加 `…`）。
     - `buildLocalTabState()` 上报 `last_reply_preview`（string）与 `last_reply_turn_seq`（number，存在非空摘要时等于当前 `turn_seq`，否则为 `0`）。
  5. **`background.js` 双白名单全量透传**：
     - `upsertTabStateCache` 与 `collectOpenChatGptTabs` 两处构造对象时必须同步包含 `last_reply_preview` 与 `last_reply_turn_seq`（且在 `stateKnown === false` 时安全保留缓存值或空值）。

### 模块 3：后台大管家路由、直发模式、切平台防空转与回复回显
- **涉及文件**：`McpReadOnlyShield.py`。
- **行为契约**：
  1. **跨平台切换自动防空转**：
     - 在 `handle_studio_action` 的 `set_task_composer_config` / `bind_session` / `bind_browser` 分支中，当 `session_key` 非空且非 `"__new_task__"`、发生 `eff_provider != prev_provider` 导致 `conv_uuid` 被清空、且本次请求未显式指定 `target_mode`（`not new_mode`）时，自动将 `b["target_mode"] = "new_window"`。
     - 若本次请求显式传了 `target_mode`，仍尊重调用方显式值。
  2. **直发原文模式（`prompt_mode`）与按平台记忆（`prompt_mode_by_provider`）**：
     - 定义归一化辅助函数 `_normalize_prompt_mode(raw, provider="chatgpt") -> str`：仅接受 `"direct"` / `"mcp_task"`；未指定时默认 `gemini -> "direct"`，其余平台默认 `"mcp_task"`（确保历史配置与既有测试对 ChatGPT 100% 保持原行为）。
     - 在 `_ensure_binding_entry` 中新增：
       - `prompt_mode`（老数据缺省为 `"mcp_task"`，防止改变既有已建任务的行为）；
       - `prompt_mode_by_provider`（默认 `{"chatgpt": "mcp_task", "gemini": "direct", "claude": "mcp_task"}`，并合并已有值）；
       - `project_prefix_by_provider`（按平台记忆可选入口前缀）；
       - `last_reply_preview`、`last_reply_turn_seq`、`last_reply_at`（持久化保存该会话最新抓到的网页回复摘要）。
     - `_BINDING_PRESET_FIELDS` 增补 `"prompt_mode"`, `"prompt_mode_by_provider"`, `"project_prefix"`, `"project_prefix_by_provider"`。
     - `mint_app_task(tasks_root, user_text, now_iso="", prompt_mode="mcp_task")` 与 `prepare_app_task_for_dispatch(..., prompt_mode="mcp_task")`：
       - 当 `prompt_mode == "direct"` 时：写入 `"prompt_mode": "direct"`、`"waiting_cloud_steps": False`、`"steps": []`、`"summary": "已直发指令至网页端，等待网页回复。"`，事件仅记创建记录，不再生成“等待云端模型接管并拆解步骤”的假步骤。
       - 当 `prompt_mode == "mcp_task"` 时：完全保持现有行为与字段不变。
     - `_enqueue_web_bridge_message`：
       - `is_new_task` 分支解析本次生效 `prompt_mode`（显式 payload `prompt_mode` 优先 → `__new_task__` 绑定预设 → 仅在未显式指定且来源为发射台/按平台默认时遵循兼容性规则：注意若外部测试直接调用 `create_task` 未传 `prompt_mode` 且 provider 为 `chatgpt`，必须保持 `"mcp_task"`；若 provider 为 `gemini` 且 payload 未显式传 `prompt_mode`，遵循 `__new_task__` 的 `prompt_mode_by_provider.get("gemini", "direct")`）。
       - 当 `effective_prompt_mode == "direct"` 时：
         - 首条消息直接发送 `first_text` 原文（**不调用** `build_app_task_prompt` 拼接 `【本机已立项任务契约】`）；
         - 若调用方未显式传 `auto_resend_enabled`，新建直发任务绑定的 `auto_resend_enabled` 默认设为 `False`（同时对应 breaker 的 `auto_enabled = False`），避免无 MCP 回调时自动催工；
         - 后续对直发任务手动触发 `new_window_handover` 时，若有 `user_text` 直接发送 `user_text`（若留空且存在 `last_reply_preview` 可附简短上下文或发送 `"请继续"`，不强行包裹 `task_manage` 契约指令）。
  3. **Gemini 入口前缀配置（`project_prefix`）**：
     - `set_task_composer_config` 支持显式设置和清空 `project_prefix`：
       - 判断 `has_project_prefix = ("project_prefix" in changed_set) if changed_set is not None else ("project_prefix" in payload)`；
       - 当 `has_project_prefix` 为真时：空串清空 `b["project_prefix"]` 及 `project_prefix_by_provider[eff_provider]`；非空串调用 `_extract_project_prefix("", raw_proj, provider_hint=eff_provider)` 归一化保存（支持用户粘贴 `/u/1/app`、`/gem/my-gem` 或完整 `https://gemini.google.com/u/1/gem/my-gem/...` 链接）；若输入为无法解析的非法文本则保留空并返回明确校验提示或忽略，不破坏合法 URL。
     - 切换平台时同步从 `project_prefix_by_provider[eff_provider]` 恢复对应平台的入口前缀。
  4. **回复摘要落盘、签名刷新与快照透传**：
     - `_update_tab_and_bindings` 接收并保存 `last_reply_preview`（限 600 字符）与 `last_reply_turn_seq`；当该标签页匹配到已绑定会话（通过 `conv_uuid` 或 `page_hints`）且收到新的非空 `last_reply_preview` 时，同步回写至对应 `session_bindings[s_key]` 的 `last_reply_preview`、`last_reply_turn_seq`、`last_reply_at`。
     - `_compute_wb_substantive_sig` 与 `_compute_wb_logical_sig` 将标签页与绑定中的 `last_reply_preview` / `last_reply_turn_seq` 纳入签名，确保新回复到达时立即落盘并触发 `/studio/events` SSE 推送。
     - `build_studio_snapshot` 的每张 `StudioSessionCard` 透传：`PromptMode`、`ProjectPrefix`、`WebLastReplyPreview`、`WebLastReplyTurnSeq`、`WebLastReplyAt`。
     - 对 `PromptMode == "direct"` 且 `!AutoResendEnabled` 的会话：
       - 若已收到 `WebLastReplyPreview` 且 `VitalState == "STOPPED"`，状态提示与诊断文本友好展示为网页已回复、等待下一条指令，不误报“已停顿，请检查网页端”告警；
       - 若用户手动为该直发会话开启了 `AutoResendEnabled`，仍照常受停顿守护与 `turn_seq` 进展重置保护。

### 模块 4：前台工作台最小增量 UI
- **涉及文件**：`ui-src/src/types/contracts.ts`、`ui-src/src/components/TaskComposer.tsx`、`ui-src/src/components/TaskPane.tsx`、`ui-src/src/styles/theme.css`（少量样式），并执行 `npm run build` 更新 `ui/`。
- **行为契约**：
  1. `contracts.ts`：
     - 新增 `export type PromptMode = 'mcp_task' | 'direct';`
     - `StudioSessionCard` 增补可选字段 `PromptMode?: PromptMode | string`、`ProjectPrefix?: string`、`WebLastReplyPreview?: string`、`WebLastReplyTurnSeq?: number`、`WebLastReplyAt?: string`。
  2. `TaskComposer.tsx`：
     - **发射台模式切换**：在 `isLaunchpad` 时于工具栏（紧邻模型/载体控件）提供紧凑的「直发原文 / MCP 任务」切换按钮（样式复用现有 `.segmented-toggle` / `.seg-btn`）；切换平台时按平台记忆自动联动（切到 `gemini` 默认 `direct` 并把默认自动重发设为关闭；切到 `chatgpt` 默认 `mcp_task`），用户手动点切后写入乐观状态与后台持久化。
     - **切平台乐观转新窗**：在已有任务（`!isLaunchpad`）中切换平台时，若 `nextProv !== cfg.provider`，乐观 patch 同步将 `targetMode` 设为 `'new_window'`，提示用户下次发送将在新平台开启新会话。
     - **Gemini 可选入口输入框**：仅当 `cfg.provider === 'gemini'` 时，在操作舱内以紧凑一行呈现可选入口前缀输入框（placeholder：`可选入口：/u/1/app 或 Gem 链接（留空默认 /app）`），失焦或按 `Enter` 提交 `project_prefix`（同时支持一键清空）。
     - 发送 `create_task` 时携带 `prompt_mode`、`project_prefix` 与 `auto_resend_enabled`。
  3. `TaskPane.tsx`：
     - 发射台右上角「打开宿主窗口 ↗」在选中 `gemini` 且配置了 `project_prefix` 时直接打开该入口前缀网址。
     - 会话主内容区在 `milestones.length === 0` 时：
       - 若存在 `card.WebLastReplyPreview`，渲染一张清晰可读的「网页最新回复摘要」卡片（标注平台名、轮次与抓取时间，正文保留换行 `white-space: pre-wrap`）；
       - 若无回复且 `card.PromptMode === 'direct'`，空态提示显示为“已直发指令至网页端，等待回复…”（而非“等待模型回传首条阶段进展…”）。
     - 直发会话无步骤时，顶部胶囊不强行显示“已执行 0 次命令”，改为“直发对话 · 第 N 轮”或“直发对话 · 等待回复”。

---

## 四、测试与验收标准

### 1. 新增自动化测试（全部离线隔离运行）
1. **扩展与网络探针测试**（扩充 `tests/test_gemini_and_oauth_guard.py` 中的 Node VM 套件，或新增独立 `.cjs` 并挂入验证）：
   - `gemini-page-hook.js`：验证对 `StreamGenerate` POST 的 `fetch` 与 `XHR` 只读监控（不篡改请求体、请求期间 `relaySseActive="1"`、2xx 完成后 `relayDispatchStatus="accepted"` 且 `relayTurnSeq` 递增、非 2xx 或流中断置 `relayStreamIncomplete="1"`、非生成 URL 静默放行）；
   - `bridge-content.js`：
     - 双 `contenteditable`（1 可见 `.ql-editor` + 1 隐藏节点）精准选中可见节点；
     - Trusted Types 模拟（给 `composer.innerHTML` 定义 setter 直接 `throw new TypeError("TrustedHTML required")`），验证 `setInputText` 兜底路径零异常成功写入多行文本；
     - 西班牙语界面（`aria-label="Enviar mensaje"`、`aria-label="Detener respuesta"`、无中英文文案）下发送与停止状态准确识别；
     - 非生成态提取最后一个 `<model-response>` 纯文本摘要（剥离 `<mat-icon>` 与按钮杂字、超 600 字截断），生成中不提前提取残缺摘要；
   - `background.js`：
     - 验证 `ensureTabScriptsInjected` 对 `gemini` 注入 `gemini-page-hook.js`、对 `chatgpt` 注入 `bridge-page-hook.js`；
     - 验证 `upsertTabStateCache` 与 `collectOpenChatGptTabs` 双白名单完整透传 `last_reply_preview` 与 `last_reply_turn_seq`。
2. **后台中枢与快照测试**（扩充 `tests/test_gemini_and_oauth_guard.py`）：
   - 已有 ChatGPT 任务切平台到 Gemini，自动清空 `conv_uuid` 且 `target_mode` 转为 `new_window`；显式传 `target_mode` 时尊重显式值；
   - `create_task` + `provider="gemini"` + `prompt_mode="direct"`：原文直发（不含 `【本机已立项任务契约】`）、`waiting_cloud_steps=False`、`steps=[]`、`auto_resend_enabled=False`；显式 `prompt_mode="mcp_task"` 时仍附加契约模板；
   - `project_prefix` 支持 `/u/1/app`、`https://gemini.google.com/gem/my-gem` 归一化与空串清空，并在生成的 `handover_url` 中精确生效且无多余斜杠；
   - `web-bridge/poll` 上报 `last_reply_preview` 后，触发签名变更、`StudioSnapshot` 透传 `WebLastReplyPreview` 且直发模式答完后不误标 `IsStalled=True`。
3. **前端编译与回归验收**：
   - `ui-src`：`npx tsc --noEmit` 与 `npm run build` 均退出码 `0`；
   - 现有测试全绿：
     - `python -m unittest tests.test_gemini_and_oauth_guard tests.test_shield_hub tests.test_composer_and_snapshot_regressions tests.test_spec_v46 tests.test_spec_v47`
     - `node tests/test_bridge_contract.cjs`
     - `node tests/test_v47_probe.cjs`
     - `node tests/test_dispatch_receipt.cjs`
     - `node tests/test_ui_composer_and_models.cjs`
     - `node tests/test_public_tunnel_ui.cjs`

### 2. 禁止事项
- 不终止、不重启当前运行中的 `RelayStudio.exe` / `McpReadOnlyShield.py`；
- 不回退或清理工作区已有的无关未提交变更；
- 不修改 `data/` 下的真实用户配置与凭据文件。
