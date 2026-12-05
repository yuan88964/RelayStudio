# RelayStudio PowerShell 5.1 兼容编码规范

> 适用范围：所有在 RelayStudio.exe 里运行的 PowerShell 代码，包括 `HostBridge.ps1`、`ConnectionManager.psm1`，以及它们 dot-source 或 Import 的文件。另外，凡是要同时在 Windows PowerShell 5.1 和 PowerShell 7 下跑的脚本（含测试）也适用。
>
> 本文的结论都在这台机器上实测过：
>
> | 项目 | 版本 / 设置 |
> |---|---|
> | Windows PowerShell | 5.1.26100.9818，运行在 .NET Framework 4.8 上 |
> | PowerShell 7 | 7.6.10，运行在 .NET 10 上 |
> | 区域与代码页 | 区域 zh-CN，ANSI 代码页 936（GBK） |
>
> 附录 B 记录了原始兼容性实验的方法和用例编号。实验草稿与原始输出不随仓库分发。

**标记说明**

| 标记 | 含义 |
|---|---|
| ✅ | 本机两套引擎都实测过 |
| 🔍 | 通过读 RelayStudio 源码核实，没有单独写运行用例 |
| 📄 | 只能追溯到官方文档，本机没法复现（比如需要组策略或旧系统） |
| ⚠️ | 本机只验证了一部分，或者找不到一手来源，按经验给出 |

## 0. 为什么要有这份规范

RelayStudio.exe（C# + WebView2）里面跑的是 **Windows PowerShell 5.1**。具体做法是：在 .NET Framework 4.x 里加载 System.Management.Automation，建一个无界面的 runspace（可以理解成“进程内的一个 PowerShell 会话”），所有 RPC 都在这个 runspace 里执行。

测试却大多在 `pwsh`（PowerShell 7）下跑，而且绕开了真实的 JSON 传输路径。于是出过两次事故：

1. **重复键事故。** 前端发来 `{"profileId":"x","ProfileId":"x"}`，`ConvertFrom-Json` 直接抛错，13 个 UI 操作静默失效。与此同时 236 个单元测试全部通过，因为测试直接传 hashtable，根本没经过 JSON。
   - 实测发现这个 JSON 在 **5.1 和 7 下都会抛错**。所以根因不在“5.1 太老”，而在于“测试没用真实报文”。
2. **乱码事故。** 5.1 读取不带 BOM 的 UTF-8 文件时，按 GBK 解码，中文“布”变成了“甯?”。

本规范的目标：以后的代码不会再因为 5.1 而出这类问题。

---

## 1. 一页速查清单

| # | ✅ 要这样做 | ❌ 不要这样做 |
|---|---|---|
| 1 | 外部 JSON（RPC、文件、HTTP）用 `ConvertFrom-JsonSafe` 解析，用 `Get-JsonField` 取字段 | 对外部输入直接 `$s \| ConvertFrom-Json`（大小写不同的重复键在 5.1 和 7 下都会抛错） |
| 2 | `ConvertTo-Json -InputObject $x -Depth 32 -Compress`，或者用 `ConvertTo-JsonSafe` | `$x \| ConvertTo-Json`：默认深度只有 2，超出部分 5.1 会静默截断；单元素数组也会被拆开 |
| 3 | 日期先转成 `.ToString('o')` 再序列化 | 直接序列化 `[datetime]`（5.1 输出 `\/Date(ms)\/`，7 输出 ISO 字符串） |
| 4 | 含非 ASCII 字符的 `.ps1/.psm1/.psd1` 一律存成 **UTF-8 带 BOM** | 存成无 BOM 的 UTF-8：5.1 会按 GBK 解码，中文乱码，引号还可能被吞掉，整个文件解析失败 |
| 5 | 读写文本用 `Read-Utf8File` / `Write-Utf8File`，或者显式写 `-Encoding UTF8` | 不写编码就用 `Get-Content` / `Set-Content` / `Out-File` / `>` / `Export-Csv`（5.1 下的默认编码各不相同） |
| 6 | 调用外部程序统一走 `Invoke-NativeCommand`，分开拿 stdout、stderr 和退出码 | 在 `$ErrorActionPreference='Stop'` 下直接 `& exe 2>&1` 或 `2>$null`（5.1 会因为 stderr 有输出而抛错） |
| 7 | 判断外部程序成败看 `$LASTEXITCODE`（或 `.ExitCode`） | 以为退出码非 0 会抛异常（两个版本都不会） |
| 8 | 函数要返回数组时写 `return ,$arr`，调用方再用 `@(f)` 包一层 | `return @()`（调用方拿到 `$null`），或 `return @(1)`（调用方拿到标量） |
| 9 | 计数一律写 `@($x).Count` | 对单个对象取 `$x.Count`（5.1 下 PSCustomObject 返回 `$null`，StrictMode 下直接抛错） |
| 10 | `$null` 放在比较的左边：`$null -eq $x` | `$x -eq $null`：如果 `$x` 是数组，这其实是过滤，结果不是布尔值 |
| 11 | 只用 5.1 的语法：`if/else` 和 `if ($null -eq $x)` | 三元运算 `? :`、`??`、`??=`、`?.`、`&&`、`\|\|`、`clean {}`、`` `u{} ``（一处出现，整个文件都无法加载） |
| 12 | 用 `$PSVersionTable.PSVersion.Major` 或 `$PSEdition` 判断版本 | 用 `$IsWindows` 判断（5.1 下它是 `$null`，判断结果为假） |
| 13 | 只用 .NET Framework 4.x 里有的 API；`ZipFile` / `HttpClient` / `JavaScriptSerializer` 先 `Add-Type -AssemblyName` | `[IO.Path]::GetRelativePath`、`[Convert]::ToHexString`、`[Environment]::ProcessId`、`System.Text.Json`、`'a::b'.Split('::')` |
| 14 | `Add-Type` 里的 C# 只写 C# 5 语法 | `$"..."` 字符串插值、`?.`、`nameof` 等 C# 6 及以后的语法（5.1 编译失败） |
| 15 | 网络调用前执行 `Enable-Tls12`；`Invoke-WebRequest` / `Invoke-RestMethod` 一律加 `-UseBasicParsing` | 依赖宿主默认的 TLS 设置；依赖 IE 引擎 |
| 16 | HTTP 请求体用 UTF-8 字节，或者把 `-ContentType` 写成 `'...; charset=utf-8'`；响应按字节自己解码成 UTF-8 | 传字符串 `-Body` 却不声明 charset：5.1 会把中文发成 `?`，读回来按 ISO-8859-1 解码 |
| 17 | 在宿主内运行的代码：不交互、不用 `exit`、不改全局偏好变量；所有错误转成显式的 RPC 错误响应 | `Read-Host`、`Write-Host` 当日志、`Clear-Host`、`exit`；在全局作用域改 `$ErrorActionPreference` |
| 18 | 长时间操作加超时，或者挪到后台 | 在 RPC 处理函数里 `Start-Sleep` 循环、做同步长等待（会卡住唯一的 worker 线程） |
| 19 | 给 .NET API 传路径前先 `Resolve-FullPath` | 把相对路径直接传给 `[IO.File]`（它按进程当前目录解析，不跟随 `$PWD`） |
| 20 | 每次改动 PS 代码，都在 **`powershell.exe` 和 `pwsh` 下各跑一遍** | 只在 pwsh 7 下跑测试 |
| 21 | RPC / IPC 测试用 **生产方真实发出的 JSON 字符串**（照抄前端报文） | 测试里直接传 hashtable，绕开序列化 |
| 22 | CI 里用 5.1 的解析器把每个脚本 parse 一遍，并检查 BOM | 等运行到某一行才发现语法不兼容 |

---

## 2. 分章规则

每条规则按这个格式写：规则 → 为什么（5.1 的实际行为）→ ❌ 错误写法 → ✅ 正确写法 → 本机实测 → 来源。

### 2.1 JSON

#### J1. 外部 JSON 必须用能容忍大小写重复键的解析器 ✅

- **为什么**
  - 5.1 的 `ConvertFrom-Json` 把 JSON 对象转成 PSCustomObject，而 PSCustomObject 的属性名不区分大小写。所以只要 JSON 里同时出现 `profileId` 和 `ProfileId`，就会抛错。
  - 5.1 没有 `-AsHashtable` 参数，没法绕开。
  - **PowerShell 7 不加 `-AsHashtable` 也会抛错。** 加上 `-AsHashtable` 后，得到的是区分大小写的 `OrderedHashtable`，两个键都能保留。
- **❌ 错误写法**

  ```powershell
  $req = $RequestJson | ConvertFrom-Json
  ```
- **✅ 正确写法**

  ```powershell
  $req = ConvertFrom-JsonSafe $RequestJson
  $id = Get-JsonField $req 'profileId'
  ```

  `Get-JsonField` 先找大小写完全一致的键，找不到再忽略大小写匹配。两个函数的定义见第 3 章。
- **本机实测**
  - `J01`，5.1：`Cannot convert the JSON string because a dictionary that was converted from the string contains the duplicated keys 'profileId' and 'ProfileId'.`
  - `J01`，7：`无法转换 JSON 字符串，因为它包含具有不同大小写的键。请改用 -AsHashTable 开关。`
  - `J38`，7 加 `-AsHashtable`：`OrderedHashtable count=2 keys=profileId,ProfileId`。
  - `J37`，5.1 用 JavaScriptSerializer 解析：得到 `Dictionary` 2 个键，都保留下来。
  - `H01`：`ConvertFrom-JsonSafe` 在两套引擎下都返回 `keys=profileId,ProfileId .profileId=x .ProfileId=y`。
  - `J02`：大小写完全相同的重复键，两套引擎都是后一个值覆盖前一个，不报错。
- **来源**
  - [ConvertFrom-Json (5.1)](https://learn.microsoft.com/en-us/powershell/module/microsoft.powershell.utility/convertfrom-json?view=powershell-5.1)
  - [ConvertFrom-Json (7.x)，-AsHashtable 一节](https://learn.microsoft.com/en-us/powershell/module/microsoft.powershell.utility/convertfrom-json)
  - 参考：PowerShell/PowerShell [#3705](https://github.com/PowerShell/PowerShell/issues/3705)

#### J2. 不要依赖 `ConvertFrom-Json` 在两个版本下的细节行为 ✅

5.1 的 `ConvertFrom-Json` 底层是 JavaScriptSerializer，7 的底层是 Newtonsoft.Json。两者差异如下：

| 场景（用例） | 5.1 | 7 |
|---|---|---|
| 可用参数（J03） | 没有 `-AsHashtable` / `-Depth` / `-NoEnumerate` / `-DateKind` | 四个都有 |
| 顶层数组 `'[1,2,3]' \| ConvertFrom-Json \| Measure`（J20） | **Count=1**：整个数组作为一个对象往下传 | Count=3 |
| ISO 日期字符串 `"2024-01-02T03:04:05Z"`（J19） | 保持 **String** | 自动转成 **DateTime**；再 `[string]` 一下会变成 `01/02/2024 03:04:05`，`Z` 丢了 |
| 整数 / 大数 / 小数（J21、J22） | Int32 / Int64 / Decimal；超大数是 Decimal | Int64 / Int64 / Double；超大数是 BigInteger |
| JSON 里有注释 `/* */`（J24） | 抛错 | 接受 |
| 尾随逗号 `{"a":1,}`（J25） | 抛错 | 接受 |
| 空键名 `{"":1}`（J26） | 抛错 | 抛错，提示改用 `-AsHashtable` |
| 嵌套深度（J29、J30） | 嵌套 120 层就报 `RecursionLimit exceeded`（上限大约 100 层） | 上限 1024 层 |
| 输入是空字符串（J23） | 返回 `$null` | 返回 `$null` |

- **规则**
  1. 生产方（前端 / Python / C#）必须输出严格 JSON：不带注释，不带尾逗号。
  2. 日期字段一律当字符串处理，自己用 `[DateTimeOffset]::Parse(..., [Globalization.CultureInfo]::InvariantCulture)` 解析。
  3. 比较数字用 `-eq`，不要比较类型。
- **❌ 错误写法**

  ```powershell
  [string]$o.LastCheckedUtc | ...
  ```

  在 7 下拿到的是 DateTime，转成字符串会丢掉时区。
- **✅ 正确写法**

  ```powershell
  $v = Get-JsonField $o 'LastCheckedUtc'
  if ($v -is [datetime]) {
      $dto = [DateTimeOffset]$v.ToUniversalTime()
  } else {
      $dto = [DateTimeOffset]::Parse([string]$v, [Globalization.CultureInfo]::InvariantCulture)
  }
  ```

  如果统一用 `ConvertFrom-JsonSafe`，在 5.1 和 7.5+ 下日期都保持字符串（`H07`）。
- **来源**
  - [Differences between Windows PowerShell 5.1 and PowerShell 7.x](https://learn.microsoft.com/en-us/powershell/scripting/whats-new/differences-from-windows-powershell)
  - [ConvertFrom-Json (7.x)](https://learn.microsoft.com/en-us/powershell/module/microsoft.powershell.utility/convertfrom-json)：`-Depth` 默认 1024，`-DateKind` 从 7.5 开始提供

#### J3. `ConvertTo-Json` 必须显式写 `-Depth` ✅

- **为什么**：默认深度是 2，超过的层级会被替换成类型名字符串。**5.1 没有任何警告**，7.1 起才会给出 warning。
- **❌ 错误写法**

  ```powershell
  $state | ConvertTo-Json
  ```
- **✅ 正确写法**

  ```powershell
  ConvertTo-Json -InputObject $state -Depth 32 -Compress
  ```
- **本机实测**（`J05`）：输入 4 层的 `[ordered]`，两套引擎都输出 `{"l1":{"l2":{"l3":"System.Collections.Specialized.OrderedDictionary"}}}`。5.1 没有任何提示，7 额外输出了“生成的 JSON 已截断…深度 2”。
- **来源**：[ConvertTo-Json (5.1)，-Depth 参数](https://learn.microsoft.com/en-us/powershell/module/microsoft.powershell.utility/convertto-json?view=powershell-5.1)

#### J4. 序列化数组时用 `-InputObject`，不要用管道 ✅

- **为什么**：管道会把数组拆成一个个元素。结果是：单元素数组变成标量，空数组根本没有输出。
- **本机实测**（两套引擎结果相同）

  | 用例 | 写法 | 结果 |
  |---|---|---|
  | J07 | `@(1) \| ConvertTo-Json` | `1` |
  | J08 | `ConvertTo-Json -InputObject @(1)` | `[1]` |
  | J09 | `@() \| ConvertTo-Json` | 没有输出（`$null`） |
  | J10 | `-InputObject @()` | `[]` |
  | J11、J12 | 数组作为属性值 | `{"a":[1]}`、`{"a":[]}`，都正常 |

- **✅ 正确写法**
  - 用 `ConvertTo-JsonSafe`（`H11`：输出 `[1] [] null`）。
  - 或者把数组放进对象的属性里再序列化。
- **来源**：[ConvertTo-Json (5.1)，-InputObject 参数](https://learn.microsoft.com/en-us/powershell/module/microsoft.powershell.utility/convertto-json?view=powershell-5.1)；[about_Pipelines](https://learn.microsoft.com/en-us/powershell/module/microsoft.powershell.core/about/about_pipelines?view=powershell-5.1)

#### J5. 日期在序列化前先转成 ISO 字符串 ✅

- **本机实测**

  | 用例 | 输入 | 5.1 | 7 |
  |---|---|---|---|
  | J15 | hashtable 里的 DateTime | `{"t":"\/Date(1704164645000)\/"}` | `{"t":"2024-01-02T03:04:05Z"}` |
  | J13 | 顶层 DateTime | `{"value":"\/Date(...)\/","DateTime":"2024年1月2日 3:04:05"}` | `"2024-01-02T03:04:05Z"` |
  | J14 | `Get-Date` 的结果 | 还会多出 `DisplayHint` 字段 | `"2024-01-02T03:04:05"` |

  5.1 的 J13 输出里，`DateTime` 字段是按当前区域格式化的中文日期，前端没法解析。
- **✅ 正确写法**

  ```powershell
  @{ t = $dt.ToUniversalTime().ToString('o') }
  ```
- **来源**：[Differences ... 5.1 and 7.x](https://learn.microsoft.com/en-us/powershell/scripting/whats-new/differences-from-windows-powershell)

#### J6. 枚举会被序列化成数字 ✅

- **本机实测**（`J16`）：两套引擎都输出 `{"d":1}`。
- **注意**：`-EnumsAsStrings` 只有 7 才有（`J04`）。
- **✅ 正确写法**：需要名字时，先 `[string]$enum` 再序列化。

#### J7. 不要对 JSON 文本做比较、哈希或字符串拼接 ✅

- **为什么**：5.1 会把 `< > & '` 转义成 `\u003c \u003e \u0026 \u0027`，7 不转义（`J17`）。这对 JSON 解析方没有影响，但同一个对象在两个版本下序列化出来的文本不同。
- **后果**：拿 JSON 文本算签名或做比较的代码，换个引擎结果就变了。
- **❌ 错误写法**

  ```powershell
  $sha.ComputeHash(UTF8.GetBytes(($Settings | ConvertTo-Json -Compress)))
  ```
