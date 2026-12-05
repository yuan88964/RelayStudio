# 公网 MCP 与专用反向通道的传输边界

日期：2026-11-14（Asia/Shanghai）  
任务：`tsk_7797d28379e94656`  
状态：默认关闭的候选接口已实现；Resume 3本地真实客户端证据保留。Resume 4已修复构建源码的受限启动回退并通过方法级专项；活动EXE未替换，私有启动器仍未接线，当前连接未迁移。

## 作用与权限

公网 OAuth 与现有 ChatGPT 专用反向通道使用不同的身份来源。公网入口继续要求真实 OAuth 授权，并执行三档权限、有效期及撤销检查。不能靠 User-Agent 或转发头认定某请求属于专用通道。

新增的私有传输入口只监听 IPv4 本机地址 `127.0.0.1`，每个请求都需要独立随机凭证。它承接专用通道已有的完整设备 MCP 管理能力，不是只读或日常权限的 OAuth grant。只应将其凭证交给已被本机所有者信任的专用客户端，不能分发给公网应用，也不能把持有此凭证误说成完成了平台 OAuth。

## 实现接口

实现位于 `McpReadOnlyShield.py`。

| 项目 | 接口或规则 |
| --- | --- |
| 独立监听类 | `PrivateShieldServer(address, public_server, transport_token)` |
| 凭证生成 | `create_private_transport_token()`；使用32随机字节 |
| 凭证格式 | `rs_pt1_` 加43位URL-safe文本 |
| 请求头 | `X-Relay-Private-Transport`，每个请求恰好一份 |
| CLI端口 | `--private-listen-port`，默认0，表示不启用 |
| CLI秘密来源 | `--private-token-env` 指定专用环境变量名；默认 `RELAYSTUDIO_PRIVATE_MCP_TOKEN` |
| 路径 | 原始request-target只能是 `/` 或 `/mcp` |
| 管理与授权路由 | 私有监听不提供 `/studio`、OAuth或其他HTTP管理入口 |

构造器中的端口0允许测试取得临时空闲端口；CLI中的0明确表示关闭。CLI只接收秘密所在的变量名，不能把凭证值作为命令行参数。变量名只允许 `RELAYSTUDIO_PRIVATE_MCP_TOKEN`，或该名称加 `_` 和1–64个大写字母、数字、下划线；解析和载入两层均拒绝系统及其他服务变量名。

Shield先从自己进程的环境取出并移除指定变量，再处理启用或关闭。关闭时丢弃其内容，不验证或使用秘密；启用时校验格式，服务端保存摘要，不另建凭证文件。这里只清理当前进程选中的专用变量，不保证清除父进程、其他进程或其他变量中的秘密。

私有监听复用所属公共Shield的授权存储、任务目录、数据目录与活动上下文，不创建第二份授权存储或第二个后台维护线程。生产入口只有在请求的监听均绑定成功后才启用共享维护线程；绑定或线程启动失败只清理本次新建资源，不停止占用端口的其他进程。公网服务在父类绑定前初始化关闭字段；绑定后的授权存储构造若失败，也显式关闭当前实例自己的socket并重抛异常。

## 请求与生命周期约束

凭证检查发生在请求解析边界，连接复用时重新验证；`100 Continue` 也在检查后才发送。查询串、编码别名、多斜杠、重复凭证、重复Host和歧义消息定界被拒绝。判断路径使用原始请求行，避免HTTP解析器的路径规范化改变准入范围。

这个保留请求头在任何上游转发中都会移除。公共监听的OAuth判断没有增加私有凭证例外：对于被识别为公网的请求，这个头不能替代OAuth。原有受信本机请求的便利保持原语义，不能把本机直接调用成功当作私有凭证在公网生效的证据。

私有凭证是可重用的bearer秘密，没有逐请求nonce或防重放承诺。泄漏后需要从独立管理入口停用或更换；关闭私有监听或其所属公共服务后，后续请求失效。已经转发的操作不会被追溯回滚。

## 专用客户端接线范围

