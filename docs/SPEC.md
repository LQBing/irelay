# irelay — 规格摘要

## 目的

单文件 Docker 镜像中转工具：在不能直连外网的机器与可联网的中转机之间，经中转仓库搬运镜像（pull → retag → push），避免重复推送。

## CLI

- `irelay push <REF>`：`docker pull REF` → `docker tag REF MIRROR` → `docker push MIRROR`。
- `irelay pull <REF>`：`docker pull MIRROR` → `docker tag MIRROR <name:tag>`；失败时 SSH 到中转机补货后重试。（`docker tag` 的目标只能是 `name[:tag]`，不能是 digest 引用；digest 引用回填为对应的 `name:tag`。）
- `irelay --check`：按 push/pull 完全相同的规则解析环境变量与配置文件，校验两个开关取值和 `DOCKER_MIRROR_REP` 语法；不接收 `REF`、不调用 `docker`。成功时 stdout 恰好为 `OK\n`、stderr 为空、退出 0；失败时 stdout 为空、输出既有冻结消息、退出 1。用法行（frozen usage）保持不变。

## 环境变量

- 必填 `DOCKER_MIRROR_REP`：中转仓库，必须带显式 registry，形如 `<registry>/<ns>/<image>`，不含 tag / digest。
- 可选 `DOCKER_TRANSPORT_SERVER_HOST`：中转机地址，仅 `pull` 失败时使用。
- 可选 `DOCKER_MIRROR_TAG_INCLUDE_HOST`：`0`（默认）或 `1`；`0` 时 `CANON` 不含 registry，`1` 时含。其他取值按用法错误处理，退出 1。
- 可选 `DOCKER_MIRROR_TAG_INCLUDE_DIGEST`：`0`（默认）或 `1`；`0` 时 `CANON` 不含 digest；`1` 时仅在输入 REF 自带 `@` 的情况下编入 digest（见中转 tag 一节）。其他取值按用法错误处理，退出 1。

## 配置文件

- 每个设置的解析优先级：**非空环境变量 > 配置文件 > 默认值**。环境变量为**空**视同未设置（落到配置文件，再到默认值）；因此无配置文件时行为与旧版完全一致。
- 路径：
  - `irelay.sh`：`${XDG_CONFIG_HOME:-$HOME/.config}/irelay/config`；该路径不存在时回退到 `$HOME/.irelay/config`。
  - `irelay.bat`：`%APPDATA%\irelay\config`。
  - 覆盖：环境变量 `IRELAY_CONFIG` 非空时**只**使用该文件，不再查询默认路径（测试用）。
- 格式：每行一个 `KEY=VALUE`，在**第一个** `=` 处分割（值内可含 `=`）；忽略空行和首个非空格字符为 `#` 的行；键和值两端去掉 ASCII 空格；容忍 CRLF（去行尾 CR）；无 `=` 的行忽略。
- 仅识别四个键：`DOCKER_MIRROR_REP`、`DOCKER_TRANSPORT_SERVER_HOST`、`DOCKER_MIRROR_TAG_INCLUDE_HOST`、`DOCKER_MIRROR_TAG_INCLUDE_DIGEST`。未知键静默忽略（不新增 stderr 输出）。
- 配置文件**从不** source / eval，两种实现都按行解析。
- 安装器遵循同一优先级：非空 `IRELAY_CONFIG` 选中安装、卸载（`--purge`）与安装后自检共用的路径。安装后的自检在清除四个 `DOCKER_*` 环境变量的子进程中运行，避免调用者环境掩盖写坏的配置。
- 配置文件存在但不可读（例如路径是目录）→ 退出 1，冻结消息：`irelay: cannot read config: <path>`。文件不存在不是错误。
- 配置值走与环境变量**相同**的校验，复用既有冻结消息（例如配置中的非法开关输出 `irelay: invalid DOCKER_MIRROR_TAG_INCLUDE_HOST: <value>`）。

## 引用解析（基于 Docker `distribution/reference`；digest 仅限 `sha256`）

