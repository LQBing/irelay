# 发布流程

按以下顺序发布一个版本（以 `0.1.0` 为例）：

1. 提交改动：`git commit`。
2. 打 tag：`git tag v0.1.0`。
3. 推送 tag：`git push origin v0.1.0`。
4. 在 GitHub 创建 Release（Release 附件仅供人下载；安装器走 raw，不依赖附件）。
5. 发布到 OSS：`release/publish-oss.sh 0.1.0`。

`publish-oss.sh` 会拒绝工作树不干净或缺少对应 tag 的情况，生成 `SHA256SUMS`
并连同四个文件与 `latest.txt` 一起上传到 `oss://lqbing/irelay/`，最后打印公网 URL。

安装器默认 GitHub raw 优先、失败回退 OSS；国内可用 `--prefer-oss`（sh）或
`-PreferOss`（PowerShell）优先走 OSS。