- **✅ 正确写法**：签名时，自己按固定顺序把字段拼成一个明确的字符串，再去哈希。
- **补充**
  - 中文本身两个版本都原样输出，不转义（`J18`）。
  - 5.1 里 `$null | ConvertTo-Json` 没有输出，7 输出 `null`（`J41`）。

#### J8. 大报文：自己 new 的 JavaScriptSerializer 必须设置 `MaxJsonLength` ✅

- **本机实测**
  - `J28`、`J31`：5.1 的 `ConvertFrom-Json` / `ConvertTo-Json` 处理 3 MB 字符串都没问题。
  - `J35`：自己 new 的 JavaScriptSerializer，默认 `MaxJsonLength=2097152`、`RecursionLimit=100`。
  - `J36`：解析 3 MB 时报 `The length of the string exceeds the value set on the maxJsonLength property`。
  - 7 下 `Add-Type System.Web.Extensions` 看起来成功了，但一调用就报 `Could not load type 'System.Web.UI.WebResourceAttribute'`。**所以 7 下不能用 JavaScriptSerializer。**
- **✅ 正确写法**
  - PowerShell 侧：用 `ConvertFrom-JsonSafe`。它在 5.1 下会把 `MaxJsonLength` 设成 `[int]::MaxValue`，在 7 下改用 `-AsHashtable`。
  - C# 侧：每一个 `new JavaScriptSerializer()` 都要设置 `MaxJsonLength`。