- 仓库路径（namespace/image）**必须全小写**；registry host 大小写不敏感；tag 大小写敏感且允许大写。
- 默认 registry `docker.io`；**仅在 docker.io 下**的单段名补 `library/`（其他 registry 的单段名不补）；缺 tag 补 `latest`。
- 支持 registry 端口、多级 namespace、IPv6（`[::1]:5000/...`）。
- 拒绝：大写仓库名、空段、非法分隔符、端口非纯数字（Docker 只要求 `:[0-9]+`，不校验端口范围）等。
- digest 仅接受 `sha256:`，hex 必须 64 位；hex 大小写不敏感、统一归一为小写；其他算法视为非法引用。

## 中转 tag（默认无哈希）

- `CANON` = 主体（`path:tag`，`DOCKER_MIRROR_TAG_INCLUDE_HOST=0` 默认；`name:tag`，`=1`）＋ 可选 digest（**仅当输入 REF 自带 `@`** 且 `DOCKER_MIRROR_TAG_INCLUDE_DIGEST=1` 时追加 `@sha256:<hex>`），再对整体做可逆转义（编码规则见 `docs/irelay-design.md`）。
- `MIRROR = REP:<转义后的 CANON>`。
- digest 处理：`DOCKER_MIRROR_TAG_INCLUDE_DIGEST=0`（默认）时 pull 按原引用取对应 image、retag 忽略哈希，**不同 digest 的同名镜像共用同一 `MIRROR`，后推覆盖先推**；`=1` 且输入自带 `@` 时 digest 编入 `CANON`，不同 digest 得到不同 `MIRROR`；`=1` 但输入不带 `@` 时不追加 digest（不额外调用 docker 解析 digest）。
- 注意：`DOCKER_MIRROR_TAG_INCLUDE_DIGEST=1` 时，同一镜像的"带 digest"与"不带 digest"引用会生成**两个不同的 `MIRROR`**；请在同一条链路上统一使用带 digest 的引用。
- 效果：可去重；未截短时可逆。`DOCKER_MIRROR_TAG_INCLUDE_HOST=0` 时 CANON 不含 registry，**不同 registry 的同 path 会共用同一 tag**（后推覆盖先推）；置 `=1` 后按 registry 区分。
- 编码后的 tag 超过 128 字符：`DOCKER_MIRROR_TAG_INCLUDE_DIGEST=0` 时报 `mirror tag too long`；`=1` 时从 digest 的 hex 尾部截短至恰好 128，但**至少保留 12 位 hex**（48 bit），放不下则报 `mirror tag too long`。截短后 digest 不可完整还原。上限来自容器 tag 语法 `[\w][\w.-]{0,127}`，不是 repository name 的 255。

## 行为与退出码

- push 三步任一失败即停，退出 1；成功 0。
- pull：先 pull MIRROR；失败且有 HOST → `ssh HOST "sh -l -c 'irelay push <REF>'"`（忽略 ssh 退出码）→ **重试一次**；成功则 tag 回 `<name:tag>`（digest 引用回填为对应 tag）。补货与重试各恰好一次，不得循环。
- 远端使用其自身登录环境的变量；中转机的 `DOCKER_MIRROR_REP`、`DOCKER_MIRROR_TAG_INCLUDE_HOST`、`DOCKER_MIRROR_TAG_INCLUDE_DIGEST` 必须与本机一致；relay 命令禁止 `export`。两端不一致时表现为"未命中 → 补货 → 仍未命中 → 退出 1"，不得静默成功。
- 受控失败统一退出 1；用法错误（缺失/未知子命令、参数个数不为 1、`DOCKER_MIRROR_TAG_INCLUDE_HOST` 或 `DOCKER_MIRROR_TAG_INCLUDE_DIGEST` 取值非法）退出 1，且不调用 `docker`。
- stdout 仅在成功时输出两行：`IMAGE=<输入引用的规范化形式>`（`<domain>/<path>:<tag>`；输入自带 digest 时追加 `@sha256:<hex>`；缺省 tag 为 `latest`）与 `MIRROR=<完整镜像引用 REP:tag>`（tag 可能因截短而短于完整转义结果）；其余进度与错误一律走 stderr。

## 平台

- `irelay.sh`：POSIX sh / dash（Ubuntu 的 `/bin/sh` 即 dash，禁止 bashism 与 GNU 扩展），LF 行尾。
- `irelay.bat`：Windows cmd，CRLF 行尾；所有外部命令参数加引号。
- 两者解析结果、成功输出的两行（`IMAGE`、`MIRROR`）、退出码必须一致。
