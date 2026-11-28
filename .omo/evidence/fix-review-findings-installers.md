# 修复审查发现（feat/installers）

- 分支：`feat/installers`，基线 HEAD `0c52e54`
- 提交：`fix(install): support piped prompts and honor IRELAY_CONFIG`
- 改动文件：`install.sh`、`install.ps1`、`irelay.bat`、`tests/run.mjs`、`tests/cases.tsv`、`README.md`、`docs/SPEC.md`、`docs/irelay-design.md`

## 修复项

- H1：`install.sh` 交互读取改用统一 fd 3（stdin 为 tty 时 `exec 3<&0`，否则 `{ command exec 3</dev/tty; } 2>/dev/null`）；REP/HOST/两个开关均 `<&3`；REP 为空且（`--yes` 或无终端）时报既有 `--rep=` 消息。
- M1：`install.sh resolve_config` 与 `install.ps1 Resolve-Config` 非空 `IRELAY_CONFIG` 优先，安装与卸载同规则。
- M2：安装后 `--check` 清除四个 `DOCKER_*`（sh 用子 shell `unset`，ps1 置 `$null`）。
- M3：`install.ps1 Get-Payload` 取不到 `SHA256SUMS` 时删载荷并 `continue` 下一个源；缺条目/校验不符仍 `Fail`。
- M4：`install.ps1` 顶部守卫式并入 TLS 1.2。
- L1：`-Uninstall` 先于 `Resolve-Target` 分支，按存在性解析目标，不再 `New-Item` 建目录。
- L2：`irelay.bat :check_done` 增加 `if /i not "%META%"=="OK" exit /b 1`。
- 覆盖：新增 `@CFG_HOST@` 夹具与 `pull-restock-config-host`（`impl=both`），REP 与 HOST 仅来自配置，ssh 日志字段为 `root@relay.example`。

## Gate 证据

### Gate 1
```
106 cases: 106 passed / 0 failed
```
（`node tests/run.mjs --impl both`，exit 0）

### Gate 2
```
decoded success rows: 56 (truncated: 3)
distinct CANON: 30, distinct tags: 30
collision pair a_b/c -> a__b_sc ; a/b_c -> a_sb__c (different: true)
OK: every untruncated row decoded exactly, every truncated row matched a >=12-hex prefix, zero collisions
```
（`node tests/decode.mjs`，exit 0）

### Gate 3
```
  bat: missing implementation file irelay.bat
106 cases: 0 passed / 106 failed
```
（`node tests/run.mjs --impl both --red-baseline`，exit 1，无 LEAK）

### Gate 4
```
dash -n irelay.sh: OK
dash -n install.sh: OK
dash -n release/publish-oss.sh: OK
```

### Gate 5（WSL，隔离 HOME）
- A 正常 `--from-file --yes --rep`：已安装、已写配置、`--check`=OK。
- B `cat install.sh | sh -s -- ... --yes --rep ... --reconfigure`：`piped install ok`、`--check`=OK（修复后 stderr 提示正常可见）。
- C `IRELAY_CONFIG=<tmp>/custom.cfg`：写入该文件、`--check`=OK；内容四键正确。
- D `IRELAY_CONFIG=<tmp>/custom.cfg ... --uninstall --purge`：`bin removed`、`custom config removed`。
- E 额外（pty 下管道提示）：`printf 'rep\nroot@relay.example\n1\n1\n' | script -qec "cat ./install.sh | sh -s -- --from-file ... --reconfigure" /dev/null`，配置四键分别为 REP/HOST/1/1，证明 `/dev/tty` 提示路径可用。
```
SMOKE-LINUX-OK
```

### Gate 6（Windows，隔离 APPDATA/LOCALAPPDATA）
- `-FromFile -Portable -Yes -Rep`：已安装、已写配置、内部 `--check`=OK、独立 `--check`=OK。
- 配置：CRLF 且无 BOM。
- `-Uninstall -Purge -Portable`：bin 与 config 均删除，portable 目录为空，`WindowsApps`/`Programs\irelay` 未被创建。
```
SMOKE-WINDOWS-OK
```

### Gate 6 补充（Windows `IRELAY_CONFIG` + 解析/TLS）
```
install.ps1 parses cleanly
TLS 1.2 guard present
custom config written, default not touched
custom config and bin removed
SMOKE-WINDOWS-CONFIG-OK
```

### Gate 7
提交后 `git status --porcelain` 为空。
