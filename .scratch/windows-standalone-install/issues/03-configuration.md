# 三个平台的配置及扩展引导
Parent: ../spec.md
Shared-Foundation: false
Blocked by: 01、02
Write-Scope: 配置与界面、tests/standalone/Configuration.ps1
Status: implemented (offline verified; guest acceptance pending)

继承 spec.md 的必读清单与隔离条件。验收：tests/Test-StandaloneInstall.ps1 -Suite Configuration；客体验收只在一次性 Windows 内运行。


## 实施结果

- 工作区使用独立的 `settings.workspace_directory`，未设置时为空。保存时保留 `workspace_roots` 额外目录列表及其他设置；失效目录可在设置中改正，不自动移动项目或扩大权限。
- 增加不进行运行探测的本地配置读写接口、原生选目录桥和设置界面。三个平台分别保存；ChatGPT 拒绝公网隧道类型，假凭据保存明确不代表连接已经验证。
- 扩展目录从实际安装根下的 `browser-bridge` 取得。界面提供打开目录按钮，以及 Chrome、Edge 开发者模式和加载已解压扩展的说明；内部管理页地址通过复制引导，不放宽宿主 URL 权限。
- 验证：Configuration 套件在 PowerShell 7 与 Windows PowerShell 5.1 各通过 22 条断言；另有 3 条生产界面工作区状态分支断言。`npm run typecheck`、`npm run build` 通过，正式 UI 资源已从源码重建。
- 未验证：未启动应用、网关、扩展或宿主服务；原生选目录对话框和界面实际呈现、资源管理器打开行为、安装后重开恢复及真实平台连接留给一次性 Windows 环境验收。离线保存与重初始化证明不替代这些客体验收。
