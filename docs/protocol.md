# Broker ↔ node protocol (v1)

The `stagehand-mcp` daemon runs an HTTP **broker**. Each plugin instance is a **node**, with one instance per DataModel.
Nodes attach to the broker, request commands, send results, and report events.

| Item | Value |
|---|---|
| Base URL | `http://127.0.0.1:<port>/v1` |
| Port | range `45491`–`45500`: the daemon binds the first free port in it when a tool needs Studio and native found none (`--port` / `STAGEHAND_PORT` move the range start); the edit node attaches to every live daemon in the range (plugin setting `Stagehand.Port` moves its range start); server/client nodes attach only to the daemon that launched them (see "Multiple daemons and Studio instances") |
| Bind | `127.0.0.1` only |
| Encoding | JSON, UTF-8, `Content-Type: application/json` |
| `protocolVersion` | `1` (broker rejects a mismatch with `400 BAD_REQUEST`) |
| Long-poll | 25 000 ms |
| Event flush | every 50 ms, and immediately on any `step.passed/failed/skipped` |
| Daemon-side step timeout | node `timeoutMs` (or `withinMs`) + 2 000 ms |

## Endpoints

| Method + path | Direction | Success | Errors |
|---|---|---|---|
| `POST /v1/attach` | node → broker | `200` attach response | `400` |
| `GET /v1/poll?node=<nodeId>[&wait=<ms>]` | node → broker | `200 {command}` or `204` after 25 s (or `wait` ms) | `410` unknown node → re-attach |
| `POST /v1/result` | node → broker | `200 {ok:true}` | `200` also for an identical retry of an accepted result (receipt kept 30 s, 256 per node); `404 BAD_REQUEST` unknown or expired commandId (late result after a daemon timeout/cancel; the node ignores it); `409 BAD_REQUEST` same commandId with different contents (first result is kept); `410` |
| `POST /v1/events` | node → broker | `200 {ack:<lastSeq>}` | `410` |
| `GET /v1/health` | anyone | `200` health | — |
| `POST /v1/yield` | another daemon | `200 {released}`; with `true` the broker closes its listener after the answer | — |

All non-2xx bodies are `{ "error": ErrorObject }`.

## Node roles and sessionId

| Role | Detected by | `sessionId` source |
|---|---|---|
| `edit` | `RunService:IsEdit()` | always `null` |
| `server` | `RunService:IsServer()` and not edit | 1. `StudioTestService:GetTestArgs().stagehand.sessionId`  2. `plugin:GetSetting("Stagehand.Session")`  3. `null` |
| `client` | `RunService:IsClient()` and not edit | same as server |

Before `Execute*Async`, the edit node stores the session ID in `Stagehand.Session` and the daemon's port in `Stagehand.SessionPort`.
It clears these settings on `end_session`.
A server or client node can attach without a session ID. The broker marks it `orphan` and sends no test steps.

## Multiple daemons and Studio instances {#several-daemons-and-studios}

Each MCP client runs a separate daemon. Multiple Studio windows can connect to these daemons.

