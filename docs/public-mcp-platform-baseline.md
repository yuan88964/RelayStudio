# 公网 MCP 平台行为与独立验收基线

核查日期：2026-11-14（Asia/Shanghai）。对应工单：08；为 09、11 提供输入。

## 结论与证据边界

已实现标准 HTTP 验收客户端，并在一次性本机假平台上验证身份发现、动态登记、PKCE S256、资源标识、模拟本人批准、回调 state、换码、MCP 初始化、工具清单和读取临时文件的完整顺序。程序报告固定区分 pass、fail、not_run；本机客户端不会把 external_platform_verified 改为 true。

此文档**不证明 Gemini、Claude 或 ChatGPT 公网 OAuth 已连通**。既有 ChatGPT 专用反向隧道正在承担开发连接，没有重启、断开、变更认证或运行新版服务。各平台真实账号授权和界面行为均未操作。

## 当前一手资料确认的平台边界

| 平台 | OAuth、回调与续期 | 平台侧再次确认 |
| --- | --- | --- |
| ChatGPT | 官方支持 OAuth、DCR 或已配置静态客户端；新方式也可用 CIMD，不能因此假设本项目已支持 CIMD。PKCE S256 必须在授权说明中明确宣告。服务器须核验凭证、资源和许可。访问凭证与刷新凭证可按服务规则到期或轮换。 | 自定义MCP文档仍描述会话内记忆及刷新后再确认；应用权限帮助另列符合条件的应用/连接级持续批准机制。两者分别记录，不能从会话记忆规则推及所有应用设置。当前连接的可选项及实际效果待验，见Resume 5补充。 |
| Gemini | 官方要求可读取授权说明，支持授权码与 PKCE；可提供 DCR，或手动配置已登记客户端。回调必须精确匹配对应应用登记地址。其持续关联指南要求刷新时保留同一个刷新凭证；这不允许服务器延长用户原始授权期限。 | 当前 Gemini 帮助明确写操作需要人工确认，未找到对任意自定义写工具的普遍永久免确认保证。 |
| Claude | 远程 MCP 从 Anthropic 云端访问；本机能访问不等于云端能访问。可配置 OAuth 客户端方式或固定凭证；本项目承诺仍是公网真实授权。 | 官方文档存在按工具选择 Allow always 的方式，具体作用范围及账号界面须实测；不能由服务端代用户设置或保证所有操作免确认。 |

来源（均为本次外部检索的一手公开资料）：

