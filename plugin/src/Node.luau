--!nonstrict
--[[
	Node — one per DataModel. attach → long-poll → dispatch → result, plus a batched event stream
	(flushed every 50 ms, immediately on step.passed/failed/skipped). docs/protocol.md is the contract.

	  410 on poll/result/events → re-attach (seq restarts at 1, unsent events are dropped)
	  connection failure        → exponential backoff (0.5 s … 10 s), then re-attach
]]

local Env = require(script.Parent.Env)
local Errors = require(script.Parent.Errors)
local Json = require(script.Parent.Json)
local Registry = require(script.Parent.Registry)
local Runner = require(script.Parent.Runner)
local Conditions = require(script.Parent.Conditions)
local Inspect = require(script.Parent.Inspect)
local Serialize = require(script.Parent.Serialize)
local Signal = require(script.Parent.Signal)
local Lua = require(script.Parent.Actions.Lua)
local Http = require(script.Parent.Transport.Http)

local Node = {}
Node.__index = Node

Node.PROTOCOL_VERSION = 1
Node.FLUSH_INTERVAL = 0.05
Node.SHORT_POLL_INTERVAL = 0.1 -- session nodes: re-poll delay when nothing is queued
Node.ACTIVE_WINDOW = 3 -- seconds after a command/result during which session nodes poll at SHORT_POLL_INTERVAL
Node.RELAY_SHORT_POLL_INTERVAL = 0.4 -- relayed (client) nodes share the server's HttpService budget
Node.RESULT_RETRY_BUDGET = 10 -- seconds of retries for POST /result
Node.RESULT_THROTTLED_BUDGET = 150 -- ... while the HttpService request budget is exhausted: wait for it, do not give up
Node.IDLE_POLL_INTERVAL = 0.75 -- session nodes: re-poll delay once idle for ACTIVE_WINDOW
Node.POLL_PER_PEER = 0.2 -- HTTP session nodes: poll interval = peers * this, so all of them share ~300 polls/min
Node.POLL_MAX_INTERVAL = 0.9 -- ... but a command is never picked up later than this
Node.HTTP_FLUSH_INTERVAL = 2 -- event batches over HTTP once the request window is filling
Node.FLUSH_RELAX_USED = 150 -- requests in the window above which event flushes slow to HTTP_FLUSH_INTERVAL
Node.EDIT_ACTIVE_WINDOW = 30 -- seconds after a command/result during which edit nodes long-poll
Node.EDIT_IDLE_POLL_INTERVAL = 2 -- edit nodes: short-poll delay once idle for EDIT_ACTIVE_WINDOW
Node.REATTACH_AFTER = 30 -- seconds of continuous poll failures before re-attaching under a new node id
Node.MAX_QUEUE = 5000
Node.SEEN_LIMIT = 512 -- command ids remembered to drop redelivered commands
Node.SESSION_QUIET = 1.5 -- seconds without PlayerAdded before session.ready when the count is unknown
-- Seconds to wait for every player's character once the players are in. Games with a menu flow keep
-- players characterless until they pick a team, so after this session.ready goes out anyway with
-- charactersLoaded = false and tests use `wait: character.loaded` themselves.
Node.CHARACTER_GRACE = 8
-- The shorter grace when no player has a character model at all: autoloaded characters appear within
-- a second or two of joining, so none by now means the game spawns them itself (menu, team pick).
Node.NO_CHARACTER_GRACE = 2.5

-- Events that are sent at once instead of with the next batch.
local TERMINAL = { ["step.passed"] = true, ["step.failed"] = true, ["step.skipped"] = true, ["pause.response"] = true }

local function orNull(v: any): any
	if v == nil then
		return Json.null
	end
	return v
end

