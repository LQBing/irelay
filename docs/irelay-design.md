# irelay — 设计说明（SPEC 扩展）

> 本文是 `SPEC.md` 的详细设计说明，供实现阶段使用。规格以 `docs/SPEC.md` 为准；两者冲突时以 SPEC 为准。

## 1. 目的

单文件 Docker 镜像中转工具：在不能直连外网的机器与可联网的中转机之间，经中转仓库搬运镜像（pull → retag → push），避免重复推送。

## 2. 命令

| 命令 | 说明 |
| --- | --- |
| `irelay push <REF>` | 从源 registry 拉取 `REF`，改名为中转 tag 后推入中转仓库 |
| `irelay pull <REF>` | 从中转仓库拉取镜像并改回 `REF`；未命中时经 ssh 让中转机补货后重试一次 |

- 缺少子命令、未知子命令、参数个数不为 1 → 用法错误，退出 1，且不调用 `docker`。

## 3. 环境变量

| 名称 | 必填 | 默认 | 说明 |
| --- | --- | --- | --- |
| `DOCKER_MIRROR_REP` | 是 | — | 中转仓库，形如 `<registry>/<ns>/<image>`，不含 tag / digest |
| `DOCKER_TRANSPORT_SERVER_HOST` | 否 | 空 | 中转机地址，仅 `pull` 失败时使用 |
| `DOCKER_MIRROR_TAG_INCLUDE_HOST` | 否 | `0` | `0` = CANON 不含 registry（tag 短）；`1` = CANON 含 registry（跨 registry 独立） |
| `DOCKER_MIRROR_TAG_INCLUDE_DIGEST` | 否 | `0` | `0` = CANON 不含 digest（后推覆盖）；`1` = 输入自带 `@` 时 digest 编入 CANON（不同 digest 独立） |

- `DOCKER_MIRROR_TAG_INCLUDE_HOST` 仅接受 `0` 或 `1`（空视同 `0`），其他取值 → 用法错误，退出 1。
- 远端补货时使用**中转机自身登录环境**中的这些变量；relay 命令不得包含 `export`。

### 3.1 配置文件

- 解析优先级（每个设置独立）：**非空环境变量 > 配置文件 > 默认值**。空环境变量视同未设置；cmd 无法稳定表达“已定义但为空”的变量，此规则同时保证无配置文件时行为与旧版完全一致。
- 路径：sh 为 `${XDG_CONFIG_HOME:-$HOME/.config}/irelay/config`，不存在则回退 `$HOME/.irelay/config`；bat 为 `%APPDATA%\irelay\config`。`IRELAY_CONFIG` 非空时只读该文件。
- 行格式：`KEY=VALUE`，按首个 `=` 分割（值内保留 `=`）；去 CRLF 的行尾 CR；键/值去 ASCII 空格；空行与首个非空格字符为 `#` 的行忽略；无 `=` 行忽略；未知键静默忽略；同一键出现多次时**最后一个生效**。
- **键名大小写不敏感**：运行时解析与 `config get/set/unset` 均不区分大小写（bat 用 `if /i` 与 `-ieq`，sh 用 ASCII 小写比较）；`config set` 始终写规范大写键名，并大小写不敏感地匹配、改写已有小写行。
- 解析而非 source/eval。存在的文件不可读（如目录）→ `irelay: cannot read config: <path>`，退出 1；文件不存在不报错。
- 配置值进入与环境变量相同的校验路径（复用全部既有冻结消息）。
- 测试通过 `IRELAY_CONFIG` 指向夹具文件，`tests/run.mjs` 为两条腿各自展开平台相关的夹具路径，避免依赖开发者真实配置。

### 3.2 `--check`

- 与 push/pull 完全一致地解析环境变量与配置，校验两个开关和 `DOCKER_MIRROR_REP` 语法，然后停止；不解析 `REF`、不调用 `docker`。
- 成功：stdout 恰好 `OK\n`、stderr 空、退出 0。失败：stdout 空、既有冻结消息、退出 1。

### 3.3 `config` 命令家族

