--!nonstrict
--[[
	Native — the Edit DataModel's side of the Studio plugin channel (docs/protocol.md "Native transport").

	One `Hub` per Edit plugin. It owns the plugin's channel endpoint and, for every daemon that opened a session
	on it, a `Link` (ordered durable stream) plus an Edit `Node` whose transport is that link. Playtest peers
	(the server and client DataModels of a test) reach their daemon through the Edit DataModel over
	PluginConnectionService; the hub forwards their attach/events/result requests on the launching daemon's link
	and pushes the daemon's commands back to the right peer.

	  daemon ⇄ Link ⇄ Hub ⇄ PluginConnection ⇄ Peer (server / client DataModel)

	Results and events are acknowledged to their producer only once the channel committed them ("commit" acks),
	so a result survives the playtest shutting down right after it was sent. Attach is a round trip (the daemon
	assigns the node id). The hub never uses HttpService:RequestAsync.
]]

local Env = require(script.Parent.Parent.Env)
local Json = require(script.Parent.Parent.Json)
local Link = require(script.Parent.Link)

local Hub = {}
Hub.__index = Hub

Hub.WIRE_VERSION = 1
Hub.ROUND_TRIP_TIMEOUT = 30 -- seconds to wait for the daemon's reply to an attach
Hub.COMMIT_TIMEOUT = 60 -- seconds to wait for the channel to commit a result/events batch
Hub.COMMIT_MEMO = 256 -- commit-acknowledged requests remembered to forward a late rejection

local function decode(text: any): any
	local hs = Env.service("HttpService")
	local ok, value = pcall(function()
		return hs:JSONDecode(text)
	end)
	return if ok then value else nil
end

function Hub.new(opts: { [string]: any })
	return setmetatable({
		opts = opts,
		endpoint = nil,
		sessions = {}, -- channel handle -> session
		byRoute = {}, -- daemon route id -> session
		peers = {}, -- PluginConnection TargetId -> peer
		bound = {}, -- PluginConnection -> true (each connection is bound exactly once)
		nodeOwners = {}, -- daemon node id -> peer
		serverPeers = {}, -- sessionId -> TargetId of the real server peer
		expected = {}, -- sessionId -> { route } announced by a daemon (attach mode)
		ridCounter = 0,
		syncing = false,
		syncAgain = false,
		lastError = nil,
		stopped = false,
	}, Hub)
end

-- Lifecycle ----------------------------------------------------------------------------------

--- Open the endpoint and start watching sessions and playtest peers. Raises when the SDK cannot open one.
function Hub:start()
	local Channel = self.opts.Channel
	self.endpoint = Channel.open(self.opts.plugin, self.opts.name or "stagehand")
	self.endpoint.Changed:Connect(function()
		self:_schedule()
	end)
	self:_watchPeers()
	self:_schedule()
end

function Hub:ready(): boolean
	return self.endpoint ~= nil and self.endpoint:ready()
end

function Hub:stop()
	self.stopped = true
	for _, session in pairs(table.clone(self.sessions)) do
		self:_closeSession(session, "plugin unloading", true)
	end
	if self.endpoint then
		pcall(function()
			self.endpoint:destroy()
		end)
	end
end

function Hub:_schedule()
	if self.syncing then
		self.syncAgain = true
		return
	end
	self.syncing = true
	Env.task().spawn(function()
		repeat
			self.syncAgain = false
			local ok, err = pcall(function()
				self:_sync()
			end)
			if not ok then
				self.lastError = tostring(err)
				Env.warn("[Stagehand] native sync failed: " .. tostring(err))
			end
		until not self.syncAgain
		self.syncing = false
	end)
end

function Hub:_sync()
	if self.stopped or not self:ready() then
		return
	end
	local handles = self.endpoint:sessions()
	local live = {}
	for _, handle in ipairs(handles) do
		live[handle] = true
		if not self.sessions[handle] then
			self:_openSession(handle)
		end
	end
	for handle, session in pairs(table.clone(self.sessions)) do
		if not live[handle] then
			self:_closeSession(session, "session closed by the daemon", true)
		else
			session.link:wake()
		end
	end
end

--- Does a live native session belong to the daemon with this route id?
function Hub:hasRoute(route: any): boolean
	return type(route) == "string" and self.byRoute[route] ~= nil
end

-- Sessions (one per daemon) -------------------------------------------------------------------

