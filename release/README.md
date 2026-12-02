# 发布流程

按以下顺序发布一个版本（以 `0.1.2` 为例）：

1. 升级版本号：`install.sh` 的 `VERSION`、`install.ps1` 的 `$VERSION`、`README.md` 的安装/卸载 URL、`docs/irelay-design.md` 的版本示例，保持一致；并在 `VERSIONS.md` 顶部新增该版本行与小节，旧版本「状态」改为「可用」。
2. 生成校验和：`sh release/gen-sums.sh` 写入 `release/dist/SHA256SUMS`（固定 5 个 payload，`hash *file` + LF；`release/dist/` 已 gitignore，不提交）。
3. 提交改动：`git add -A && git commit -m "release: 0.1.2 (release-asset GitHub source, release-only SHA256SUMS)"`。
4. 打 tag：`git tag -a v0.1.2 -m "irelay v0.1.2"`。
5. 推送：`git push https://github.com/LQBing/irelay.git main` 与 `git push https://github.com/LQBing/irelay.git v0.1.2`。
6. 创建 GitHub Release（安装器默认就从这些附件下载；需先 `gh auth login`）：

   ```
   gh release create v0.1.2 --repo LQBing/irelay --title "irelay v0.1.2" \
     --notes-file release/notes/v0.1.2.md \
     irelay.sh irelay.bat install.sh install.ps1 install.cmd release/dist/SHA256SUMS
   ```

   附件名必须正好是 `irelay.sh` / `irelay.bat` / `install.sh` / `install.ps1` / `install.cmd` / `SHA256SUMS`（`gh` 默认取文件 basename，`release/dist/SHA256SUMS` 上传后即为 `SHA256SUMS`）。
7. 发布到 OSS：`sh release/publish-oss.sh 0.1.2`（校验 tag blob 的 EOL 与版本锁步，用 tag blob 重建 `SHA256SUMS`，再上传 5 个 payload → `SHA256SUMS` → `latest.txt`）。
8. 验证：`SHA256SUMS` 在 GitHub Release 与 OSS 两处应一致；分别用默认源与 `--prefer-oss` 各安装一次。

`publish-oss.sh` 会拒绝：版本号带前导 `v`、工作树脏、缺少 `v<version>` tag、`install.sh`/`install.ps1` 版本与 `<version>` 不一致、`README.md` 缺 `v<version>` 或缺 `/<version>/` 安装 URL、tag blob 存在 LF/CRLF 违规。它不读取任何已提交的 `SHA256SUMS`：校验和由 tag blob 现场重建后上传。

安装器默认 GitHub Release 附件优先、失败回退 OSS；国内可用 `--prefer-oss`（sh）或 `-PreferOss`（PowerShell）。Windows cmd 用户可用 `install.cmd`（薄封装，须与 `install.ps1` 同目录）。
