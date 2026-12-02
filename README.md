# irelay

单文件 Docker 镜像中转工具：经中转仓库在「不能直连外网的机器」与「可联网的中转机」之间搬运镜像（`pull` → `retag` → `push`），避免重复推送。提供 POSIX sh（`irelay.sh`）与 Windows cmd（`irelay.bat`）两套实现，行为逐字节一致。

## 安装

默认 GitHub Release 优先，失败回退 OSS：

```sh
# Linux / macOS
curl -fsSL https://github.com/LQBing/irelay/releases/download/v0.1.2/install.sh | sh -s --
```

```powershell
# Windows PowerShell
irm https://github.com/LQBing/irelay/releases/download/v0.1.2/install.ps1 -OutFile "$env:TEMP\irelay-install.ps1"
powershell -NoProfile -ExecutionPolicy Bypass -File "$env:TEMP\irelay-install.ps1"
```

> GitHub 路径要求对应版本的 GitHub Release 已创建（附件为五个 payload 加 `SHA256SUMS`）；校验和只存在于发布附件（GitHub Release / OSS），仓库里不再提交 `SHA256SUMS`。

国内网络可优先走 OSS（`--prefer-oss`）：

```sh
# Linux / macOS
curl -fsSL https://lqbing.oss-cn-hangzhou.aliyuncs.com/irelay/0.1.2/install.sh | sh -s -- --prefer-oss
```

```powershell
# Windows PowerShell
irm https://lqbing.oss-cn-hangzhou.aliyuncs.com/irelay/0.1.2/install.ps1 -OutFile "$env:TEMP\irelay-install.ps1"
powershell -NoProfile -ExecutionPolicy Bypass -File "$env:TEMP\irelay-install.ps1" -PreferOss
```

> Windows cmd 用户也可用 `install.cmd`：它是 `install.ps1` 的薄封装（`powershell -File "%~dp0install.ps1" %*`），必须和 `install.ps1` 放在同一目录。

安装器会自动询问中转仓库与开关，然后调用已安装的 `irelay config init` 写配置（不再自己拼文件），并运行 `irelay --check` 自检。安装位置：

- Linux/macOS：root → `/usr/local/bin/irelay`，普通用户 → `~/.local/bin/irelay`（`--bin-dir` 可覆盖）。
- Windows：`%LOCALAPPDATA%\Microsoft\WindowsApps\irelay.bat`（在默认用户 PATH 上，直接敲 `irelay`）；不可写时退到 `%LOCALAPPDATA%\Programs\irelay\irelay.bat` 并打印完整调用方式。

安装器**不会**修改 `PATH`、profile 或注册表。

> 用 `curl ... | sh -s --` 时标准输入是脚本文本，安装器会改从 `/dev/tty` 读取交互输入，因此仍能正常提问。若没有可用终端（例如在 CI 中），请显式传入 `--rep=<value>`；需要完全无人值守时再加 `--yes`，否则会在必填项处报错退出。

## 配置

四个键，按「环境变量 > 配置文件 > 默认值」解析（环境变量为空视同未设置）：

| 键 | 必填 | 默认 | 说明 |
| --- | --- | --- | --- |
| `DOCKER_MIRROR_REP` | 是 | — | 中转仓库，形如 `<registry>/<ns>/<image>`，不含 tag/digest |
| `DOCKER_TRANSPORT_SERVER_HOST` | 否 | 空 | 中转机地址，仅 `pull` 未命中时使用 |
| `DOCKER_MIRROR_TAG_INCLUDE_HOST` | 否 | `0` | `1` 时镜像 tag 含 registry |
| `DOCKER_MIRROR_TAG_INCLUDE_DIGEST` | 否 | `0` | `1` 且输入引用自带 digest 时把 digest 编入 tag |

配置文件路径：Linux/macOS 为 `${XDG_CONFIG_HOME:-$HOME/.config}/irelay/config`（不存在且旧路径 `~/.irelay/config` 存在时用旧路径），Windows 为 `%APPDATA%\irelay\config`。格式为每行 `KEY=VALUE`，`#` 开头为注释，同一键重复时最后一个生效；键名大小写不敏感，`config set` 始终写入规范大写键名；也可用环境变量 `IRELAY_CONFIG` 指定其它路径（安装器与 `irelay` 同规则：非空即优先，安装、卸载与安装后的 `--check` 都用该路径）。安装器通过 `irelay config init` 写入上述键。安装后的 `--check` 会在清除四个 `DOCKER_*` 环境变量的子进程中运行，确保校验的是刚写入的配置文件而不是调用者环境。

### 配置命令

```sh
irelay config                                  # 四行生效值+来源（env/config/default），不打印路径
irelay config showall                          # 路径(present/missing) + 每键 env/config/default/effective
irelay config path                             # 配置文件路径（无论是否存在）
irelay config get DOCKER_MIRROR_REP            # 只打印生效值；未设置为 0 字节
irelay config init --rep=registry.example.com/ns/img \
  --host=root@relay.example --switch-host=0 --switch-digest=0
irelay config init                             # 交互：逐项询问（回车保留方括号默认值）
irelay config init --force --rep=registry.example.com/alt/img   # 覆盖已有配置
irelay config set DOCKER_MIRROR_TAG_INCLUDE_HOST=1
irelay config set DOCKER_TRANSPORT_SERVER_HOST=                  # 删除该键
irelay config unset DOCKER_MIRROR_TAG_INCLUDE_DIGEST
```

