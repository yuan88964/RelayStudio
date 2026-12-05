# Windows 独立安装版

1.5.0 的 Windows x64 MSI 作为[预发布版 v1.5.0-rc.1](https://github.com/yuan88964/RelayStudio/releases/tag/v1.5.0-rc.1) 提供下载。已完成离线包检查；尚未在干净 Windows 桌面实测安装、升级、卸载，以及三个平台各自保存配置后重开的结果。仓库首页中旧的 v1.4.0 便携版不是这份 MSI。

## 安装与首次设置

1. 从[本版 GitHub Release](https://github.com/yuan88964/RelayStudio/releases/tag/v1.5.0-rc.1) 下载文件名以 `windows-x64.msi` 结尾的安装包，而不是 GitHub 提供的源代码 ZIP。安装自带核心程序、Python 和浏览器扩展，不需要开发工具。如果提示缺少 Microsoft Edge WebView2 Runtime，请按提示安装微软运行时，再重新打开安装包。
2. 按当前 Windows 用户安装。从开始菜单打开 RelayStudio；也可以在安装向导中选择桌面快捷方式。程序默认位于 `%LOCALAPPDATA%\Programs\RelayStudio`，个人设置位于 `%LOCALAPPDATA%\RelayStudio`。程序不会导入旧电脑的账号、密钥、任务和项目。
3. 在设置里选择自己的项目目录。浏览器扩展需要开发者模式：从 RelayStudio 打开扩展所在目录，在 Chrome 或 Edge 的扩展管理页启用开发者模式，选择“加载已解压的扩展程序”，并选择刚打开的 `browser-bridge` 目录。
4. 只配置你要用的平台。ChatGPT 保留专用隧道编号和 API Key；使用 Gemini 或 Claude 不需要先填写 ChatGPT 的凭据。界面显示“已保存”只代表设置写入本机，不代表平台连接已验证。平台按工具实际能力处理确认，RelayStudio 不额外增加逐次操作弹窗，既有连接授权仍然有效。
5. 安装版之间升级时，使用同一个 Windows 用户运行新版安装程序。不要把程序目录当作工作区。本方案不自动迁移旧便携版的数据。

## 测试与发布

准备干净 Windows 10 或 11 x64 桌面虚拟机，在没有开发环境的标准账户内，从快照分别测试全新安装和覆盖升级。使用带中文和空格的实际用户配置文件目录及项目目录。验收使用假配置，不使用真实平台账户。只为实际验收过的系统版本作发布说明。

分发包构建先准备锁定的运行时、官方客户端、启动器和固定源码编译的核心，构建前端后提交对应静态资源；使用 `scripts/stage-windows-payload.py --help` 查看构建素材入口。使用 `scripts/build-windows-installer.py --help` 查看 WiX 原包及素材收据要求。包内文件、依赖和 MSI 数据表可以离线检查，但这些检查不能替代真实安装及配置验收。本次预发布提供已经离线核对的 MSI。后续实机验收以发行页公布的 SHA-256 锁定同一份文件，不用重新构建的文件代替。