function Hub:_openSession(handle: string)
	local session = { handle = handle, pending = {}, commits = {}, commitOrder = {}, editNode = nil, route = nil }
	session.link = Link.new({
		endpoint = self.endpoint,
		handle = handle,
		onMessage = function(msg)
			self:_onMessage(session, msg)
		end,
		onFatal = function(reason)
			self:_closeSession(session, reason, false)
		end,
	})
	session.transport = self:_transport(session)
	self.sessions[handle] = session
	session.link:wake()
end

function Hub:_closeSession(session: any, reason: string, closeLink: boolean)
	if self.sessions[session.handle] ~= session then
		return
	end
	self.sessions[session.handle] = nil
	if session.route and self.byRoute[session.route] == session then
		self.byRoute[session.route] = nil
	end
	Env.warn(`[Stagehand] native session {session.handle} closed: {reason}`)
	for _, wait in pairs(table.clone(session.pending)) do
		wait(nil, "channel closed")
	end
	if session.editNode and self.opts.dropEditNode then
		pcall(self.opts.dropEditNode, session.editNode, session)
	end
	session.editNode = nil
	for id, peer in pairs(table.clone(self.peers)) do
		if peer.session == session then
			if peer.nodeId then
				self.nodeOwners[peer.nodeId] = nil
			end
			if peer.sessionId and self.serverPeers[peer.sessionId] == id then
				self.serverPeers[peer.sessionId] = nil
			end
			peer.session = nil
			pcall(function()
				if peer.conn.Connected then
					peer.conn:SendMessage(Json.encode({ t = "bye", reason = reason }))
				end
			end)
		end
	end
	if closeLink then
		session.link:close(reason)
		pcall(function()
			self.endpoint:close(session.handle)
		end)
	end
end

function Hub:_onMessage(session: any, msg: any)
	if type(msg) ~= "table" then
		return
	end
	if msg.t == "hello" then
		if session.route then
			return
		end
		session.route = tostring(msg.route)
		self.byRoute[session.route] = session
		local info = if self.opts.placeInfo then self.opts.placeInfo() else {}
		session.link:enqueue(
			Json.ordered({ "t", "v", "version", "placeId", "placeName" }, {
				t = "welcome",
				v = Hub.WIRE_VERSION,
				version = self.opts.version,
				placeId = info.placeId,
				placeName = info.placeName,
			}),
			0
		)
		if self.opts.makeEditNode then
			session.editNode = self.opts.makeEditNode(session)
		end
	elseif msg.t == "res" then
		local wait = session.pending[msg.rid]
		if wait then
			wait(msg)
		else
			local nack = session.commits[msg.rid]
			if nack then
				session.commits[msg.rid] = nil
				nack(msg.status, msg.data)
			end
		end
	elseif msg.t == "cmd" then
		self:_routeCommand(session, msg)
	elseif msg.t == "expect" then
		if type(msg.sessionId) == "string" and session.route then
			self.expected[msg.sessionId] = { route = session.route }
		end
	elseif msg.t == "bye" then
		self:_closeSession(session, tostring(msg.reason or "daemon said bye"), true)
	end
end

function Hub:_routeCommand(session: any, msg: any)
	local node = msg.node
	local edit = session.editNode
	if edit and edit.nodeId == node then
		edit:receive(msg.command)
		return
	end
	local peer = self.nodeOwners[node]
	local delivered = false
	if peer and peer.session == session then
		delivered = pcall(function()
			assert(peer.conn.Connected, "peer disconnected")
			peer.conn:SendMessage(Json.encode({ t = "cmd", command = msg.command }))
		end)
	end
	if not delivered then
		-- the target data model is gone: the daemon reports its in-flight work as interrupted
		session.link:enqueue({ t = "gone", node = node, reason = "peer not connected" }, 0)
	end
end

-- Requests on a session's link ------------------------------------------------------------------

function Hub:_rid(): string
	self.ridCounter += 1
	return "q" .. tostring(self.ridCounter)
end