交互模式（stdin 是 TTY 且未传 `--yes`/`-y`）下，`irelay config init` **总是**逐项询问，方括号内为默认值（依次取非空环境变量、`--force` 时的现有配置值、内建值），直接回车保留默认，其它输入替换：

```
DOCKER_MIRROR_REP [registry.example.com/ns/img]:
DOCKER_TRANSPORT_SERVER_HOST [empty]:
DOCKER_MIRROR_TAG_INCLUDE_HOST [0]:
DOCKER_MIRROR_TAG_INCLUDE_DIGEST [0]:
```

只有该键自己的 flag（`--rep`/`--host`/`--switch-host`/`--switch-digest`）会跳过对应询问，因此环境里已设置 `DOCKER_MIRROR_REP` 也不会静默跳过——它只是作为默认值显示。非交互（`--yes` 或无 TTY）按 flag → 非空环境变量 → 现有配置（`--force`）→ 内建值取值，REP 仍为必填。两个开关在交互模式下只接受空/`0`/`1`。

`config init/set` 会先在同目录写候选文件，并用 `IRELAY_CONFIG=<候选>` 跑一次 `irelay --check`；只有校验通过才原子替换正式文件（Unix 600/LF，Windows 仅当前用户 ACL/CRLF/无 BOM）。校验失败时正式文件保持不变。`config unset` 和 `set KEY=` 不做校验。

`config set` 只接受**一个** `KEY=VALUE` 参数：`irelay config set KEY=VALUE`。值中含空格时必须把整个键值对加引号，例如 `irelay config set "DOCKER_TRANSPORT_SERVER_HOST=root@relay example"`；写成 `irelay config set KEY VALUE`（两个参数）或 `irelay config set KEY=VALUE extra`（多余参数）都是用法错误，退出 1 且不改动文件。

`config set` 写入前会用 `--check` 校验候选配置，而校验要求存在合法的 `DOCKER_MIRROR_REP`，因此全新机器上请先运行 `irelay config init`（或先设置 REP），否则任何键的 `set` 都会因缺少 REP 失败。`config set KEY=` 与 `config unset` 不做校验，不需要已有 REP。

## 使用

```sh
irelay push alpine:3.19       # 拉取源镜像、改名为中转 tag、推送
irelay pull alpine:3.19       # 从中转仓库拉取并改回原名；未命中时经中转机补货后重试一次
irelay --check                # 仅校验配置与 REP 语法，不调用 docker
```

示例（也可把 `DOCKER_MIRROR_REP` 放进配置文件，而不用 `export`）：

```sh
export DOCKER_MIRROR_REP=registry.example.com/ns/img
irelay push docker.io/library/alpine:3.19
irelay pull alpine:3.19
```

成功时 stdout 恰好两行：`IMAGE=<规范化输入引用>` 与 `MIRROR=<中转引用>`；其余进度与错误走 stderr。

## 中转机要求

`pull` 未命中时会执行 `ssh <HOST> "sh -l -c 'irelay push <REF>'"`。因此中转机需要：

- 已把 `irelay` 安装到其登录 `PATH` 上（如 `/usr/local/bin/irelay`）。
- 登录环境里的 `DOCKER_MIRROR_REP` 及两个 `DOCKER_MIRROR_TAG_INCLUDE_*` 与本机一致（或使用相同的配置文件）。

## 卸载

`install.sh` / `install.ps1` 只用于安装与卸载，**不会被装到 PATH 上**（PATH 上只有 `irelay` / `irelay.bat`）。因此卸载前要先重新取回安装脚本，或直接运行本地克隆里的同名文件。

```sh
# Linux / macOS：先把安装脚本取回当前目录（或改用本地克隆里的 install.sh）
curl -fsSL https://lqbing.oss-cn-hangzhou.aliyuncs.com/irelay/0.1.2/install.sh -o install.sh
# 只删二进制；加 --purge 连配置一起删
sh ./install.sh --uninstall
sh ./install.sh --uninstall --purge
```

若安装时用了自定义 `--bin-dir`，卸载时必须传同一个目录，否则会去默认位置找二进制：

```sh
sh ./install.sh --uninstall --bin-dir /custom/bin
```

```powershell
# Windows：install.ps1 同样不在 PATH 上，先取回（或直接用本地克隆里的）
irm https://lqbing.oss-cn-hangzhou.aliyuncs.com/irelay/0.1.2/install.ps1 -OutFile "$env:TEMP\irelay-install.ps1"
powershell -NoProfile -ExecutionPolicy Bypass -File "$env:TEMP\irelay-install.ps1" -Uninstall -Purge
```

Windows 安装时若用了 `-Portable <dir>`，卸载时要传同一个 `-Portable <dir>`。

## 文档

- `VERSIONS.md` — 版本发布记录。
- `docs/SPEC.md` — 规格摘要。
- `docs/irelay-design.md` — 设计说明与已确认决策。