| 命令 | 行为 |
| --- | --- |
| `irelay config` | 四行生效值+来源，不打印路径 |
| `irelay config showall` | 只读：路径（present/missing）+ 四键的 env/config/default/effective，块间空行 |
| `irelay config path` | 一行解析后的路径（无论文件是否存在） |
| `irelay config get <KEY>` | 一行生效值；空/未设置为 0 字节 |
| `irelay config init [--force] [--yes] [--rep=..] [--host=..] [--switch-host=..] [--switch-digest=..]` | 创建配置；仅自有 flag 抑制对应询问；交互总提示（方括号默认值）；非交互 flag→env→现有配置(`--force`)→内建，且必须有 REP |
| `irelay config set <KEY=VALUE>` | 一次一个键；无 `=` 为用法错误；`KEY=` 删除；先校验后写 |
| `irelay config unset <KEY>` | 删除（不校验）；文件/键缺失为成功 no-op |

- 精确输出（来源判定：非空环境变量 `env` > 配置非空值 `config` > `default`）：
  - `DOCKER_MIRROR_REP=<value|(unset)> (<source>)`
  - `DOCKER_TRANSPORT_SERVER_HOST=<value|(empty)> (<source>)`
  - `DOCKER_MIRROR_TAG_INCLUDE_HOST=<0|1> (<source>)`
  - `DOCKER_MIRROR_TAG_INCLUDE_DIGEST=<0|1> (<source>)`
- `config showall` 精确输出（先解析文件，不可读时仍以 `irelay: cannot read config: <path>` 失败、stdout 为空）：
  - 首行 `CONFIG_FILE=<path> (present|missing)`，其后空行；四键各一块，块间空行，末块无尾随空行。
  - 每块：键名一行，然后 `  <label> = <value>`，`label` 为 9 宽的 `env`/`config`/`default`/`effective`。
  - `env`/`config` 缺失或空 → `(unset)`；`default` 依次 `(unset)`/`(empty)`/`0`/`0`；`effective` 尾随 `(<env|config|default>)`，空生效值对 REP/HOST 显示 `(unset)`/`(empty)`、开关显示 `0`。
- 交互仅在 stdin 是 TTY 且未传 `--yes`/`-y` 时进行（`config init` 不使用 `/dev/tty`；安装器仍保留自己的 `/dev/tty` 提示）。`config init` 在交互模式下**总是**逐项询问，环境变量与现有配置值只作为方括号中的默认值（回车保留），不再是「静默取值」；某个键仅在其自身 flag 被传入时跳过。开关仅接受空/`0`/`1`。退出码：成功 `0`，受控失败 `1`。
- **校验不重复实现**：`init`/`set` 先在同目录写候选临时文件，再以 `IRELAY_CONFIG=<temp>` 且清空四个 `DOCKER_*` 运行工具自身 `--check`；仅退出 0 时原子替换正式文件。失败时打印子进程冻结 stderr、退出 1，正式文件不变。这样语法与消息只有一份实现。
- **写语义**：Unix `umask 077` + `chmod 600` + LF；Windows UTF-8 无 BOM + CRLF + `Move-Item -Force`，ACL 仅当前用户。`init` 恰好四行规范内容；`set` 保留注释/未知行，替换第一条有效匹配行、删除后续重复项、缺失则追加；`unset`/`KEY=` 只删除。
- **重复键最后生效**：sh 与 bat 的运行时解析都采用 last-wins（bat 不再用 first-wins），且非空环境变量仍优先于文件。
- **Windows 实现**：config 家族由一个独立的 PowerShell 调用实现（脚本嵌在 `irelay.bat` 末尾的 `IR_CFG_PS` 标记之间，运行时读取自身文件执行），不扩展 push/pull 的 META 校验助手，也不捕获其多行 stdout；`IR_SELF` 提供自检所需的自身路径。
- 新冻结消息：`irelay: config already exists: <path>`、`irelay: unknown config key: <key>`、`irelay: cannot write config: <path>`。
- 冻结用法行：
  `irelay: usage: irelay push <REF> | irelay pull <REF> | irelay --check | irelay config <show|showall|path|get|init|set|unset>`

## 4. 引用解析

对齐 Docker `distribution/reference`。

### 4.1 归一化

