# Claude Code parameters and project settings

`claude.ps1` passes **any** Claude Code command-line flag through and supports per-project settings.

## Passing flags and options

    claude.ps1 -Project C:\work\app -- --model sonnet --append-system-prompt "be brief" --verbose

- Everything after `--` goes to `claude` exactly as written (the arguments are written to a file, copied into the container and read by the container's entry script, so spaces and quotes survive).
- `-Prompt "<text>"` runs non-interactively (`claude -p`); edits are accepted automatically in that mode.
- `-AddDir <folder>` and `-AddDirRO <folder>`: extra folders from your PC, mounted at `/mnt/add/N` (read-write or read-only) with `--add-dir`. Separate several folders with `;` (or with commas when you call the script from an open PowerShell session; `powershell -File` passes a comma list as one string).
- `-EnvVar KEY=VALUE` (several values separated by `;`, for example `-EnvVar "A=1;B=two words"`): environment variables for Claude Code. Protected and refused: `ANTHROPIC_BASE_URL`, `ANTHROPIC_AUTH_TOKEN`, `ANTHROPIC_API_KEY`, `CLAUDE_CONFIG_DIR`, `CLAUDE_CODE_SIMPLE`, `CLAUDE_CODE_MAX_CONTEXT_TOKENS` (the context comes from the engine profile).
- `-DryRun` prints the arguments, mounts and environment keys without starting anything.
- Flags that need the internet or your desktop (`--chrome`, `--cloud`, `--desktop`, `--ide`, `--remote-control`, `--teleport`, `--plugin-url`, `--from-pr`) are reported and passed on; they are expected not to work in the offline container. Flags missing from the inventory of `claude --help` (`build\params`, made by `inventory-params.ps1`) are reported too.
- In `bare` mode Claude Code itself disables hooks, skills, MCP servers, subagents and project instruction files; use `lean` or `full` for those.

## Project settings: `.cco.json`

A file `.cco.json` in the project folder:

    {
      "mode": "lean",
      "claude_args": ["--verbose"],
      "env": { "MY_SETTING": "1" },
      "add_dirs": ["C:\\libs\\shared", { "path": "C:\\docs", "readonly": true }],
      "append_system_prompt": "Use tabs for indentation.",
      "config_volume": "project"
    }

| Key | Meaning |
|---|---|
| `mode` | `bare`, `lean` or `full` for this project |
| `claude_args` | extra Claude Code arguments (before the ones given on the command line) |
| `env` | environment variables for Claude Code |
| `add_dirs` | extra folders, as strings or `{ "path": ..., "readonly": true }` |
| `append_system_prompt` | text added to the system prompt after the mode's own text |
| `config_volume` | `shared` (default) or `project`: a separate volume for Claude Code's history and settings of this project |

Precedence: command line, then the project file, then `CCO_CLAUDE_MODE` and the defaults.

**Approval.** A project file can mount folders from your PC and add arguments, so everything except `mode` and `config_volume` needs your approval the first time: the script shows what the file asks for and you type `YES`. The approval is remembered by the file's SHA-256 (in `config/approved-projects.json`, which is git-ignored) and expires when the file changes. In non-interactive runs (`-Prompt`) those parts are ignored unless you pass `-TrustProjectConfig`. `-NoProjectConfig` ignores the file.

## Status of the Claude Code flags (from the inventory of version 2.1.299)

- **Used and tested here:** `-p/--print`, `--output-format`, `--max-turns`, `--permission-mode`, `--allowedTools`, `--tools`, `--append-system-prompt`, `--add-dir`.
- **Passed through, not individually tested:** the other flags of `claude --help` (for example `--model`, `--system-prompt`, `--settings`, `--setting-sources`, `--mcp-config`, `--resume`, `--continue`, `--session-id`, `--name`, `--verbose`, `--debug`, `--effort`, `--json-schema`, `--input-format`, `--include-partial-messages`, `--fork-session`, `--no-session-persistence`, `--worktree`, `--agents`, `--plugin-dir`). Whether a flag has an effect with a local model depends on the model (for example `--effort`, `--fallback-model`, `--max-budget-usd`).
- **Expected not to work offline:** the list above.