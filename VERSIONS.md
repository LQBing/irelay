# 版本

本文件记录已完整发布的版本，按时间倒序。各版本的校验和见其 `SHA256SUMS` 发布附件（GitHub Release 与 OSS），安装方式见 README。

> `v0.1.0` 发布不完整（GitHub Release 未上传附件，只有源码包；raw 校验链路损坏），不收录。

| 版本 | 发布日期 | 状态 | 获取 |
| --- | --- | --- | --- |
| `v0.1.2` | 2026-11-28 | 当前 | [GitHub Release](https://github.com/LQBing/irelay/releases/tag/v0.1.2) · [OSS](https://lqbing.oss-cn-hangzhou.aliyuncs.com/irelay/0.1.2/install.sh) |
| `v0.1.1` | 2026-11-28 | 可用 | [GitHub Release](https://github.com/LQBing/irelay/releases/tag/v0.1.1) · [OSS](https://lqbing.oss-cn-hangzhou.aliyuncs.com/irelay/0.1.1/install.sh) |

## v0.1.2

- 发布：2026-11-28（来源：GitHub Release 附件时间，UTC）
- 附件：`irelay.sh`、`irelay.bat`、`install.sh`、`install.ps1`、`install.cmd`、`SHA256SUMS`
- 变更：
  - 安装器 GitHub 源由 `raw.githubusercontent.com` 改为 GitHub Release 附件（跟随 302）；OSS 源不变。
  - `SHA256SUMS` 移出仓库，改由发布流程从 tag blob 现场生成，作为 Release/OSS 附件发布。
  - 两个安装器在任何下载前拒绝带前导 `v` 的版本号。
  - 工具行为与 `v0.1.1` 一致（无功能变化）。
- 校验：GitHub 与 OSS 的 `SHA256SUMS` 逐字节一致，5 个 payload 均匹配。

## v0.1.1

- 发布：2026-11-28（来源：GitHub Release 附件时间，UTC）
- 附件：6 个（与 v0.1.2 同名的 `irelay.sh`、`irelay.bat`、`install.sh`、`install.ps1`、`install.cmd`、`SHA256SUMS`）
- 变更：
  - 新增 `irelay config` 家族：`config` / `showall` / `path` / `get` / `init` / `set` / `unset`。
  - 配置统一按「环境变量 > 配置文件 > 默认值」解析；安装器与 `config init` 的交互提示统一。
  - 修复 Windows 分发：`.bat/.cmd/.ps1` 以 CRLF blob 提交，`SHA256SUMS` 提交进 tag，raw 校验链路恢复可用。
  - OSS 发布改为从 tag blob 重算上传，新增版本锁步、EOL 与哈希一致性校验。