- 默认 registry `docker.io`；docker.io 下的单段名补 `library/`；缺 tag 补 `latest`。
- registry host 大小写不敏感 → 统一转小写（含 IPv6 字面量中的十六进制 `A-F` → `a-f`）。
- repository path 必须全小写，否则报错。
- tag 大小写敏感，允许大写。
- 支持：registry 端口（`:5000`）、多级 namespace、IPv4、IPv6 字面量（`[::1]:5000/ns/img:tag`）。
- digest 引用 `name[:tag]@sha256:...` 允许；`pull` 使用原引用。`DOCKER_MIRROR_TAG_INCLUDE_DIGEST=0`（默认）时 `retag` 丢弃 `@` 之后的部分；`=1` 时 digest 参与 `CANON`。digest 仅接受 `sha256:`，hex 64 位、大小写归一为小写；其他算法视为非法引用。

### 4.2 产物

| 名称 | 定义 |
| --- | --- |
| `NAME` | `<domain>/<path>`，domain 已小写 |
| `PATH` | `<path>`（不含 domain） |
| `TAG` | 归一化后的 tag（缺省 `latest`） |
| `CANON` | 见 4.3 |

### 4.3 CANON（由 `DOCKER_MIRROR_TAG_INCLUDE_HOST` 决定）

| 取值 | CANON |
| --- | --- |
| `0`（默认） | `PATH:TAG` |
| `1` | `NAME:TAG` |

- 两种模式下 `NAME` / `PATH` / `TAG` 的解析结果完全一致，差异只体现在 CANON。
- 默认模式下，同一中转仓库内同一 `PATH` 的不同源 registry 视为同一镜像（共用 tag）；需要按 registry 区分时置 `1`。
- 端口与 IPv6 在两种模式下都必须正确解析（否则会把端口冒号误判为 tag 分隔符）；仅模式 `1` 才把它们编码进 tag。
- digest 追加：`DOCKER_MIRROR_TAG_INCLUDE_DIGEST=0`（默认）不追加；`=1` 且输入 REF 自带 `@` 时在主体后追加 `@sha256:<hex>`，因此 `CANON` 可能形如 `path:tag@sha256:<hex>` 或 `name:tag@sha256:<hex>`；输入不带 `@` 时不追加（不额外调用 docker 解析 digest）。

### 4.4 拒绝

大写 repository path、空段、非法分隔符、非法端口、非法 digest、纯 64 位 hex identifier、repository name 超过 255 字符、tag 含非法字符 → 解析失败，退出 1。

## 5. 中转 tag 转义

### 5.1 编码

CANON → tag 使用单射、可逆编码，引导符 `_`：

| 原字符 | 编码 |
| --- | --- |
| `_` | `__` |
| `/` | `_s` |
| `:` | `_c` |
| `[` | `_b` |
| `]` | `_e` |
| `@` | `_a` |

- 仅这六个字符需要处理；其余字符原样保留（`a-z`、`0-9`、`.`、`-`，以及 tag 中的 `A-Z`）。
- 编码结果必然匹配 Docker tag 语法 `[\w][\w.-]{0,127}`。
- 必须使用引导符编码，不得直接替换（否则 `a_b/c` 与 `a/b_c` 会撞成同一 tag，破坏单射）。

### 5.2 解码

从左到右扫描：`__` → `_`，`_s` → `/`，`_c` → `:`，`_b` → `[`，`_e` → `]`，`_a` → `@`；`_` 位于末尾或后接其他字符 → 非法。

### 5.3 长度

- 编码后长度 > 128：`DOCKER_MIRROR_TAG_INCLUDE_DIGEST=0` 时报 `mirror tag too long`，退出 1，且不调用 `docker`；`=1` 时从 digest 的 hex 尾部截短至恰好 128，但至少保留 12 位 hex（48 bit），放不下则报 `mirror tag too long`；截短后 digest 不可完整还原。报错中的 `<len>` 一律为**未截短的完整编码长度**。
- 上限 128 来自容器标准 tag 语法 `[\w][\w.-]{0,127}`；repository name 上限 255 不适用此判据。

### 5.4 中转引用

