local H = require("./harness")
local Setup = require("./setup")
local Node = H.require(H.src.Node)
local Json = H.require(H.src.Json)
local serde = require("@lune/serde")
local task = require("@lune/task")

local describe, it, eq, truthy = H.describe, H.it, H.eq, H.truthy

-- Scripted fake broker: records requests, answers from queues.
local function fakeTransport()
	local t = { kind = "http", requests = {}, attaches = 0, commands = {}, results = {}, events = {}, polls = 0 }
	function t:request(method, path, body)
		-- round-trip through JSON like the wire does
		local decoded = if body ~= nil then serde.decode("json", Json.encode(body)) else nil
		table.insert(self.requests, { method = method, path = path, body = decoded })
		if path == "/attach" then
			self.attaches += 1
			return 200, { nodeId = "n_" .. self.attaches, playerIndex = nil, pollTimeoutMs = 25000, eventFlushMs = 50 }
		elseif path:sub(1, 5) == "/poll" then
			self.polls += 1
			local cmd = table.remove(self.commands, 1)
			if cmd == "410" then
				return 410, { error = { code = "UNKNOWN_NODE", message = "gone" } }
			elseif cmd then
				return 200, { command = cmd }
			end
			task.wait(0.02)
			return 204, nil
		elseif path == "/result" then
			table.insert(self.results, decoded)
			return 200, { ok = true }
		elseif path == "/events" then
			for _, e in ipairs(decoded.events) do
				table.insert(self.events, e)
			end
			return 200, { ack = decoded.events[#decoded.events].seq }
		end
		return 404, nil
	end
	return t
end

local function waitFor(pred, timeout)
	local t0 = os.clock()
	while not pred() and os.clock() - t0 < (timeout or 2) do
		task.wait(0.02)
	end
	return pred()
end

describe("Node", function()
	it("attaches, dispatches commands, posts results and flushes events; re-attaches on 410", function()
		Setup.world()
		local tr = fakeTransport()
		tr.commands = {
			{ id = "c_1", type = "ping", params = {} },
			{
				id = "c_2",
				type = "run_segment",
				params = {
					runId = "r_1",
					segmentId = "seg_1",
					vars = {},
					steps = {
						{
							id = "steps.0",
							verb = "expect",
							name = "instance.exists",
							params = { target = "Workspace.Map" },
							timeoutMs = 1000,
							soft = false,
						},
					},
				},
			},
			{ id = "c_3", type = "inspect", params = { path = "Workspace.Map", depth = 1, limit = 200 } },
			{ id = "c_4", type = "eval", params = { code = "return 1 + 1", env = {} } },
			{ id = "c_5", type = "launch_session", params = { sessionId = "s", mode = "play", players = 1 } },
			{ id = "c_6", type = "bogus", params = {} },
			{ id = "c_7", type = "catalog", params = {} },
			"410",
		}
		local node = Node.new({ role = "edit", transport = tr, version = "0.1.0" })
		node:start()
		truthy(
			waitFor(function()
				return #tr.results >= 7 and tr.attaches >= 2
			end, 3),
			"results: " .. #tr.results .. " attaches: " .. tr.attaches
		)
		node:stop()

		local attach = tr.requests[1]
		eq(attach.path, "/attach")
		eq(attach.body.protocolVersion, 1)
		eq(attach.body.role, "edit")
		eq(attach.body.transport, "http")
		eq(attach.body.pluginVersion, "0.1.0")

		local byId = {}
		for _, r in ipairs(tr.results) do
			byId[r.commandId] = r
		end
		eq(byId.c_1.result.pong, true)
		eq(byId.c_2.ok, true)
		eq(byId.c_2.result.status, "passed")
		eq(byId.c_2.result.steps[1].status, "passed")
		eq(byId.c_3.result.nodes[1].path, "Workspace.Map")
		eq(#byId.c_3.result.nodes[1].children, 2)
		eq(byId.c_4.result.value, 2)
		eq(byId.c_5.ok, false)
		eq(byId.c_5.error.code, "UNKNOWN_COMMAND") -- no launcher in this test
		eq(byId.c_6.error.code, "UNKNOWN_COMMAND")
		truthy(#byId.c_7.result.entries >= 51, "catalog entries")

		local types = {}
		for _, e in ipairs(tr.events) do
			types[e.type] = (types[e.type] or 0) + 1
		end
		truthy(types["node.ready"] and types["node.ready"] >= 1, "node.ready")
		truthy(types["step.started"] == 1 and types["step.passed"] == 1, "step events")
		eq(tr.events[1].type, "node.ready")
		eq(tr.events[1].seq, 1)
		eq(#tr.events[1].catalogHash, 40)
	end)

	it("receive drops a redelivered command id so its handler runs once", function()
		Setup.world()
		local tr = fakeTransport()
		local node = Node.new({ role = "edit", transport = tr, version = "0.1.0" })
		node.nodeId = "n_1"
		local runs = 0
		local original = Node.handlers.ping
		Node.handlers.ping = function()
			runs += 1
			return { pong = true }
		end
		node:receive({ id = "c_1", type = "ping", params = {} })
		node:receive({ id = "c_1", type = "ping", params = {} })
		waitFor(function()
			return #tr.results >= 1
		end, 1)
		task.wait(0.1)
		Node.handlers.ping = original
		eq(runs, 1)
		-- the redelivery is answered from the stored outcome: same command id, same payload, no second run
		truthy(#tr.results >= 1 and #tr.results <= 2, "results: " .. #tr.results)
		for _, r in ipairs(tr.results) do
			eq(r.commandId, "c_1")
			eq(r.result.pong, true)
		end
	end)

	it("a redelivery of a command still running posts only its own result", function()
		Setup.world()
		local tr = fakeTransport()
		local node = Node.new({ role = "edit", transport = tr, version = "0.1.0" })
		node.nodeId = "n_1"
		local runs = 0
		local original = Node.handlers.ping
		Node.handlers.ping = function()
			runs += 1
			task.wait(0.15)
			return { pong = true }
		end
		node:receive({ id = "c_1", type = "ping", params = {} })
		task.wait(0.03)
		node:receive({ id = "c_1", type = "ping", params = {} })
		waitFor(function()
			return #tr.results >= 1
		end, 1)
		task.wait(0.1)
		Node.handlers.ping = original
		eq(runs, 1)
		eq(#tr.results, 1)
	end)

	it("does not retry a result the daemon rejects as conflicting", function()
		Setup.world()
		local tr = fakeTransport()
		local posts = 0
		local base = tr.request
		function tr:request(method, path, body)
			if path == "/result" then
				posts += 1
				return 409, { error = { code = "BAD_REQUEST", message = "conflict" } }
			end
			return base(self, method, path, body)
		end
		local node = Node.new({ role = "edit", transport = tr, version = "0.1.0" })
		node.nodeId = "n_1"
		node:receive({ id = "c_1", type = "ping", params = {} })
		task.wait(0.3)
		eq(posts, 1)
	end)

	it("launch_session passes the node's own daemon port and transport to the launcher", function()
		Setup.world()
		local tr = fakeTransport()
		tr.port = 38493
		tr.commands =
			{ { id = "c_1", type = "launch_session", params = { sessionId = "s_9", mode = "play", players = 1 } } }
		local got = nil
		local launcher = {
			launch = function(_self, params, owner)
				got = { params = params, port = owner.port, transport = owner.transport }
				return { accepted = true }
			end,
		}
		local node = Node.new({ role = "edit", transport = tr, version = "0.1.0", launcher = launcher })
		node:start()
		truthy(
			waitFor(function()
				return #tr.results >= 1
			end, 2),
			"launch result"
		)
		node:stop()
		eq(tr.results[1].ok, true)
		eq(got.params.sessionId, "s_9")
		eq(got.port, 38493)
		eq(got.transport, tr)
	end)

	local function pollPaths(tr)
		local out = {}
		for _, r in ipairs(tr.requests) do
			if r.path:sub(1, 5) == "/poll" then
				table.insert(out, r.path)
			end
		end
		return out
	end

	it("idle edit nodes short-poll; a command switches them to long polls for EDIT_ACTIVE_WINDOW", function()
		Setup.world()
		local window, interval = Node.EDIT_ACTIVE_WINDOW, Node.EDIT_IDLE_POLL_INTERVAL
		Node.EDIT_ACTIVE_WINDOW, Node.EDIT_IDLE_POLL_INTERVAL = 0.3, 0.2
		local tr = fakeTransport()
		local node = Node.new({ role = "edit", transport = tr, version = "0.1.0" })
		node:start()
		task.wait(0.5)
		local idle = pollPaths(tr)
		truthy(#idle >= 2 and #idle <= 4, "idle polls are spaced: " .. #idle)
		for _, p in ipairs(idle) do
			truthy(p:find("&wait=0", 1, true) ~= nil, "idle poll is short: " .. p)
		end
		table.insert(tr.commands, { id = "c_1", type = "ping", params = {} })
		truthy(
			waitFor(function()
				return #tr.results >= 1
			end, 2),
			"ping answered"
		)
		task.wait(0.1)
		local after = pollPaths(tr)
		truthy(after[#after]:find("&wait=0", 1, true) == nil, "long poll after a command: " .. after[#after])
		task.wait(0.6)
		after = pollPaths(tr)
		truthy(after[#after]:find("&wait=0", 1, true) ~= nil, "short again once idle: " .. after[#after])
		node:stop()
		Node.EDIT_ACTIVE_WINDOW, Node.EDIT_IDLE_POLL_INTERVAL = window, interval
	end)

	it("an edit node whose daemon refuses connections hands the port back to the scanner", function()
		Setup.world()
		local interval = Node.EDIT_IDLE_POLL_INTERVAL
		Node.EDIT_IDLE_POLL_INTERVAL = 0.05
		local tr = fakeTransport()
		local alive, failedCalls = true, 0
		local request = tr.request
		function tr:request(method, path, body)
			if path:sub(1, 5) == "/poll" and self.dead then
				table.insert(self.requests, { method = method, path = path })
				return 0, nil, "HttpError: ConnectFail"
			end
			return request(self, method, path, body)
		end
		local node = Node.new({
			role = "edit",
			transport = tr,
			version = "0.1.0",
			canAttach = function()
				return alive
			end,
			onAttachFailed = function()
				failedCalls += 1
				alive = false
			end,
		})
		node:start()
		truthy(
			waitFor(function()
				return node.state == "attached"
			end, 1),
			"attached"
		)
		tr.dead = true
		truthy(
			waitFor(function()
				return failedCalls == 1
			end, 1),
			"onAttachFailed called"
		)
		task.wait(0.2)
		eq(node.nodeId, nil)
		eq(node.state, "connecting")
		eq(tr.attaches, 1) -- gated until the scanner sees the port alive again
		tr.dead = false
		alive = true
		truthy(
			waitFor(function()
				return tr.attaches == 2 and node.state == "attached"
			end, 2),
			"re-attached once the port answers"
		)
		node:stop()
		Node.EDIT_IDLE_POLL_INTERVAL = interval
	end)

	-- Fake Players service: the Lune stub has no GetPlayers/PlayerAdded.
	local function fakePlayers(list)
		local signal = {
			Connect = function()
				return { Disconnect = function() end }
			end,
		}
		return {
			CharacterAutoLoads = true,
			PlayerAdded = signal,
			PlayerRemoving = signal,
			GetPlayers = function()
				return list
			end,
		}
	end

	local function sessionReady(tr)
		for _, e in ipairs(tr.events) do
			if e.type == "session.ready" then
				return e
			end
		end
		return nil
	end

	it("server node emits session.ready once every player's character has a Humanoid", function()
		local _, Instance = Setup.dataModel()
		local char = Instance.new("Model")
		Instance.new("Humanoid").Parent = char
		local Env = H.require(H.src.Env)
		Env.override({ ["service:Players"] = fakePlayers({ { Name = "Alice", UserId = 1, Character = char } }) })
		local tr = fakeTransport()
		local node = Node.new({ role = "server", transport = tr, sessionId = "s_1", expectedPlayers = 1 })
		node:start()
		truthy(
			waitFor(function()
				return sessionReady(tr) ~= nil
			end, 2),
			"session.ready emitted"
		)
		node:stop()
		local ev = sessionReady(tr)
		eq(ev.sessionId, "s_1")
		eq(ev.charactersLoaded, true)
		eq(ev.players[1].name, "Alice")
		eq(ev.players[1].userId, 1)
	end)

	-- `character`: what Alice has (nil = no model at all); the graces are shrunk for the test.
	local function graceCase(sessionId: string, character: any, expectAfter: number, notBefore: number)
		local Env = H.require(H.src.Env)
		Env.override({ ["service:Players"] = fakePlayers({ { Name = "Alice", UserId = 1, Character = character } }) })
		local tr = fakeTransport()
		local grace, noGrace = Node.CHARACTER_GRACE, Node.NO_CHARACTER_GRACE
		Node.CHARACTER_GRACE, Node.NO_CHARACTER_GRACE = 0.8, 0.3
		local node = Node.new({ role = "server", transport = tr, sessionId = sessionId, expectedPlayers = 1 })
		local t0 = os.clock()
		node:start()
		task.wait(notBefore)
		eq(sessionReady(tr), nil) -- still inside the grace period
		truthy(
			waitFor(function()
				return sessionReady(tr) ~= nil
			end, 3),
			"session.ready emitted after the grace period"
		)
		node:stop()
		Node.CHARACTER_GRACE, Node.NO_CHARACTER_GRACE = grace, noGrace
		local ev = sessionReady(tr)
		truthy(os.clock() - t0 >= expectAfter, "waited for the grace period")
		eq(ev.charactersLoaded, false)
		eq(ev.players[1].name, "Alice")
		return os.clock() - t0
	end

	it("server node gives up after NO_CHARACTER_GRACE when no character exists (menu-driven spawns)", function()
		Setup.dataModel()
		local took = graceCase("s_2", nil, 0.3, 0.15)
		truthy(took < 0.8, "did not wait the full CHARACTER_GRACE")
	end)

	it("server node waits CHARACTER_GRACE for a character that is still loading", function()
		local _, Instance = Setup.dataModel()
		graceCase("s_3", Instance.new("Model"), 0.8, 0.5) -- a model with no Humanoid yet
	end)

	it("a progress snapshot with a pause hands the widget an answer function that reports back at once", function()
		Setup.world()
		local tr = fakeTransport()
		local shown = {}
		local ui = {
			progressUI = {
				update = function(_, snap, mine, answer)
					table.insert(shown, { snap = snap, mine = mine, answer = answer })
				end,
				destroy = function() end,
			},
		}
		tr.commands = {
			{ id = "c_1", type = "progress", params = { runId = "r_1", status = "running", steps = {} } },
			{
				id = "c_2",
				type = "progress",
				params = {
					runId = "r_1",
					status = "running",
					steps = {},
					pause = { stepId = "steps.1", message = "x" },
				},
			},
		}
		local node = Node.new({ role = "edit", transport = tr, version = "0.1.0", ui = ui, plugin = {} })
		node:start()
		truthy(
			waitFor(function()
				return #shown == 2
			end),
			"snapshots shown: " .. #shown
		)
		eq(shown[1].answer, nil)
		shown[2].answer("problem", "the dash is too short")
		local function response()
			for _, e in ipairs(tr.events) do
				if e.type == "pause.response" then
					return e
				end
			end
			return nil
		end
		truthy(waitFor(response), "no pause.response")
		local e = response()
		eq(e.runId, "r_1")
		eq(e.stepId, "steps.1")
		eq(e.action, "problem")
		eq(e.note, "the dash is too short")
		node:stop()
	end)
end)
