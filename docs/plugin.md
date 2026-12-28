# Studio plugin

The Stagehand plugin creates a node in each Studio DataModel. Each node receives commands from the local `stagehand-mcp` daemon.
It uses the native Studio channel if the roblox-assistant bridge is available, and HTTP if it is not. See [Transports](#transports).
Install the plugin once. The daemon then uses it to start sessions and run test steps.

## Install

**From a release:** download `Stagehand.rbxm` from a GitHub release or the latest CI artifact.
Copy the file into the local plugins folder:

| OS | Folder |
|---|---|
| Windows | `%LOCALAPPDATA%\Roblox\Plugins` |
| macOS | `~/Documents/Roblox/Plugins` |

To find this folder in Studio, select **Plugins → Plugins Folder**. After you copy the file, restart Studio or reopen the place.

**From source** (needs [Rojo](https://rojo.space) 7.x; the plugin has no Wally dependencies):

```sh
rojo build plugin --plugin Stagehand.rbxm      # builds straight into the Studio plugins folder
# or: rojo build plugin -o Stagehand.rbxm      # then copy it manually
```

The **Stagehand** toolbar button opens the dock widget. The widget contains the test list, run button, logs, and last result.

## HTTP permission prompt

This section applies to the HTTP transport. The plugin connects to `http://127.0.0.1:45491`–`45500`.
The `Stagehand.Port` plugin setting and `STAGEHAND_PORT` daemon variable change the range start.
Studio asks for permission to access `127.0.0.1`. Select **Allow**.
This permission applies to the plugin and host. It does not depend on `HttpService.HttpEnabled` in Game Settings.

If access was denied, open **Plugins → Manage Plugins → Stagehand → (edit permissions)**.
Give the plugin permission to connect to `127.0.0.1`.
Studio can request this permission again when a server or client node first connects. Give permission in that window also.

Each MCP client runs a daemon. A daemon takes the next available port only when a tool needs Studio, and releases it when it is idle.
Edit nodes attach to each daemon, so every daemon sees open Studio instances. See [port allocation](protocol.md#port-allocation).
Test server and client nodes connect only to the daemon that started their session.
Studio runs one test at a time. A new launch fails until the current test ends.

## Transports {#transports}

| Setting `Stagehand.Transport` | Behavior |
|---|---|
| `auto` (default) | Native when the roblox-assistant bridge observer registers the plugin's channel endpoint in 6 s or less, otherwise HTTP. Decided once per plugin load. |
| `native` | Plugin channel only. The plugin makes **no** HTTP request (no health scan, attach, poll, event flush or result POST) and no permission prompt appears. If the observer never registers, the dock says so and nothing else is attempted. |
| `http` | The behavior described in "HTTP permission prompt". |

Native needs Windows Studio 0.746.0.7461264 with the bridge package installed (close Studio, run
`assistant_bridge/tools/install-bridge.ps1`, restart) and a daemon started with `--transport native` or `auto`
(the default). A daemon in WSL also needs Node.js on Windows. In native mode the Edit DataModel owns one channel session per daemon and relays the server and client DataModels
of a test over `PluginConnectionService`; those DataModels need no HTTP access at all. Run mode on that build spawns
a real server plugin peer and no client peers: the peer is preferred, and the in-process server node (used where Run
simulates inside the edit DataModel) is only started when the Edit DataModel positively reports the Run state, and
is retired if a real server peer attaches. The dock shows `Native: …` instead of the scanned port range.

In `auto` mode, the daemon looks for native Studio instances first. It opens its HTTP port only if it finds no suitable one, or as a fallback for a test.

The channel is a trusted-local transport: any installed plugin could impersonate Stagehand's endpoint. See the
bridge's `STAGEHAND_TRANSPORT.md` and [protocol.md](protocol.md#native-transport).

## Headless Studio {#headless-studio}

A headless Studio does not load plugins. The daemon thus injects the plugin's node through `StudioMCP`, which Roblox installs with Studio.
You do not install or configure anything. Open the place headless, for example with the `studio_workspace` tool of roblox-assistant (`backend: headless`).
The daemon uses a headless Studio in two cases:

- The place matches the project: the place ID or name agrees with the project folder or its `*.project.json` files.
- You select it with the `place` argument of a tool, or with `--place`.

All steps operate, including `gui.*`, `input.*`, and game hooks. These limits apply:

- Studio permits one player, so multiplayer tests need a normal Studio window.
- There are no widgets. Stagehand skips `pause` steps.

See [the protocol](protocol.md#headless-transport) for the details.

## How nodes map to DataModels

Studio loads plugins in each DataModel. One plugin installation can thus create multiple nodes:

| DataModel | Node role | Detected by | What runs there |
|---|---|---|---|
| Edit (the place you have open) | `edit` | `RunService:IsEdit()` | `edit`-mode steps, `inspect`, launching/ending sessions |
| Test server (Run, Play, Multiplayer) | `server` | `RunService:IsServer()` | server-context steps (the default for most actions/conditions), `EndTest` |
| Each test client (Play: 1, Multiplayer: 2–8) | `client` | `RunService:IsClient()` | client-context steps (`gui.*`, `input.*`, `remote.fire`), with `playerIndex` = actor `pN` |

The edit node writes the session ID to `Stagehand.Session`.
It also passes the ID in test arguments through `StudioTestService` when it calls the selected `Execute*Async` method.
Server and client nodes use this ID to attach to the session.
A node without a session ID attaches as an **orphan**. Stagehand does not send test steps to orphan nodes.
See [protocol.md](protocol.md) for communication details and [writing-tests.md](writing-tests.md) for context selection.

## Input visualization {#input-visualisation}

Each client window shows its `VirtualInput` actions. Play has one client window; multiplayer has one per player.
The `plugin/src/UI/InputOverlay.luau` module draws these indicators in the `StagehandInput` ScreenGui:

- **Cursor:** a 128-pixel arrow uses `rbxasset://textures/Cursors/KeyboardMouse/ArrowFarCursor.png`, shown at twice its normal size. Its tip follows `SendMousePosition`, with a blue dot below it. The arrow dims after one second without input. It disappears after five seconds.
- **Motion trail:** `input.click` and position-based `input.mouseMove` move the cursor along a short Bézier curve. The curve offset is 3–7% of the straight-line distance and alternates sides. Each trail segment fades after 0.5 seconds. Delta-based movement uses the raw delta without this curve.

  Movement starts at the current mouse position if it is inside the viewport and below the top bar. Otherwise, it starts at the viewport center. Stagehand skips intermediate samples that CoreGui rejects. The cursor must be able to reach the target position.
- **Click pulse:** each press shows a ring and disc that expand from 10 to 96 pixels. Left clicks use blue, right clicks use amber, and middle clicks use gray. The arrow moves inward on a press. A static ring stays until release.
- **Key strip:** `input.key` and `input.move` show pressed keys at the bottom center. Indicators stay for 0.6 seconds after release. The `input.text` indicator shows the entered text for one second.

The overlay uses `CoreGui` as its parent. If that operation fails, it uses the local player's `PlayerGui`.
Elements have `Active = false`. The ScreenGui has `IgnoreGuiInset = true`, so positions use the same screen coordinates as `VirtualInput`.
The overlay does not intercept input. GUI actions ignore it unless it uses the PlayerGui alternative.
For CoreGui-related click errors, set `INPUT_VISUALS = false` and repeat the test.

To disable these indicators, set `INPUT_VISUALS = false` in `plugin/src/Config.luau`. This option is not a runtime setting.
The `MOUSE_SPEED_PX_S` constant controls cursor speed, with a default of 4000.
Stagehand limits movement duration to 0.06–0.22 seconds for all distances.

A cursor movement uses at most 24 position samples over 0.22 seconds.
Samples above 60 Hz share a frame. A press and release follow in one frame.
At 60 fps, a click adds at most 0.25 seconds to a step. A slower background window can increase this duration.
If the overlay cannot show an indicator, the test step continues. The node gives one warning per DataModel.

## Progress widget

The daemon sends progress snapshots to the **Stagehand Progress** dock widget.
The widget code is in `plugin/src/UI/Progress.luau`. The layout code is in `UI/ProgressModel.luau`.
In the edit window, the widget opens when a session starts. It shows **Starting session** until a snapshot arrives.
Dock the widget at the required position. Studio restores that position for later tests.

Studio gives each test window its own copy of the widget and hides it. With the native transport, the daemon shows this copy when the test starts.
It docks the copy at the position of the edit widget. In a multiplayer test, it does this in each client window.
The daemon does this once per test window. If you close the widget, it stays closed for that test.
With the HTTP transport, select **Progress** in the client window's Stagehand toolbar.

- **Header:** shows the run name, status, progress bar, step number, and run time. A client window also shows **YOU ARE P1**.
- **Testing card:** shows the [note](spec.md#notes) of the active step, which says what the test examines now. After a failure, it shows the note of the failed step.
- **Steps:** one list in the order of the test. The active step stays near the top. Earlier and later steps fold into one row each. Select the row to open it.
- **Players:** the tag at the right shows the player that the step is about. In a client window, **YOU** marks the steps of its player. **SERVER** marks steps without a player.
- **Parallel steps:** branches of a `parallel` step are next to each other in columns. A finished branch shows which branch it waits for. Below the columns, the list continues.
- **Timed waits:** a `wait: 8s` step is a line across the list with a countdown, for example `waiting… (6s)`.
- **Times:** the widget shows a time for steps of 0.1 seconds or more. It turns amber and shows the time limit after 75% of the limit.
- **After the run:** a test with notes shows one row per note with its result, and the failed steps. Select a row to see its steps.
- **Short panels:** a panel with little height shows the header in one line, so that the note and the active step stay visible. Each column of a `parallel` step then takes one line.
- **Titles:** the widget shows the step's `label` value, or a plain-English title. Lua steps without labels show their code. Add a label to each Lua step.

If you scroll or open a row, the list does not follow the test for eight seconds.

### Pauses {#pauses}

When the run waits in a [`pause` step](spec.md#pause), the widget shows **YOUR TURN** with the message, the remaining time, and these buttons:

| Button | Result |
|---|---|
| **Continue** | the run continues. The shortcut in the banner is Ctrl+Enter |
| **Report a problem** | the step fails with your note as the reason |
| **Stop run** | Stagehand cancels the run |

You can write a note before you select a button. The agent reads the note in the report.
The client window also shows the message in a banner at the top of the game view, so you do not need the widget.
Select **Hide** to make the banner small while you play.
In a multiplayer test, only the window of the step's player shows the banner. The other widgets show the player's number in the title.

## Phase 0 spike checklist

In Studio, make sure that plugins load in simulated client DataModels.
Record the results in the [Phase 0 checklist](https://github.com/unix-system/Stagehand/blob/main/docs/architecture.md#phase-0-spike-checklist).
If client nodes do not load, Stagehand uses an injected client runtime with the same protocol.

## Troubleshooting

**Daemon not found** (the widget shows *disconnected* or `stagehand_status` lists no nodes)

1. Make sure that the MCP client runs `stagehand-mcp`. Call `stagehand_status`: the daemon connects only when a tool needs Studio.
2. Examine the daemon's `STAGEHAND_PORT` and the plugin's `Stagehand.Port` settings.
3. Examine localhost access permissions.
4. Read `broker.error` in `stagehand_status`. If all ports are in use, it names the project of each daemon that holds one.
5. If needed, select an available port range for both the daemon and plugin.
6. Run `curl http://127.0.0.1:45491/v1/health` to examine the broker.

**Session does not start** (`launching` persists or a step reports `SESSION_ERROR`)

1. Find Studio dialogs that need a response.
2. If Stagehand marks nodes `orphan`, stop the test. Start it again through the MCP tool instead of F5.
3. Use `stop_session` or Studio's **Stop** button. The daemon also ends sessions after 120 seconds without activity.
4. During investigation, set `session.reuse: false`.

**Test windows stay open**

The daemon tries the edit node if `EndTest` does not finish before the time limit.
If windows stay open, select **Stop** in Studio or close the client windows. The next run starts a new session.

**Multiplayer windows receive keyboard focus**

Client windows receive focus when they open. `VirtualInput` actions target the selected client and do not depend on operating-system focus.
Do not type in Studio while a multiplayer session starts.
Keep `session.reuse: true` to open windows once per suite. Use `run_suite { tag: "multiplayer" }` to group multiplayer tests.

**`UNKNOWN_ACTION game.*`**

The hook is not registered, or the hooks package is missing.
The sample place maps `hooks/src` to `ReplicatedStorage.Packages.StagehandHooks` with Rojo.
During an active session, run `list_actions { namespace: "game" }` to list available hooks.
