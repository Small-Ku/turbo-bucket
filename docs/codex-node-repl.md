# Codex `node_repl` runtime repair

`turbo/codex` ships the official native Windows package. That package does not bundle the Desktop-managed `cua_node` runtime, so a previously configured `mcp_servers.node_repl` entry can point at a Desktop runtime that has since been removed.

## Scope

`scripts/Update-CodexNodeReplRuntime.ps1` repairs only the native Desktop-generated `mcp_servers.node_repl` stanza:

- `[mcp_servers.node_repl]` with a simple quoted `command`
- `[mcp_servers.node_repl.env]` with simple quoted `NODE_REPL_NODE_MODULE_DIRS`, `NODE_REPL_NODE_PATH`, and `NODE_REPL_TRUSTED_CODE_PATHS`

The helper refuses inline tables, arrays, duplicate keys, comments or other unsupported syntax in those fields. It does not repair `cua_repl`, `codex_apps`, or unrelated MCP servers, and it does not install or bundle a Desktop runtime.
Extra paths in `NODE_REPL_TRUSTED_CODE_PATHS` are preserved.

It recognizes both Desktop-managed locations:

- `%LOCALAPPDATA%\OpenAI\Codex\runtimes\cua_node\<runtime-id>\...`
- `C:\Program Files\WindowsApps\OpenAI.Codex_<package>\app\resources\cua_node\...`

## Preview and apply

From the Turbo bucket checkout:

``` powershell
.\scripts\Update-CodexNodeReplRuntime.ps1
```

The default is a dry run. It discovers a valid Desktop `cua_node` runtime, validates the four paths and manifest, and verifies a minimal four-field stanza with `codex mcp get node_repl` using a protected temporary `CODEX_HOME`.

``` powershell
.\scripts\Update-CodexNodeReplRuntime.ps1 -Apply
```

`-Apply` checks that `config.toml` did not change during preparation, creates a timestamped `.node-repl.*.bak` file with an ACL restricted to the current user before writing its contents, and atomically replaces `config.toml` in the same directory. The temporary replacement file is also restricted before secret content is written. A matching `.sha256` sidecar records the post-repair hash.

## Restore a backup

``` powershell
.\scripts\Update-CodexNodeReplRuntime.ps1 -RestoreBackup .\config.toml.node-repl.20261226-160200-abcdef12.bak
```

The backup path is printed after a successful repair. The restore operation uses the same atomic replacement path.
Restore refuses to overwrite `config.toml` if its current hash no longer matches the recorded post-repair hash, so later unrelated edits are not discarded.

## Explicit runtime selection

If more than one valid runtime has the same manifest timestamp, select one explicitly:

``` powershell
.\scripts\Update-CodexNodeReplRuntime.ps1 -RuntimePath "$env:LOCALAPPDATA\OpenAI\Codex\runtimes\cua_node\<runtime-id>"
```

`-Architecture x64` or `-Architecture arm64` can be supplied when validating on a different architecture.