--- A node's request, carried by `session`'s link. `/attach` waits for the daemon's reply; `/result` and
--- `/events` return once the channel committed the message (the daemon applies it from its journal).
--- Returns (status, data, err) like Transport/Http.
function Hub:request(session: any, method: string, path: string, body: any, onNack: ((number, any) -> ())?)
	local link = session.link
	if link.closed then
		return 0, nil, "channel closed"
	end
	local task = Env.task()
	local text = if type(body) == "string" then body else Json.encode(body)
	local rid = self:_rid()
	local co = coroutine.running()
	local finished = false
	local yielded = false
	local early = nil -- an outcome that arrived before this thread yielded (a synchronous send/commit)
	local timer
	local function finish(...)
		if finished then
			return
		end
		finished = true
		if timer then
			task.cancel(timer)
		end
		session.pending[rid] = nil
		if yielded then
			task.spawn(co, ...)
		else
			early = table.pack(...)
		end
	end
	if path == "/attach" then
		session.pending[rid] = function(res, err)
			if res == nil then
				finish(0, nil, err)
			else
				finish(res.status, res.data, nil)
			end
		end
		timer = task.delay(Hub.ROUND_TRIP_TIMEOUT, function()
			timer = nil
			finish(0, nil, "timed out waiting for the daemon")
		end)
		link:enqueue(
			{ t = "req", rid = rid, method = method, path = path, ack = "reply", body = text },
			0,
			function(ok, err)
				if not ok then
					finish(0, nil, err)
				end
			end
		)
	elseif path == "/result" or path == "/events" then
		if onNack then
			session.commits[rid] = onNack
			table.insert(session.commitOrder, rid)
			if #session.commitOrder > Hub.COMMIT_MEMO then
				session.commits[table.remove(session.commitOrder, 1)] = nil
			end
		end
		local ack = nil
		if path == "/events" then
			local decoded = if type(body) == "table" then body else decode(body)
			local events = decoded and decoded.events
			ack = events and events[#events] and events[#events].seq
		end
		timer = task.delay(Hub.COMMIT_TIMEOUT, function()
			timer = nil
			finish(0, nil, "timed out waiting for the channel to commit")
		end)
		link:enqueue(
			{
				t = "req",
				rid = rid,
				node = type(body) == "table" and body.node or nil,
				method = method,
				path = path,
				ack = "commit",
				body = text,
			},
			if path == "/result" then 0 else 1,
			function(ok, err)
				if ok then
					finish(200, if ack ~= nil then { ack = ack } else { ok = true }, nil)
				else
					finish(0, nil, err)
				end
			end
		)
	else
		return 404, nil, "path not carried by the native transport: " .. path
	end
	if early then
		return table.unpack(early, 1, early.n)
	end
	yielded = true
	return coroutine.yield()
end

--- The transport object an Edit-side Node uses for one session.
function Hub:_transport(session: any)
	local hub = self
	local transport = { kind = "native", push = true, label = "native", session = session }
	transport.request = function(_, method: string, path: string, body: any?)
		return hub:request(session, method, path, body, function(status, data)
			if transport.onNack then
				transport.onNack(status, data)
			end
		end)
	end
	return transport
end

-- Playtest peers ---------------------------------------------------------------------------------

function Hub:_watchPeers()
	local svc = self.opts.connectionService or Env.service("PluginConnectionService")
	if not svc then
		return
	end
	local testType = Env.Enum().PluginConnectionTargetType.Test
	-- subscribe before enumerating so a connection made in between is never missed; each is bound once
	svc.Connected:Connect(function(conn)
		self:_bindPeer(conn, testType)
	end)
	local ok, existing = pcall(function()
		return svc:GetPluginConnectionsOfType(testType)
	end)
	if ok then
		for _, conn in ipairs(existing) do
			self:_bindPeer(conn, testType)
		end
	end
end

function Hub:_bindPeer(conn: any, testType: any)
	if conn.Type ~= testType or not conn.Connected or self.bound[conn] then
		return
	end
	self.bound[conn] = true
	local peer = { conn = conn, targetId = conn.TargetId, nodeId = nil, session = nil, role = nil, sessionId = nil }
	self.peers[peer.targetId] = peer
	conn:BindToMessage(function(raw)
		Env.task().spawn(function()
			self:_onPeerMessage(peer, raw)
		end)
	end)
	conn:GetPropertyChangedSignal("Connected"):Connect(function()
		if not conn.Connected then
			self:_peerGone(peer)
		end
	end)
end

function Hub:_peerGone(peer: any)
	if self.peers[peer.targetId] == peer then
		self.peers[peer.targetId] = nil
	end
	if peer.nodeId and self.nodeOwners[peer.nodeId] == peer then
		self.nodeOwners[peer.nodeId] = nil
		local session = peer.session
		if session and not session.link.closed then
			session.link:enqueue({ t = "gone", node = peer.nodeId, reason = "data model disconnected" }, 0)
		end
	end
	if peer.sessionId and self.serverPeers[peer.sessionId] == peer.targetId then
		self.serverPeers[peer.sessionId] = nil
	end
end

local function reply(peer: any, rid: any, status: number, data: any)
	pcall(function()
		if peer.conn.Connected then
			peer.conn:SendMessage(Json.encode({ t = "res", rid = rid, status = status, data = data }))
		end
	end)
end

local function failure(code: string, message: string): any
	return { error = { code = code, message = message } }
end

--- Is `sessionId` a test this Edit DataModel launched for `route`, or one that daemon announced?
function Hub:_launchPending(sessionId: any, route: string): boolean
	local expected = self.expected[sessionId]
	if expected and expected.route == route then
		return true
	end
	local launcher = self.opts.launcher
	local cur = launcher and launcher.current
	return cur ~= nil and cur.sessionId == sessionId and cur.route == route
end

function Hub:_onPeerMessage(peer: any, raw: any)
	if type(raw) == "buffer" then
		raw = buffer.tostring(raw)
	end
	local msg = decode(raw)
	if type(msg) ~= "table" then
		return
	end
	if msg.t == "probe" then
		pcall(function()
			peer.conn:SendMessage(Json.encode({ t = "probe-ok", rid = msg.rid, version = Hub.WIRE_VERSION }))
		end)
		return
	end
	if msg.t ~= "req" then
		return
	end
	if msg.path == "/attach" then
		local body = decode(msg.body)
		local session = self.byRoute[tostring(msg.route)]
		if type(body) ~= "table" or not session then
			return reply(
				peer,
				msg.rid,
				409,
				failure("SESSION_ERROR", `no daemon is linked for route {tostring(msg.route)}`)
			)
		end
		if peer.nodeId then
			return reply(peer, msg.rid, 409, failure("SESSION_ERROR", "this data model already has a node attached"))
		end
		if body.role ~= "server" and body.role ~= "client" then
			return reply(peer, msg.rid, 400, failure("BAD_REQUEST", "playtest peers attach as server or client"))
		end
		if not self:_launchPending(body.sessionId, session.route) then
			return reply(
				peer,
				msg.rid,
				409,
				failure("SESSION_ERROR", `no pending launch for session {tostring(body.sessionId)} on this route`)
			)
		end
		local existing = self.serverPeers[body.sessionId]
		if body.role == "server" and existing and existing ~= peer.targetId and self.peers[existing] then
			return reply(
				peer,
				msg.rid,
				409,
				failure("SESSION_ERROR", "a server node is already attached for this session")
			)
		end
		local status, data, err = self:request(session, "POST", "/attach", msg.body)
		if status == 200 and type(data) == "table" and data.nodeId then
			peer.nodeId, peer.session, peer.role, peer.sessionId = data.nodeId, session, body.role, body.sessionId
			self.nodeOwners[data.nodeId] = peer
			if body.role == "server" then
				self.serverPeers[body.sessionId] = peer.targetId
				if self.opts.onServerPeer then
					pcall(self.opts.onServerPeer, body.sessionId)
				end
			end
		end
		return reply(peer, msg.rid, status, if status == 0 then failure("SESSION_ERROR", tostring(err)) else data)
	end
	if not peer.nodeId or msg.node ~= peer.nodeId or not peer.session then
		return reply(peer, msg.rid, 410, failure("UNKNOWN_NODE", "unknown node; re-attach"))
	end
	local body = decode(msg.body)
	if type(body) ~= "table" or body.node ~= peer.nodeId then
		return reply(peer, msg.rid, 400, failure("BAD_REQUEST", "request does not belong to this node"))
	end
	local status, data, err = self:request(
		peer.session,
		tostring(msg.method or "POST"),
		tostring(msg.path),
		msg.body,
		function(st, d)
			pcall(function()
				if peer.conn.Connected then
					peer.conn:SendMessage(Json.encode({ t = "nack", status = st, data = d }))
				end
			end)
		end
	)
	reply(peer, msg.rid, status, if status == 0 then failure("SESSION_ERROR", tostring(err)) else data)
end

--- A test ended: it no longer counts as expected, and its server peer slot is free.
function Hub:forgetSession(sessionId: string)
	self.expected[sessionId] = nil
	self.serverPeers[sessionId] = nil
end

-- Observability --------------------------------------------------------------------------------

--- Transport, endpoint readiness, per-daemon session/node mapping, cursors and backlog. Resume credentials
--- live only in the daemon and never reach the plugin.
function Hub:status(): any
	local sessions = {}
	for handle, session in pairs(self.sessions) do
		local snap = session.link:snapshot()
		table.insert(sessions, {
			handle = handle,
			route = session.route,
			editNode = session.editNode and session.editNode.nodeId,
			sent = snap.sent,
			cursor = snap.cursor,
			backlog = snap.backlog,
			lastError = snap.lastError,
		})
	end
	local peers = 0
	for _ in pairs(self.peers) do
		peers += 1
	end
	return { transport = "native", ready = self:ready(), sessions = sessions, peers = peers, lastError = self.lastError }
end

return Hub
