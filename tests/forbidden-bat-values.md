# Values deliberately kept out of `tests/cases.tsv`

`tests/cases.tsv` drives **both** implementations with a single set of
expectations, and `tests/run.mjs` requires `impl=both` rows to be byte-equal
after `\r\n` → `\n`. A value belongs here — not in the table — when either

* the Windows `cmd` argv splitter cannot deliver it to `irelay.bat` unchanged,
  so the two legs diverge (exit code and/or text), or
* the harness's own argv grammar cannot carry it (an empty token, a space),
  independent of either implementation.

Every value below was measured with the same spawn shape the harness uses
(`wsl -e dash` through a generated LF launcher for the `sh` leg; `cmd.exe /c
irelay.bat push <REF>` with the isolated environment and the recording shims in
`tests/shim/` for the `bat` leg). The hard invariants of `docs/SPEC.md`
§行为与退出码 were checked in every case: **zero bytes on stdout**, **no
`docker` call** (the per-leg `DOCKER_LOG` was never created), and a non-zero
exit. Only the exit code / message differ where noted.

| REF value | `irelay.sh` (dash) | `irelay.bat` (cmd) | Why it is not a table row |
| --- | --- | --- | --- |
| `a"b:1` (literal double quote) | exit **1**, `irelay: invalid reference: a"b:1`, 0-byte stdout, no docker | exit **255**, `The syntax of the command is incorrect.`, 0-byte stdout, no docker | `"` is structural to `cmd`'s argv splitter: it cannot be handed to `irelay.bat` as a literal byte. `irelay.bat` re-parses its own arguments (`%~1` / `%1`), so the embedded quote tears the command line apart and `cmd` fails before the script's own frozen message. Exit codes diverge (255 vs 1). **Cannot be expressed by the cmd argv splitter; belongs here, not in the table.** |
| `%PATH%:1` (cmd variable expansion) | exit **1**, `irelay: invalid reference: %PATH%:1` | exit **1**, `irelay: usage: irelay push <REF> \| irelay pull <REF>` | Before `irelay.bat` runs, `cmd` expands `%PATH%` to the ambient path, which injects spaces/`;` and changes the argument count. The script never sees the literal value, so the frozen message cannot match the `sh` leg. **Cannot be expressed by the cmd argv splitter faithfully.** |
| *(empty)* — `irelay push ""` | exit **1**, `irelay: invalid reference: ` (trailing space, then LF) | exit **1**, `irelay: invalid reference: ` (then CRLF) | The two legs *agree* (byte-equal after `\r\n`→`\n`), but `tests/run.mjs` splits `argv` on spaces and drops empty tokens, so an empty argument cannot be a row. This is the empty-REF proof required by the todo: both implementations reject it with the frozen `invalid reference` message, zero-byte stdout and **no docker call**; it is simply proven here by direct invocation instead of a table row. `tests/run.mjs` is frozen, so the row cannot be added without weakening the harness contract. |
| `a b:1` (embedded space) | exit **1**, `irelay: invalid reference: a b:1` | exit **1**, `irelay: invalid reference: a b:1` | The harness contract in `tests/run.mjs` states "no test value may contain a space" (argv/env cells are space-separated). The value is otherwise a clean, non-divergent rejection (zero-byte stdout, no docker), but it cannot be carried by the table grammar. |

## Config-file / environment values containing `%` or a literal `"`

Distinct from the REF values in the table above, a **configuration-file value**
or **environment value** (one of the four settings, realistically
`DOCKER_TRANSPORT_SERVER_HOST`) that contains a `%` or a literal `"` cannot be
carried reliably into `irelay.bat`:

* **Observed behaviour.** `irelay.sh` (dash) accepts and uses such a value
  verbatim — its config parser reads `KEY=VALUE` literally and never `eval`s it,
  so e.g. a host like `user@host%20example` or a value with an embedded `"`
  reaches the `docker`/`ssh` call unchanged. `irelay.bat` does not: the value
  round-trips through `cmd`'s parser and the two legs diverge.
* **Reason.** `irelay.bat` surfaces the value through `set`/`call` and `%VAR%`
  expansion. `cmd` re-parses the substituted text, so `%` starts a variable
  reference and a `"` toggles quoting — there is no batch-level way to hand such
  bytes to the child `docker` invocation unexpanded.
* **This is a documented platform limitation of `cmd`, not a parity gap.** The
  supported reference/path grammar in `docs/SPEC.md` never contains `%` or `"`,
  so no supported input is affected, and we do not intend to make the batch leg
  accept these bytes. No `tests/cases.tsv` row was added: the harness cannot
  express them for the `bat` leg without diverging by construction.

## Notes

- The literal-double-quote row is the important one: it is a **real
  divergence** (255 vs 1) with the hard invariants still holding, caused by the
  `cmd` argument splitter rather than by `irelay.bat`'s logic. It is not a bug
  to "fix" by changing the frozen message, and it is not a legal reference in
  any case (`"` is outside every grammar in `docs/SPEC.md` §引用解析).
- Everything else the todo asked for (length 127/128/129, the 12/11-hex
  truncation floor, the four HOST×DIGEST combinations, an empty-but-set mode
  variable, uppercase-hex digests, IPv6+port, `host:port/path`, uppercase tags,
  IPv4, NAME > 255, `--help`/`-h`, the two-fault ordering rows and duplicate
  push idempotence) is a normal `impl=both` row in `tests/cases.tsv`.

- tests/run.mjs now also injects a per-case IRELAY_CONFIG fixture. Rows whose expectations embed a fixture path (for example the cannot-read-config message with @CFGDIR@) are inherently platform-specific (a WSL /mnt path vs a Windows drive path), so the runner verifies them per leg and skips the cross-leg byte comparison for those rows only; every other row stays byte-equal after CRLF folding.