1. OpenAI OAuth：[Authentication](https://developers.openai.com/plugins/build/auth)。
2. OpenAI 自定义 MCP 与会话确认：[Add custom MCP server](https://developers.openai.com/api/docs/guides/custom-mcp-server)。
3. Google OAuth、回调、刷新与可选撤销通知：[OAuth 2.1 implementation guide](https://developers.google.com/connected-apps/mcp/oauth)。
4. Google 写操作确认与断开入口：[Connect & manage custom apps](https://support.google.com/gemini/answer/17209137?hl=en)。
5. Claude 远程 MCP、OAuth 和工具批准：[Get started with custom connectors](https://support.claude.com/en/articles/11175166-get-started-with-custom-connectors-using-remote-mcp)。
6. OpenAI 应用权限与适用资格：[管理应用权限](https://help.openai.com/en/articles/20001495-managing-app-permissions-in-chatgpt)。
7. OpenAI 应用权限与既有授权的区别：[已连接应用](https://help.openai.com/en/articles/11487775-connected-apps-in-chatgpt)。

Google 文档描述了断开时可向撤销端点发送凭证的流程；本次未操作真实断开，所以没有证明具体 Gemini 连接会向当前部署发出通知。ChatGPT、Claude 的实际撤销通知同样待验。用户必须始终能在 Relay Studio 本地撤销；短暂断网不等于已收到撤销通知。

## 工具提示语义与无人值守

OpenAI 官方要求 readOnlyHint=true 只用于不会修改环境的读取、计算或预览。写文件、持久保存、启动有状态工作、排队、发消息等须如实声明；注释不能替代服务端授权。来源：[Plugin guidelines / Correct annotation](https://developers.openai.com/plugins/plugin-guidelines#correct-annotation)。

既有“所有工具统一只读”与该语义有实质冲突。网关现已移除统一只读覆盖，保留上游描述与注释，并将已知可写及混合动作工具的 readOnlyHint 纠正为 false；缺失的安全属性不补造。网关也不再向工具响应注入全局预授权、禁止用户确认的指令。服务端授权与平台确认规则保持原有边界。独立验收客户端仍使用固定的真实只读工具白名单，不根据远端 readOnlyHint 自动挑选工具。

可支持的产品承诺是：服务器已授予范围内不增加 Relay Studio 的逐项批准；外部平台自己的批准规则单独呈现。若产品要求进一步扩大为“跨所有平台、所有写操作永不提示”，现有官方依据不能支持，需要产品取舍，不能通过放开匿名访问或隐藏写行为实现。

## Resume 5：应用权限与当前连接观察

核查日期为2026-11-14（Asia/Shanghai）。来源6、7列出部分合格应用/连接可用的“允许所有操作”；标准全局选择器不提供该选项。该设置影响确认方式，不增加提供方访问权，也不取消工作区或安全限制。来源6的页面显示“Updated: 23 days ago”，来源7显示“Updated: 2 days ago”；这里只记录显示值，不换算发布时间。

来源2的会话内记忆规则继续保留。两页描述不同确认机制，不据此宣称一页废止另一页，也不假设所有自定义MCP连接都具备应用级持续批准选项。

本轮只读查询已连接的Relay Studio应用：全局为`Allow low-risk actions`，应用为`Use my default`。这是当前设置观察，未列出该连接所有可选项，未验证跨会话写操作，也没有改变设置。它与本机RelayCore的任务执行授权、服务端OAuth/三档权限分别记账。证据见`.scratch/public-mcp-tunnel-auth-unattended/evidence/resume-5-app-permission-observation.json`；公开资料核查见同目录`resume-5-platform-permission-research.json`。

**建议，尚未决定或执行：** 若Relay Studio实际连接具备上述应用级选项，可评估按真实副作用标注工具、由该连接的公开确认设置配合服务端权限控制。正式采纳前须核对可用选项，并在独立管理入口存在后保存真实读/写、刷新与新会话的验收回执；仍确认或拒绝的动作单独记录。当前旧注释、全局/应用设置与产品承诺均未改，09不因此完成。

## 验收客户端

文件：

- scripts/test_public_mcp.py：Python 标准库实现，无需安装依赖。
- tests/test_public_mcp_harness.py：完全隔离的 HTTP 假平台与只读文件验收。
- tests/test_public_mcp_shield_integration.py：真实授权入口的隔离验收；2 项通过，覆盖完整 OAuth/MCP 读取、公开轮询不交码、本机一次性回调交付、匿名拒绝与越权拒绝。阶段回执见 .scratch/public-mcp-tunnel-auth-unattended/evidence/mcp-standard-client.json。

默认仅查身份发现，不登记、不授权、不调用工具：

    python scripts/test_public_mcp.py --url https://example.invalid/mcp --report .scratch/discovery.json

在维护者明确手动发起的验收中，用已有凭证的环境变量验证只读调用，凭证不放命令参数或报告：

    python scripts/test_public_mcp.py --url https://example.invalid/mcp --bearer-env RELAY_MCP_ACCEPTANCE_TOKEN --report .scratch/acceptance.json

需要新授权时，显式 --authorize 打开真正的授权页面；客户端监听一次性本机回调，等待用户批准，不存在自动同意生产授权的功能：

    python scripts/test_public_mcp.py --url https://example.invalid/mcp --authorize --timeout 180 --report .scratch/acceptance.json

退出码：0=读取调用成功；1=某阶段失败；2=未执行完整调用（例如仅身份发现）。报告不含访问/刷新凭证、授权码、state、PKCE verifier、工具返回内容或原始错误页面。

HTTP JSON 和 SSE 均受共同截止时间及响应大小上限约束。工具清单有分页去重和页数上限。初始化版本可配置，且按服务器实际回应的受支持版本继续，不强制要求服务器使用客户端首选版本。仅支持已验证的初始化协议家族 2025-11-25、2025-06-18、2025-03-26、2024-11-05；2026-07-28 的现代逐请求协议尚未实现，客户端会明确拒绝，不能宣称通过。该新旧协议差异依据 [MCP lifecycle](https://modelcontextprotocol.io/specification/2026-07-28/basic/lifecycle) 及 [MCP authorization](https://modelcontextprotocol.io/specification/2026-07-28/basic/authorization)。

验收工具不从隧道健康检查调用，普通巡检不触发平台账号关联。所有测试采用空闲回环端口和临时目录，不访问生产认证文件，不复用用户 OAuth 客户端，不操作当前平台账号。

## Google 既有失败的只读证据

检查对象：原 data/logs/oauth-shim.log，读取时约 282 KB，1003 条可解析事件，末条时间 2026-11-13T16:16:16.715720Z。未更改原日志。关联时仅在进程内比对真实客户端标识，输出只保留短哈希和统计。

- 与 Google 回调登记相关的客户端共 10 个；能关联 9 次登记、12 次授权入口请求、11 次凭证请求。
- Google 授权入口请求中观察到 S256 和 resource 参数。旧日志未记录 token POST 正文，不能据此断言换码请求是否带 resource。
- 历史上存在凭证交换请求及后续刷新请求，说明不能把所有尝试归结为“从未到达换码”。
- 最近两次有 Google 回调的授权入口请求发生于 2026-11-13T01:42:41.097743Z 和 2026-11-13T16:10:10.762374Z；当前日志未见它们对应的后续换码事件。
- 旧 oauth_token 事件在验证之前记录，缺少成功/失败响应、批准与回调抵达证据，也没有和 MCP 工具清单、真实只读调用关联的回执。故当前无法裁定 Google 的第一处确定性错误。

这里没有把 Google 账号资格作为默认根因。旧实现存在自动发码、资源/回调/客户端绑定不完整、确定性密钥等可以由源代码确认的缺口，授权工作线负责修复；这些缺口的修复不能替代真实 Google 端到端验收。

## 后续真实平台验收门槛

在安全切换至新服务后，由实际平台发起一次授权，保留脱敏的同一条连接链：身份发现 → 登记 → 用户批准 → 回调 → 换码成功 → MCP 工具列表 → 一次真实只读调用。平台级确认、token 续期和断开通知分别记录。

本机标准客户端成功只能证明它经过的协议路径。真实外网可达、真实平台授权、真实工具调用、24 小时运行稳定性各自保留独立结论。