- **来源**：[JavaScriptSerializer.MaxJsonLength](https://learn.microsoft.com/en-us/dotnet/api/system.web.script.serialization.javascriptserializer.maxjsonlength)

#### J9. 先搞清楚“谁区分大小写” ✅

| 对象（用例） | 是否区分大小写 |
|---|---|
| PSCustomObject 的属性（J27） | 不区分：`$o.PROFILEID` 也能取到值；`Add-Member` 加一个只是大小写不同的属性会报错（L17） |
| `@{}`、`[ordered]@{}`（L14、L15） | 不区分：`'Key'` 和 `'key'` 是同一个键 |
| 字面量 `@{ a = 1; A = 2 }`（S12） | 两个版本都**报解析错误** |
| `Dictionary[string,object]`（L16） | 区分：两个键都能保留，`$d.KEY` 取到空 |
| `-eq`、`-contains`、`switch`（L23–L25） | 默认不区分；要区分请用 `-ceq`、`-ccontains`、`switch -CaseSensitive` |
| `Group-Object`、`Sort-Object -Unique`（L57–L59） | 不区分 |
| `Select-Object -Unique`（L58） | **区分** |

- **规则**：协议层的键名一律只用一种大小写（统一用 camelCase）。前端不要为了“兼容”同时发 camelCase 和 PascalCase 两份。

---

### 2.2 编码

#### E1. 含非 ASCII 字符的 `.ps1/.psm1/.psd1` 必须存成 UTF-8 带 BOM ✅

- **为什么**：5.1 读取没有 BOM 的脚本时，按系统 ANSI 代码页（本机是 936 / GBK）解码。UTF-8 的中文字节按 GBK 读，相邻字节会两两“错位”组成别的字，**结尾的引号常常被吞进乱码里**，最后整个文件解析失败。7 默认按 UTF-8 读，所以没有这个问题。
- **本机实测**

  | 用例 | 场景 | 5.1 | 7 |
  |---|---|---|---|
  | C01 | 无 BOM，`$s = '布'` | 解析错误 `The string is missing the terminator: '.` | `len=1 codes=U+5E03` |
  | C04 | 无 BOM，`'中文布'` | 乱码成 `'涓枃甯?`，报 `Missing closing '}'` | 正常 |
  | C02 | 带 BOM | `len=1 codes=U+5E03` | `len=1 codes=U+5E03` |
  | C03 | 中文只出现在注释里 | 恰好能运行（不能依赖这种运气） | 正常 |
  | C05 | 无 BOM 的 `.psm1`，Import-Module | **没有抛错**，但函数没定义，`Get-M` 报“not recognized” | 正常 |

- **✅ 正确写法**
  - 编辑器设成“UTF-8 with BOM”。
  - 脚本生成器用 `Write-Utf8File -Bom`。
  - 测试里检查前 3 个字节是不是 `EF BB BF`。仓库里的 Test-HostBridge.ps1 和 Test-ConnectionManager.ps1 已经在检查。
- **来源**：[about_Character_Encoding (5.1)](https://learn.microsoft.com/en-us/powershell/module/microsoft.powershell.core/about/about_character_encoding?view=powershell-5.1)

#### E2. 读文本时必须指定 UTF-8 ✅

- **本机实测**（文件内容是无 BOM 的 UTF-8“布”）
  - `C10`：5.1 `Get-Content` 不写编码 → `U+752F`（“甯”，乱码）；7 → `U+5E03`。
  - `C11`：`Get-Content -Encoding UTF8` → 两边都对。
  - `C12`：`[IO.File]::ReadAllText` 不传编码 → 两边都对。它默认按 UTF-8 读，遇到 BOM 会自动识别。
- **❌ 错误写法**

  ```powershell
  Get-Content $log -Tail 100
  ```
- **✅ 正确写法**

  ```powershell
  Get-Content $log -Tail 100 -Encoding UTF8
  # 或者
  Read-Utf8File $path
  ```

#### E3. 写文本时不要用 cmdlet 的默认编码 ✅

本机实测，写入一个“布”字后文件开头的字节：

| 写法（用例） | 5.1 | 7 |
|---|---|---|
| `Set-Content`（C20） | `B2 BC`（GBK） | `E5 B8 83`（UTF-8） |
| `Add-Content`，新文件（C21） | `B2 BC`（GBK） | `E5 B8 83` |
| `Out-File`（C22） | `FF FE 03 5E`（UTF-16LE） | `E5 B8 83` |
| `>` 重定向（C23） | `FF FE 03 5E 0D 00 0A 00`（UTF-16LE） | `E5 B8 83 0D 0A` |
| 用 `>>` 追加到已有的无 BOM UTF-8 文件（C24） | `61 03 5E 0D 00`：**一个文件里混了两种编码，已经损坏** | `61 E5 B8 83 0D 0A` |
| `Set-Content -Encoding UTF8`，内容是纯 ASCII（C26） | `EF BB BF 61 62 63`：**也会写 BOM** | `61 62 63` |
| `-Encoding utf8NoBOM`（C27） | 参数绑定错误：5.1 没有这个值 | 正常 |
| `Out-File -Encoding UTF8`（C28） | `EF BB BF E5 B8 83` | `E5 B8 83` |
| `[IO.File]::WriteAllText(p, t)`（C29） | `E5 B8 83`（无 BOM） | `E5 B8 83` |
| `$PSDefaultParameterValues['*:Encoding']='utf8'`（C33） | 带 BOM 的 UTF-8 | 不带 BOM |

- **规则**
  - 写 JSON、日志、数据文件：用 `Write-Utf8File`（UTF-8，不带 BOM）。
  - 写脚本文件：用 `Write-Utf8File -Bom`。
  - 不要用 `>` / `>>` 写文件。
- **注意**：`[Text.Encoding]::UTF8` 自带 BOM 前缀（`N25`：preamble 长度为 3）。不想要 BOM 时，请用 `New-Object Text.UTF8Encoding($false)`。
- **来源**
  - [about_Character_Encoding (5.1)](https://learn.microsoft.com/en-us/powershell/module/microsoft.powershell.core/about/about_character_encoding?view=powershell-5.1)
  - [Out-File (5.1)](https://learn.microsoft.com/en-us/powershell/module/microsoft.powershell.utility/out-file?view=powershell-5.1)
  - [Set-Content (5.1)](https://learn.microsoft.com/en-us/powershell/module/microsoft.powershell.management/set-content?view=powershell-5.1)
  - [about_Redirection (5.1)](https://learn.microsoft.com/en-us/powershell/module/microsoft.powershell.core/about/about_redirection?view=powershell-5.1)

#### E4. `Export-Csv` 必须写 `-Encoding UTF8` ✅

- **本机实测**（`C25`）：5.1 默认按 ASCII 写，中文直接变成 `?`（字节 `3F`），**数据无法恢复**。
- **来源**：[Export-Csv (5.1)，-Encoding 参数](https://learn.microsoft.com/en-us/powershell/module/microsoft.powershell.utility/export-csv?view=powershell-5.1)

#### E5. 往外部程序的 stdin 管道送中文前，先设置 `$OutputEncoding` ✅

- **为什么**：5.1 的 `$OutputEncoding` 默认是 `us-ascii`。
- **本机实测**
  - `C40`：`'布' | python`，python 收到的字节是 `3f0d0a`（变成了 `?`）；7 收到 `e5b883`。
  - `C41`：设置 `$global:OutputEncoding = UTF8(无 BOM)` 后，收到 `e5b883`。
- ⚠️ **作用域**：在子作用域里赋值 `$OutputEncoding` 没有生效，要用 `$global:`。更推荐直接用 `Invoke-NativeCommand -InputText`（`H32`）。
- **来源**：[about_Preference_Variables，$OutputEncoding](https://learn.microsoft.com/en-us/powershell/module/microsoft.powershell.core/about/about_preference_variables?view=powershell-5.1)

#### E6. 外部程序的输出按 `[Console]::OutputEncoding` 解码；宿主里它是 GBK ✅

- **本机实测**
  - `C42`、`C43`：python 输出 UTF-8 的“布”。`OutputEncoding` 为 GBK 时，PowerShell 解码成 `U+752F`（乱码）；改成 UTF8 后得到 `U+5E03`。
  - `E11`：在仿 RelayStudio 的嵌入宿主里，`Console.Out=gb2312`，`$OutputEncoding=us-ascii`。
  - `E15`：同一个宿主里，`& python` 输出的“布”被解码成 `29999`（即 `U+752F`）。
- **规则**：嵌入宿主里调用会输出 UTF-8 的外部程序（tailscale、python、node 等）时，用 `Invoke-NativeCommand`。它通过 `StandardOutputEncoding` 显式指定 UTF-8。
- **来源**
  - [Console.OutputEncoding](https://learn.microsoft.com/en-us/dotnet/api/system.console.outputencoding)
  - [ProcessStartInfo.StandardOutputEncoding](https://learn.microsoft.com/en-us/dotnet/api/system.diagnostics.processstartinfo.standardoutputencoding)

#### E7. HTTP 的编码要自己掌控 ✅

本机起了一个本地 HTTP 服务端，测试结果如下：

| 场景（用例） | 5.1 | 7 |
|---|---|---|
| 响应 `application/json` 不带 charset，用 `Invoke-RestMethod`（W01） | 得到 `U+00E5 U+00B8 U+0083`（按 ISO-8859-1 解码，乱码） | 正常 |
| 响应带 `charset=utf-8`（W02） | 正常 | 正常 |
| 响应不带 charset，用 `Invoke-WebRequest -UseBasicParsing` 取 `.Content`（W03、W04） | 乱码 | 正常 |
| 把 `RawContentStream` 的字节自己按 UTF-8 解码（W05） | 正常 | 正常 |
| 请求体是字符串，`-ContentType application/json` 不带 charset（W14） | **服务端收到 `7b2273223a223f227d`，中文变成了 `?`** | 收到 `e5b883` |
| 请求带 `; charset=utf-8`（W15），或者 `-Body` 直接给 UTF-8 字节（W16） | 正常 | 正常 |
| `Net.WebClient` 的默认编码（W12） | `gb2312`，乱码 | `utf-8` |

- **✅ 正确写法**

  ```powershell
  $body = [Text.Encoding]::UTF8.GetBytes((ConvertTo-JsonSafe $payload))
  $r = Invoke-WebRequest $url -Method Post -Body $body -ContentType 'application/json; charset=utf-8' -UseBasicParsing
  $text = [Text.Encoding]::UTF8.GetString($r.RawContentStream.ToArray())
  ```

  用 `WebClient` 时，先设置 `$wc.Encoding = [Text.Encoding]::UTF8`。我们自己写的服务端，响应头一律带上 `charset=utf-8`。
- **来源**
  - [Invoke-RestMethod (5.1)](https://learn.microsoft.com/en-us/powershell/module/microsoft.powershell.utility/invoke-restmethod?view=powershell-5.1)
  - [What's new in PowerShell 7.4](https://learn.microsoft.com/en-us/powershell/scripting/whats-new/what-s-new-in-powershell-74)（Web cmdlet 的请求体默认改为 UTF-8；本机 7.6 的 W14 结果与之一致）
  - [WebClient.Encoding](https://learn.microsoft.com/en-us/dotnet/api/system.net.webclient.encoding)

#### E8. `[Text.Encoding]::Default` 在两个版本下不是同一个东西 ✅

- **本机实测**（`N24`、`C00`）：5.1 是 `gb2312`（ANSI），7 是 `utf-8`。
- **规则**：代码里不要出现 `[Text.Encoding]::Default`，也不要写 `-Encoding Default`。

---

### 2.3 只有 PowerShell 7 才有的语法、命令和参数

#### S1. 一处不兼容的语法，会让整个文件失效 ✅

- **为什么**：PowerShell 先把整个文件 parse 完才开始执行。parse 失败时，**连第一行都不会执行**。如果是模块，Import 时函数一个都定义不出来（C05 和这里是同一个道理）。
- **本机实测**（`S20`，文件共 4 行，第 3 行用了 `??`）
  - 5.1：报 `Unexpected token '??'`，第 1 行和第 4 行都没有输出。
  - 7：输出 `line 1 runs? | line 4 runs?`。
- **后果**：在 RelayStudio 里，`HostBridge.ps1` 是 dot-source 的，一旦 parse 失败，**整个 bridge 都起不来**。

#### S2. 禁用以下语法 ✅

| 语法 | 5.1 实测（S01–S18） | 替代写法 |
|---|---|---|
| `$a ? 1 : 2` | `Unexpected token '?'` | `if ($a) { 1 } else { 2 }` |
| `$x ?? 5`、`$x ??= 5` | `Unexpected token '??'` / `'??='` | `if ($null -eq $x) { 5 } else { $x }` |
| `${a}?.Length`、`${a}?[0]` | `Unexpected token '?.Length'` | 先判断是否为 `$null` |
| `cmd1 && cmd2`、`cmd1 \|\| cmd2` | `The token '&&' is not a valid statement separator in this version.` | `cmd1; if ($LASTEXITCODE -eq 0) { cmd2 }` |
| 函数里的 `clean { }` 块 | `Missing closing '}'` | 用 `try/finally` |
| `` "`u{2713}" `` | **能解析，但结果是字面上的 `u{2713}`**（S16b：长度 7），静默出错 | `[char]0x2713` |
| `'a'..'c'` 字符范围 | 运行时报错 `Cannot convert value "a" to type "System.Int32"`（S18b） | `[char[]](97..99)` |

`ForEach-Object -Parallel`（S09）能解析，但运行时 5.1 会报“找不到参数”。下面这些 5.1 可以放心用：`class`、`using namespace`、`::new()`、`-in`。

- **来源**
  - [about_Operators（三元、`??`、`?.`，注明 7.0 起提供）](https://learn.microsoft.com/en-us/powershell/module/microsoft.powershell.core/about/about_operators)
  - [about_Pipeline_Chain_Operators](https://learn.microsoft.com/en-us/powershell/module/microsoft.powershell.core/about/about_pipeline_chain_operators)
  - [What's new in PowerShell 7.0](https://learn.microsoft.com/en-us/powershell/scripting/whats-new/what-s-new-in-powershell-70)
  - [What's new in PowerShell 7.3（clean 块）](https://learn.microsoft.com/en-us/powershell/scripting/whats-new/what-s-new-in-powershell-73)
  - [about_Special_Characters（`` `u{} `` 从 6.0 起提供）](https://learn.microsoft.com/en-us/powershell/module/microsoft.powershell.core/about/about_special_characters)

#### S3. 5.1 里没有的命令和自动变量 ✅

- **没有的命令**（`S30`）：`Get-Error`、`Join-String`、`Test-Json`、`ConvertFrom-Markdown`、`Get-Uptime`、`Remove-Alias`。
- **反过来**：`Get-WmiObject` 在 5.1 里有，在 7 里没有，跨版本请统一用 `Get-CimInstance`。
- **没有的自动变量**（`S31`）：5.1 里 `$IsWindows`、`$IsCoreCLR`、`$PSStyle`、`$PSNativeCommandArgumentPassing`、`$PSNativeCommandUseErrorActionPreference` 都是 `$null`。
- **❌ 错误写法**

  ```powershell
  if ($IsWindows) { ... }
  ```

  在 5.1 下条件永远为假。
- **✅ 正确写法**

  ```powershell
  if ($PSVersionTable.PSVersion.Major -le 5 -or $IsWindows) { ... }
  ```
- **来源**：[about_Automatic_Variables](https://learn.microsoft.com/en-us/powershell/module/microsoft.powershell.core/about/about_automatic_variables)

#### S4. 5.1 里没有的参数 ✅

以下参数都在 5.1 下实测确认不存在：

- **Invoke-WebRequest**（`S32`）：`-SkipCertificateCheck`、`-SslProtocol`、`-SkipHttpErrorCheck`、`-Authentication`、`-Token`、`-MaximumRetryCount`、`-Resume`、`-Form`、`-NoProxy`
- **Invoke-RestMethod**（`S33`）：`-StatusCodeVariable`、`-ResponseHeadersVariable`、`-FollowRelLink`、`-SkipHeaderValidation`
- **Get-Content / Set-Content**（`S34`、`C32`）：`-AsByteStream`。5.1 里写成 `-Encoding Byte`（`C31`）。
- **其它**（`S35`）：`Select-String -Raw`、`Sort-Object -Top`、`Get-Random -Shuffle`、`Split-Path -LeafBase`、`Test-Connection -TargetName`、`Start-Process -Environment`
- **JSON**（`J03`、`J04`）：`ConvertFrom-Json -AsHashtable/-Depth/-NoEnumerate/-DateKind`，`ConvertTo-Json -EnumsAsStrings/-AsArray/-EscapeHandling`
- **编码值**（`C27`）：`-Encoding utf8NoBOM/utf8BOM`。5.1 能接受的值只有：Unknown、String、Unicode、Byte、BigEndianUnicode、UTF8、UTF7、UTF32、Ascii、Default、Oem、BigEndianUTF32。

`Write-Output -NoEnumerate` 两个版本都能用（`S36`）。

#### S5. 文件头写明版本要求，CI 里用 5.1 的解析器检查 ✅

- 文件头加上 `#Requires -Version 5.1`。
- CI 用 `powershell.exe` 跑下面这段，只要有 parse 错误就判失败：

  ```powershell
  [System.Management.Automation.Language.Parser]::ParseFile($path, [ref]$null, [ref]$errs)
  ```

  `05-syntax.ps1` 里的 `ParseCheck` 就是这个思路。
- **来源**：[about_Requires](https://learn.microsoft.com/en-us/powershell/module/microsoft.powershell.core/about/about_requires?view=powershell-5.1)

---

### 2.4 网络

#### N1. 发 HTTPS 请求前先确保启用了 TLS 1.2 ✅

- **为什么**：.NET Framework 的 `ServicePointManager.SecurityProtocol` 默认值取决于两件事：宿主 exe 编译时针对的框架版本，以及注册表设置。所以**不同的宿主默认值不一样**。
- **本机实测**
  - `W09`：`powershell.exe` 里是 `SystemDefault`。
  - `E26`：用 `csc`/`Add-Type` 编译出来的嵌入宿主（编译方式和 RelayStudio.exe 一样，没有 app.config）里是 `Tls, Tls11, Tls12`。
  - `H41`：把值手动设成 `Tls` 后调用 `Enable-Tls12`，结果是 `Tls, Tls12`。
  - `H40`：值为 `SystemDefault` 时 `Enable-Tls12` 保持不动，因为这时由系统决定，Win10 及以后的系统会启用 TLS 1.2 / 1.3。
- ⚠️ **在旧版 Windows / .NET 4.5–4.6 上**，默认值可能是 `Ssl3, Tls`，本机没法复现。
- **❌ 错误写法**：`[Net.ServicePointManager]::SecurityProtocol = 'Tls12'`。这样会把 TLS 1.3 和系统默认策略一起覆盖掉。
- **✅ 正确写法**：在初始化时调用一次 `Enable-Tls12`。
- 📄 在 PowerShell 7 里，Web cmdlet 走 HttpClient，不受 `ServicePointManager` 影响，要用 `-SslProtocol`。
- **来源**
  - [Transport Layer Security (TLS) best practices with .NET Framework](https://learn.microsoft.com/en-us/dotnet/framework/network-programming/tls)
  - [ServicePointManager.SecurityProtocol](https://learn.microsoft.com/en-us/dotnet/api/system.net.servicepointmanager.securityprotocol)

#### N2. `Invoke-WebRequest` / `Invoke-RestMethod` 一律加 `-UseBasicParsing` ⚠️

- **为什么**：5.1 不加这个参数时，会用 IE 引擎解析 HTML；没装 IE 的机器（比如 Server Core）上会出错。7 里这个参数已经废弃，但仍然接受。所以加上它在两个版本下都安全。
- **本机实测**（只验证了一部分）
  - `W06`：在一个 `-NonInteractive` 子进程里不加 `-UseBasicParsing` 调用，正常退出。
  - 但在第一次跑 `-File`、输出被重定向的那一轮里，不加这个参数的那一步**挂起超过 60 秒，最后被强制结束**。原因没能稳定复现。
- **来源**：[Invoke-WebRequest (5.1)，-UseBasicParsing 参数](https://learn.microsoft.com/en-us/powershell/module/microsoft.powershell.utility/invoke-webrequest?view=powershell-5.1)

#### N3. HTTP 错误的处理方式在两个版本下不同 ✅

| 项目（用例） | 5.1 | 7 |
|---|---|---|
| 状态码非 2xx 时抛出的异常（W07） | `System.Net.WebException` | `HttpResponseException` |
| 响应体在哪里 | `$_.ErrorDetails.Message`（W07 能拿到完整 body） | `$_.ErrorDetails.Message` |
| 再去读 `$_.Exception.Response.GetResponseStream()`（W08） | **读到空**，因为流已经被读完了 | — |
| `-SkipHttpErrorCheck` | 没有 | 有 |

- **✅ 正确写法**：先 `try { ... } catch { $body = $_.ErrorDetails.Message }`，再从 `$_.Exception.Response.StatusCode` 拿状态码。

#### N4. 用 HttpClient 前先 `Add-Type -AssemblyName System.Net.Http` ✅

- **本机实测**：`N18`，5.1 不加载时报 `Unable to find type`；`N19`，加载后正常。7 默认已经加载。

#### N5. 两个版本的代理行为不同 ⚠️

- **本机实测**（`W11`）
  - 5.1 的默认代理对象是 `WebRequest+WebProxyWrapper`，即系统（WinINET / IE）代理设置。
  - 7 的默认代理对象是 `HttpEnvironmentProxy`，会读 `HTTP_PROXY` / `HTTPS_PROXY` 环境变量。
- 📄 本机没有配置代理，没验证实际的走向。访问本地服务（127.0.0.1）时，建议在两个版本下都显式绕过代理：5.1 用 `-Proxy $null`，或者 `[Net.WebRequest]::DefaultWebProxy = $null`；7 用 `-NoProxy`。
- **来源**：[HttpClient.DefaultProxy](https://learn.microsoft.com/en-us/dotnet/api/system.net.http.httpclient.defaultproxy)、[WebRequest.DefaultWebProxy](https://learn.microsoft.com/en-us/dotnet/api/system.net.webrequest.defaultwebproxy)

---

### 2.5 .NET Framework 4.x 缺少的 API

#### D1. 下面这些 API 只在 .NET Core / .NET 5+ 里有 ✅

| API（用例） | 5.1 实测 | 5.1 替代写法 |
|---|---|---|
| `[IO.Path]::GetRelativePath`（N10） | 方法不存在 | `[Uri]` 的 `MakeRelativeUri`，或者自己写 |
| `[IO.Path]::Join`（N11） | 不存在 | `Join-Path` / `[IO.Path]::Combine` |
| `[Convert]::ToHexString`（N12） | 不存在 | `($bytes \| % { $_.ToString('X2') }) -join ''`，或者 `[BitConverter]::ToString($b) -replace '-'` |
| `[Environment]::ProcessId`（N13） | 返回 `$null`，**不报错** | `$PID` |
| `[Random]::Shared`（N14） | 返回 `$null` → `You cannot call a method on a null-valued expression` | `New-Object Random` |
| `System.Text.Json`（N15） | 找不到类型 | 见第 3 章的 `ConvertFrom-JsonSafe` |
| `[Math]::Clamp`（N20） | 不存在 | `[Math]::Min([Math]::Max($v, $lo), $hi)` |
| `[datetime]::UnixEpoch`（N21） | 返回 `$null` | `[DateTimeOffset]::FromUnixTimeSeconds(0)`（N22，5.1 可用） |
| `[Text.Encoding]::Latin1`（N26） | 返回 `$null` | `[Text.Encoding]::GetEncoding(28591)` |
| `ProcessStartInfo.ArgumentList`（N27） | 没有 | `ConvertTo-NativeArgument` 拼接后赋给 `.Arguments` |
| `ProcessStartInfo.StandardInputEncoding`（N28） | 没有 | 直接往 `StandardInput.BaseStream` 写字节（见 `Invoke-NativeCommand`） |
| `ReadAllTextAsync`、`WaitForExitAsync`、`Dictionary.TryAdd`、`Span`、`GetFullPath(path, base)`、`Directory.CreateSymbolicLink`（N23、N29–N33） | 都没有 | 用同步版本或旧写法 |
| `String.Contains(char)`、`StartsWith(char)`、`Replace(s, s, StringComparison)`、`Join(char, ...)`（N01、N06、N08、N09） | 这些重载都没有 | PowerShell 会把 char 转成 string，所以 `'abc'.Contains([char]'b')` 还能用（N05）；后两个改用 `-replace` / `-join` |

**最危险的是“静默返回 `$null`”这一类**（N13、N14、N21、N26）：静态属性不存在时，PowerShell 不报错，直接给 `$null`。在 StrictMode 下也是这样，实测 N13 没有报错。

#### D2. `'a::b'.Split('::')` 在 5.1 下会静默出错 ✅

- **为什么**：.NET Framework 没有 `Split(string)` 这个重载。PowerShell 会把 `'::'` 转成字符数组 `[':', ':']`，结果是按单个冒号切分。
- **本机实测**（`N03`）：5.1 得到 `count=3 -> [a||b]`，中间多出一个空串；7 得到 `count=2`。
- **✅ 正确写法**
  - `'a::b' -split '::'`（`N04`，两个版本一致）。注意 `-split` 的分隔符是正则表达式（见 L9）。
  - 或者 `$s.Split([string[]]@('::'), [StringSplitOptions]::None)`。
- **补充**：单字符分隔符没有这个问题，`'k=v=w'.Split('=', 2)` 在两个版本下都返回 2 段（`N40`）。

#### D3. 程序集要手动加载；`Add-Type` 里只能写 C# 5 ✅

- **要先 `Add-Type -AssemblyName` 的程序集**
  - `ZipFile`（N16、N17）：`System.IO.Compression.FileSystem`
  - `HttpClient`：`System.Net.Http`
  - `JavaScriptSerializer`：`System.Web.Extensions`
- **C# 版本**（`N41`）：5.1 的 `Add-Type` 编译 C# 6 的字符串插值 `$"hi {n}"` 时报 `Compilation errors occurred`，同一段代码 7 下正常；C# 5 写法两个版本都能编译（`N42`）。RelayStudio 的 `build-launcher.ps1` 用的 `csc.exe v4.0.30319` 也只支持 C# 5，内嵌 C# 代码遵守同一条限制。
- **来源**：[Add-Type (5.1)](https://learn.microsoft.com/en-us/powershell/module/microsoft.powershell.utility/add-type?view=powershell-5.1)

#### D4. `[uri]::EscapeDataString` 在 4.x 下有长度上限 ✅

- **本机实测**（`N37`）：5.1 下转义 70000 个字符时报 `Invalid URI: The Uri string is too long.`；7 正常。
- **✅ 正确写法**：长文本要么分段转义，要么放进请求体传输。

---

### 2.6 语言层面的陷阱（5.1 和嵌入宿主里更容易踩到）

#### L1. 函数返回的数组会被“展开” ✅

| 写法（用例） | 调用方拿到什么 |
|---|---|
| `return @()`（L01） | `$null` |
| `return @(1)`（L02） | `Int32` 标量 |
| `return ,@()`（L03） | 空的 `Object[]` |
| `return ,@(1)`（L04） | 1 个元素的 `Object[]` |
| `$r = @(f)`（L05） | 调用方自己包一层，结果总是数组 |
| `Write-Output -NoEnumerate`（S36） | 和 `return ,$x` 一样有效 |
| 只有 1 个元素的 `List[string]`（L06） | **变成 String** |

两个版本行为一致。

- **规则**：返回集合时写 `return ,$x`；调用方需要数组时，一律写 `@(...)`。

#### L2. 永远不要对“可能是单个对象”的变量直接取 `.Count` ✅

| 写法（用例） | 5.1 | 7 |
|---|---|---|
| 单个 PSCustomObject 取 `.Count`，不开 StrictMode（L63） | **返回 `$null`**，于是 `if ($o.Count -gt 0)` 判为假 | 返回 1 |
| 同上，开 `Set-StrictMode -Version Latest`（L61） | **抛错**，找不到 `Count` 属性 | 返回 1 |
| 对标量 `5` 或字符串取 `.Count`，开 StrictMode（L08、L62） | 抛错 | 抛错 |
| `Where-Object` 只筛出 1 个结果（L56） | 拿到的是标量本身 | 同左 |
| `Get-ChildItem` 只有 1 个结果（L53） | 拿到 `FileInfo`，不是数组 | 同左 |

- **✅ 正确写法**：`@($x).Count`、`@(Get-ChildItem ...).Count`。
- **注意**：`HostBridge.ps1` 和 `ConnectionManager.psm1` 第 1 行都开了 `Set-StrictMode -Version Latest`。这类问题在 7 下的测试里**发现不了**。

#### L3. `$null` 写在比较的左边 ✅

- **本机实测**（两个版本一致）
  - `L11`：`$a = @(1, $null, 2); $a -eq $null` 返回的是一个过滤后的数组（count=1），不是布尔值。放进 `if` 里结果为 **False**，尽管数组里明明有 `$null`。
  - `L13`：`if (@() -eq $null)` 结果也是 False。
- **✅ 正确写法**：`$null -eq $x`（`L12`）。
- **来源**：[about_Comparison_Operators](https://learn.microsoft.com/en-us/powershell/module/microsoft.powershell.core/about/about_comparison_operators?view=powershell-5.1)

#### L4. 调用外部程序时，stderr 可能被当成终止错误 ✅

- **为什么**：5.1（以及 7.1 及更早版本）会把外部程序写到 stderr 的每一行包装成 `ErrorRecord`。如果当时 `$ErrorActionPreference='Stop'`，这条记录就会**直接抛出终止异常**，哪怕程序最后的退出码是 0。7.2 起 stderr 不再受 `$ErrorActionPreference` 影响。
- **本机实测**（命令行进程，python 先往 stderr 写一行，再在 stdout 打印 ok）

  | 写法 | 5.1 | 7 |
  |---|---|---|
  | `Stop` + 不重定向（L30） | 不抛错（stderr 直接写到控制台） | 不抛错 |
  | `Stop` + `2>&1`（L31） | **抛错 `e`** | `out=e;ok exit=0` |
  | `Stop` + `2>$null`（L32） | **也抛错**，`RemoteException: e` | 不抛错 |
  | 用 `2>&1` 收集到的元素类型（L34） | `ErrorRecord,String` | `ErrorRecord,String` |

- **嵌入宿主里更严重**（`E12`–`E14`）：宿主没有控制台，外部程序的 stderr 总是被捕获。
  - `Continue` 下，stderr 也会变成错误记录（`ERR:RemoteException`，`HadErrors=True`）。
  - `Stop` 下，**不写任何重定向也会抛 `ActionPreferenceStopException`**。
- **❌ 错误写法**：模块顶部写 `$ErrorActionPreference = 'Stop'`，后面再 `& $tsExe status --json 2>$null`。
- **✅ 正确写法**：`$r = Invoke-NativeCommand $tsExe @('status','--json')`，然后判断 `$r.ExitCode`、解析 `$r.StdOut`（`H31`：在 `Stop` 下 stderr 也能正常拿到，不抛错）。如果必须用 `&`，在局部作用域里先写 `$ErrorActionPreference = 'Continue'`。
- **来源**
  - [What's new in PowerShell 7.2（PSNotApplyErrorActionToStderr 转为正式功能）](https://learn.microsoft.com/en-us/powershell/scripting/whats-new/what-s-new-in-powershell-72)
  - [about_Preference_Variables，$PSNativeCommandUseErrorActionPreference](https://learn.microsoft.com/en-us/powershell/module/microsoft.powershell.core/about/about_preference_variables)

#### L5. 退出码非 0 不会抛错，要自己检查 `$LASTEXITCODE` ✅

- **本机实测**：`L33`，`Stop` 下 `sys.exit(4)` 不抛错，得到 `exit=4 $?=False`；`L60`，`$?` 为 False。两个版本一致。
- **注意**：7.4 起有 `$PSNativeCommandUseErrorActionPreference`，但 5.1 里没有，**不要依赖它**。

#### L6. 给外部程序传参数：5.1 会弄丢引号和空字符串 ✅

- **本机实测**（python 打印收到的 argv）

  | 写法（用例） | 5.1 收到的 | 7.6 收到的（默认 `Windows` 模式） |
  |---|---|---|
  | `& py ... 'say "hi"' 'a b' ''`（L40） | `["say hi", "a b"]`：**引号丢了，空参数也没了** | `["say \"hi\"", "a b", ""]` |
  | 参数以反斜杠结尾 `'C:\dir with space\'`（L41） | `["C:\\dir with space\""]`：坏了 | 正确 |
  | 传 JSON 参数 `'{"k":"v w"}'`（L43） | `["{k:v w}"]`：**引号全丢** | 正确 |
  | `Start-Process -ArgumentList @('a b','c')`（L42） | `["a","b","c"]` | `["a","b","c"]`：**两个版本都不会自动加引号** |

- **✅ 正确写法**：用 `Invoke-NativeCommand`（`H30`）。它按 Windows 命令行规则给每个参数加引号，两个版本都得到 `["a b", "say \"hi\"", "", "C:\\dir with space\\", "x\\\"y"]`。JSON 这类复杂数据尽量通过 stdin 或临时文件传。
- **来源**
  - [about_Parsing，“Passing arguments that contain quote characters”和 `$PSNativeCommandArgumentPassing`](https://learn.microsoft.com/en-us/powershell/module/microsoft.powershell.core/about/about_parsing)
  - 参考：PowerShell/PowerShell [#1995](https://github.com/PowerShell/PowerShell/issues/1995)

#### L7. `Set-StrictMode -Version Latest` 的影响 ✅

- **本机实测**（两个版本一致）
  - `L09`：访问不存在的属性会抛错。
  - `L10`：使用未赋值的变量会抛错。
  - `L08`：对标量取 `.Count` 会抛错。单个 PSCustomObject 的 `.Count` 只在 5.1 下抛错，见 L2。
- **规则**：可选字段要先判断再访问，可以用 `Get-JsonField`，或者 `$o.PSObject.Properties['x']`。

#### L8. 集合和运算符的大小写规则 ✅

见 J9 的表格。

#### L9. `-split` / `-replace` 用的是正则表达式 ✅

- **本机实测**（两个版本一致）
  - `L18`：`'a.b.c' -split '.'` 得到 6 个空串。
  - `L19`：加 `SimpleMatch` 选项后得到 3 段。
  - `L20`：`-replace 'price','cost $5'` 碰巧还能输出 `cost $5`，因为 `$5` 不是一个已存在的分组。但 `$0`、`$1` 等会被当成分组引用替换掉。
- **✅ 正确写法**
  - 模式用 `[regex]::Escape($s)`（`L22`）。
  - 替换串里的 `$` 写成 `$$`（`L21`）。

#### L10. 模块里的 class 和动词规范 ✅

- **class 不会随模块导出**（`L50`）：`Import-Module` 之后，可以通过模块函数拿到类的实例，但 `[MyCls]::new()` 报找不到类型。两个版本一致。要用类型名，必须写 `using module <path>`。这一行要放在文件开头，而且路径是在 parse 时就确定的。
- **动词不规范会出警告**（`L51`、`E19`）：函数名用了未批准的动词（比如 `Foo-Bar`），Import 时会输出 warning。在嵌入宿主里，warning 进入 Warning 流，没人看见。所以只是噪音，不是错误。建议用 `Get-Verb` 里列出的动词。
- **来源**：[about_Using](https://learn.microsoft.com/en-us/powershell/module/microsoft.powershell.core/about/about_using?view=powershell-5.1)、[Approved Verbs](https://learn.microsoft.com/en-us/powershell/scripting/developer/cmdlet/approved-verbs-for-windows-powershell-commands)

#### L11. `$PSScriptRoot` 只在“文件”里有值 ✅

- **本机实测**
  - `L52`：在脚本文件里有值。
  - `E02`：嵌入宿主通过 `AddScript(". 'file'")` dot-source 一个文件，文件里的 `$PSScriptRoot` 正确。
  - `E03`：直接通过 `AddScript(代码文本)` 执行时，`$PSScriptRoot` 是**空字符串**。
- **规则**：要用 `$PSScriptRoot` 的代码必须放在文件里，通过 dot-source 或模块加载，并且在加载时把它存进 `$script:` 变量。

#### L12. .NET API 的相对路径按进程当前目录解析，不跟随 `$PWD` ✅

- **本机实测**（`H23`）：`Push-Location $tmp` 之后，`[Environment]::CurrentDirectory` 还是原来的目录，`[IO.File]::WriteAllText('.\rel.txt')` 把文件写到了**原目录**。两个版本一致。
- **✅ 正确写法**：先 `Resolve-FullPath $p`，再传给 .NET。

#### L13. `Remove-Item` 的两个坑 ✅

- `S37`：删除不存在的路径，加了 `-Force` 也会报错。两个版本一致。请先 `Test-Path`，或者加 `-ErrorAction SilentlyContinue`。
- `S38`：删除非空目录却没加 `-Recurse` 时，在无交互的宿主里会弹出“确认”提示，结果直接变成错误，目录也没删掉。删目录一定要写 `-Recurse -Force`。

---

### 2.7 嵌入式 runspace（RelayStudio.exe 的运行环境）

本机用 `04-embedded.ps1` 编译了一个最小宿主，做法和 `build-launcher.ps1` 中的 `HostRunspaceWorker` 一样：

- 用 `RunspaceFactory.CreateRunspace()` 创建 runspace，不提供自定义 PSHost；
- STA 线程，`UseCurrentThread`；
- 执行 `Set-ExecutionPolicy -Scope Process Bypass`；
- 通过 `AddScript` dot-source 脚本；
- 每次调用都新建一个 `PowerShell.Create()`。

下面的结论都来自这个宿主，`$Host.Name` 显示为 `Default Host`。

#### H1. 宿主里不能有任何交互操作 ✅

| 操作（用例） | 结果 |
|---|---|
| `Read-Host`（E04）、`pause`（E28） | `HostException`：提示用户的命令失败，因为宿主不支持用户交互 |
| `$Host.UI.PromptForChoice`（E09）、`Get-Credential`（E10） | 同上 |
| 删除非空目录且没加 `-Recurse`（S38）等需要确认的操作 | 同上 |
| `Clear-Host`（E06）、设置 `$Host.UI.RawUI.WindowTitle`（E08） | 报错 |
| `Write-Host`（E05） | 不报错，进入 Information 流；**RelayStudio 的 C# 不读这个流，输出等于丢了** |
| `Write-Progress`（E07） | 进入 Progress 流，被忽略 |

- **规则**
  - 不要交互。
  - 日志写文件，不要用 `Write-Host`。
  - 可能触发确认的 cmdlet 一律加 `-Confirm:$false -Force`。

#### H2. 宿主里的编码是 GBK / ASCII ✅

- **本机实测**（`E11`）：`Console.Out=gb2312`，`Console.In=gb2312`，`$OutputEncoding=us-ascii`，`Default=gb2312`。
- **规则**：在 `Initialize-RelayHostBridge` 里设置一次 `$global:OutputEncoding = New-Object Text.UTF8Encoding($false)`。调用外部程序用 `Invoke-NativeCommand`（见 E5、E6）。
- ⚠️ 在没有控制台的进程里给 `[Console]::OutputEncoding` 赋值，本机没测过是否生效，所以不推荐依赖。

#### H3. 宿主里外部程序的 stderr 一定会变成错误 ✅

见 L4：`E12`（`Continue` 下也会产生错误记录）、`E13`（`Stop` 下不写重定向也会抛错）、`E14`。

#### H4. 宿主代码里禁止 `exit` ✅

- **本机实测**（`E16`）：函数里执行 `exit 3` 后，这次调用**没有任何输出，没有错误，也没有异常**，后面的 `'after exit'` 也没执行。RPC 会收到 `"{}"`，前端只能干等到超时。
- **✅ 正确写法**：用 `throw`，或者返回一个错误响应。

#### H5. 全局状态会在多次 RPC 之间保留 ✅

- **本机实测**
  - `E20`、`E21`：上一次调用设置的 `$global:EmbCounter = 41`，下一次调用读出来是 42。
  - `E13b`：在一次调用里写 `$ErrorActionPreference='Stop'`，**会泄漏到下一次调用**（读到 `EAP now=Stop`）。原因是 `AddScript` 默认在全局作用域执行。
- **规则**：RPC 处理函数只能修改函数内部的局部状态，偏好变量只在函数内设置。缓存要显式放进 `$script:`，并说明它的生命周期。

#### H6. 非终止错误 C# 看不见；C# 只取最后一个输出 ✅

- **本机实测**
  - `E17`：`Write-Error` 之后脚本继续执行，`Invoke()` 不抛异常，只是 `HadErrors=True`。
  - `E18`：`throw` 才会让 `Invoke()` 抛出 `RuntimeException`。
- 🔍 **源码核实**：`build-launcher.ps1:731-735` 只取 `results[results.Count-1]`，不检查 `Streams.Error`；没有输出时返回 `"{}"`（第 748 行）。
- **规则**
  - RPC 入口必须 `try { ... } catch { 返回 {ok:false, error, id} }`，内部用 `-ErrorAction Stop` 把错误变成可以捕获的异常。
  - 函数的**最后一个输出必须是响应 JSON 字符串**。中间的多余输出（比如 `$list.Add()` 的返回值）要用 `[void]` 或 `$null =` 吞掉。

#### H7. 所有 RPC 共用一个 worker 线程 ✅

- 🔍 **源码核实**：`build-launcher.ps1:585-700` 用一个 STA 线程加一个 `BlockingCollection` 串行处理所有 RPC，外加每 10 秒一次的 guardian tick。
- **本机实测**（`E23`）：`Start-Sleep` 会实实在在地占住线程。
- **规则**
  - 单个 RPC 的处理时间要远小于前端超时（25 秒）。
  - 网络探测、等待外部进程这类操作要有明确的超时（`Invoke-NativeCommand -TimeoutMs`）。
  - 更长的任务交给后台进程或独立的 runspace。

#### H8. 执行策略 ✅ / 📄

- ✅ **本机实测**（`E25`）：`Set-ExecutionPolicy -Scope Process Bypass` 在宿主里生效，结果是 `Process=Bypass`。
- 📄 如果组策略强制了执行策略（MachinePolicy / UserPolicy），这个 cmdlet 会报错，而组策略的设置依然优先。本机没有组策略环境，没能验证。建议：用 try/catch 包住这次调用；或者改用 `InitialSessionState.CreateDefault()` 并设置 `ExecutionPolicy = Bypass`，再创建 runspace。
- ✅ **模块自动加载可用**（`E24`）：`ConvertTo-Json` 等命令能自动加载所在模块。
- **来源**：[about_Execution_Policies (5.1)](https://learn.microsoft.com/en-us/powershell/module/microsoft.powershell.core/about/about_execution_policies?view=powershell-5.1)、[InitialSessionState.ExecutionPolicy](https://learn.microsoft.com/en-us/dotnet/api/system.management.automation.runspaces.initialsessionstate.executionpolicy)

---

### 2.8 测试规则（强制）

- **T1. 每次修改 PS 代码，都要在 `powershell.exe -NoProfile` 和 `pwsh -NoProfile` 下各跑一遍全部测试。** 只过了 7 的测试不算通过。本文实测到的引擎差异有：J2、J5、L2、L4、L6、E1–E7、S1–S4、D1–D2。
- **T2. 跨进程 / 跨语言的边界，必须用真实的线上报文做契约测试。**
  - 把前端 TypeScript 实际发出的 JSON 原样抄成字符串字面量，包括重复的大小写键和所有字段，喂给 `Invoke-RelayHostRpc -RequestJson '<原文>'`。
  - 不能只用 `@{...} | ConvertTo-Json` 构造请求，因为 hashtable 不可能有重复键。
- **T3. CI 用 5.1 的解析器 parse 所有 `.ps1/.psm1`，并检查 BOM**（见 S5、E1）。
- **T4. 至少有一条冒烟测试跑在嵌入宿主里。** 可以直接复用 `04-embedded.ps1` 的宿主，或者用真实的 RelayStudio.exe，覆盖 H1–H6 这类只在宿主里出现的行为。

---

## 3. 可以直接复用的兼容函数

下面的代码整体是 ASCII 字符，所以存成什么编码都能被两个版本正确读取。

- 本机在 5.1.26100 和 7.6.10 下各跑了 `02-helpers.ps1` 的 27 个用例（H01–H42），**全部通过、结果一致**。
- 唯一的差别是数字类型：5.1 是 Int32 / Decimal，7 是 Int64 / Double（`H08`）。比较时用 `-eq` 就没有影响。

建议放到仓库的 `RelayCompat.ps1`（存成 UTF-8 BOM），由 HostBridge 和模块 dot-source。

```powershell
# RelayCompat.ps1 -- PowerShell 5.1 / 7 dual-engine compat helpers (ASCII only on purpose).

function ConvertTo-OrdinalTree {
    # Recursively normalise parser output into: OrderedDictionary (case-SENSITIVE, ordinal) / object[] / scalar
    param([AllowNull()]$Node)
    if ($null -eq $Node) { return $null }
    if ($Node -is [System.Collections.IDictionary]) {
        $d = New-Object System.Collections.Specialized.OrderedDictionary ([StringComparer]::Ordinal)
        foreach ($k in @($Node.Keys)) { $d[[string]$k] = ConvertTo-OrdinalTree $Node[$k] }
        return , $d
    }
    if ($Node -is [System.Collections.IList] -and $Node -isnot [string]) {
        $list = New-Object 'System.Collections.Generic.List[object]'
        foreach ($i in $Node) { $list.Add((ConvertTo-OrdinalTree $i)) }
        return , $list.ToArray()
    }
    return $Node
}

function ConvertFrom-JsonSafe {
    <#
      Tolerant JSON parse that behaves the same in Windows PowerShell 5.1 and PowerShell 7:
      - keys differing only by case (profileId / ProfileId) are both kept (no exception)
      - no 2 MB / depth-2 style limits (MaxJsonLength = Int32.MaxValue)
      - top-level arrays stay arrays ('[]' -> empty object[], never $null)
      - ISO date strings stay strings where the engine allows it (5.1 always; 7.5+ via -DateKind String)
      Result: OrderedDictionary(ordinal) / object[] / scalar.  Read fields with Get-JsonField.
    #>
    [CmdletBinding()]
    param([Parameter(Mandatory = $true)][AllowEmptyString()][AllowNull()][string]$Json)
    if ([string]::IsNullOrWhiteSpace($Json)) { return $null }
    if ($PSVersionTable.PSVersion.Major -le 5) {
        Add-Type -AssemblyName System.Web.Extensions
        $js = New-Object System.Web.Script.Serialization.JavaScriptSerializer
        $js.MaxJsonLength = [int]::MaxValue
        $js.RecursionLimit = 256
        $raw = $js.DeserializeObject($Json)
    }
    else {
        $p = @{ AsHashtable = $true; NoEnumerate = $true; Depth = 256 }
        if ((Get-Command ConvertFrom-Json).Parameters.ContainsKey('DateKind')) { $p['DateKind'] = 'String' }
        $raw = ConvertFrom-Json -InputObject $Json @p
    }
    return , (ConvertTo-OrdinalTree $raw)
}

function Get-JsonField {
    # Exact-case match first, then a case-insensitive fallback. Works on dictionaries and PSCustomObject.
    param(
        [Parameter(Mandatory = $true)][AllowNull()]$Object,
        [Parameter(Mandatory = $true)][string]$Name,
        [AllowNull()]$Default = $null
    )
    if ($null -eq $Object) { return $Default }
    if ($Object -is [System.Collections.IDictionary]) {
        foreach ($k in @($Object.Keys)) { if ([string]::Equals([string]$k, $Name, [StringComparison]::Ordinal)) { return , $Object[$k] } }
        foreach ($k in @($Object.Keys)) { if ([string]::Equals([string]$k, $Name, [StringComparison]::OrdinalIgnoreCase)) { return , $Object[$k] } }
        return $Default
    }
    $prop = $Object.PSObject.Properties[$Name]
    if ($null -ne $prop) { return , $prop.Value }
    return $Default
}

function ConvertTo-JsonSafe {
    # Always pass -InputObject (no pipeline unwrapping), always an explicit -Depth, always -Compress.
    param([AllowNull()]$InputObject, [int]$Depth = 32)
    if ($null -eq $InputObject) { return 'null' }
    return (ConvertTo-Json -InputObject $InputObject -Depth $Depth -Compress)
}

function Resolve-FullPath {
    # .NET APIs resolve relative paths against [Environment]::CurrentDirectory, NOT PowerShell's $PWD.
    param([Parameter(Mandatory = $true)][string]$Path)
    return $ExecutionContext.SessionState.Path.GetUnresolvedProviderPathFromPSPath($Path)
}

function Read-Utf8File {
    # BOM is detected and stripped if present; BOM-less files are read as UTF-8 (never the ANSI code page).
    param([Parameter(Mandatory = $true)][string]$Path)
    return [IO.File]::ReadAllText((Resolve-FullPath $Path), (New-Object System.Text.UTF8Encoding($false)))
}

function Write-Utf8File {
    # Default: UTF-8 WITHOUT BOM (JSON, data, .md). Use -Bom for .ps1/.psm1/.psd1 containing non-ASCII.
    param([Parameter(Mandatory = $true)][string]$Path, [AllowEmptyString()][string]$Text, [switch]$Bom)
    $enc = New-Object System.Text.UTF8Encoding($Bom.IsPresent)
    [IO.File]::WriteAllText((Resolve-FullPath $Path), $Text, $enc)
}

function ConvertTo-NativeArgument {
    # Quote one argument per the MSVC / CommandLineToArgvW rules (net4x has no ProcessStartInfo.ArgumentList).
    param([AllowEmptyString()][string]$Arg)
    if ($Arg.Length -gt 0 -and $Arg -notmatch '[\s"]') { return $Arg }
    $sb = New-Object System.Text.StringBuilder
    [void]$sb.Append('"')
    $bs = 0
    foreach ($c in $Arg.ToCharArray()) {
        if ($c -eq [char]'\') { $bs++; continue }
        if ($c -eq [char]'"') { [void]$sb.Append([char]'\', (2 * $bs + 1)); [void]$sb.Append([char]'"'); $bs = 0; continue }
        if ($bs -gt 0) { [void]$sb.Append([char]'\', $bs); $bs = 0 }
        [void]$sb.Append($c)
    }
    if ($bs -gt 0) { [void]$sb.Append([char]'\', (2 * $bs)) }
    [void]$sb.Append('"')
    return $sb.ToString()
}

function Invoke-NativeCommand {
    <#
      Run an exe, capture stdout / stderr / exit code separately, never throw because of stderr text,
      independent of $ErrorActionPreference, console code page and PS 7.3 argument-passing changes.
    #>
    param(
        [Parameter(Mandatory = $true)][string]$FilePath,
        [string[]]$ArgumentList = @(),
        [string]$InputText = $null,
        [System.Text.Encoding]$Encoding = (New-Object System.Text.UTF8Encoding($false)),
        [int]$TimeoutMs = 60000,
        [string]$WorkingDirectory = $null
    )
    $psi = New-Object System.Diagnostics.ProcessStartInfo
    $psi.FileName = $FilePath
    $psi.Arguments = (@($ArgumentList | ForEach-Object { ConvertTo-NativeArgument ([string]$_) }) -join ' ')
    $psi.UseShellExecute = $false
    $psi.CreateNoWindow = $true
    $psi.RedirectStandardOutput = $true
    $psi.RedirectStandardError = $true
    $psi.RedirectStandardInput = $true
    $psi.StandardOutputEncoding = $Encoding
    $psi.StandardErrorEncoding = $Encoding
    if ($WorkingDirectory) { $psi.WorkingDirectory = (Resolve-FullPath $WorkingDirectory) } else { $psi.WorkingDirectory = (Get-Location -PSProvider FileSystem).ProviderPath }
    $p = New-Object System.Diagnostics.Process
    $p.StartInfo = $psi
    [void]$p.Start()
    $outTask = $p.StandardOutput.ReadToEndAsync()
    $errTask = $p.StandardError.ReadToEndAsync()
    if ($InputText) {
        # net4x has no StandardInputEncoding: write raw bytes so the encoding is explicit
        $bytes = $Encoding.GetBytes($InputText)
        $p.StandardInput.BaseStream.Write($bytes, 0, $bytes.Length)
        $p.StandardInput.BaseStream.Flush()
    }
    $p.StandardInput.Close()
    $timedOut = -not $p.WaitForExit($TimeoutMs)
    if ($timedOut) { try { $p.Kill() } catch { } ; $p.WaitForExit() }
    $result = [pscustomobject]@{
        ExitCode = $(if ($timedOut) { -1 } else { $p.ExitCode })
        StdOut   = $outTask.Result
        StdErr   = $errTask.Result
        TimedOut = $timedOut
    }
    $p.Dispose()
    return $result
}

function Enable-Tls12 {
    # Only affects .NET Framework WebRequest stack (Invoke-WebRequest/RestMethod in 5.1, WebClient, HttpWebRequest).
    # SystemDefault (0) means "let the OS decide" (TLS 1.2/1.3 on Win10+) -> keep it; otherwise OR-in Tls12.
    $cur = [Net.ServicePointManager]::SecurityProtocol
    if ([int]$cur -ne 0) {
        [Net.ServicePointManager]::SecurityProtocol = $cur -bor [Net.SecurityProtocolType]::Tls12
    }
    return [Net.ServicePointManager]::SecurityProtocol
}

function ConvertTo-Array {
    # $null -> empty array; scalar -> 1-element array; array/list -> object[]. Call as: $a = ConvertTo-Array $x
    param([AllowNull()]$InputObject)
    # (note: @($null) would be a 1-element array holding $null, hence the explicit check)
    if ($null -eq $InputObject) { return , @() }
    return , @($InputObject)
}
```

本仓库的实现见 [RelayCompat.ps1](../RelayCompat.ps1)。

**两套引擎的实测结果**（`results\02-helpers.*.txt`，两边输出逐条相同）

| 用例 | 内容 | 结果 |
|---|---|---|
| H01–H02 | 大小写重复键 | 两个键都保留；精确匹配优先，找不到再忽略大小写 |
| H03–H04 | `'[1]'`、`'[]'` | 都得到 `Object[]`，count 分别是 1 和 0，不会变成 `$null` |
| H05 | 嵌套结构 + 中文 | 正确 |
| H06 | 3 MB 报文 | 正确 |
| H07 | ISO 日期字符串 | 保持 String |
| H10、H11 | `ConvertTo-JsonSafe` 往返 | `{"a":[1],"b":[],"c":{"d":{"e":{"f":1}}}}`、`[1] [] null` |
| H20–H22 | 无 BOM 写入 / 带 BOM 写入 / 读取时去掉 BOM | 字节分别是 `E5 B8 83`、`EF BB BF ...`，读回正确 |
| H30 | 参数加引号 | 5 种难搞的参数全部原样到达 |
| H31 | `Stop` 下 stderr + 退出码 3 | 不抛错，拿到 `exit=3 err=boom` |
| H32 | stdin / stdout 传 UTF-8 中文 | 往返正确 |
| H33 | 超时 | 500 ms 后结束进程，`TimedOut=True` |
| H40–H41 | TLS | 见 N1 |
| H42 | `ConvertTo-Array` | 对 `$null`、`5`、`@(1,2)`、hashtable 分别得到 0、1、2、1 个元素 |

---

## 附录 A：RelayStudio 仓库现有的风险点（只读扫描，未修改）

扫描范围：`HostBridge.ps1`、`ConnectionManager.psm1`、`Launch-ConnectionManager.ps1`、`连接管理.ps1`、`scripts\*.ps1`、`tests\*.ps1`、`scripts\build-launcher.ps1` 里内嵌的 C#，以及前端 `ui-src`。行号截至 2026-11-12。标了 🔍 的条目已逐行打开核对。

**已经做对的地方**

- 11 个 PS 文件全部是 UTF-8 BOM，源文件不会再出乱码；测试里也已经在检查 BOM。
- 没有用到只有 PS 7 才有的语法或参数，也没有用到只有 .NET Core 才有的 API。
- 没有 `Read-Host`、`Write-Host`、`Clear-Host`、`exit`。
- 没有把 `$null` 写在比较右边。
- `Invoke-WebRequest` 都加了 `-UseBasicParsing`。

### 高风险

| # | 位置 | 风险 | 建议 |
|---|---|---|---|
| A1 🔍 | `HostBridge.ps1:1496` `$reqObj = $RequestJson \| ConvertFrom-Json`；前端 `ui-src\src\components\TunnelHubPopover.tsx:361,398,465,474,530,547,772`、`GlobalSettingsPopover.tsx:347,858,932,1004,1041,1112` 同时发 camelCase 和 PascalCase 两份键 | 这就是本次事故：大小写重复键在 5.1 和 7 下都会抛错。C# 侧（`build-launcher.ps1:1307`）用的 JavaScriptSerializer 区分大小写，所以重复键能活下来；随后第 1567 行把**原始字符串**原样转给 PowerShell | ① 前端删掉 PascalCase 那一份（`Get-RpcParam` 本来就不区分大小写）；② `HostBridge.ps1:1496` 改用 `ConvertFrom-JsonSafe`；③ 可选：C# 侧合并大小写重复键后重新序列化 |
| A2 🔍 | `tests\Test-HostBridge.ps1:38-50` 的 `Invoke-TestRpc` 用 `[ordered]@{...} \| ConvertTo-Json` 构造请求（调用了 58 次） | 永远构造不出前端那种报文，所以测不出 A1；整套测试也只在 pwsh 7 下跑 | 按 T2 增加契约测试，用前端原文作为字符串字面量；按 T1 改成两个引擎都跑 |
| A3 🔍 | `ConnectionManager.psm1:2` 在模块顶部设了 `$ErrorActionPreference='Stop'`；`:6942` `& $tsExe status --json 2>$null`；`:7495`（以及 7600、7745）`& $tsExe funnel ... 2>&1 \| Out-Null` | 在 5.1 和嵌入宿主里，tailscale 只要往 stderr 写一行（比如一条警告），就会抛终止错误（L32、E13 已实测），被外层 catch 吞掉后表现为“状态为空 / funnel 失败”。7 下不会出现 | 改用 `Invoke-NativeCommand`，或者在这几处局部写 `$ErrorActionPreference='Continue'`，再判断 `$LASTEXITCODE` |
| A4 🔍 | `HostBridge.ps1:658` `[string]$pubRaw.LastCheckedUtc`，然后交给 `DateTimeOffset.TryParse`；同类写法还在 `ConnectionManager.psm1:7241,7266,7454,8498,9396` | 7 会把 ISO 字符串自动转成 DateTime，再 `[string]` 时丢掉 `Z`，在 UTC+8 下时间偏差 8 小时，于是“新鲜度”判断走了另一个分支。也就是说，测试（7）和生产（5.1）执行的是不同的逻辑 | 按 J2 的写法处理日期；或者统一改用 `ConvertFrom-JsonSafe` |

### 中风险

| # | 位置 | 风险 | 建议 |
|---|---|---|---|
| A5 🔍 | `ConnectionManager.psm1:938,1023` `Get-Content` 没写 `-Encoding`。第 1023 行还会把读到的内容**按 UTF-8 写回** `tunnel.out.log` | 5.1 按 GBK 读、再按 UTF-8 写，中文被**永久损坏** | 加上 `-Encoding UTF8`，或者用 `Read-Utf8File` |
| A6 🔍 | `ConnectionManager.psm1:8596-8607` 的 `ProcessStartInfo` 重定向了输出，却没设置 `StandardOutputEncoding`；输出随后在 8708、9170 行当 JSON 解析 | .NET Framework 会用控制台 / ANSI 代码页解码，中文变成乱码，JSON 可能无法解析 | 设置 `StandardOutputEncoding` / `StandardErrorEncoding` 为 UTF-8，或者直接改用 `Invoke-NativeCommand` |
| A7 | `ConnectionManager.psm1:6942` 的 `& $tsExe` 输出按 `[Console]::OutputEncoding` 解码；宿主里这个值是 gb2312（E11、E15 已实测） | 设备名等非 ASCII 字段会乱码 | 同 A3、A6 |
| A8 🔍 | `ConnectionManager.psm1:734` 的 `Get-ConnectionSignature` 对 `$Settings \| ConvertTo-Json -Compress` 算哈希：默认深度 2，而且转义规则因引擎而异 | 同一份设置在 5.1 和 7 下算出不同的签名，可能导致不必要的重启 | 自己拼一个稳定的字符串再哈希，至少要加 `-Depth` |
| A9 🔍 | `build-launcher.ps1:585-700`：一个 worker 线程处理所有 RPC 和 guardian tick；`ConnectionManager.psm1:925-933`（5 秒探测循环）、`1815`（4.5 秒 HTTPS 请求）、`7499`（3.5 秒 WaitForExit） | 慢调用会把所有 UI 操作排在后面，前端 25 秒就超时 | 慢操作挪到后台；guardian 在队列非空时跳过本轮 |
| A10 🔍 | `build-launcher.ps1:617-621`（以及 560-563）用 `Set-ExecutionPolicy -Scope Process Bypass` | 组策略强制执行策略时这一步会抛错，`_initError` 被置位，**整个 bridge 起不来**（📄 未实测） | 用 try/catch 包住，或者改用 `InitialSessionState` 设置执行策略 |
| A11 🔍 | `build-launcher.ps1:54` `$smaAssembly = [System.Management.Automation.PowerShell].Assembly.Location` | 在 pwsh 7 下运行构建脚本时，会引用 PS 7 的 SMA.dll，csc v4 编译失败，或者产物不可用 | 加上 `#Requires -PSEdition Desktop`，或者把 5.1 SMA 的 GAC 路径写死 |
| A12 🔍 | `ConnectionManager.psm1:1813` 用 `HttpWebRequest` 访问外部 HTTPS，但前面没有设置 TLS 1.2（7009、7123 两处有设置） | 宿主的默认 TLS 设置因机器而异（N1）；旧系统上可能失败 | 在 `Initialize-RelayHostBridge` 里调用一次 `Enable-Tls12` |
| A13 🔍 | `build-launcher.ps1:719-748` `InvokePsStringCommand` 不检查 `Streams.Error`；没有输出时返回不带 id 的 `"{}"` | 非终止错误和 `exit`（E16、E17）都会变成静默超时 | 无输出或 `HadErrors` 时，返回一个带请求 id 的错误响应 |

### 低风险

| # | 位置 | 风险 / 建议 |
|---|---|---|
| A14 | `HostBridge.ps1:175` `Get-RpcParam` 返回 `$prop.Value` | 单元素数组会被展开（L1）；以后如果有数组参数，调用方要写 `@()`，或者改成 `return ,$prop.Value` |
| A15 | `HostBridge.ps1:1`、`ConnectionManager.psm1:1` 开了 `Set-StrictMode -Version Latest` | 单个对象取 `.Count` 只在 5.1 下抛错（L2）；扫描没有发现明确的生产命中，但只有在 5.1 下跑测试才能兜住 |
| A16 🔍 | `ConnectionManager.psm1:6272` `Start-Process -ArgumentList @($tmpPy)` | 路径里有空格时两个版本都会坏（L6）；给路径加引号 |
| A17 🔍 | `ConnectionManager.psm1:1030` 给自动变量 `$args` 赋值 | 改个变量名 |
| A18 | `ConnectionManager.psm1:2630` `Add-Type ... -ErrorAction SilentlyContinue` | 会把 C# 编译失败也藏起来（D3：5.1 只支持 C# 5）；建议去掉 SilentlyContinue，或者把错误记到日志 |
| A19 | `ConnectionManager.psm1:1042,7545,7586,7641,7692,7717`：`ConvertTo-Json` 没写 `-Depth`（目前的对象都是扁平的）；`6162` 用 `-Depth 5`，而同类写入 `6436`、`6518` 用 6 | 统一显式写 `-Depth 32` |
| A20 | `ConnectionManager.psm1:1910,1929,1945`：`Invoke-RestMethod` 依赖服务端返回 `charset=utf-8`（`McpReadOnlyShield.py` 目前会返回） | 如果服务端去掉 charset，5.1 就会乱码（E7）；保持服务端带 charset |
| A21 | `build-launcher.ps1:430,489`：`new JavaScriptSerializer()` 没设置 `MaxJsonLength`（第 800 行的 `_json` 设置了） | 处理超过 2 MB 的报文会失败（J8）；待确认这两处的数据规模 |

**Top 5**：A1（重复键）、A2（测试没走真实报文）、A3（stderr 在 Stop 下抛错）、A5 + A6（运行时数据编码）、A4（日期在两个引擎下表现不同）。

---

## 附录 B：验证方法

### B.1 运行复现脚本

```powershell
# 以下命令是对原实验的说明，需在包含这些复现脚本的目录中执行。
pwsh -NoProfile -File run.ps1 01-json.ps1      # 一次跑一个文件；-Filter 不支持 [0-9] 这种范围
# 结果在 results\<脚本名>.ps51.txt 和 results\<脚本名>.pwsh7.txt
```

| 文件 | 内容 |
|---|---|
| `_t.ps1` | 测试小工具：`T` 会捕获错误流，`T2` 不重定向（用来测外部程序的 stderr） |
| `run.ps1` | 先把所有 `.ps1` 重新存成 UTF-8 BOM，再用 `powershell.exe` 和 `pwsh.exe` 分别以 `-File` 运行（避免 `-Command` 的引号被破坏） |
| `01-json.ps1` | J01–J42 |
| `02-helpers.ps1` + `RelayCompat.ps1` | 第 3 章函数的验证 |
| `03-encoding.ps1` | C00–C44 |
| `04-embedded.ps1` | 编译并运行仿 RelayStudio 的嵌入宿主（`embedded\EmbHost.exe`，只能在 5.1 下构建），探针定义在 `embedded\probe.probes.txt`，每行一个 |
| `05-syntax.ps1` | S01–S38 |
| `06-dotnet.ps1` | N01–N42 |
| `07-language.ps1` | L01–L64 |
| `08-net.ps1` | W01–W17，起一个本地 TcpListener 做 HTTP 服务端，不需要外网 |

### B.2 两个引擎都跑（规则 T1）

```powershell
powershell.exe -NoProfile -ExecutionPolicy Bypass -File .\tests\Test-HostBridge.ps1
pwsh          -NoProfile -ExecutionPolicy Bypass -File .\tests\Test-HostBridge.ps1
```

两个都通过才算通过。CI 里的做法：做成 matrix，或者两个 step 串起来跑。

### B.3 用真实报文测 RPC（规则 T2）

```powershell
# 1. 把前端实际发送的 JSON 原样抄过来（来源：TunnelHubPopover.tsx 里 profile_select 的那次调用）。不要用 hashtable 重新构造。
$wire = '{"type":"rpc_request","id":"t1","method":"profile_select","params":{"profileId":"p1","ProfileId":"p1","platform":"x","Platform":"x"}}'
# 2. 走和 C# 宿主完全一样的入口
$respJson = Invoke-RelayHostRpc -RequestJson $wire
# 3. 用同样容忍重复键的解析器断言响应
$resp = ConvertFrom-JsonSafe $respJson
if (-not (Get-JsonField $resp 'ok')) { throw "wire-level RPC failed: $respJson" }
```

> 字段名以前端实际代码为准，上面只是格式示例。更理想的做法是在前端加一个开关，把真实请求导出成 fixture 文件，由 PS 测试逐个回放。也可以直接通过 RelayStudio.exe 里的 WebView 发消息做端到端测试。

### B.4 本次结论统计

- 规则共 52 条：J1–J9、E1–E8、S1–S5、N1–N5、D1–D4、L1–L13、H1–H8。T1–T4 是流程规则，不计入。
- **本机实测完整验证：48 条。** 其中 H6、H7 另有源码核实 🔍。
- **只验证了一部分：3 条。** N2（`-UseBasicParsing` 是否必需，现象不稳定）、N5（代理只看了对象类型）、H8（组策略强制执行策略的情况没有环境验证）。
- **没有本机验证、只能引用文档：1 条。** N1 里“7 的 Web cmdlet 不受 `ServicePointManager` 影响”和“旧系统默认是 Ssl3|Tls”。规则本身已实测，这两句是补充说明。
- **一手来源的局限**：L2（5.1 下单个 PSCustomObject 的 `.Count` 为 `$null`、开 StrictMode 时抛错）、E5 里“子作用域给 `$OutputEncoding` 赋值不生效”、H1–H5 嵌入宿主的各项行为，Microsoft Learn 上都没有逐条说明。本文以本机实测为准。