现有 `tunnel-client run --help` 已确认支持为MCP请求和发现请求提供 `env:变量名` 形式的附加请求头。对应的两个选项是 `--mcp.extra-headers` 与 `--mcp.discovery-extra-headers`。接线时两类请求都需要专用头，目标只能是明确配置的私有本机端口。

既有上游 `Authorization` 仍是另一项身份材料，不能将它与私有传输凭证混用，也不复用 `relay-token.dpapi` 或公网OAuth记录。Resume 3已在真实二进制的dev proxy模式验证两类请求头、发现、调用、日志捕获与候选回收；生产run模式、现有启动器及云端控制链仍需在独立管理入口存在后验收。

**当前 `Start-ReadOnlyShield` 与 `Start-ConnectionTunnel` 没有接入这些新选项。** 默认生产启动不会因此新增私有监听或自动迁移目标端口。当前连接的真实请求头、平台身份及升级行为没有通过本地替身测试自动变成已验证。

## 本机候选验证与正式切换

普通Shield主入口会启用生产维护动作；不能仅换一个端口，就把它当成隔离测试入口。候选验证应沿用本任务已验证的方法：独立ReleaseRoot/DataRoot/任务目录/空白用户配置，明确关闭宿主副作用和后台维护，通过构造器启动自己拥有的监听，结束后只回收自己的进程与目录。

真正切换前仍须有不依赖待重启网关的本机终端或独立远程管理入口，保留当前实例。`Prepare-PublicMcpRecovery.ps1` 只生成源码恢复材料，它不是管理通道，也不是完整运行实例快照；没有自动回退或服务控制入口。

本地dev proxy候选不依赖当前网关切换，已单独完成真实客户端程序验证。取得独立管理条件后，再验证生产专用客户端接线，并按09取得真实平台发现、本人批准、回调、换码、工具列表及只读调用的证据。平台确认行为和旧工具注释的产品选择仍独立处理，不能通过传输凭证跳过这些门槛。

## Resume 3：真实客户端程序的本地验证

新增 `tests/test_private_mcp_native_client.py`，默认跳过，只有显式设置 `RELAYSTUDIO_RUN_NATIVE_PRIVATE_CLIENT_TEST=1` 才启动候选。它复制已核对的当前 `tunnel-client.exe` 并改名为 `relay-private-client-candidate.exe`，直接使用真实二进制自带的 `dev proxy --backend go --engine-queue-backend inmem`。客户端程序版本为0.0.14，SHA256为 `fcc85a69ec0ad82518e4f8964f60c45e31787957782a0fc9c1b0c44e82d61b9b`。

该模式在本地运行内存控制面与真实client runtime。测试的父进程和子进程都使用全新环境与用户配置目录；MCP、health、控制面后备地址都来自本次自建的127.0.0.1监听。候选Shield通过构造器明确设置data/tasks/activity/workspace且关闭维护和宿主副作用。固定假core只返回协议数据和无副作用的fixture_echo，不执行本机工具。没有调用CM、Host或桌面启动器，没有读取生产凭证。

唯一第二次候选运行1/1通过，含39次检查，耗时0.839秒。实际取得下列证据：

- discovery与runtime都携带正确的专用头；两条受保护资源发现路径携密后仍被原私有入口排除，客户端能够进入ready。
- initialize、initialized通知、tools/list及固定echo实际经过真实客户端和原Shield往返，JSON-RPC响应ID与请求相符。
- 上游收到10个实际请求，其中6个discovery、4个runtime；每个都已剥离专用头，独立的临时上游Authorization保留。private_requests数组记录鉴权检查，同一HTTP请求可产生多次观察，不能把其长度当作独立请求数量。
- 直接访问私有入口时，缺失或错误专用头均为401；这两项是直接负向检查，另行区分于真实二进制的正向链路。
- 返回的入口与health端口属于自有候选PID，后备控制面收到0请求。两个有限TCP快照仅显示本地连接；这是配置和采样证据，不是完整出站审计。
- stdout79字节、stderr20861字节完整捕获，无溢出、无未收尾reader、未检出测试秘密。自有候选由测试terminate回收，Windows返回码1；临时根、配置和复制文件删除，不表述为自然退出0。