- A daemon selects the first available port in `45491`–`45500`. It reports the port in `stagehand_status` and `health`. It skips ports used by other processes.
- A daemon holds no port and no Studio connection until a tool needs Studio. It looks for native links first. It opens the HTTP broker when no suitable Studio has one, and before each native launch (test peers fall back to HTTP). See [Port allocation](#port-allocation).
- The edit plugin keeps one node per port in the range. Each node retries attachment with backoff. Thus, every daemon can see every open Studio instance.
- To select a Studio, use the `place` argument of a tool, `--place`, or `STAGEHAND_PLACE`. The value is a place ID or a case-insensitive part of a place name. The daemon never replaces a selected place with a different open Studio.
- Without a selection, the daemon prefers the Studio that matches the project. It compares the place ID and name with the project folder and its `*.project.json` files (`placeId`, `servePlaceIds`, `name`). Without a match, it uses the most recently attached edit node. Status lists all edit nodes.
- The test arguments contain the launching daemon's port. Server and client nodes connect only to that port. They use `Stagehand.SessionPort` if the arguments are unavailable. A different daemon cannot see or stop these nodes. Studio rejects a new launch with `SESSION_ERROR` while a test is active. The edit node first waits up to 10 seconds for the previous test to stop.
- A restarted daemon can reuse its previous port. A remaining session then reattaches as an untracked session. Before a new launch, the daemon sends `end_session` to its server node. It waits up to 20 seconds for `session.ended`. The edit node's `RunService:Stop()` ends only Run mode. Play and multiplayer use separate DataModels.
- Every edit node in that Studio instance reports `session.ended`. Daemons ignore sessions that they do not own.

### Port allocation {#port-allocation}

1. The daemon tries each port of the range in order and keeps the first one that it can bind.
2. If all ports are in use, it reads `/v1/health` on each port. A daemon that can release its port reports `idleMs`.
3. It sends `POST /v1/yield` to these daemons, longest idle time first. A daemon answers `{ "released": true }` after 60 seconds without use, if it has no session and no run. It then closes its listener and detaches its HTTP nodes.
4. If no daemon releases a port, `stagehand_status` lists the owner of each port.

A daemon with a native link closes an unused HTTP port after 60 seconds. After 10 minutes without use (`--release-after`), a daemon releases its port and its Studio connections.
The next tool that needs Studio opens them again. A daemon of an older version has no `idleMs`. It keeps its port until it stops.

## Attach

Request:

```json
{
  "protocolVersion": 1,
  "role": "client",
  "placeId": 1234567890,
  "placeName": "Example Place",
  "sessionId": "s_01J9Z4K2",
  "playerName": "Player1",
  "userId": -1,
  "playerIndex": null,
  "pluginVersion": "0.1.0",
  "transport": "http",
  "instanceId": "9f3a1c2e-41b07d55"
}
```

| Field | Type | Notes |
|---|---|---|
| `role` | `"edit" \| "server" \| "client"` | |
| `placeId` | integer | `game.PlaceId` (0 for unpublished) |
| `placeName` | string | `game.Name` |
| `sessionId` | string \| null | see table above |
| `playerName` | string \| null | client only (`Players.LocalPlayer.Name`); null for edit/server |
| `userId` | integer \| null | client only; Studio test users are negative |
| `playerIndex` | null | always null from nodes; the broker assigns it |
| `pluginVersion` | string | semver |
| `transport` | `"http" \| "remote" \| "native" \| "studiomcp"` | `remote` = client node relayed through the server node (play clients cannot use HttpService); `native` = [plugin channel](#native-transport); `studiomcp` = [headless Studio](#headless-transport) |
| `instanceId` | string, optional | random per plugin Node, stable across its re-attaches |

Response:

```json
{ "nodeId": "n_7", "playerIndex": 1, "pollTimeoutMs": 25000, "eventFlushMs": 50, "brokerVersion": "0.1.0" }
```

Attachment with the same `instanceId` replaces the previous node and preserves its `playerIndex`.
Without `instanceId`, matching uses `{role, sessionId, userId}` or `{role:"edit", placeId}`.
The broker cancels the old node's queued commands with `CANCELLED`.
The `instanceId` field distinguishes unpublished places, which all have `placeId` 0.

### playerIndex assignment

1. Client nodes receive `playerIndex` 1..N in **attach order** in a session.
2. When the server node emits `session.ready {players:[…]}` (order of `Players:GetPlayers()`), the broker
   **re-numbers** clients so that `playerIndex = i` ⇔ `players[i-1].userId` (match by userId, then name).
3. The daemon sends `run_segment` only after `session.ready` and after all N clients attach.
   Nodes read their final index from `run_segment.steps[].actor.playerIndex`; they never need to store it.

### Actor → node resolution (done by the daemon at compile/dispatch time)

| Step context | Target node | Actor meaning on the node |
|---|---|---|
| `client` | client node with `{sessionId, playerIndex: actor.playerIndex}`; no actor → p1; players=0 → compile error | `Players.LocalPlayer` |
| `server` | the session's server node | `Player` whose userId = `session.ready.players[playerIndex-1].userId` |
| `edit` | edit node with matching `placeId` | none (actor ignored) |

## Poll and commands

```http
GET /v1/poll?node=n_7
GET /v1/poll?node=n_7&wait=0
```

The optional `wait` value limits how long the broker holds a poll request open. Its unit is milliseconds.
The broker limits the value to `[0, pollTimeoutMs]`. The default is `pollTimeoutMs`.
With `wait=0`, a queued command returns `200` immediately. Otherwise, the response is `204`.

**Session nodes use short polling.** Studio limits simultaneous HttpService requests from a game server.
During tests, long polls from the server and relayed clients caused delays in other requests. Commands reached clients a few seconds late.
Server and client nodes thus use `wait=0`.
They poll immediately after a command, then every 100 ms for three seconds after the last command or result.
When idle, they poll every 750 ms.
The game server also limits HttpService to 500 requests per minute. Three nodes at 10 polls per second exhausted this limit in approximately 20 seconds.
A throttled request can fail like a connection loss. Nodes preserve their IDs through poll failures.
They reattach after 30 seconds of continuous failure or an HTTP `410` response.
Reattachment fails the old node's active commands with `SESSION_ERROR`.

**Edit nodes use long polling only when they are active.** Studio limits simultaneous HTTP requests for all
of its DataModels together. Each running daemon has one edit node, and each long poll holds a request for up
to 25 seconds. With seven daemons, other requests waited 10 to 25 seconds in Studio before Studio sent them.
Thus, an edit node uses long polling for 30 seconds after its last command or result. At other times, it uses
`wait=0` every 2 seconds. The first command to an idle edit node can thus arrive up to 2 seconds late.
If a poll from an edit node fails with `ConnectFail`, the daemon has stopped. The node then stops polling and
waits until the port answers `GET /v1/health` again. Then it attaches with a new node ID.

`200`:

```json
{ "command": { "id": "c_42", "type": "run_segment", "params": { } } }
```

After `204`, the node polls again. Most command types run one at a time.
The node can run `run_segment`, `cancel`, and `ping` at the same time in separate coroutines while the node continues to poll.

The broker permits one active command per type on each node, except `run_segment`, `cancel`, and `ping`.
For example, a second `eval` stays queued until the first returns or times out.
Multiple segments can run at the same time on one node. Thus, parallel branches can send overlapping input to that node.
Each segment has its own ID, variables, and cancellation flag.
A log event uses the most recently started step that is still active on that node.

## Result

```json
{ "node": "n_7", "commandId": "c_42", "ok": true, "result": { } }
```

```json
{ "node": "n_7", "commandId": "c_42", "ok": false, "error": { "code": "RESOLVE_FAILED", "message": "…" } }
```

A failed step is **not** a command error: `run_segment` returns `ok:true` with `status:"failed"`.
`ok:false` is for commands that could not execute at all.

## Commands

| type | Sent to | params | result |
|---|---|---|---|
| `run_segment` | any | see below | see below |
| `cancel` | any | `{ "segmentId": "seg_3" }` or `{ "segmentId": "all" }` | `{ "cancelled": ["seg_3"] }` |
| `catalog` | any | `{}` | `{ "entries": [CatalogEntry…] }` (static + live `game.*`, shape of `schema/catalog.json` entries) |
| `inspect` | any | `{ "path"?: string, "tag"?: string, "className"?: string, "depth": 1, "limit": 200 }` (exactly one of path/tag/className) | `{ "nodes": [InspectNode…], "truncated": false }` |
| `eval` | any | `{ "code": string, "env": { "actor"?: Actor, "vars"?: object } }` | `{ "value": any, "logs": [LogEvent…] }` |
| `launch_session` | edit | `{ "sessionId": string, "mode": "run" \| "play" \| "multiplayer", "players": 0..8, "port"?: number }` | `{ "accepted": true }` (immediately; readiness = `session.ready` event). `port` is the daemon's HTTP port. A native Edit node passes it to the test, so that its nodes can fall back to HTTP |
| `end_session` | server (edit fallback) | `{ "sessionId": string, "result"?: "passed" \| "failed", "abandon"?: boolean }` | `{ "ended": boolean, "via": "EndTest" \| "RunService.Stop", "reason"?: string, "abandoned"?: boolean }` — the edit fallback answers `ended: false` with a `reason` for a Play/multiplayer test, which `RunService:Stop()` cannot end. `abandon` (edit only): the daemon gave up on a launch whose server node never attached; the Launcher forgets that session (`current` → `null`, `last.result` = `"abandoned: …"`) so the next `launch_session` is not refused for a test with no confirmed start |
| `launcher_status` | edit | `{}` | `{ "current": { sessionId, mode, players, port, startedAt } \| null, "last": { sessionId, ok, result, endedAt, elapsedMs } \| null }` — the shared Launcher's active Studio test (any daemon's test) |
| `add_players` | server | `{ "count": 1..7 }` | `{ "requested": 1 }` |
| `ping` | any | `{}` | `{ "pong": true, "t": 1234.5, "transport": "native", "httpRequests": 0 }` (`transport` and `httpRequests` — HttpService requests made by this DataModel's plugin — tell a native node from an HTTP one) |
| `progress` | edit, client | Progress snapshot (below) | `{}` |

The `progress` command updates the **Stagehand Progress** widget. The daemon sends snapshots to the newest edit node and each client in the session.
It sends a snapshot when the session becomes ready, when steps change, and when the run ends.
The daemon combines step changes into at most one update per 150 ms. Failed deliveries do not stop the run.
The edit widget serves the main window in Run mode and multiplayer. In Play, the main window uses the client DataModel.
Each client has its own widget. The snapshot has this format:

```json
{
  "runId": "r_…", "name": "smoke-play", "status": "running",
  "elapsedMs": 6400, "total": 11, "finished": 4,
  "steps": [
    { "id": "steps.0", "display": "Wait until the character is alive", "target": "server", "player": 1,
      "status": "passed", "verb": "wait", "soft": false, "timeoutMs": 10000, "durationMs": 1204 },
    { "id": "steps.4", "display": "spawn via menu", "target": "client#1", "player": 1, "status": "running",
      "verb": "do", "soft": false, "timeoutMs": 10000, "note": "The menu can spawn a player", "elapsedMs": 2400 },
    { "id": "steps.5", "display": "Wait 8s", "target": "server", "status": "pending", "verb": "do",
      "soft": false, "timeoutMs": 10000, "note": "The menu can spawn a player", "waitMs": 8000 },
    { "id": "steps.6", "display": "Check that health is 100", "target": "client#1", "player": 1,
      "status": "failed", "verb": "expect", "soft": false, "timeoutMs": 3000, "durationMs": 3002,
      "reason": "condition character.health not true within 3s" }
  ]
}
```

Run `status` values are `running`, `passed`, `failed`, `cancelled`, and `error`.
Step values are `pending`, `running`, `passed`, `failed`, `skipped`, and `cancelled`.
The `target` is `server`, `client#N`, `edit`, or `daemon`.
The `display` field is the step's label. Without a label, it is a plain-English title that the daemon writes.
The `player` field is the index of the player that the step is about. A step that is about no player does not have it.
The `note` field is the text of the [note](spec.md#notes) above the step.
The `waitMs` field marks a timed wait and gives its length, or 0 if a variable sets the length. Its label is in `waitLabel`.
Steps of one `parallel` block have the block's ID, `.parallel.`, and the branch number at the start of their ID.
The widget uses this to show the branches side by side.
The `elapsedMs` fields give elapsed time at the snapshot. The widget continues timing locally, without clock synchronization.
The `timeoutMs` field gives the time limit. The `durationMs` field gives the final duration.
Older fields retain their meanings. Plugins ignore unknown fields.

While the run waits in a [`pause` step](spec.md#pause), the snapshot also has a `pause` object:

```json
{ "pause": { "stepId": "steps.5", "message": "Try the new dash.", "actor": { "name": "p1", "playerIndex": 1 },
             "until": "character.near as p1", "elapsedMs": 4200, "timeoutMs": 900000 } }
```

The edit widget, each client widget, and a banner in the client's game view show the message.
The banner appears only in the window of the `actor`, or in all client windows without an actor. All widgets have the buttons.
The node sends the answer as a `pause.response` event. The next snapshot has no `pause` object.

For `launch_session`, the edit node stores `Stagehand.Session` and `Stagehand.SessionPort`.
It starts the selected method in a new thread: `ExecuteRunModeAsync(args)`, `ExecutePlayModeAsync(args)`, or `ExecuteMultiplayerTestAsync(players, args)`.
The arguments contain `stagehand = { sessionId, port, mode, players }`.
The server reads the expected player count from `GetTestArgs().stagehand` before it reports `session.ready`.
Run mode expects no players. Without test arguments, the server reports readiness after 1.5 seconds without new players.
Run mode uses the edit DataModel, so its plugin also hosts the server node.
When `Execute*Async` returns, the edit node clears its settings unless a newer launch owns them.
It then reports `session.ended`.

An accepted launch has two time limits. The server node must attach in 90 seconds or less (`--launch-timeout`). The `session.ready` event must arrive 30 seconds after that limit, or earlier.
Multiplayer limits are 1.5 times longer. Studio normally starts a test in 3–6 seconds. A large place can need more than 30 seconds.
Background pauses, dialogs, or an unfinished previous session can delay launch.

Either timeout causes `SESSION_ERROR`. The daemon sends `end_session` to the server, or to the edit node with `abandon: true`.

The server reports `session.ready` after the expected players join and their characters load.
It also permits a grace period when characters are unavailable.
The period is eight seconds if a character exists but is still loading.
It is 2.5 seconds if no player has a character, for example when a menu controls character creation.

The protocol has no `clear_logs` command. Each node keeps logs by `runId` for node-level `log.*` conditions and `eval`.
The log period starts with the first segment of a new run. A `respawn` or `hook` reset does not clear it.
The daemon's combined log collection for `scope: all` also applies to one run.

### run_segment

```json
{
  "runId": "r_20261015T150102_blue-team-gun-hostile",
  "segmentId": "seg_2",
  "vars": { "spawn": [120, 5, -40] },
  "actors": { "p1": 1, "blue": 1 },
  "steps": [
    {
      "id": "steps.3",
      "verb": "do",
      "name": "character.teleport",
      "params": { "to": [120, 5, -40] },
      "timeoutMs": 10000,
      "withinMs": null,
      "soft": false,
      "actor": { "name": "p1", "playerIndex": 1 },
      "label": null,
      "save": null
    },
    {
      "id": "steps.5",
      "verb": "expect",
      "name": "instance.hasTag",
      "params": { "target": "@p1.character", "tag": "Hostile" },
      "timeoutMs": 10000,
      "withinMs": 2000,
      "soft": false,
      "actor": { "name": "p1", "playerIndex": 1 },
      "label": null,
      "save": null
    },
    {
      "id": "steps.6",
      "verb": "lua",
      "name": null,
      "params": { "code": "return workspace:GetAttribute('Round')" },
      "timeoutMs": 10000,
      "withinMs": null,
      "soft": false,
      "actor": null,
      "label": "read round",
      "save": "round"
    }
  ]
}
```

| Step field | Type | Notes |
|---|---|---|
| `id` | string | stable path in the spec: `setup.N`, `steps.N`, `teardown.N`, nested `steps.4.parallel.1.0`, `steps.2.each.p2.1`, `steps.0.use.<fragment>.3` (a `use:` expansion) |
| `verb` | `"do" \| "wait" \| "expect" \| "lua"` | the daemon expands `parallel`/`each` into steps |
| `name` | string \| null | catalog name (`lua` for `wait: lua`/`expect: lua`); null for a `lua` verb |
| `params` | object | `$var` already substituted where known at compile time; values still in JSON form (node coerces per catalog param type) |
| `timeoutMs` | integer | time limit for a wait or action |
| `withinMs` | integer \| null | `expect` only: poll until true for this long; null = instant check |
| `soft` | boolean | the node records the failure and continues the segment |
| `actor` | `{name, playerIndex}` \| null | |
| `label` | string \| null | display only |
| `save` | string \| null | store the action's / lua's return value in `vars[save]` |
| `if` | string? | **optional, normally absent.** The daemon evaluates `if: $var` itself before dispatch (see below) and does not send it. A node that receives it skips the step (`step.skipped`, reason `if`) when the var is falsy; absent = run |

| Segment field | Type | Notes |
|---|---|---|
| `runId`, `segmentId` | string | reset segments use `reset_<sessionId>_<n>` / `reset_<n>` |
| `vars` | object | the run's vars at dispatch time |
| `actors` | object | **always sent**: the run's full actor map, name → playerIndex (`p1..pN` plus spec aliases). Nodes use it to resolve selectors naming an actor other than the step's own (`@red.character` in a step `as: blue`); unknown names fall back to `pN` parsing |
| `steps` | WireStep[] | |
| `failOnError` | `"any"`? | sent only if the test sets `failOnError: any`. A `log.noErrors` on the node then counts errors of all origins |
| `ignoreErrors` | string[]? | sent only if the test has `ignoreErrors`. A `log.noErrors` on the node does not count errors that match |

### Daemon-evaluated steps

The daemon evaluates some steps without sending them to a node. It reports the same `step.*` events to MCP:

| Step | Daemon behaviour |
|---|---|
| `if: $var` (any step, `parallel`, `each`) | the daemon compares this value with the run's variables immediately before it sends the step's segment; falsy (`null`, `false`, `0`, `""`, missing; same rule on nodes) → every step in scope is `skipped` with reason `if`; a step carrying `if` is dispatched as its own segment |
| `wait`/`expect` `log.noErrors`, `log.matches` with `scope: all` (the default) | evaluated over the run's collected `log` events from every node of the session (after a 150 ms settle, polling until `timeoutMs`/`withinMs`) |
| `log.*` with `scope: server` / `client` | sent to that node like any condition (node-side buffer, see above) |
| `pause` | waits for a `pause.response` event, `resume_run`, or its `until` condition. The daemon sends `until` as a segment with one `wait` step and the ID `<stepId>.until`, and cancels it when the pause ends. The time limit of the run does not include the pause. Error logs during a pause do not fail the run |

The node does steps in order. It resolves remaining `$name` references from `params.vars` and values saved earlier in the segment.
On a non-soft failure, the node stops. It marks the remaining steps `skipped` with reason `aborted`.

Result:

```json
{
  "segmentId": "seg_2",
  "status": "failed",
  "steps": [
    { "id": "steps.3", "status": "passed", "durationMs": 12, "value": 2 },
    { "id": "steps.5", "status": "failed", "durationMs": 2003,
      "reason": "condition instance.hasTag not true within 2s",
      "expected": { "target": "Workspace.Player1", "tag": "Hostile", "value": true },
      "actual": { "value": false, "tags": ["Blue"] },
      "error": { "code": "ASSERTION_FAILED", "message": "…", "stepId": "steps.5" } },
    { "id": "steps.6", "status": "skipped", "durationMs": 0 }
  ],
  "vars": { "spawn": [120, 5, -40] }
}
```

`status` ∈ `passed | failed | cancelled`; step `status` ∈ `passed | failed | skipped | cancelled`.

| Result entry field | When | Notes |
|---|---|---|
| `value` | a `lua` step or an action returned a non-nil value, or the step has `save` | the serialized return value (`save` stores it in `vars`; with `save` a nil value is sent as `null`) |
| `reason` | `failed` / `cancelled` | the same text as the `step.failed` event (`"cancelled"` for cancelled) |
| `expected`, `actual` | `failed`, when known | **omitted** when unknown (not `null`); conditions fill them, actions do not |
| `error` | `failed` / `cancelled` | ErrorObject, same as the event |

Both the command result and `step.failed` event contain failure details.
The result is the ordered response to the command. Events use a separate channel and can arrive later.
Client nodes send events through the server.
The daemon records the first response and fills missing fields from the second.

The result's `vars` contains the full variable map after the segment. The daemon merges these values.

### Cancel

On `cancel`, the node sets the segment's cancellation flag. The active step stops at its next yield.
The node reports `step.failed` with `error.code: "CANCELLED"`. Its result status and remaining step statuses are `cancelled`.
If the daemon requested cancellation, it records the step as `cancelled`.
This includes run cancellation, another parallel branch's failure, and run timeout.
A step already marked as failed keeps its failure. An unrequested `CANCELLED`, such as a reattachment cancellation, counts as a failure.

## Events

```json
{
  "node": "n_7",
  "events": [
    { "seq": 101, "type": "step.started", "t": 5123.4, "runId": "r_…", "segmentId": "seg_2", "stepId": "steps.5" },
    { "seq": 102, "type": "log", "t": 5130.0, "level": "warn", "message": "Gun: no ammo", "node": "n_7", "stepId": "steps.5" },
    { "seq": 103, "type": "step.failed", "t": 7126.9, "runId": "r_…", "segmentId": "seg_2", "stepId": "steps.5",
      "reason": "condition instance.hasTag not true within 2s",
      "expected": { "target": "Workspace.Player1", "tag": "Hostile", "value": true },
      "actual": { "value": false, "tags": ["Blue"] },
      "error": { "code": "ASSERTION_FAILED", "message": "…" } }
  ]
}
```

Every event includes `seq`, `type`, and `t`. Sequence numbers increase per node and start at 1 after attachment.
The time `t` is `os.clock()*1000` on the node, in milliseconds.
The response acknowledges the sequence number, for example `{ "ack": 103 }`. The node can remove acknowledged events.

| type | Emitted by | Extra fields |
|---|---|---|
| `node.ready` | node, after attach + catalog built | `role`, `catalogHash` (see below) |
| `session.ready` | server node, after required players joined and their characters loaded, or after a grace period when the game does not spawn them (2.5 s with no character at all, e.g. menu flows; 8 s while a character is still loading) | `sessionId`, `players: [{name, userId}]` in `Players:GetPlayers()` order, `charactersLoaded` (boolean; false after the grace period) |
| `session.ended` | edit node, when `Execute*Async` returns | `sessionId`, `ok` (boolean), `reason` (string), `result?` (string: what `Execute*Async` returned, i.e. the `EndTest` argument when the game or a tool ended the test), `elapsedMs?` (test lifetime) |
| `segment.started` | node | `runId`, `segmentId` |
| `segment.finished` | node | `runId`, `segmentId`, `status` |
| `step.started` | node | `runId`, `segmentId`, `stepId` |
| `step.passed` | node | `…stepId`, `durationMs`, `value?` |
| `step.failed` | node | `…stepId`, `durationMs`, `reason` (string), `expected` (any), `actual` (any), `error` (ErrorObject) |
| `step.skipped` | node or daemon | `…stepId`, `reason: "if" \| "aborted"` |
| `log` | node (`LogService.MessageOut`) | `level: "info" \| "warn" \| "error"`, `message`, `node` (nodeId), `stepId \| null`, `origin?: "script" \| "plugin" \| "engine"` (errors only, see below). The daemon adds `ignored: true` to an error that cannot fail the run |
| `pause.response` | edit or client node, when the user answers a pause | `runId`, `stepId`, `action: "continue" \| "problem" \| "stop"`, `note?` (string) |
| `run.started` / `run.finished`, `step.cancelled` | daemon only (never in HTTP messages; forwarded to MCP) | `runId`, `status?` |
| `run.paused` | daemon only | `runId`, and the fields of the `pause` object above |
| `run.resumed` | daemon only | `runId`, `stepId`, `action` (as above, or `timeout`, `aborted`), `by: "user" \| "agent" \| "condition" \| "timeout" \| "run"`, `note`, `waitedMs`, `errors?` (error logs during the pause) |

The `catalogHash` is a lowercase SHA-1 hexadecimal value for the node's catalog entries, including live game hooks.
The node sorts entries by name. Each line contains `name .. compactJson(params)`. The node joins lines with `"\n"`.
The daemon stores this value per node and compares hashes only for equality.
After `node.ready`, it always requests the full catalog.

If `session.ended` identifies the current session, the daemon marks that session `ended`, unless the session is in the `ending` state.
It clears the current session and removes its server and client nodes.
Removal rejects their active commands. An active `run_segment` fails its step with `SESSION_ERROR`.
The next run starts a new session.

`MessageOutput` → level: `MessageOutput`/`MessageInfo` → `info`, `MessageWarning` → `warn`, `MessageError` → `error`.

The `origin` of an error tells who caused it:

| `origin` | Source |
|---|---|
| `script` | a script of the game, or the `lua` code of a test |
| `plugin` | a plugin, a Studio tool, or a CoreScript |
| `engine` | all other sources: asset loading, uploads, physics, services |

`MessageOut` does not give the origin. The node also listens to `ScriptContext.Error`.
This event occurs for each unhandled script error, immediately before the `MessageOut` line with the same text.
It does not occur for engine errors.
Some script errors do not cause this event: syntax errors, `TestService:Error`, and `Logger:Error`.
The node finds these errors by their text, their context table, or their logger path in the log history.
A node that cannot listen to `ScriptContext.Error` sends no `origin`.
The daemon then uses the text: known asset errors are `engine`, and all errors that it does not know are `script`.

With `failOnError: true` the daemon fails the active step on a `log` with `level:"error"` and `origin:"script"` from any node
in the session (error code `ACTION_ERROR`, `expected: {errors: 0}`). Such an error while no step is active fails the run.
With `failOnError: "any"` the origin has no effect: each error fails the step.
Errors that match `ignoreErrors` never fail a step. Warnings never fail a step.

## Health

```json
{
  "ok": true,
  "version": "0.1.0",
  "port": 45491,
  "pid": 21480,
  "root": "C:/Projects/MyGame",
  "idleMs": 5200,
  "route": null,
  "uptimeMs": 81234,
  "nodes": [
    { "nodeId": "n_1", "role": "edit", "placeId": 1234567890, "sessionId": null, "playerIndex": null, "playerName": null, "orphan": false, "lastSeenMs": 120 },
    { "nodeId": "n_7", "role": "client", "placeId": 1234567890, "sessionId": "s_01J9Z4K2", "playerIndex": 1, "playerName": "Player1", "orphan": false, "lastSeenMs": 40 }
  ],
  "sessions": [ { "sessionId": "s_01J9Z4K2", "mode": "play", "players": 1, "state": "ready" } ],
  "activeRun": null
}
```

The `root` is the project folder. The `idleMs` field gives the time since a tool last needed Studio. It is 0 during a session or run.
The `route` is set while the daemon has a native link.

Session `state` ∈ `launching | ready | resetting | ending | ended`. The daemon removes a node after 60 s without a poll.

## Native transport {#native-transport}

The HTTP endpoints above are one carrier of this protocol. The **native transport** carries the same
`attach`, `result` and `events` requests and the same commands over the Studio plugin channel of the
roblox-assistant bridge (`rml-assistant-bridge/plugin-channels`, Windows Studio 0.746, bridge capability
`pluginChannelsV1`). Nothing in a command, result, event or step changes; only delivery does.

```text
daemon ⇄ authenticated pipe (one per daemon per Edit PID) ⇄ bridge channel store
       ⇄ Edit plugin endpoint "stagehand" ⇄ PluginConnectionService ⇄ server / client plugin
```

**Selection.** `--transport native|http|auto` on the daemon (default `auto`; `STAGEHAND_TRANSPORT`), and the
plugin setting `Stagehand.Transport` / `Config.TRANSPORT`. `http` serves only the broker; `native` runs no
broker at all and the plugin issues no HTTP request of any kind (no health scan, attach, poll, event flush or
result POST); `auto` prefers native on both sides. The daemon looks for native links first and opens the HTTP broker
only if no suitable Studio has one, or as the fallback for a test. The plugin uses native when the observer registers
the endpoint within `Config.NATIVE_READY_WAIT` (6 s), else HTTP only. With native active it still scans the HTTP port range, so a
daemon the channel cannot reach (e.g. one whose pipe was refused) attaches over HTTP;
`GET /v1/health` carries the daemon's `route`, and a port whose route already has a native session is skipped
(one node per daemon). A daemon only puts `route` in attach-mode test args while a native link exists. A playtest DataModel follows the
route in its test args and, in `auto`, falls back to HTTP when the Edit DataModel has no native hub.

**Ownership and routing.** Each daemon has a random `route` id (`r` + 10 hex). It opens the session
`stagehand-<route>` on the Edit plugin's endpoint; different daemons get different channel handles even for
identical keys. Test args carry only non-secret identifiers: `{ sessionId, port, route, mode, players }`.
The resume credential never leaves the daemon. The Edit plugin binds each `Test` connection once, validates a
runtime's `/attach` against a pending launch (`launcher.current` for that route, or a session the daemon
announced with `expect`), rejects a second server for one session, and forwards on the launching daemon's
link only. Commands reach a peer through its immutable `TargetId` mapping (node id → connection).

**Messages.** One JSON object per channel message (UTF-8, ≤ 1 MiB; larger ones are chunked, below). `t` names
the type.

| Direction | `t` | Fields | Meaning |
|---|---|---|---|
| daemon → plugin | `hello` | `v`, `route`, `version` | first message; the plugin answers `welcome` and creates the Edit node for this daemon |
| daemon → plugin | `res` | `rid`, `status`, `data`, `node?` | reply to a `req`; for a commit-acknowledged request only sent when it failed with `410`/`5xx` (the node re-attaches) |
| daemon → plugin | `cmd` | `node`, `command {id,type,params}` | push a command to a node (cancellation takes priority) |
| daemon → plugin | `expect` | `sessionId`, `mode`, `players` | a test launched by something else (attach mode) is coming |
| daemon → plugin | `bye` | `reason` | closing |
| plugin → daemon | `welcome` | `v`, `version`, `placeId`, `placeName` | answer to `hello` |
| plugin → daemon | `req` | `rid`, `method`, `path`, `body` (JSON text), `ack`, `node?` | `POST /attach` (`ack:"reply"`), `/result`, `/events` (`ack:"commit"`) |
| plugin → daemon | `gone` | `node`, `reason` | a peer DataModel vanished or could not be reached; the daemon drops the node and its in-flight commands fail with "interrupted, outcome unknown" |
| both | `chunk` | `x`, `i`, `n`, `h`, `d` | see below |

Node ids are daemon-assigned. A `req` for a node the session did not attach is refused with `410`. Command ids are
`<route>.c_<n>`, unique per daemon, so a redelivery is never ambiguous.

**Ordering and durability.** Per direction and per channel handle, sequence numbers start at 1. A sender
allocates a sequence once, keeps the exact bytes, and sends the next message only after the receipt for the
current one. A timeout leaves delivery uncertain: the same bytes are retried (an identical retry of the latest
sequence returns the original receipt; a gap, changed payload or retry behind it fails, which ends the link).
The receiver reads from a byte cursor and moves it only after applying the message; a lost pipe reconnects with
the retained credential, verifies the bridge `instance`, re-opens the same session and reads from the old cursor.
Results and cancellation go before events and logs, but never pre-empt a send in flight.

**Commit acknowledgement.** A producer's `result`/`events` request is acknowledged once the channel *committed*
it, not when an intermediate Edit relay merely received it. A play client keeps retrying its result until that
acknowledgement, so a result sent right before the playtest shuts down is not lost. `end_session` commits its
result before `EndTest` runs. The Node keeps each command's outcome by id: a redelivered command is answered
from it and never runs twice.

**Chunking.** A logical message larger than 512 KiB travels as ordered chunks
`{t:"chunk", x:transferId, i:index (from 0), n:count, h:sha1(full text), d:piece}` of ≤ 128 KiB. The receiver
reassembles in order, verifies `h`, and only then handles the message; the sender's request completes after the
final chunk is committed. Events are batched below 200 KiB by encoded size.

**Liveness.** Native nodes never expire by poll. They live while their link does: a dropped pipe keeps nodes for
a grace period (30 s) while the daemon reconnects; after it, a different bridge `instance` (Studio restarted), a
replaced plugin endpoint generation (plugin reload), a closed or conflicting channel, or a `gone` message, the
nodes are detached and their in-flight commands rejected with `SESSION_ERROR` ("… interrupted, outcome unknown").
Outcomes committed earlier are kept.

**Status.** `stagehand_status` reports `transport` (mode, route) and, per Edit PID: state, bridge instance,
endpoint generation, handle, sent sequence, inbound cursor, send backlog, nodes and last error. Credentials are
never shown.

**Daemons in WSL.** A Linux process cannot open a Windows named pipe. A daemon in WSL thus starts a small helper
with the Windows `node.exe`. The helper loads the channel SDK and carries its calls over stdin and stdout. If Windows
has no Node.js, `nativeError` says so and the daemon uses HTTP. `STAGEHAND_WINDOWS_NODE` sets the path of `node.exe`.

**Connections.** A bridge accepts a limited number of clients. For a test, the daemon thus keeps only the link to the
Studio that runs it. `stagehand_status` connects to all open Studios again.

**Test panels.** Studio hides the panels that a plugin creates in a test DataModel, and the plugin cannot dock them. When a client
attaches over a native link, the daemon uses the bridge's window control (`native_windows`). It shows the client's
**Stagehand Progress** panel once, in the position of the Edit panel. It does this once per window, so a panel that
the user closes stays closed.

## Headless transport {#headless-transport}

A headless Studio loads no plugins and blocks HTTP to `localhost`. For such a Studio, the daemon uses `StudioMCP`,
the MCP server that Roblox installs with Studio. It is part of `--transport auto`, after native and before the wait for HTTP.

```text
daemon ⇄ stdio (MCP) ⇄ StudioMCP ⇄ headless Studio ⇄ injected node (one per DataModel)
```

- **Selection.** The daemon uses a headless Studio only if its place matches the project or the selected `place`. A different headless Studio can belong to another agent. `stagehand_status` lists it under `transport.headless`.
- **Injection.** The build packs the plugin modules into `dist/headless.luau`. The daemon runs this file with `execute_luau` in the Edit, Server, and Client DataModels. It starts the same `Node` as the plugin, with `Transport/Mailbox.luau` as its transport.
- **Messages.** The node keeps a mailbox in `_G`, one per daemon route. The daemon calls `deliver(first, messages)` to send and `poll(ack, wait)` to receive. Both directions number their messages and repeat unacknowledged ones. The messages are those of the native transport. Large messages use the same chunks.
- **Session control.** The daemon starts and stops tests with `start_stop_play`. It answers `launch_session`, `end_session`, `launcher_status`, and `progress` itself. The nodes do not receive these commands.
- **Run mode.** `RunService:Run()` does not restore the place in a headless Studio. Run mode is thus a Play test without its player.

| Limit | Behavior |
|---|---|
| Studio permits one player | a session with 2–8 players fails with `SESSION_ERROR` |
| No widgets, and no user | `pause` steps are skipped |
| `StudioMCP` not found | set `STAGEHAND_STUDIO_MCP` to its path |

## Error object

```json
{ "code": "RESOLVE_FAILED", "message": "selector @p1.backpack.Gun matched nothing", "stepId": "steps.4", "details": { "selector": "@p1.backpack.Gun" } }
```

| code | Meaning |
|---|---|
| `BAD_REQUEST` | malformed body, wrong `protocolVersion` (HTTP 400); unknown route or unknown `commandId` on `/v1/result` (HTTP 404) |
| `UNKNOWN_NODE` | nodeId not attached (HTTP 410) |
| `UNKNOWN_COMMAND` | command `type` not supported by this node/role |
| `UNKNOWN_ACTION` | step `name` not in the node's catalog |
| `BAD_PARAMS` | params fail the catalog schema or coercion |
| `RESOLVE_FAILED` | selector / actor did not resolve |
| `TIMEOUT` | wait or action exceeded `timeoutMs` (node) or +2 s (daemon); run-level `timeout` exceeded |
| `CANCELLED` | cancelled by `cancel` or re-attach |
| `ACTION_ERROR` | action threw; also set by the daemon when `failOnError` fails a step on an error log |
| `ASSERTION_FAILED` | `expect` condition false |
| `LUA_ERROR` | `lua` / `eval` code threw or failed to compile |
| `SESSION_ERROR` | launch / end / add_players failed; set by the daemon when a node drops (expired, re-attached away, `session.ended`) while a command is active, or a session never becomes ready |
| `INTERNAL` | anything else |

## Shared shapes

```ts
type Actor = { name: string; playerIndex: number };
type InspectNode = { path: string; className: string; name: string; attributes: Record<string, unknown>;
                     tags: string[]; children?: InspectNode[] };
type LogEvent = { level: "info" | "warn" | "error"; message: string; t: number };
```

Roblox values in `result`, `value`, `expected`, `actual`, `attributes`: Vector3 → `[x,y,z]`, CFrame →
`{pos:[…], look:[…]}`, Color3 → `"#rrggbb"`, EnumItem → `"Enum.X.Y"`, Instance → full-name path string,
other userdata → `tostring(v)`.
