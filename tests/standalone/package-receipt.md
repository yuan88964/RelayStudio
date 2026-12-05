# 离线素材预检与构建收据

`Package` 是 `offline-preflight` 阶段，不是 Windows 安装验收。它不构建、解压到磁盘、导入候选代码、运行候选程序，也不联网。`Installed` 才负责一次性 Windows 环境中的安装、正式界面启动、配置恢复、升级和卸载；这些项目不作为本预检的固定失败条件。

## 输入与结果

```powershell
powershell -NoProfile -File .\tests\Test-StandaloneInstall.ps1 -Suite Package -Installer C:\audit\payload.zip
python -I -X utf8 -B tests/standalone/package_preflight.py --repo-root C:\checkout --installer C:\audit\payload.zip
```

候选路径必须是绝对路径。文件类型由内容识别，不凭扩展名判断。可可靠读取的 ZIP 作为 `zip-payload` 逐文件检查；即使预检成功，它也只是素材归档，不能被称为符合规格的 Windows 安装程序。可辨认 PE 头但不能可靠检查其内部安装内容时，返回 `pe-installer-unclassified` 和 `inspection-not-supported`，退出码为 1。空文件、未知类型、缺失候选和无法读取的收据同样不能通过。

JSON 报告的 `schema` 为 2，包含 `stage`、`artifact_type`、`status`、`checks_run`、逐层 `layers` 和汇总 `blockers`。各层分别核对候选字节与清单、组件来源、静态引用、当前工作树必需输入和真实 `tools/list` 改写结果。所有实际执行的层都通过才返回 `status=passed` 和退出码 0。不存在固定失败的占位检查，也不存在跳过实际源码标注检查的参数。

## 收据契约

对 `payload.zip`，收据固定放在相邻的 `payload.zip.receipt.json`。所有 ZIP 文件路径均相对归档根目录，使用 `/`，不允许绝对路径、上级目录、Windows 保留名、符号链接或大小写冲突。清单必须恰好覆盖全部普通文件，不允许未登记、缺失、空文件、重复登记或摘要不符。

以下为结构示意，省略号不能出现在实际收据中：

```json
{
  "schema": 1,
  "type": "zip-payload",
  "artifact": {"sha256": "候选 ZIP 实际字节的 64 位小写十六进制摘要"},
  "files": [
    {"path": "bin/python/python.exe", "size": 123456, "sha256": "该文件的实际摘要"}
  ],
  "components": [
    {
      "id": "python",
      "version": "3.13.5",
      "source": {
        "url": "https://www.python.org/ftp/python/3.13.5/python-3.13.5-embed-amd64.zip",
        "revision": "3.13.5",
        "archive": "originals/python-3.13.5-embed-amd64.zip",
        "sha256": "本地留存原始归档实际字节的摘要"
      },
      "license": {"spdx": "Python-2.0", "path": "licenses/python.txt"},
      "files": ["bin/python/python.exe", "licenses/python.txt"]
    }
  ]
}
```

组件必须包括 `application`、`python`、`native-core`、`tunnel-client`、`cloudflared` 和 `webview2`。每个归档文件必须恰好归属一个组件。已知组件的关键入口必须归属正确组件；其余运行时文件、UI、扩展资源和许可文件也必须完整登记。

`version` 必须是精确数字版本，可带确定的预发行或构建后缀，不接受范围、`latest` 或空值。`source.revision` 必须等于该版本或为完整 40 位小写 Git 提交号。原始来源必须是包含该固定版本或提交号的 HTTPS URL，不能带账户、查询参数或片段。

`source.archive` 是相对收据所在目录的本地原始下载物或源码归档，不能通过路径或目录链接逃出该目录。检查程序会读取其实际字节，确认非空且 SHA-256 与收据一致，但不会解包或执行。这样既能核对来源记录与留存材料，也不需要网络。离线核验不能证明这些字节确实来自声明的网站，也不能代替供应商签名或独立可信来源核验。SPDX 字段和随包许可文本均为必需，但本检查不裁定许可文本的法律效力。

## 静态检查的范围

必需输入包括新布局中的 `RelayPaths.ps1`、`bin/python/python.exe`、启动器、核心组件、WebView2、UI 入口和扩展资源。Python 组件版本还决定必需的 `python<主版本><次版本>.dll`、标准库 ZIP 和 `._pth` 文件；检查 ZIP 中的编码模块以及路径文件列出的本地文件。

逐文件摘要清单覆盖全部普通文件。另行检查 UI 的 HTML 资源、JavaScript 字面量导入和 `new URL(..., import.meta.url)`、CSS `url(...)`，以及扩展清单中的服务工作线程、图标和内容脚本引用。引用必须在归档中存在且非空；远程资源、绝对路径和越界引用不会被当作离线可用文件。动态计算出来的资源路径与运行时行为不能靠这些静态检查证明，需在后续运行验收中核实。

所有 `.exe` 和 `.dll` 还需具备可辨认的 PE 头；这只是文件类型检查，不证明二进制有效或可运行。归档最多 20,000 项，单文件最多 96 MiB（涵盖已固定版本的 cloudflared 程序），解压后的文件合计最多 256 MiB；超出时明确拒绝，而不是不完整扫描后放行。

## 检查程序自身的验证

```powershell
python -X utf8 -B -m unittest discover -s tests/standalone -p test_package_preflight.py
```

正反例只在一次性临时目录中制造惰性测试字节、虚构收据和不产生副作用的替身函数；不把现有网关制作成发行包，不要求仓库根目录已有构建产物。实际工作树的工具标注检查单独执行，只变换虚构 `tools/list` JSON，不产生任何 `tools/call`。单测通过证明检查程序能正确接受和拒绝这些样例，不代表现有候选包已通过。
