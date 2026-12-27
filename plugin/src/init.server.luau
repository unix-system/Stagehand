--!nonstrict
--[[
	Stagehand plugin entry. Runs in every DataModel Studio loads the plugin into and becomes a node:
	  RunService:IsEdit()   → edit   (launches sessions, dock UI, edit-mode steps)
	  RunService:IsServer() → server (server steps, session.ready, EndTest)
	  RunService:IsClient() → client (client steps, VirtualInput)
	Never errors on load: every Studio-only call is guarded.

	Transport (Config.TRANSPORT / the Stagehand.Transport setting):
	  http    HttpService against the daemon broker. Several daemons (one per MCP client) may run at once, each on
	          the next free port of [Stagehand.Port, +PORT_RANGE); the edit DataModel keeps one node per port so
	          every daemon sees this Studio, and a test session's nodes attach only to the daemon that launched
	          it (its port travels in the test args).
	  native  the roblox-assistant plugin channel only (Transport/Native, Transport/Peer): no HttpService
	          request of any kind. The edit DataModel owns one channel session per daemon; test DataModels
	          reach their daemon through the edit DataModel (PluginConnectionService).
	  auto    native when the bridge's observer registers the endpoint in time, else http. Decided once per load.
]]

local Config = require(script.Config)

local function getSetting(key: string): any
	local ok, v = pcall(function()
		return plugin:GetSetting(key)
	end)
	return if ok then v else nil
end

local function detectRole(): string?
	local ok, role = pcall(function()
		local rs = game:GetService("RunService")
		if rs:IsEdit() then
			return "edit"
		elseif rs:IsServer() then
			return "server"
		elseif rs:IsClient() then
			return "client"
		end
		return nil
	end)
	return if ok then role else nil
end

local function testArgs(): { [string]: any }?
	local ok, args = pcall(function()
		return game:GetService("StudioTestService"):GetTestArgs()
	end)
	if ok and type(args) == "table" and type(args.stagehand) == "table" then
		return args.stagehand
	end
	return nil
end

local function transportMode(): string
	local s = getSetting(Config.SETTING_TRANSPORT)
	if s == "native" or s == "http" or s == "auto" then
		return s
	end
	return Config.TRANSPORT
end

