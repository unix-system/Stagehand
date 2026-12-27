<p align="center"><img src="docs/logo.svg" alt="Stagehand" width="160"></p>

# Stagehand

Declarative, agent-driven playtests for Roblox Studio. Write a playtest as a short YAML list of
**actions**, **waits** and **expectations**; a coding agent runs it through the `stagehand-mcp` MCP server,
and the Stagehand Studio plugin executes each step on the edit, server or client DataModel, with live
step-by-step reporting.

```yaml
name: blue-team-gun-hostile
session: { mode: play, players: 1 }
steps:
  - { do: player.setTeam,      as: p1, team: Blue }
  - { do: game.requestSpawn,   as: p1 }                       # game-defined hook
  - { wait: character.loaded,  as: p1, timeout: 10s }
  - { do: character.teleport,  as: p1, to: [120, 5, -40] }
  - { do: character.equipTool, as: p1, tool: Gun }
  - { expect: instance.hasTag, target: "@p1.character", tag: Hostile, within: 2s }
```

## Quickstart

1. Build the daemon: `pnpm install && pnpm build` (Node 20+, pnpm 10). This produces the `stagehand-mcp`
   binary at `packages/mcp/dist/index.js`.
2. Register it with your agent, from your game's project directory, e.g.
   `claude mcp add stagehand -- node /path/to/Stagehand/packages/mcp/dist/index.js`. It reaches Studio over
   the native plugin channel when the roblox-assistant bridge is installed, else over HTTP on the first free
   port from `45491`. See [docs/mcp.md](docs/mcp.md).
3. Build and install the Studio plugin: `rojo build plugin --plugin Stagehand.rbxm` (or
   `rojo build plugin -o Stagehand.rbxm` and copy it into your plugins folder). Allow localhost HTTP if
   Studio prompts. Headless Studios need no plugin. See [docs/plugin.md](docs/plugin.md).
4. Optional: expose game-defined `game.*` actions with the `hooks/` package (`StagehandHooks`); the example
   place maps it from `hooks/src` via Rojo.
5. Try the example: `rojo build examples/place -o StagehandExample.rbxl`, open it in Studio, and point the
   daemon at `--root examples` to run the playtests in `examples/playtests/`.

## Following a test

Put a `note` above each part of a test. The Stagehand Progress panel shows it while that part runs:

```yaml
  - note: A gun makes a Blue player hostile
  - { do: character.equipTool, as: p1, tool: Gun }
```

See [docs/spec.md](docs/spec.md#notes).

## Pausing for a person

A `pause` step hands the game to you in the middle of a test, for example to try what the agent changed:

```yaml
  - { pause: "Try the new dash with Q. Does the speed feel right?", as: p1, save: feedback }
```

The run waits until you press **Continue** in the Stagehand Progress panel or the banner in the game view, answer
in the chat, or make its `until` condition true. See [docs/writing-tests.md](docs/writing-tests.md#pause-for-the-user).

## Repo layout

| Path | What |
|---|---|
| `packages/mcp/` | `stagehand-mcp` (bin): MCP server, HTTP broker, engine, stores (TypeScript, vitest) |
| `plugin/` | Stagehand Studio plugin (Luau, Rojo; Lune tests in `plugin/tests/`) |
| `hooks/` | `StagehandHooks` package for game-defined `game.*` actions |
| `tools/` | Lune scripts (`gen-catalog.luau` regenerates/checks `schema/catalog.json`) |
| `schema/` | `catalog.json`, `playtest.schema.json` (shared contracts) |
| `examples/place/` | Sample Rojo place (teams, spawns, gun tool, hook bindings) |
| `examples/playtests/` | Sample `*.playtest.yaml` files |
| `docs/` | Documentation |

## Docs

Visit the [Stagehand documentation site](https://unix-system.github.io/Stagehand/) for the quickstart,
guides, and searchable action reference.

To work on the site locally, run `pnpm docs:dev`. Use `pnpm docs:test` and `pnpm docs:build`
to validate it, then `pnpm docs:preview` to preview the production build. Reference pages are
generated from `schema/catalog.json`; edit the catalog's source metadata rather than generated pages.

- [Writing tests](docs/writing-tests.md)
- [MCP server and tools](docs/mcp.md)
- [Studio plugin](docs/plugin.md)
- [Playtest spec](docs/spec.md)
- [Broker ↔ node protocol](docs/protocol.md)
- [Architecture](docs/architecture.md)
- [Implementation brief](docs/implementation-brief.md)

MIT licensed.
