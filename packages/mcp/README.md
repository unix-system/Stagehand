# stagehand-mcp

The Stagehand daemon: an **MCP server** (stdio) for coding agents that drives the Stagehand plugin in Roblox
Studio, over the native plugin channel of the roblox-assistant bridge, Roblox's `StudioMCP` for headless Studios,
or an **HTTP broker** on the first free port from `127.0.0.1:45491`. Agents write declarative YAML
playtests; the daemon validates them, launches Studio test sessions (Run / Play / multiplayer), routes each
step to the right DataModel (edit, server, client N), and returns pass/fail reports with expected/actual
values and the Output logs around a failure.

See [`docs/spec.md`](../../docs/spec.md) for the playtest format and [`docs/protocol.md`](../../docs/protocol.md)
for the broker protocol.

## Install

```sh
pnpm add -D stagehand-mcp      # or: npm i -D stagehand-mcp
```

From this repo:

```sh
pnpm install
pnpm -F stagehand-mcp build    # dist/: bundle, packed plugin, schema
pnpm -F stagehand-mcp test
```

Requires Node 20+. Install the Stagehand plugin in Roblox Studio and open your place. The daemon connects when a
tool first needs Studio (`stagehand_status`), and releases its port and connections when it is idle.

## Run

```sh
npx stagehand-mcp --root .              # MCP over stdio
npx stagehand-mcp --broker-only         # broker only, for debugging plugins (curl /v1/health)
```

| Flag | Default | Meaning |
|---|---|---|
| `--root <dir>` | cwd | project dir: tests in `<root>/playtests/*.playtest.yaml`, reports in `<root>/.stagehand/runs/<ts>-<name>/` |
| `--port <n>` | `$STAGEHAND_PORT` or `45491` | start of the broker's port range (`n`..`n+9`) |
| `--place <id\|name>` | `$STAGEHAND_PLACE` | Studio to use when several are open; without it, the one that matches the project |
| `--transport <mode>` | `$STAGEHAND_TRANSPORT` or `auto` | `native`, `http` or `auto` (native, then headless, then HTTP) |
| `--idle-timeout <dur>` | `120s` | end an idle reused Studio session (`0` = never) |
| `--launch-timeout <dur>` | `90s` | how long Studio may take to start a test |
| `--release-after <dur>` | `10m` | release the port and Studio connections after this long without use (`0` = never) |

Each run writes `events.ndjson`, `result.json` and `summary.md` under `.stagehand/runs/`.

## MCP client configuration

**Claude Code**

```sh
claude mcp add stagehand -- npx stagehand-mcp --root .
```

**Cursor** (`.cursor/mcp.json`):

```json
{
  "mcpServers": {
    "stagehand": {
      "command": "npx",
      "args": ["stagehand-mcp", "--root", "."]
    }
  }
}
```

Any number of clients can run a daemon at once: each takes a port only while it uses HTTP, and asks idle daemons
for theirs when the range is full. `stagehand_status` names the holders if none can be freed.

## Tools

| Tool | Purpose |
|---|---|
| `stagehand_status` | broker, attached Studio nodes, session, active run, catalog |
| `list_actions` | actions/conditions (+ live `game.*` hooks) with params and a syntax cheat sheet |
| `inspect` | browse the live DataModel (paths, tags, attributes) to write selectors |
| `validate_test` | schema + catalog validation with line numbers, compiled plan |
| `run_steps` | run unsaved steps (ad hoc) |
| `run_test` / `run_suite` | run saved tests (by name / tag) |
| `get_run` / `tail_run` / `cancel_run` | reports, event streaming (or waiting for the end), cancellation |
| `resume_run` | answer a run that waits in a `pause` step |
| `list_tests` / `get_test` / `save_test` / `delete_test` | manage `playtests/` |
| `start_session` / `stop_session` | keep a Studio session warm / end it; `attach: true` lets roblox-assistant start the test |

Resources: `stagehand://catalog`, `stagehand://tests/{name}`, `stagehand://runs/latest`.
Prompt: `write_playtest` (inspect → draft → validate_test → run_steps → save_test).

During `run_*` calls the server sends `notifications/progress` and logging messages for every step when
the client provides a `progressToken`.

## Layout

```
src/index.ts      bin entry (flags, stdio transport)
src/daemon.ts     wiring
src/broker/       node registry, command queues and HTTP broker (docs/protocol.md); native/ and studiomcp/ transports
src/spec/         YAML/JSON loader, JSON Schema validation, catalog, selector parser, values
src/engine/       compiler (plan/segments), sessions, runner, reporter
src/store/        playtests/ and .stagehand/runs/
src/server/       MCP tools, resources, prompt
test/             vitest (fake Studio nodes over real HTTP)
```