首轮在就绪阶段失败，stderr停在3994字节且无请求；原包装器到结束阶段才读取日志。有界持续排空修正后第二次通过，原9秒就绪等待与20秒原生运行边界不变。每路最多保存2MiB，超限仍排空；不完整的那一路持久日志只写固定省略标记，secret_scan_complete=false且整体失败。首轮失败、准确测试快照及脱敏日志保留，未进行第三次原生运行。

独立管道诊断确认了4096字节的管道元数据，但PeekNamedPipe返回的可见字节不符合该诊断预设，因此记录为inconclusive/pass=false，并保留原始记录；不将它或第二次通过写成首轮唯一根因已经证明。第二次回执在 `.scratch/public-mcp-tunnel-auth-unattended/evidence/resume-3-native-private-attempt2/`，首轮在对应attempt1目录。

## 正式启动器接线仍需处理的边界

Resume 3源码审查确认以下约束，原记录保存在 `evidence/resume-3-launcher-boundary-review.json`。Resume 4仅修复下表中的构建源码回退边界；现有活动启动器和私有传输接线均未切换：

| 现有路径 | 后续接线必须处理的行为 |
| --- | --- |
| Start-ReadOnlyShield | 可复用/替换匹配实例，且当前未显式传data/tasks/activity根；仅更换Context.DataRoot不保证Shield隔离。 |
| core端点解析 | runtime_root下已有运行记录和控制面设置可能覆盖端点，不能只看传入端口。 |
| Host连接与恢复动作 | 会停止匹配专用客户端；非隔离core恢复及旧关闭路径可能按进程名停止服务。 |
| 桌面复制与回落 | 普通路径固定互斥量仍会复用既有窗口；Resume 4构建源码对旧WPF无法兑现的隔离/跳过启动/自定目录/冒烟要求直接拒绝回退。活动EXE未替换，也未把旧WPF扩展为隔离管理入口。 |
| Shield主入口 | 默认启用维护与宿主副作用，普通main加新端口不能代替隔离构造器。 |

独立入口调查没有取得当前ChatGPT会话可用的第二条管理通道。受查SSH/远程桌面/WinRM服务及常用端口未提供入口；Tailscale监听本身不能证明独立管理会话。所需条件是另一端实际可用的接入方式、独立认证和生命周期，以及通过该通道回传的一次主机识别/只读操作证据。范围与局限见 `evidence/resume-3-independent-entry-readiness.json`；没有启用新服务或复制生产凭证。

## Resume 2保留的证据

- 私有传输初版专项15/15通过：缺失/错误/重复凭证、连接复用、精确路由、Expect100、头字段不泄漏、公网OAuth独立性、关闭失效与启动失败回收。该回执对应初版源码hash，保留原样。
- 独立审查随后发现公网构造失败清理与关闭状态env残留；旧源码上新增4个定向用例为3失败/1错误。修复后最终源码的受影响8项通过，并经另一原生子智能体只读复核。测试文件现含18项，最终版没有宣称18项全量重跑通过。
- 最终源码既有授权、权限、寿命、网页表单及Shield HTTP共43项通过（20.447秒）；原真实core验收1/1通过（14.212秒），源码及测试hash在运行前后保持一致。前一次43/1的旧hash回执也独立保留。
- 上述测试没有迁移生产客户端，没有新建公网映射，没有批准生产OAuth，也没有建立独立云端恢复入口。最后真实core候选进程、监听与复制材料均已回收，覆盖的四类生产进程和监听前后相同。

最终Shield SHA256：`49fe42e2d2dd6fc4d4113a5221850e5b60ca08745ff0e0417b6d1877b2bc189e`。

回执保存在 `.scratch/public-mcp-tunnel-auth-unattended/evidence/resume-2-private-transport-final.json`、`resume-2-private-lifecycle-{before,after}.json` 与 `evidence/resume-2-public-final/`。旧证据在 `resume-2-private-transport-attempt1.*` 和 `evidence/resume-2-public-regression/`。测试之间存在共享辅助代码，不将各组数字相加称为独立场景总数。

