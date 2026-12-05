# 随包隧道客户端的来源和许可

本目录只记录两个独立第三方程序，不受 RelayStudio 自身的 MIT 许可证覆盖。两个程序均保持官方二进制内容不变；仅 Cloudflare 文件在安装后命名为 `bin/cloudflared.exe`。取得和校验过程中没有执行客户端、建立隧道或访问平台账户。

## cloudflared 2025.8.1

- 官方原件：https://github.com/cloudflare/cloudflared/releases/download/2025.8.1/cloudflared-windows-amd64.exe
- 官方发布页：https://github.com/cloudflare/cloudflared/releases/tag/2025.8.1
- 官方发布资产 API：https://api.github.com/repos/cloudflare/cloudflared/releases/assets/284836104
- 原件大小：68,513,948 字节。
- SHA256：`b5d598b00cc3a28cabc5812d9f762819334614bae452db4e7f23eefe7b081556`。此值同时与官方 release asset digest、实测文件和本分支参考清单一致。
- 固定源码提交：`f9c2bd51ae2439b099b88c5c52229758f8e03f7c`。
- 许可证：Apache-2.0，全文保存在 `cloudflared/LICENSE`。它允许按第 4 节条件分发源代码及目标代码，不授予商标权。
- `cloudflared/vendor/` 保守保留固定源码包中全部依赖的 LICENSE、NOTICE 和 COPYING，包含不一定编入本 Windows 程序的依赖；不应把这份较宽的集合误认为精确二进制软件物料清单。
- `cloudflared/Go-LICENSE` 是二进制静态构建标记所示 Go 1.24.2 的官方 BSD 许可证。
- 固定源码包：https://codeload.github.com/cloudflare/cloudflared/zip/refs/tags/2025.8.1 ，SHA256：`fe634bee39800ac7c4073ffb531a1afe5ce77710d39b21588458784dc8e5f73d`。

## OpenAI tunnel-client v0.0.14

- 官方原件：https://github.com/openai/tunnel-client/releases/download/v0.0.14/tunnel-client-v0.0.14-windows-amd64.zip
- 官方发布页：https://github.com/openai/tunnel-client/releases/tag/v0.0.14
- 官方发布资产 API：https://api.github.com/repos/openai/tunnel-client/releases/assets/540136646
- ZIP 大小：27,824,988 字节。
- ZIP SHA256：`784ab8da7b5a88f0109f1fd8aaf0a1c86067430b896dddf307ef7e3cc49fa1a5`，与官方 release asset digest 和实测原件一致。
- ZIP 根目录的 `tunnel-client.exe` SHA256：`fcc85a69ec0ad82518e4f8964f60c45e31787957782a0fc9c1b0c44e82d61b9b`，与本分支参考清单一致。
- 固定源码提交：`0f870e50a973fa820d4c409000059e181e8d242b`，附注 tag 对象：`f80d310ef554bf9547a53c839f9e11abe3c8fa35`。
- 许可证：Apache-2.0；`tunnel-client/LICENSE`、`tunnel-client/NOTICE`、官方 Windows 许可证报告和 SPDX 均逐字保留自同一官方 ZIP。
- `tunnel-client/licenses/` 补齐官方报告列出的 108 份依赖许可证全文，具体上游 URL、固定版本、散列与必要的模块 ZIP 散列保存在 `tunnel-client/license-inventory.json`。官方报告汇总的许可证为 Apache-2.0、BSD-2-Clause、BSD-3-Clause 和 MIT。
- `tunnel-client/Go-LICENSE` 是二进制静态构建标记所示 Go 1.27.0 的官方 BSD 许可证。
- 原始 ZIP 同时含有另一版 `cloudflared.exe`；本项目没有提取或替换为该文件，而是固定上述 2025.8.1 原件。官方报告和 SPDX 保持原样，不将其中附带 cloudflared 的记录冒称为本项目单独固定版本的记录。

## 再准备与发布

运行 `scripts/prepare-tunnel-dependencies.ps1` 可从锁定清单校验本地原件及许可证并准备 `bin/` 下两个程序；`-VerifyOnly` 只核实来源文件；仅显式加 `-Download` 才下载缺失原件。脚本不会执行程序。来源清单是 `scripts/tunnel-dependencies.lock.json`。

两项目的 Apache-2.0 条款允许在遵守许可证和声明保留条件下随包分发目标代码。本目录及其全部子目录必须随 ZIP 和安装包完整分发，不可只带一条许可证名称或链接。第三方许可不替代使用在线隧道服务时适用的服务条款；本次没有检查或变更任何账号与服务配置。
