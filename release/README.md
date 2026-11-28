# 发布流程

按以下顺序发布一个版本（以 `0.1.1` 为例）：

1. 升级版本号：`install.sh` 的 `VERSION`、`install.ps1` 的 `$VERSION`、`README.md` 的安装/卸载 URL、`docs/irelay-design.md` 的版本示例，保持一致。
2. 生成校验和：`sh release/gen-sums.sh`（在仓库根写入 `SHA256SUMS`，固定 5 个 payload，`hash *file` + LF）。
3. 提交改动：`git add -A && git commit -m "release: 0.1.1 (CRLF blobs, committed SHA256SUMS)"`。
4. 打 tag：`git tag -a v0.1.1 -m "irelay v0.1.1"`。
5. 推送：`git push https://github.com/LQBing/irelay.git main` 与 `git push https://github.com/LQBing/irelay.git v0.1.1`。
6. 发布到 OSS：`sh release/publish-oss.sh 0.1.1`（校验 tag blob 的 EOL、版本锁步与哈希，再上传 blob 字节，`SHA256SUMS` 最后）。
7. 创建 GitHub Release（附件仅供人下载，安装器走 raw；需先 `gh auth login`）：

   ```
   gh release create v0.1.1 --repo LQBing/irelay --title "irelay v0.1.1" \
     --notes-file release/notes/v0.1.1.md \
     irelay.sh irelay.bat install.sh install.ps1 install.cmd SHA256SUMS
   ```

`publish-oss.sh` 会拒绝：版本号带前导 `v`、工作树脏、缺少 `v<version>` tag、`install.sh`/`install.ps1` 版本与 `<version>` 不一致、`README.md` 含旧 `0.1.0` URL、tag blob 存在 LF/CRLF 违规、或 committed `SHA256SUMS` 与从 blob 重算结果不一致。上传顺序为 5 个 payload → `SHA256SUMS` → `latest.txt`（`latest.txt` 为保留位，安装器不使用）。

安装器默认 GitHub raw 优先、失败回退 OSS；国内可用 `--prefer-oss`（sh）或 `-PreferOss`（PowerShell）。Windows cmd 用户可用 `install.cmd`（薄封装，须与 `install.ps1` 同目录）。