function Node.new(opts: { [string]: any })
	local self = setmetatable({
		role = opts.role,
		plugin = opts.plugin,
		transport = opts.transport,
		sessionId = opts.sessionId,
		expectedPlayers = opts.expectedPlayers,
		mode = opts.mode, -- test mode from GetTestArgs (run | play | multiplayer), nil on edit
		version = opts.version or "0.1.0",
		logCapture = opts.logCapture,
		launcher = opts.launcher,
		-- Who launches tests for this edit node: { port } for an HTTP daemon, { route, transport } for a native one.
		owner = opts.owner,
		-- Optional attach gate (edit nodes): `canAttach()` false = no daemon known on this transport, so wait
		-- without sending requests; `onAttachFailed()` tells the owner the daemon went away.
		canAttach = opts.canAttach,
		onAttachFailed = opts.onAttachFailed,
		-- Studio-only UI shared between the nodes of one DataModel ({ progressUI }); a node given no
		-- shared table owns its own and destroys it on stop.
		ui = opts.ui or {},
		_ownsUi = opts.ui == nil,
		registry = opts.registry or Registry.new(opts.role),
		nodeId = nil,
		-- re-attach key; placeId alone collides across unpublished places (all 0)
		instanceId = string.format("%08x-%08x", math.random(0, 0x7fffffff), math.random(0, 0x7fffffff)),
		playerIndex = nil,
		seq = 0,
		queue = {},
		state = "idle", -- idle | connecting | attached | stopped
		lastError = nil,
		sessionPlayers = nil,
		running = false,
		busy = {},
		_seen = {},
		_seenOrder = {},
		-- Terminal outcome per command id ({ ok, payload }), kept so a redelivered command (a push retry after a
		-- reconnect) is answered from here instead of running its handler twice.
		_outcomes = {},
		statusChanged = Signal.new(),
		eventEmitted = Signal.new(),
		_flushNow = Signal.new(),
		_generation = 0,
	}, Node)
	self.runner = Runner.new(self)
	if self.logCapture then
		self.logCapture.onLog = function(entry)
			self:emit({
				type = "log",
				level = entry.level,
				message = entry.message,
				origin = entry.origin,
				node = orNull(self.nodeId),
				stepId = orNull(entry.stepId),
			})
		end
	end
	return self
end

function Node:_setState(state: string, err: string?)
	self.state = state
	self.lastError = err
	self.statusChanged:Fire(state, err)
end

-- Events -------------------------------------------------------------------------------------

function Node:emit(event: { [string]: any })
	self.seq += 1
	event.seq = self.seq
	event.t = Env.clock() * 1000
	table.insert(self.queue, event)
	if #self.queue > Node.MAX_QUEUE then
		-- drop the oldest log line first, else the oldest event
		local dropAt = 1
		for i, e in ipairs(self.queue) do
			if e.type == "log" then
				dropAt = i
				break
			end
		end
		table.remove(self.queue, dropAt)
	end
	self.eventEmitted:Fire(event)
	if TERMINAL[event.type] then
		self._flushNow:Fire()
	end
end

Node.MAX_BATCH_BYTES = 200 * 1024 -- native channel messages are capped at 1 MiB; batches stay far below

--- Poll delay for a session node over HTTP when `players` clients (plus the server) share one request budget.
function Node.sessionPollInterval(players: number): number
	return math.min(Node.POLL_MAX_INTERVAL, math.max(Node.SHORT_POLL_INTERVAL, (players + 1) * Node.POLL_PER_PEER))
end