Resume 3新测试最终SHA256：`3ede81a580db31cb5fd0df47bd915e5cf2212a545b366585bdd1ab6cc4fc32bc`。Shield源码保持上述49fe开头的冻结版本；本轮没有复跑旧43项、公网真实core或Host套件。新增证据仅证明上述本地真实二进制模式，不等于生产迁移、外部平台关联或独立恢复入口成立。

## Resume 4：构建源码的受限回退保护

本轮只修改 `scripts/build-launcher.ps1` 中的C#构建源码，新增 `tests/Test-LauncherLegacyBoundary.ps1`。没有执行构建脚本、发布脚本或替换活动RelayStudio.exe；CM、HostBridge、Shield及所有既有测试未变。首次触及该构建脚本前，逐字保留了其已有未提交内容，原始SHA256为368e84be6b6cd3b58d86e5b4db30c960329000f77cbaf83812354cf8b9490397。

四处旧版回退调用统一传递完整LaunchOptions。在查找旧脚本、创建PowerShell运行空间或显示对话框之前，只要要求Isolated、SkipBootServices、SmokeTest，或规范化后的DataRoot不同于BaseDir/data，就返回1并写诊断；SmokeTest同时写已有格式的失败回执。普通默认目录、大小写/尾分隔符等价的默认目录及StartMinimized继续旧行为。此处没有假定旧WPF支持这些隔离要求，也没有为它添加新的服务控制能力。

专项仅解析构建脚本中的单引号C#字面源码，使用已有本机编译器和依赖，在新临时目录编译。通过反射实际ParseArgs及RunLegacyWpf方法，以只会写自己marker的固定临时脚本验证行为，不执行Program.Main、真实旧界面或Host。4处调用点统一传opts的检查是静态辅助，不等同于实际桌面/WebView2降级验收。

本轮套件总执行两次并已停止：
- 第一次使用旧源码，编译成功，但反射参数出现PSObject到String转换错误，行为case为0，耗时2.147915秒；5项记录中3过2失败，仅涉及结构与收尾。没有取得旧缺陷的动态复现。原始source/test、stdout/stderr、runner和result全部保留。
- 仅修测试包装器在反射边界显式取BaseObject，并补失败阶段/堆栈记录；15个case、原断言、60秒外层时限和清理规则不变。缺少首轮堆栈，具体首抛位置仍是推断。
- 唯一第二次使用修后源码，15/15个case、40/40项检查通过，exit0，耗时1.475332秒：5个普通场景正确进入固定桩并保留参数；10个受限组合返回1且无桩marker，4个含SmokeTest的组合产生失败回执。两次临时编译根均已删除，没有第三次运行或补跑旧源。

最终构建源码SHA256为4451be3e2bae5fd2c1a145003c50ef131642859f2de3f0c86fb9c630538cd91a；新测试最终SHA256为e5846e479c7872dc3ab2b1429df3a08cba442bd611e35b3700283fefd4c41a6b。证据分别保存在 `evidence/resume-4-launcher-boundary-before/`、`evidence/resume-4-launcher-boundary-after/` 及独立审查回执中。

私有通道正式接线仍缺同一代凭证向Shield/client的分发、旧私有监听复用的真实身份与就绪判断、新建进程的可靠归属和失败清理、显式data/tasks/activity及workspace上下文。详见 `evidence/resume-4-private-launcher-gap-review.json`。本轮未新增无消费者的计划模块，也未另建CM生命周期实现。

独立管理入口条件没有实质变化：当前可用工具未提供第二条已认证Windows管理会话，也没有经独立通道回传的主机只读回执。本轮没有重复服务/端口扫描，上轮设备观察仅作历史证据；见 `evidence/resume-4-independent-entry-readiness.json`。源码回退保护和本地方法专项都不能替代独立入口、生产run/云端迁移、真实平台验收或产品兼容决定，09仍blocked。