- `IMAGE = <domain>/<path>:<tag>`（输入引用的规范化形式）；输入自带 digest 时追加 `@sha256:<hex>`，与 `DOCKER_MIRROR_TAG_INCLUDE_DIGEST` 无关。
- `MIRROR_TAG = <编码后的 CANON>`
- `MIRROR = <DOCKER_MIRROR_REP>:<MIRROR_TAG>`

## 6. 输出与退出码

- stdout：整体成功（退出 0）时按顺序输出**恰好两行** `IMAGE=<IMAGE>` 与 `MIRROR=<MIRROR>`。
- stderr：irelay 自身产生的进度与错误，每条以 `irelay: ` 开头；被重定向到 stderr 的外部命令输出不保证此前缀。
- 退出码：`0` 成功；`1` 全部受控失败。
- sh 与 bat 的错误文本必须逐字一致。稳定文本如下：

```
irelay: usage: irelay push <REF> | irelay pull <REF> | irelay --check | irelay config <show|showall|path|get|init|set|unset>
irelay: DOCKER_MIRROR_REP is required
irelay: invalid DOCKER_MIRROR_REP: <value>
irelay: invalid DOCKER_MIRROR_TAG_INCLUDE_HOST: <value>
irelay: invalid DOCKER_MIRROR_TAG_INCLUDE_DIGEST: <value>
irelay: invalid reference: <value>
irelay: mirror tag too long: <len> > 128
irelay: docker pull failed: <ref>
irelay: docker tag failed: <src> -> <dst>
irelay: docker push failed: <ref>
irelay: cannot read config: <path>
irelay: config already exists: <path>
irelay: unknown config key: <key>
irelay: cannot write config: <path>
```

## 7. 行为

### 7.1 push

1. 解析 `REF`、计算 `MIRROR`；失败即退出 1。
2. `docker pull <REF 原样>`。
3. `docker tag <REF 原样> <MIRROR>`。
4. `docker push <MIRROR>`。
5. 成功 → stdout 先输出 `IMAGE=<IMAGE>` 再输出 `MIRROR=<MIRROR>`，退出 0。

任一步失败 → 立即停止，退出 1。

### 7.2 pull

1. 解析 `REF`、计算 `MIRROR`；失败即退出 1。
2. `docker pull <MIRROR>`。
3. 失败且 `DOCKER_TRANSPORT_SERVER_HOST` 非空 → `ssh <HOST> "sh -l -c 'irelay push <REF>'"`（**忽略其退出码**），随后重试一次 `docker pull <MIRROR>`。
4. 仍未成功 → 退出 1。
5. 成功 → `docker tag <MIRROR> <NAME>:<TAG>`（digest 引用在此丢弃 `@` 之后的部分，缺 tag 时为 `latest`）。
6. 成功 → stdout 先输出 `IMAGE=<IMAGE>` 再输出 `MIRROR=<MIRROR>`，退出 0。

约束：

- 补货与重试各恰好一次，不得循环。
- 未配置 `DOCKER_TRANSPORT_SERVER_HOST` 时失败直接退出 1。
- 两端 `DOCKER_MIRROR_TAG_INCLUDE_HOST` 与 `DOCKER_MIRROR_TAG_INCLUDE_DIGEST` 必须一致；不一致时表现为"未命中 → 补货 → 仍未命中 → 退出 1"，不得静默成功。

## 8. 平台

| 文件 | 运行环境 | 行尾 |
| --- | --- | --- |
| `irelay.sh` | POSIX sh / dash | LF |
| `irelay.bat` | Windows cmd | CRLF |

- `.bat` 中所有外部命令参数必须加引号。
- 两者解析结果、`IMAGE` / `MIRROR`、stdout / stderr 文本、退出码必须一致。

## 9. 一致性验收

- 以同一份用例表驱动 sh 与 bat；对每个用例分别比较 stdout、stderr、退出码。比较前**只**把 `\r\n` 折算为 `\n`（cmd 的 `echo` 天然输出 CRLF）；不删除孤立的 `\r`、不折叠空白、不改大小写、不替换路径分隔符。折算后必须逐字节相同。
- 用例至少覆盖：归一化（默认 registry / `library/` / `latest`）、大小写、端口、IPv4、IPv6、digest、六个转义字符、长度边界（127 / 128 / 129）、两种 CANON 模式、全部失败分支。