local function main()
	local role = detectRole()
	if not role then
		return
	end
	local Node = require(script.Node)
	local Http = require(script.Transport.Http)
	local Remote = require(script.Transport.Remote)
	local LogCapture = require(script.LogCapture)

	local mode = transportMode()
	local basePort = tonumber(getSetting(Config.SETTING_PORT)) or Config.DEFAULT_PORT
	local nodes = {}
	local runModeNode = nil
	local hub = nil -- native: the edit DataModel's channel hub
	local dock = nil
	-- Shared by every edit node: one "Stagehand Progress" widget per DataModel (widget ids are unique).
	local ui = {}
	-- Surface the progress widget the moment a session launches instead of waiting for its first
	-- `progress` snapshot (which only comes once every node attached and the run started).
	local function showStarting(sessionId: string?, detail: string?)
		local okUi, err = pcall(function()
			if not ui.progressUI then
				ui.progressUI = require(script.UI.Progress).new(plugin, { autoOpen = role == "edit" })
			end
			ui.progressUI:starting(sessionId, detail)
		end)
		if not okUi then
			warn("[Stagehand] progress UI unavailable: " .. tostring(err))
		end
	end

	if role ~= "edit" then
		local args = testArgs()
		local sessionId = (args and args.sessionId) or getSetting(Config.SETTING_SESSION)
		if type(sessionId) ~= "string" or sessionId == "" then
			sessionId = nil
		end
		local route = (args and type(args.route) == "string" and args.route ~= "") and args.route or nil
		-- Attach only to the daemon that launched this session.
		local port = tonumber(args and args.port) or tonumber(getSetting(Config.SETTING_SESSION_PORT)) or basePort
		local transport = nil
		if mode ~= "http" and route then
			local peer, why = require(script.Transport.Peer).connect({ route = route, timeout = Config.PEER_WAIT })
			if peer then
				transport = peer
			elseif mode == "native" then
				warn("[Stagehand] native transport only, and the Edit DataModel is unreachable: " .. tostring(why))
				return
			elseif port == 0 then
				warn(
					"[Stagehand] native route unavailable ("
						.. tostring(why)
						.. ") and its daemon has no HTTP port open"
				)
				return
			else
				warn("[Stagehand] native route unavailable (" .. tostring(why) .. "); using HTTP with a request budget")
			end
		elseif mode == "native" then
			warn("[Stagehand] native transport only, but this test was not launched over a native route")
			return
		end
		print(
			`[Stagehand] {role} node starting (session {sessionId or "none"}, `
				.. (if transport then `native route {route}` else `daemon port {port}`)
				.. ")"
		)
		-- A server peer always offers the HTTP relay, even when it itself is native: a client that could not reach
		-- the Edit hub falls back to it instead of finding no relay at all.
		if role == "server" and Config.USE_REMOTE_RELAY and port ~= 0 then
			Remote.serve(Http.new(port))
		end
		if not transport then
			local http = Http.new(port)
			transport = http
			if role == "client" and Config.USE_REMOTE_RELAY then
				transport = Remote.client()
			end
		end
		local node = Node.new({
			role = role,
			plugin = plugin,
			transport = transport,
			sessionId = sessionId,
			expectedPlayers = args and tonumber(args.players) or nil,
			mode = args and args.mode or nil,
			version = Config.VERSION,
			logCapture = LogCapture.new(),
			ui = ui,
		})
		node:start()
		table.insert(nodes, node)
		-- Only Stagehand-launched tests (they carry a session id); servers have no progress widget.
		if role == "client" and sessionId then
			showStarting(sessionId, "waiting for the session to be ready")
		end
	else
		local Launcher = require(script.Launcher)
		local launcher = Launcher.new({
			plugin = plugin,
			onRunModeStarted = function(sid, owner)
				-- Run mode simulates in this DataModel and, on some builds, spawns no separate server DataModel:
				-- host the session's server node in-process, talking to the daemon that launched it. When a real
				-- server peer attaches for the session instead, the hub retires this node (see onServerPeer).
				if runModeNode then
					runModeNode:stop()
				end
				runModeNode = Node.new({
					role = "server",
					plugin = plugin,
					transport = owner.transport,
					sessionId = sid,
					expectedPlayers = 0,
					version = Config.VERSION,
					logCapture = LogCapture.new(),
					ui = ui,
				})
				runModeNode:start()
			end,
			onSessionEnded = function(sid, ok, result, elapsedMs)
				if runModeNode then
					runModeNode:stop()
					runModeNode = nil
				end
				if hub then
					hub:forgetSession(sid)
				end
				-- Tell every daemon the test is over (stopped in Studio, EndTest, or Execute*Async
				-- errored); daemons ignore sessions they did not launch. `result` is what Execute*Async
				-- returned (the EndTest argument, if any) so the daemon can say why it ended.
				for _, node in ipairs(nodes) do
					node:emit({
						type = "session.ended",
						sessionId = sid,
						ok = ok,
						reason = if ok then "ended in Studio" else "Studio test failed: " .. tostring(result),
						result = if result == nil then nil else tostring(result),
						elapsedMs = elapsedMs,
					})
				end
			end,
		})

		local shownSession = nil
		launcher.changed:Connect(function()
			local cur = launcher.current
			if cur and cur.sessionId ~= shownSession then
				shownSession = cur.sessionId
				showStarting(
					cur.sessionId,
					`launching {cur.mode}` .. (if cur.mode == "multiplayer" then `, {cur.players} players` else "")
				)
			end
		end)

		local function startDock(count: number)
			local okUi, err = pcall(function()
				dock = require(script.UI.Dock).new(plugin, nodes, launcher, basePort, {
					mode = mode,
					count = count,
					hub = hub,
				})
			end)
			if not okUi then
				warn("[Stagehand] dock UI unavailable: " .. tostring(err))
			end
		end

		-- `hybrid`: the native hub is active too. Daemons it already reaches over the channel are skipped (their
		-- /health carries the native route), so a Windows daemon is one node; daemons the channel cannot reach
		-- (a WSL daemon, or a second daemon whose pipe was refused) still attach over HTTP.
		local function startHttp(hybrid: boolean?)
			-- One scanner probes the ports that have no attached node, one cheap request at a time. Per-port
			-- nodes only start attaching once their port answers, so a range with no daemons costs a single
			-- request stream instead of PORT_RANGE retry loops competing with the real attach for HttpService.
			local transports, alive, firstSeen = {}, {}, {}
			for i = 0, Config.PORT_RANGE - 1 do
				transports[i] = Http.new(basePort + i)
				alive[i] = false
			end
			local httpNodes = {}
			task.spawn(function()
				while true do
					for i = 0, Config.PORT_RANGE - 1 do
						local node = httpNodes[i]
						if node and node.state ~= "attached" and not alive[i] then
							local status, data = transports[i]:request("GET", "/health")
							if status == 200 then
								local route = if type(data) == "table" then data.route else nil
								if not hybrid or type(route) ~= "string" then
									alive[i] = true
								elseif hub and hub:hasRoute(route) then
									firstSeen[i] = nil
								else
									-- Its native link may still be coming up: give it a few seconds before using HTTP.
									firstSeen[i] = firstSeen[i] or os.clock()
									if os.clock() - firstSeen[i] >= 5 then
										alive[i] = true
									end
								end
							else
								firstSeen[i] = nil
							end
						end
					end
					-- HttpService allows ~500 requests/min per DataModel; a hybrid scan runs forever, so keep it slow.
					task.wait(if hybrid then 10 else 2)
				end
			end)
			for i = 0, Config.PORT_RANGE - 1 do
				local node = Node.new({
					role = "edit",
					plugin = plugin,
					transport = transports[i],
					canAttach = function()
						return alive[i]
					end,
					onAttachFailed = function()
						alive[i] = false
					end,
					version = Config.VERSION,
					logCapture = LogCapture.new(),
					launcher = launcher,
					ui = ui,
				})
				node:start()
				httpNodes[i] = node
				table.insert(nodes, node)
				if hybrid and dock then
					dock:addNode(node)
				end
			end
			if not hybrid then
				startDock(Config.PORT_RANGE)
			end
		end

		local function startNative(): boolean
			local Hub = require(script.Transport.Native)
			local candidate = Hub.new({
				plugin = plugin,
				Channel = require(script.Transport.PluginChannel),
				name = "stagehand",
				version = Config.VERSION,
				launcher = launcher,
				placeInfo = function()
					return { placeId = game.PlaceId, placeName = game.Name }
				end,
				-- One Edit node per daemon session; it lives exactly as long as that session.
				makeEditNode = function(session)
					local node = Node.new({
						role = "edit",
						plugin = plugin,
						transport = session.transport,
						version = Config.VERSION,
						logCapture = LogCapture.new(),
						launcher = launcher,
						ui = ui,
						owner = { route = session.route, transport = session.transport },
					})
					node:start()
					table.insert(nodes, node)
					if dock then
						dock:addNode(node)
					end
					return node
				end,
				dropEditNode = function(node)
					node:stop()
					local at = table.find(nodes, node)
					if at then
						table.remove(nodes, at)
					end
					if dock then
						dock:refresh()
					end
				end,
				-- Prefer a real server peer over the in-process Run-mode fallback; never run both.
				onServerPeer = function(sid)
					if runModeNode and runModeNode.sessionId == sid then
						runModeNode:stop()
						runModeNode = nil
					end
				end,
			})
			local started, err = pcall(function()
				candidate:start()
			end)
			if not started then
				warn("[Stagehand] native channel unavailable: " .. tostring(err))
				return false
			end
			local deadline = os.clock() + Config.NATIVE_READY_WAIT
			while not candidate:ready() and os.clock() < deadline do
				task.wait(0.1)
			end
			if not candidate:ready() and mode == "auto" then
				candidate:stop()
				print("[Stagehand] native channel observer not registered; using HTTP (transport auto)")
				return false
			end
			hub = candidate
			if not candidate:ready() then
				warn(
					"[Stagehand] transport is native-only but the channel observer has not registered "
						.. "(install the roblox-assistant bridge for this Studio build and restart it); waiting"
				)
			else
				print("[Stagehand] native transport active")
			end
			startDock(0)
			return true
		end

		task.spawn(function()
			if mode ~= "http" and startNative() then
				if mode == "auto" then
					-- Daemons the channel cannot reach (WSL, a refused second pipe) are still found over HTTP.
					startHttp(true)
				end
				return
			end
			if mode == "native" then
				startDock(0)
				return
			end
			startHttp()
		end)
	end

	pcall(function()
		plugin.Unloading:Connect(function()
			if hub then
				hub:stop()
			end
			for _, node in ipairs(nodes) do
				node:stop()
			end
			if runModeNode then
				runModeNode:stop()
			end
			if ui.progressUI then
				ui.progressUI:destroy()
				ui.progressUI = nil
			end
		end)
	end)
end

local ok, err = pcall(main)
if not ok then
	warn("[Stagehand] failed to start: " .. tostring(err))
end