function Node:_flushOnce(): boolean
	if #self.queue == 0 or not self.nodeId then
		return true
	end
	local batch = Json.array(table.clone(self.queue))
	if self.transport.push then
		-- batch by encoded size: always at least one event, so a huge event still goes out on its own
		local size = 0
		local count = 0
		for i, e in ipairs(batch) do
			size += #Json.encode(e)
			if i > 1 and size > Node.MAX_BATCH_BYTES then
				break
			end
			count = i
		end
		batch = Json.array(table.move(batch, 1, count, 1, {}))
	end
	local last = batch[#batch].seq
	local status, data, err = self.transport:request("POST", "/events", { node = self.nodeId, events = batch })
	if status == 200 then
		local ack = (type(data) == "table" and tonumber(data.ack)) or last
		local keep = {}
		for _, e in ipairs(self.queue) do
			if e.seq > ack then
				table.insert(keep, e)
			end
		end
		self.queue = keep
		return true
	elseif status == 410 then
		self:_reattach("events: unknown node")
	end
	self._flushThrottled = Http.isThrottled(err)
	return false
end

function Node:_flushLoop(gen: number)
	local task = Env.task()
	while self.running and gen == self._generation do
		local sending = #self.queue > 0 and self.nodeId ~= nil
		local ok = self:_flushOnce()
		if not ok then
			-- a throttled HttpService budget is left to the results: events wait it out
			task.wait(if self._flushThrottled then 2 else 0.5)
		elseif sending and self.transport.push then
			-- native: the next batch goes out as soon as this one committed
			task.wait()
		elseif sending then
			-- HTTP: while the shared budget has room, flush quickly; once it fills, one request per interval
			-- and the events accumulate into the next batch
			task.wait(
				if Http.windowUsed() > Node.FLUSH_RELAX_USED then Node.HTTP_FLUSH_INTERVAL else Node.FLUSH_INTERVAL
			)
		else
			Conditions.waitForWake({ self._flushNow }, Node.FLUSH_INTERVAL, nil)
		end
	end
end

-- Attach / poll ------------------------------------------------------------------------------

function Node:_identity(): (string?, number?)
	if self.role ~= "client" then
		return nil, nil
	end
	local players = Env.service("Players")
	local lp = players and players.LocalPlayer
	local t0 = Env.clock()
	while not lp and Env.clock() - t0 < 10 do
		Env.task().wait(0.1)
		lp = players and players.LocalPlayer
	end
	if lp then
		return lp.Name, lp.UserId
	end
	return nil, nil
end

function Node:_attachOnce(): (boolean, string?)
	local g = Env.game()
	local playerName, userId = self:_identity()
	local okId, placeId = pcall(function()
		return g.PlaceId
	end)
	local okName, placeName = pcall(function()
		return g.Name
	end)
	placeId = if okId and type(placeId) == "number" then placeId else 0
	placeName = if okName and type(placeName) == "string" then placeName else ""
	local body = Json.ordered({
		"protocolVersion",
		"role",
		"placeId",
		"placeName",
		"sessionId",
		"playerName",
		"userId",
		"playerIndex",
		"pluginVersion",
		"transport",
		"instanceId",
	}, {
		protocolVersion = Node.PROTOCOL_VERSION,
		role = self.role,
		placeId = placeId,
		placeName = placeName,
		sessionId = orNull(self.sessionId),
		playerName = orNull(playerName),
		userId = orNull(userId),
		playerIndex = Json.null,
		pluginVersion = self.version,
		transport = self.transport.kind or "http",
		instanceId = self.instanceId,
	})
	local status, data, err = self.transport:request("POST", "/attach", body)
	if status == 200 and type(data) == "table" and data.nodeId then
		self.nodeId = data.nodeId
		self.playerIndex = data.playerIndex
		if tonumber(data.eventFlushMs) then
			Node.FLUSH_INTERVAL = math.max(0.01, tonumber(data.eventFlushMs) / 1000)
		end
		return true, nil
	end
	if status == 0 then
		return false, err or "connection failed"
	end
	local msg = type(data) == "table" and type(data.error) == "table" and data.error.message or ("HTTP " .. status)
	return false, msg
end

function Node:_attachLoop(): boolean
	local task = Env.task()
	local backoff = 0.5
	self:_setState("connecting", self.lastError)
	while self.running do
		if self.canAttach and not self.canAttach() then
			-- the shared scanner probes dead ports; this node stays silent until it finds a daemon
			task.wait(0.5)
			continue
		end
		local ok, err = self:_attachOnce()
		if not ok and self.onAttachFailed then
			self.onAttachFailed()
		end
		if ok then
			self._lastActivity = Env.clock()
			-- command ids are per daemon process and restart after a daemon restart
			self._seen = {}
			self._seenOrder = {}
			self._outcomes = {}
			-- seq restarts at 1 per attach; unsent events are renumbered after node.ready
			local pending = self.queue
			self.seq = 0
			self.queue = {}
			self:_setState("attached", nil)
			self:emit({
				type = "node.ready",
				role = self.role,
				catalogHash = Registry.hash(self.registry:catalog()),
			})
			for _, e in ipairs(pending) do
				if e.type ~= "node.ready" then
					if e.type == "log" then
						e.node = self.nodeId
					end
					local t = e.t
					self:emit(e)
					e.t = t
				end
			end
			if self.role == "server" and self.sessionId then
				self:_scheduleSessionReady()
			end
			return true
		end
		self:_setState("connecting", err)
		task.wait(backoff)
		backoff = math.min(backoff * 2, 10)
	end
	return false
end

function Node:_reattach(reason: string)
	if self.nodeId == nil then
		return
	end
	self.nodeId = nil
	self.lastError = reason
end

--- Native transport: the daemon pushes commands, so there is nothing to poll. This only keeps the node
--- attached (re-attaching when the daemon forgot it) until it is stopped.
function Node:_pushLoop(gen: number)
	local task = Env.task()
	self.transport.onCommand = function(command)
		self:receive(command)
	end
	self.transport.onNack = function(status, _data)
		if status == 410 then
			self:_reattach("daemon does not know this node")
		end
	end
	while self.running and gen == self._generation do
		if not self.nodeId then
			if not self:_attachLoop() then
				return
			end
		end
		task.wait(0.25)
	end
end

function Node:_pollLoop(gen: number)
	if self.transport.push then
		return self:_pushLoop(gen)
	end
	local task = Env.task()
	local failures = 0
	local firstFailure = nil
	-- Short polls (docs/protocol.md "Poll and commands"): Studio caps concurrent HTTP requests across every
	-- DataModel, and held long-polls (one edit node per running daemon) queued all other requests.
	-- Session nodes always short-poll; edit nodes long-poll only while their daemon is sending commands.
	local edit = self.role == "edit"
	while self.running and gen == self._generation do
		if not self.nodeId then
			if not self:_attachLoop() then
				return
			end
			failures = 0
		end
		local short = not edit or Env.clock() - (self._lastCommand or -math.huge) > Node.EDIT_ACTIVE_WINDOW
		local query = if short then "&wait=0" else ""
		local status, data, err = self.transport:request("GET", "/poll?node=" .. tostring(self.nodeId) .. query)
		if status == 200 and type(data) == "table" and type(data.command) == "table" then
			failures = 0
			firstFailure = nil
			self:receive(data.command)
		elseif status == 204 or status == 200 then
			failures = 0
			firstFailure = nil
			if short and edit then
				task.wait(Node.EDIT_IDLE_POLL_INTERVAL)
			elseif short then
				-- Fast while commands are flowing, slow when idle: all session nodes share one game server's
				-- HttpService budget (500 requests/min), and 10 polls/s per node blew through it mid-run.
				-- No fast/idle split: the interval is derived from the peer count (server + every client share
				-- one HttpService budget), so the total stays near 300 polls/min and pickup is under 1 s.
				task.wait(Node.sessionPollInterval(tonumber(self.expectedPlayers) or 3))
			end
		elseif status == 0 and Http.isThrottled(err) then
			-- Our own request budget (or Roblox's) is exhausted: results get it first. Not an outage.
			task.wait(1)
		elseif status == 410 then
			self:_reattach("poll: unknown node")
		elseif status == 0 and self.onAttachFailed and string.find(tostring(err), "ConnectFail", 1, true) then
			-- Nothing listens on the port: the daemon exited. Hand the port back to the scanner instead of
			-- retrying (each refused localhost connect holds an HTTP slot for ~2 s).
			self.onAttachFailed()
			self:_reattach("daemon unreachable: " .. tostring(err))
		else
			-- Transient failures (including HttpService throttling) keep the node id: re-attaching would
			-- make the daemon cancel the command in flight. Only a sustained outage re-attaches.
			failures += 1
			firstFailure = firstFailure or Env.clock()
			self:_setState(if status == 0 then "connecting" else self.state, err or ("HTTP " .. tostring(status)))
			if failures >= 3 and Env.clock() - firstFailure >= Node.REATTACH_AFTER then
				firstFailure = nil
				self:_reattach("poll failed: " .. tostring(err or status))
			else
				task.wait(math.min(0.5 * 2 ^ failures, 2))
			end
		end
	end
end

function Node:start()
	if self.running then
		return
	end
	self.running = true
	self._generation += 1
	local gen = self._generation
	local task = Env.task()
	if self.logCapture then
		self.logCapture:start()
	end
	-- loops restart after an unexpected error instead of silently dying
	local function supervise(name: string, fn: () -> ())
		task.spawn(function()
			while self.running and gen == self._generation do
				local ok, err = pcall(fn)
				if ok then
					return
				end
				Env.warn("[Stagehand] " .. name .. " loop error: " .. tostring(err))
				task.wait(1)
			end
		end)
	end
	supervise("poll", function()
		self:_pollLoop(gen)
	end)
	supervise("flush", function()
		self:_flushLoop(gen)
	end)
end

function Node:stop()
	self.running = false
	self._generation += 1
	self.runner:cancel("all")
	if self.logCapture then
		self.logCapture:stop()
	end
	if self._ownsUi and self.ui.progressUI then
		self.ui.progressUI:destroy()
		self.ui.progressUI = nil
	end
	self:_setState("stopped", nil)
end

-- Results ------------------------------------------------------------------------------------

function Node:_postResult(commandId: string, ok: boolean, payload: any)
	local body = { node = self.nodeId, commandId = commandId, ok = ok }
	if ok then
		body.result = if payload == nil then Json.object({}) else payload
	else
		body.error = payload
	end
	self._lastActivity = Env.clock()
	self._lastCommand = self._lastActivity
	-- Retry with backoff for ~RESULT_RETRY_BUDGET s (the broker waits much longer for a result): a busy game
	-- server or a throttled HttpService fails single attempts, and a silently lost result times the step out.
	local started = Env.clock()
	local delay = 0.25
	local attempt = 0
	while true do
		attempt += 1
		local status, _, err = self.transport:request("POST", "/result", body)
		if status == 200 or status == 404 then
			return
		elseif status == 409 then
			-- the daemon already committed a different result for this command and keeps the first
			Env.warn("[Stagehand] result for " .. tostring(commandId) .. " conflicts with the committed one; dropped")
			return
		elseif status == 410 then
			self:_reattach("result: unknown node")
			return
		end
		local elapsed = Env.clock() - started
		local budget = if Http.isThrottled(err) then Node.RESULT_THROTTLED_BUDGET else Node.RESULT_RETRY_BUDGET
		Env.warn(
			string.format(
				"[Stagehand] POST /result for %s failed (attempt %d, status %s, %.1fs): %s",
				tostring(commandId),
				attempt,
				tostring(status),
				elapsed,
				tostring(err)
			)
		)
		if elapsed + delay > budget then
			Env.warn(
				"[Stagehand] giving up on the result of "
					.. tostring(commandId)
					.. " after "
					.. attempt
					.. " attempts; the daemon will time the command out"
			)
			return
		end
		Env.task().wait(delay)
		delay = math.min(delay * 2, 2)
	end
end

-- Players ------------------------------------------------------------------------------------

function Node:playerByIndex(index: number?, stepActor: any?): any
	local players = Env.service("Players")
	if not players or not index then
		return nil
	end
	if self.role == "client" then
		local lp = players.LocalPlayer
		if stepActor == nil or stepActor.playerIndex == index then
			return lp
		end
	end
	local entry = self.sessionPlayers and self.sessionPlayers[index]
	if entry then
		local p = (entry.userId and players:GetPlayerByUserId(entry.userId)) or players:FindFirstChild(entry.name)
		if p then
			return p
		end
	end
	return players:GetPlayers()[index]
end

--- The Player a step's actor means on this node (client → LocalPlayer, server → by playerIndex).
function Node:actorPlayer(actor: any?): any
	local players = Env.service("Players")
	if not players then
		return nil
	end
	if self.role == "client" then
		return players.LocalPlayer
	end
	if self.role == "server" and actor and actor ~= Json.null then
		return self:playerByIndex(tonumber(actor.playerIndex), actor)
	end
	return nil
end

--- Resolve an actor name used inside a selector (@p2, @red) to a Player.
function Node:playerFor(name: string, stepActor: any?, actors: any?): any
	if stepActor and stepActor ~= Json.null and stepActor.name == name then
		if self.role == "client" then
			return self:actorPlayer(stepActor)
		end
		return self:playerByIndex(tonumber(stepActor.playerIndex), stepActor)
	end
	local index = type(actors) == "table" and tonumber(actors[name]) or tonumber(name:match("^p(%d+)$"))
	if index then
		return self:playerByIndex(index, if self.role == "client" then stepActor else nil)
	end
	return nil
end

-- session.ready (server node) ----------------------------------------------------------------

--- Returns the player list, whether every character is loaded, and whether any player has a character
--- model yet (loaded or not).
function Node:_playersSnapshot(): ({ any }, boolean, boolean)
	local players = Env.service("Players")
	local list = Json.array({})
	local allLoaded = true
	local anyCharacter = false
	if not players then
		return list, true, false
	end
	local autoLoads = true
	pcall(function()
		autoLoads = players.CharacterAutoLoads
	end)
	for _, p in ipairs(players:GetPlayers()) do
		table.insert(list, Json.ordered({ "name", "userId" }, { name = p.Name, userId = p.UserId }))
		local c = p.Character
		if c then
			anyCharacter = true
		end
		if autoLoads and not (c and c:FindFirstChildOfClass("Humanoid")) then
			allLoaded = false
		end
	end
	return list, allLoaded, anyCharacter
end

function Node:onPlayersRequested(count: number)
	if self.expectedPlayers then
		self.expectedPlayers += count
	end
end

function Node:_scheduleSessionReady()
	if self._sessionWatcher then
		self._sessionReadyKey = nil -- force a re-emit after re-attach
		return
	end
	local task = Env.task()
	local players = Env.service("Players")
	local lastChange = Env.clock()
	if players then
		pcall(function()
			players.PlayerAdded:Connect(function()
				lastChange = Env.clock()
			end)
			players.PlayerRemoving:Connect(function()
				lastChange = Env.clock()
			end)
		end)
	end
	local enoughSince = nil
	self._sessionWatcher = task.spawn(function()
		while self.running do
			local list, loaded, anyCharacter = self:_playersSnapshot()
			local enough
			if self.expectedPlayers then
				enough = #list >= self.expectedPlayers
			else
				enough = Env.clock() - lastChange >= Node.SESSION_QUIET
			end
			if enough then
				enoughSince = enoughSince or Env.clock()
			else
				enoughSince = nil
			end
			local grace = if anyCharacter then Node.CHARACTER_GRACE else Node.NO_CHARACTER_GRACE
			local gaveUp = enough and not loaded and Env.clock() - enoughSince >= grace
			local keys = {}
			for _, p in ipairs(list) do
				table.insert(keys, tostring(p.userId))
			end
			local key = table.concat(keys, ",")
			if enough and (loaded or gaveUp) and self.nodeId and key ~= self._sessionReadyKey then
				self._sessionReadyKey = key
				self.sessionPlayers = list
				self:emit({
					type = "session.ready",
					sessionId = self.sessionId,
					players = list,
					charactersLoaded = loaded,
				})
			end
			task.wait(0.25)
		end
	end)
end

-- Commands -----------------------------------------------------------------------------------

local handlers = {}

function handlers.ping(self, _params)
	-- `transport` and `httpRequests` let a daemon verify a native node never touched HttpService.
	return {
		pong = true,
		t = Env.clock() * 1000,
		transport = self.transport.kind or "http",
		httpRequests = Http.count,
	}
end

function handlers.progress(self, params)
	if self.role == "server" or not self.plugin then
		Errors.throw("UNKNOWN_COMMAND", "progress is shown by edit and client nodes")
	end
	-- Every client shows its own widget: multiplayer clients have their own windows, and in Play solo
	-- the main window displays the play DataModel, which hides the edit node's widgets until the test
	-- stops (verified live: the edit widget was Enabled but invisible).
	-- `ui` is shared by all nodes of a DataModel (one per daemon): the widget id must stay unique.
	local ui = self.ui
	if not ui.progressUI then
		-- required lazily: Studio-only widget code
		-- Only the edit DataModel's widget docks reliably; test DataModels open it from the toolbar.
		ui.progressUI = require(script.Parent.UI.Progress).new(self.plugin, { autoOpen = self.role == "edit" })
	end
	local pause = params.pause
	ui.progressUI:update(
		params,
		if self.role == "client" then "client#" .. tostring(self.playerIndex) else nil,
		type(pause) == "table"
				and function(action: string, note: string)
					self:emit({
						type = "pause.response",
						runId = params.runId,
						stepId = pause.stepId,
						action = action,
						note = note,
					})
				end
			or nil
	)
	return Json.object({})
end

function handlers.cancel(self, params)
	return { cancelled = self.runner:cancel(params and params.segmentId or "all") }
end

function handlers.catalog(self, _params)
	return { entries = self.registry:catalog() }
end

function handlers.inspect(self, params)
	local ctx = {
		vars = {},
		playerFor = function(name)
			return self:playerFor(name, nil, nil)
		end,
	}
	return Inspect.run(params, ctx)
end

function handlers.eval(self, params)
	local env = (params and params.env) or {}
	local actor = env.actor
	local vars = env.vars or {}
	local ctx = {
		node = self,
		role = self.role,
		vars = vars,
		player = function(required)
			local p = self:actorPlayer(actor)
			if p == nil and required ~= false then
				Errors.throw("RESOLVE_FAILED", "eval: no actor Player on this node")
			end
			return p
		end,
	}
	local from = self.logCapture and (self.logCapture:count() + 1) or 1
	local value = Lua.run(ctx, params.code)
	Env.task().wait() -- let MessageOut deliver prints from the code
	local logs = Json.array({})
	if self.logCapture then
		for _, e in ipairs(self.logCapture:since(from)) do
			table.insert(logs, { level = e.level, message = e.message, t = e.t })
		end
	end
	return { value = orNull(Serialize.value(value)), logs = logs }
end

function handlers.run_segment(self, params)
	return self.runner:runSegment(params or {})
end

function handlers.launch_session(self, params)
	if self.role ~= "edit" or not self.launcher then
		Errors.throw("UNKNOWN_COMMAND", "launch_session is only supported by the edit node")
	end
	-- The session's nodes must attach to the daemon that asked, i.e. this node's port.
	return self.launcher:launch(params or {}, self.owner or { port = self.transport.port, transport = self.transport })
end

function handlers.launcher_status(self, _params)
	if self.role ~= "edit" or not self.launcher then
		Errors.throw("UNKNOWN_COMMAND", "launcher_status is only supported by the edit node")
	end
	local st = self.launcher:status()
	return { current = orNull(st.current), last = orNull(st.last) }
end

function handlers.end_session(self, params)
	if self.role == "edit" and self.launcher then
		return self.launcher:stop(params and params.sessionId, params and params.abandon == true)
	end
	if self.role ~= "server" then
		Errors.throw("UNKNOWN_COMMAND", "end_session is handled by the server node (edit fallback)")
	end
	local sts = Env.service("StudioTestService")
	local result = params and params.result or "passed"
	-- reply first, then tear the DataModel down
	return { ended = true, via = "EndTest" }, function()
		Env.task().wait(0.3)
		local ok = sts ~= nil and pcall(function()
			sts:EndTest(result)
		end)
		if not ok then
			pcall(function()
				Env.service("RunService"):Stop()
			end)
		end
	end
end

function handlers.add_players(self, params)
	if self.role ~= "server" then
		Errors.throw("UNKNOWN_COMMAND", "add_players is only supported by the server node")
	end
	local count = tonumber(params and params.count)
	if not count or count < 1 or count > 7 then
		Errors.throw("BAD_PARAMS", "count must be 1..7")
	end
	local sts = Env.service("StudioTestService")
	local ok, err = pcall(function()
		sts:AddPlayers(count)
	end)
	if not ok then
		Errors.throw("SESSION_ERROR", "AddPlayers failed: " .. tostring(err))
	end
	self:onPlayersRequested(count)
	return { requested = count }
end

Node.handlers = handlers

-- Not serialized per type (docs/protocol.md): parallel branches on this node run concurrently.
local IMMEDIATE = { run_segment = true, cancel = true, ping = true }

--- Transport-neutral entry point: every adapter (HTTP poll today, a push adapter later) hands each received
--- command here. A command id seen before is dropped, so a redelivery never runs a handler twice.
function Node:receive(command: any)
	local id = command.id
	if id ~= nil then
		if self._seen[id] then
			-- A redelivery (the daemon retried after a reconnect). Running it again could repeat a game action:
			-- answer a finished command from its stored outcome, and let a running one post its own result.
			local outcome = self._outcomes[id]
			if outcome then
				Env.task().spawn(function()
					self:_postResult(id, outcome.ok, outcome.payload)
				end)
			end
			return
		end
		self._seen[id] = true
		table.insert(self._seenOrder, id)
		if #self._seenOrder > Node.SEEN_LIMIT then
			local old = table.remove(self._seenOrder, 1)
			self._seen[old] = nil
			self._outcomes[old] = nil
		end
	end
	self._lastActivity = Env.clock()
	self._lastCommand = self._lastActivity
	self:_dispatch(command)
end

function Node:_dispatch(command: any)
	local task = Env.task()
	local id, kind = command.id, command.type
	local handler = handlers[kind]
	if not handler then
		task.spawn(function()
			self:_postResult(
				id,
				false,
				{ code = "UNKNOWN_COMMAND", message = "unsupported command " .. tostring(kind) }
			)
		end)
		return
	end
	task.spawn(function()
		if not IMMEDIATE[kind] then
			-- one command at a time per type
			while self.busy[kind] do
				task.wait(0.05)
			end
			self.busy[kind] = true
		end
		local ok, result, after = pcall(handler, self, command.params or {})
		if not IMMEDIATE[kind] then
			self.busy[kind] = nil
		end
		if ok then
			self._outcomes[id] = { ok = true, payload = result }
			-- the result is committed (native: acknowledged by the channel) before `after` tears anything down
			self:_postResult(id, true, result)
			if after then
				task.spawn(after)
			end
		else
			local e = Errors.from(result, if kind == "eval" then "LUA_ERROR" else "INTERNAL")
			self._outcomes[id] = { ok = false, payload = e }
			self:_postResult(id, false, e)
		end
	end)
end

return Node