## 10. 部署（远端补货）

- 中转机需将 `irelay` 安装为可执行文件（如 `/usr/local/bin/irelay` 并 `chmod +x`），否则 `sh -l -c 'irelay push ...'` 会 command not found。中转机登录环境需设置与本机一致的 `DOCKER_MIRROR_REP`、`DOCKER_MIRROR_TAG_INCLUDE_HOST`、`DOCKER_MIRROR_TAG_INCLUDE_DIGEST`。

## 11. 已确认的设计决策（2026-11-27）

- **CANON 模式默认值**：`DOCKER_MIRROR_TAG_INCLUDE_HOST` 默认 `0`（不含 registry，tag 短）。已知限制见 4.3：同一 `PATH` 的不同源 registry 被视为同一镜像、共用 tag，后推覆盖先推；需要按 registry 区分时置 `1`。
- **digest 引用**：由 `DOCKER_MIRROR_TAG_INCLUDE_DIGEST` 控制，默认 `0`——`repo@sha256:X` 与 `repo[:tag]` 共用同一 MIRROR，后推覆盖先推。置 `1` 时 digest 编入 `CANON`，不同 digest 得到不同 MIRROR；编码后超过 128 时从 digest 的 hex 尾部截短（有损，不可完整还原）。

## 12. 实现前必须处理的评审项（摘要）

以下为对本文的独立评审（Oracle）结论，实现阶段必须处理：

- **运行期输出行尾**：cmd 的 `echo` 产生 CRLF，sh 产生 LF。**已定**：按平台习惯输出（`.bat` 为 CRLF，sh 为 LF），一致性以 §9 的 `\r\n`→`\n` 折算后比较为准。
- **外部命令 stdout**：`docker` / `ssh` 的 stdout 必须重定向到 stderr，否则 6 的"stdout 恰好两行"失效（ssh 补货腿会带出远端的 `IMAGE=` / `MIRROR=` 行）。
- **`DOCKER_MIRROR_REP` 判定规则**：需明确段数、是否含显式 registry、是否允许端口、大小写是否归一、何时报 `invalid DOCKER_MIRROR_REP`。
- **其他**：校验顺序、补货失败/重试耗尽的稳定错误文本、`PATH` 是否包含补出的 `library/`、64-hex 拒绝的作用域、255 长度是否包含 domain、`--help` 行为、sh 侧用 dash 执行（Git Bash 的 bash 会掩盖不兼容）。

## 13. 安装器与发布

