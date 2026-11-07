local H = require("./harness")
local Setup = require("./setup")
local Env = H.require(H.src.Env)
local Json = H.require(H.src.Json)
local Signal = H.require(H.src.Signal)
local Node = H.require(H.src.Node)
local Framing = H.require(H.src.Transport.Framing)
local Link = H.require(H.src.Transport.Link)
local Hub = H.require(H.src.Transport.Native)
local Peer = H.require(H.src.Transport.Peer)
local serde = require("@lune/serde")
local task = require("@lune/task")

local describe, it, eq, truthy = H.describe, H.it, H.eq, H.truthy

local function waitFor(pred, timeout)
	local t0 = os.clock()
	while not pred() and os.clock() - t0 < (timeout or 2) do
		task.wait(0.01)
	end
	return pred()
end

local function setupEnv()
	Setup.dataModel()
	Env.override({
		["service:HttpService"] = {
			JSONDecode = function(_, s)
				return serde.decode("json", s)
			end,
		},
		Enum = { PluginConnectionTargetType = { Test = "Test", Edit = "Edit" } },
	})
end

-- A stand-in for the PluginChannel endpoint: per-handle journals with the real sequence/receipt rules.
local function fakeEndpoint()
	local ep = {
		handles = { "h1" },
		sent = {}, -- handle -> { { seq, data } }
		inbox = {}, -- handle -> { string }
		failures = {}, -- queue of { commit = bool, message = string } consumed by send
		sendCalls = 0,
		closedHandles = {},
		Changed = Signal.new(),
	}
	function ep:ready()
		return true
	end
	function ep:sessions()
		return table.clone(self.handles)
	end
	function ep:send(handle, seq, data)
		task.wait(0.001) -- the real endpoint yields while the observer commits
		self.sendCalls += 1
		local log = self.sent[handle] or {}
		self.sent[handle] = log
		local last = log[#log]
		local lastSeq = if last then last.seq else 0
		local failure = table.remove(self.failures, 1)
		if seq == lastSeq then
			if last.data ~= data then
				error("sequence conflict")
			end
		elseif seq ~= lastSeq + 1 then
			error("sequence conflict")
		else
			if not failure or failure.commit then
				table.insert(log, { seq = seq, data = data })
			end
		end
		if failure then
			error(failure.message)
		end
		return { seq = seq, cursor = seq }
	end
	function ep:read(handle, cursor)
		local box = self.inbox[handle] or {}
		local data = box[cursor + 1]
		if data ~= nil then
			return { available = true, data = data, cursor = cursor + 1, status = "running" }
		end
		return {
			available = false,
			cursor = cursor,
			status = if self.closedHandles[handle] then "completed" else "running",
		}
	end
	function ep:close(handle)
		self.closedHandles[handle] = true
	end
	function ep:destroy() end
	function ep:daemonSend(handle, msg)
		self.inbox[handle] = self.inbox[handle] or {}
		table.insert(self.inbox[handle], if type(msg) == "string" then msg else Json.encode(msg))
		self.Changed:Fire()
	end
	function ep:decodedSent(handle)
		local out = {}
		for _, m in ipairs(self.sent[handle] or {}) do
			table.insert(out, serde.decode("json", m.data))
		end
		return out
	end
	return ep
end

local function fakeConn(targetId)
	local c = { Type = "Test", TargetId = targetId, Connected = true, sent = {}, changed = Signal.new() }
	function c:BindToMessage(fn)
		self.handler = fn
		return {
			Disconnect = function() end,
		}
	end
	function c:SendMessage(m)
		table.insert(self.sent, m)
	end
	function c:GetPropertyChangedSignal(_)
		return self.changed
	end
	function c:drop()
		self.Connected = false
		self.changed:Fire()
	end
	function c:fromPeer(msg)
		self.handler(Json.encode(msg))
	end
	function c:decodedSent()
		local out = {}
		for _, m in ipairs(self.sent) do
			table.insert(out, serde.decode("json", m))
		end
		return out
	end
	return c
end

local function fakeService(conns)
	local svc = { Connected = Signal.new(), conns = conns or {} }
	function svc:CanHaveConnectionType()
		return true
	end
	function svc:GetPluginConnectionsOfType(t)
		local out = {}
		for _, c in ipairs(self.conns) do
			if c.Type == t then
				table.insert(out, c)
			end
		end
		return out
	end
	return svc
end

describe("Transport/Framing", function()
	it("passes small messages and chunks large ones with a verified hash", function()
		eq(#Framing.frame('{"t":"x"}', "a"), 1)
		local big = Json.encode({ t = "res", data = string.rep('x"\\é', 200000) })
		local frames = Framing.frame(big, "x1")
		truthy(#frames > 3, "chunked")
		local r = Framing.Reassembler.new()
		local out = nil
		for _, f in ipairs(frames) do
			truthy(#f < 1024 * 1024, "chunk under 1 MiB")
			out = r:accept(serde.decode("json", f))
		end
		eq(out, big)
	end)

	it("rejects unknown, out-of-order and corrupted transfers", function()
		local frames = {}
		for _, f in ipairs(Framing.frame(string.rep("y", 600000), "x2")) do
			table.insert(frames, serde.decode("json", f))
		end
		local ok = pcall(function()
			Framing.Reassembler.new():accept(frames[2])
		end)
		eq(ok, false)
		local r = Framing.Reassembler.new()
		r:accept(frames[1])
		eq(
			pcall(function()
				r:accept(frames[3])
			end),
			false
		)
		local bad = Framing.Reassembler.new()
		frames[#frames].d = "tampered" .. frames[#frames].d
		local failed = false
		for _, f in ipairs(frames) do
			local okChunk = pcall(function()
				bad:accept(f)
			end)
			failed = failed or not okChunk
		end
		truthy(failed, "hash mismatch detected")
	end)
end)

describe("Transport/Link", function()
	it("sends in order with allocated sequences and lets results overtake queued events", function()
		setupEnv()
		local ep = fakeEndpoint()
		local link = Link.new({ endpoint = ep, handle = "h1", onMessage = function() end, onFatal = function() end })
		link:enqueue({ n = 1 }, 1)
		link:enqueue({ n = 2 }, 1)
		link:enqueue({ n = 3 }, 0)
		truthy(
			waitFor(function()
				return #(ep.sent.h1 or {}) == 3
			end),
			"sent"
		)
		local order = {}
		for _, m in ipairs(ep:decodedSent("h1")) do
			table.insert(order, m.n)
		end
		-- n=1 was already in flight; the result (priority 0) goes before the still-queued n=2
		eq(table.concat(order, ","), "1,3,2")
		eq(ep.sent.h1[3].seq, 3)
		eq(link:snapshot().sent, 3)
	end)

	it("retries the exact bytes after a timeout that committed, delivering once", function()
		setupEnv()
		local ep = fakeEndpoint()
		table.insert(ep.failures, { commit = true, message = "Channel request timed out; delivery is unknown" })
		local done = nil
		local link = Link.new({ endpoint = ep, handle = "h1", onMessage = function() end, onFatal = function() end })
		link:enqueue({ n = 1 }, 0, function(ok)
			done = ok
		end)
		truthy(
			waitFor(function()
				return done ~= nil
			end, 3),
			"committed"
		)
		eq(done, true)
		eq(#ep.sent.h1, 1)
		eq(ep.sendCalls, 2)
		eq(link:snapshot().sent, 1)
	end)

	it("fails the link on a conflicting sequence and reports pending commits as failed", function()
		setupEnv()
		local ep = fakeEndpoint()
		ep.sent.h1 = { { seq = 5, data = "{}" } } -- the channel is ahead of this link
		local fatal, done = nil, nil
		local link = Link.new({
			endpoint = ep,
			handle = "h1",
			onMessage = function() end,
			onFatal = function(r)
				fatal = r
			end,
		})
		link:enqueue({ n = 1 }, 0, function(ok)
			done = ok
		end)
		truthy(
			waitFor(function()
				return fatal ~= nil
			end),
			"fatal"
		)
		truthy(string.find(fatal, "conflict"), fatal)
		eq(done, false)
		eq(link.closed, true)
	end)

	it("applies inbound messages once, skips a poison message and reassembles chunks", function()
		setupEnv()
		local ep = fakeEndpoint()
		local got = {}
		local link = Link.new({
			endpoint = ep,
			handle = "h1",
			onMessage = function(m)
				table.insert(got, m.n or m.big and #m.big)
			end,
			onFatal = function() end,
		})
		ep:daemonSend("h1", { n = 1 })
		ep:daemonSend("h1", "not json")
		ep:daemonSend("h1", "")
		for _, f in ipairs(Framing.frame(Json.encode({ big = string.rep("z", 700000) }), "t1")) do
			ep:daemonSend("h1", f)
		end
		ep:daemonSend("h1", { n = 2 })
		link:wake()
		truthy(
			waitFor(function()
				return #got == 3
			end, 3),
			"got " .. #got
		)
		eq(got[1], 1)
		eq(got[2], 700000)
		eq(got[3], 2)
		link:wake()
		task.wait(0.05)
		eq(#got, 3)
	end)

	it("a closed channel ends the link once buffered data is drained", function()
		setupEnv()
		local ep = fakeEndpoint()
		local got, fatal = 0, nil
		local link = Link.new({
			endpoint = ep,
			handle = "h1",
			onMessage = function()
				got += 1
			end,
			onFatal = function(r)
				fatal = r
			end,
		})
		ep:daemonSend("h1", { n = 1 })
		ep.closedHandles.h1 = true
		link:wake()
		truthy(waitFor(function()
			return fatal ~= nil
		end))
		eq(got, 1)
	end)
end)

describe("Transport/Native hub", function()
	local function newHub(ep, svc, extra)
		local created, dropped, serverPeers = {}, {}, {}
		local received = {}
		local launcher = { current = nil }
		local opts = {
			plugin = {},
			Channel = {
				open = function()
					return ep
				end,
			},
			connectionService = svc,
			version = "t",
			launcher = launcher,
			placeInfo = function()
				return { placeId = 7, placeName = "P" }
			end,
			makeEditNode = function(session)
				local node = {
					nodeId = "n_1",
					receive = function(_, cmd)
						table.insert(received, cmd)
					end,
				}
				table.insert(created, { node = node, session = session })
				return node
			end,
			dropEditNode = function(node)
				table.insert(dropped, node)
			end,
			onServerPeer = function(sid)
				table.insert(serverPeers, sid)
			end,
		}
		for k, v in pairs(extra or {}) do
			opts[k] = v
		end
		local hub = Hub.new(opts)
		hub:start()
		return hub,
			{
				created = created,
				dropped = dropped,
				serverPeers = serverPeers,
				received = received,
				launcher = launcher,
			}
	end

	local function linkUp(ep, hub, ctx)
		ep:daemonSend("h1", { t = "hello", v = 1, route = "rA", version = "x" })
		truthy(
			waitFor(function()
				return #ctx.created == 1
			end),
			"edit node created"
		)
		truthy(
			waitFor(function()
				return #(ep.sent.h1 or {}) >= 1
			end),
			"welcome sent"
		)
		return hub.byRoute.rA
	end

	it("welcomes the daemon and creates one Edit node per session", function()
		setupEnv()
		local ep = fakeEndpoint()
		local hub, ctx = newHub(ep, fakeService())
		linkUp(ep, hub, ctx)
		local welcome = ep:decodedSent("h1")[1]
		eq(welcome.t, "welcome")
		eq(welcome.placeId, 7)
		eq(hub:status().sessions[1].route, "rA")
	end)

	it("carries attach as a round trip and result/events as commit-acknowledged, never over HTTP", function()
		setupEnv()
		local ep = fakeEndpoint()
		local hub, ctx = newHub(ep, fakeService())
		local session = linkUp(ep, hub, ctx)
		local status, data
		task.spawn(function()
			status, data = session.transport:request("POST", "/attach", { role = "edit" })
		end)
		truthy(
			waitFor(function()
				return #ep.sent.h1 >= 2
			end),
			"attach sent"
		)
		local req = ep:decodedSent("h1")[2]
		eq(req.t, "req")
		eq(req.ack, "reply")
		ep:daemonSend("h1", { t = "res", rid = req.rid, status = 200, data = { nodeId = "n_9" } })
		truthy(
			waitFor(function()
				return status ~= nil
			end),
			"attach reply"
		)
		eq(status, 200)
		eq(data.nodeId, "n_9")

		local rStatus, rData
		task.spawn(function()
			rStatus, rData =
				session.transport:request("POST", "/events", { node = "n_9", events = { { seq = 4 }, { seq = 5 } } })
		end)
		truthy(
			waitFor(function()
				return rStatus ~= nil
			end),
			"events committed"
		)
		eq(rStatus, 200)
		eq(rData.ack, 5)
		local last = ep:decodedSent("h1")[3]
		eq(last.ack, "commit")
		eq(last.path, "/events")
	end)

	it("routes commands to the edit node and pushes unknown targets back as gone", function()
		setupEnv()
		local ep = fakeEndpoint()
		local hub, ctx = newHub(ep, fakeService())
		linkUp(ep, hub, ctx)
		ep:daemonSend("h1", { t = "cmd", node = "n_1", command = { id = "r.c_1", type = "ping", params = {} } })
		ep:daemonSend("h1", { t = "cmd", node = "n_404", command = { id = "r.c_2", type = "ping", params = {} } })
		truthy(
			waitFor(function()
				return #ctx.received == 1
			end),
			"edit node got it"
		)
		eq(ctx.received[1].id, "r.c_1")
		truthy(
			waitFor(function()
				return #ep.sent.h1 >= 2
			end),
			"gone sent"
		)
		local gone = ep:decodedSent("h1")[2]
		eq(gone.t, "gone")
		eq(gone.node, "n_404")
	end)

	describe("playtest peers", function()
		local function attachBody(role, sid)
			return Json.encode({ protocolVersion = 1, role = role, sessionId = sid, placeId = 0, placeName = "x" })
		end
		local function peerAttach(conn, role, sid, route)
			conn:fromPeer({
				t = "req",
				rid = "p1",
				route = route or "rA",
				method = "POST",
				path = "/attach",
				body = attachBody(role, sid),
			})
		end

		it("refuses an attach that matches no pending launch", function()
			setupEnv()
			local ep = fakeEndpoint()
			local conn = fakeConn("T1")
			local hub, ctx = newHub(ep, fakeService({ conn }))
			linkUp(ep, hub, ctx)
			peerAttach(conn, "server", "s_1")
			truthy(
				waitFor(function()
					return #conn.sent == 1
				end),
				"reply"
			)
			local res = conn:decodedSent()[1]
			eq(res.status, 409)
			eq(#ep.sent.h1, 1) -- only the welcome: nothing was forwarded
		end)

		it("forwards a validated attach, routes commands and events, and enforces node ownership", function()
			setupEnv()
			local ep = fakeEndpoint()
			local conn = fakeConn("T1")
			local hub, ctx = newHub(ep, fakeService({ conn }))
			linkUp(ep, hub, ctx)
			ctx.launcher.current = { sessionId = "s_1", route = "rA" }
			peerAttach(conn, "server", "s_1")
			truthy(
				waitFor(function()
					return #ep.sent.h1 >= 2
				end),
				"forwarded"
			)
			local fwd = ep:decodedSent("h1")[2]
			eq(fwd.path, "/attach")
			ep:daemonSend("h1", { t = "res", rid = fwd.rid, status = 200, data = { nodeId = "n_5" } })
			truthy(
				waitFor(function()
					return #conn.sent >= 1
				end),
				"peer reply"
			)
			eq(conn:decodedSent()[1].status, 200)
			eq(conn:decodedSent()[1].data.nodeId, "n_5")
			eq(ctx.serverPeers[1], "s_1")

			-- daemon command → that peer
			ep:daemonSend("h1", { t = "cmd", node = "n_5", command = { id = "r.c_9", type = "ping", params = {} } })
			truthy(
				waitFor(function()
					return #conn.sent >= 2
				end),
				"command pushed"
			)
			local pushed = conn:decodedSent()[2]
			eq(pushed.t, "cmd")
			eq(pushed.command.id, "r.c_9")

			-- result from the peer: acknowledged only after the channel committed it
			conn:fromPeer({
				t = "req",
				rid = "p2",
				route = "rA",
				node = "n_5",
				method = "POST",
				path = "/result",
				body = Json.encode({ node = "n_5", commandId = "r.c_9", ok = true, result = {} }),
			})
			truthy(
				waitFor(function()
					return #conn.sent >= 3
				end),
				"result acked"
			)
			local ack = conn:decodedSent()[3]
			eq(ack.rid, "p2")
			eq(ack.status, 200)
			local committed = ep:decodedSent("h1")[3]
			eq(committed.path, "/result")
			eq(committed.ack, "commit")

			-- a peer cannot speak for another node
			conn:fromPeer({
				t = "req",
				rid = "p3",
				route = "rA",
				node = "n_5",
				method = "POST",
				path = "/events",
				body = Json.encode({ node = "n_1", events = {} }),
			})
			truthy(waitFor(function()
				return #conn.sent >= 4
			end))
			eq(conn:decodedSent()[4].status, 400)
		end)

		it("rejects a second server for the same session and reports a vanished peer as gone", function()
			setupEnv()
			local ep = fakeEndpoint()
			local c1, c2 = fakeConn("T1"), fakeConn("T2")
			local hub, ctx = newHub(ep, fakeService({ c1, c2 }))
			linkUp(ep, hub, ctx)
			ctx.launcher.current = { sessionId = "s_1", route = "rA" }
			peerAttach(c1, "server", "s_1")
			truthy(waitFor(function()
				return #ep.sent.h1 >= 2
			end))
			ep:daemonSend(
				"h1",
				{ t = "res", rid = ep:decodedSent("h1")[2].rid, status = 200, data = { nodeId = "n_5" } }
			)
			truthy(waitFor(function()
				return #c1.sent >= 1
			end))
			peerAttach(c2, "server", "s_1")
			truthy(waitFor(function()
				return #c2.sent >= 1
			end))
			eq(c2:decodedSent()[1].status, 409)
			c1:drop()
			truthy(
				waitFor(function()
					return #ep.sent.h1 >= 3
				end),
				"gone"
			)
			local gone = ep:decodedSent("h1")[3]
			eq(gone.t, "gone")
			eq(gone.node, "n_5")
			eq(hub.nodeOwners.n_5, nil)
		end)

		it("binds a connection that appears after start exactly once and answers probes", function()
			setupEnv()
			local ep = fakeEndpoint()
			local svc = fakeService()
			local hub, ctx = newHub(ep, svc)
			linkUp(ep, hub, ctx)
			local conn = fakeConn("T9")
			svc.Connected:Fire(conn)
			svc.Connected:Fire(conn)
			local binds = 0
			local original = conn.BindToMessage
			conn.BindToMessage = function(self, fn)
				binds += 1
				return original(self, fn)
			end
			conn:fromPeer({ t = "probe", rid = "x" })
			truthy(waitFor(function()
				return #conn.sent == 1
			end))
			eq(conn:decodedSent()[1].t, "probe-ok")
			eq(binds, 0) -- bound once, at the first Connected
		end)

		it("closes peers and the Edit node when the daemon session disappears", function()
			setupEnv()
			local ep = fakeEndpoint()
			local conn = fakeConn("T1")
			local hub, ctx = newHub(ep, fakeService({ conn }))
			linkUp(ep, hub, ctx)
			ep.handles = {}
			ep.Changed:Fire()
			truthy(
				waitFor(function()
					return #ctx.dropped == 1
				end),
				"edit node dropped"
			)
			eq(next(hub.sessions), nil)
		end)
	end)
end)

describe("Transport/Peer", function()
	it("probes the hub, relays requests and delivers pushed commands", function()
		setupEnv()
		local conn = fakeConn("EDIT")
		conn.Type = "Edit"
		local svc = fakeService({ conn })
		-- a scripted hub on the other end
		function conn:SendMessage(m)
			local msg = serde.decode("json", m)
			task.spawn(function()
				if msg.t == "probe" then
					self.handler(Json.encode({ t = "probe-ok", rid = msg.rid }))
				elseif msg.t == "req" then
					self.handler(Json.encode({ t = "res", rid = msg.rid, status = 200, data = { nodeId = "n_2" } }))
				end
			end)
		end
		local transport, why = nil, nil
		task.spawn(function()
			transport, why = Peer.connect({ route = "rA", connectionService = svc, timeout = 1 })
		end)
		truthy(
			waitFor(function()
				return transport ~= nil or why ~= nil
			end),
			"connected"
		)
		truthy(transport, tostring(why))
		eq(transport.kind, "native")
		eq(transport.push, true)
		local status, data
		task.spawn(function()
			status, data = transport:request("POST", "/attach", { role = "client", sessionId = "s_1" })
		end)
		truthy(waitFor(function()
			return status ~= nil
		end))
		eq(status, 200)
		eq(data.nodeId, "n_2")

		local got
		transport.onCommand = function(c)
			got = c
		end
		conn.handler(Json.encode({ t = "cmd", command = { id = "c_1", type = "ping" } }))
		eq(got.id, "c_1")
	end)

	it("reports a missing hub after the probe times out", function()
		setupEnv()
		local conn = fakeConn("EDIT")
		conn.Type = "Edit"
		local transport, why = nil, nil
		local done = false
		task.spawn(function()
			transport, why = Peer.connect({
				route = "rA",
				connectionService = fakeService({ conn }),
				timeout = 1,
				probeTimeout = 0.1,
			})
			done = true
		end)
		truthy(waitFor(function()
			return done
		end, 2))
		eq(transport, nil)
		truthy(string.find(tostring(why), "no native Stagehand hub"), tostring(why))
	end)
end)

describe("Node over a push transport", function()
	it("attaches, receives pushed commands, posts commit-acked results and never polls", function()
		setupEnv()
		local requests = {}
		local tr = { kind = "native", push = true }
		function tr:request(method, path, body)
			local decoded = if body ~= nil then serde.decode("json", Json.encode(body)) else nil
			table.insert(requests, { method = method, path = path, body = decoded })
			if path == "/attach" then
				return 200, { nodeId = "n_1", eventFlushMs = 50 }
			elseif path == "/events" then
				return 200, { ack = decoded.events[#decoded.events].seq }
			end
			return 200, { ok = true }
		end
		local node = Node.new({ role = "edit", transport = tr, version = "t" })
		node:start()
		truthy(
			waitFor(function()
				return node.nodeId == "n_1" and tr.onCommand ~= nil
			end),
			"attached"
		)
		tr.onCommand({ id = "r.c_1", type = "ping", params = {} })
		truthy(
			waitFor(function()
				for _, r in ipairs(requests) do
					if r.path == "/result" then
						return true
					end
				end
				return false
			end),
			"result posted"
		)
		task.wait(0.4) -- an idle push node must stay quiet
		node:stop()
		for _, r in ipairs(requests) do
			truthy(string.sub(r.path, 1, 5) ~= "/poll", "no polling: " .. r.path)
		end
		local attach = requests[1]
		eq(attach.body.transport, "native")
		-- a 410 nack makes the node attach again
		node.running = true
		tr.onNack(410, {})
		eq(node.nodeId, nil)
		node.running = false
	end)
end)