- 三个入口：`install.sh`（POSIX sh，无 bashism）、`install.ps1`、`install.cmd`（薄封装：`powershell -NoProfile -ExecutionPolicy Bypass -File "%~dp0install.ps1" %*`）。
- 版本常量 `VERSION="0.1.2"` 置于每个安装器顶部，`--version <v>` 覆盖；版本号不得带前导 `v`（两个安装器都在任何下载前拒绝）；安装文件为 `irelay.sh` / `irelay.bat`。
- 源顺序：默认 GitHub Release 附件（`https://github.com/LQBing/irelay/releases/download/v<ver>/<file>`）优先，失败转 OSS（`https://lqbing.oss-cn-hangzhou.aliyuncs.com/irelay/<ver>/<file>`）；`--prefer-oss` 或 `IRELAY_SOURCE=oss` 反转顺序；`--source <base>` 覆盖整个列表。GitHub Release 附件地址会 302 到 `release-assets.githubusercontent.com`，故下载必须跟随重定向（curl `-L`、wget `--max-redirect=10`）；GitHub 使用 5 秒连接超时，失败立即切换下一源，其它源 10 秒连接 / 300 秒上限。GitHub 路径要求对应 `v<ver>` Release 已存在。
- 完整性：从**同一个** base 取 `SHA256SUMS`，匹配 `<hex> *<name>` 行并比对；该源缺 `SHA256SUMS` 时切换下一源；有 sums 但缺条目或哈希不符则中止；`--insecure` 跳过；`--from-file <path>` 安装本地脚本且跳过下载与校验。`SHA256SUMS` 是**发布附件**（GitHub Release 附件与 OSS 对象），仓库不提交。
- 分发字节：`.bat/.cmd/.ps1` 以 `-text` 存储工作树字节（CRLF），GitHub Release 附件与 OSS 对象都直接取 tag blob，故下载即 CRLF；`.sh` 为纯 LF。发布时一律从 `git cat-file blob v<ver>:<f>` 取字节重算并上传，保证两处来源与 tag 逐字节一致。
- 目标：Linux/macOS root → `/usr/local/bin/irelay`，非 root → `${HOME}/.local/bin/irelay`，`--bin-dir` 覆盖；`chmod 755`，先在目标目录写临时文件、`chmod`、再 `mv` 原子替换；目标目录不在 `PATH` 时只打印完整调用方式，绝不修改 `PATH` 或 profile。
- Windows：探测 `%LOCALAPPDATA%\Microsoft\WindowsApps` 可写性（建临时文件再删）；可写则装 `irelay.bat`（默认用户 `PATH` 已含，用户直接敲 `irelay`）；不可写则装到 `%LOCALAPPDATA%\Programs\irelay\irelay.bat` 并打印完整调用方式；`-Portable <dir>` 强制目录；同样写 `.tmp` 后 `Move-Item -Force` 原子替换。两种平台都不改 `PATH`/profile/注册表。
- 交互（中文）：依次询问 `DOCKER_MIRROR_REP`（必填，空则重问）、`DOCKER_TRANSPORT_SERVER_HOST`（可选，说明为中转补货用）、两个开关（默认 0）。stdin 不是终端时（如 `curl ... | sh`）改从 `/dev/tty` 读取；无终端时只有显式 `--rep=`/`--yes` 才能非交互安装。配置写完运行 `<bin> --check`，失败保留配置、打印冻结错误并退出 1。
- 配置写入：安装器**不再自己写配置**，而是调用刚安装的工具 `config init --yes --rep ... --host ... --switch-host ... --switch-digest ...`（`--reconfigure` 时加 `--force`；`--dry-run` 只打印并跳过）。因此规范格式、原子 0600 写入与“先 `--check` 校验候选文件”只有一份实现。sh 与 bat 的默认路径解析必须与工具一致，保证安装、安装后自检和 `--uninstall --purge` 指向同一个文件。重复运行默认保留配置并升级二进制；`--reconfigure` 重写配置；`--uninstall` 只删二进制，`--purge` 连同配置一起删。
- `IRELAY_CONFIG`：安装器与运行时同规则，非空即选中该路径，安装写入、卸载 `--purge` 删除、安装后 `--check` 读取都用它。安装后的 `--check` 在清空 `DOCKER_MIRROR_REP`、`DOCKER_TRANSPORT_SERVER_HOST`、`DOCKER_MIRROR_TAG_INCLUDE_HOST`、`DOCKER_MIRROR_TAG_INCLUDE_DIGEST` 的子进程中执行，确保校验的是刚写下的配置而非调用者环境。
- `release/gen-sums.sh [output]`：按固定顺序 `irelay.sh irelay.bat install.sh install.ps1 install.cmd` 生成 `sha256sum -b`（`hash *file`）+ LF 的校验和，默认写 `release/dist/SHA256SUMS`（已 gitignore），可传输出路径；相对路径按仓库根解析，与调用目录无关。
- `release/publish-oss.sh <version>`：拒绝带前导 `v`、工作树脏、缺少 `v<version>` tag；校验 `install.sh` 的 `VERSION` 与 `install.ps1` 的 `$VERSION` 均等于 `<version>`、`README.md` 含 `v<version>` 与 `/<version>/` 安装 URL；从 tag blob 断言 EOL（bat/cmd/ps1 纯 CRLF、sh 纯 LF），并用 tag blob 在临时目录重建 `SHA256SUMS`（5 条、LF、固定顺序）；最后用 `git cat-file blob` 的字节上传五个 payload → `SHA256SUMS` → `latest.txt`（保留位，安装器不使用）到 `oss://lqbing/irelay/<version>/`，打印公网 URL。不要求、也不读取任何已提交的 `SHA256SUMS`。发布顺序见 `release/README.md`。

