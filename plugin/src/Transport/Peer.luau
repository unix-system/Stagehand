--!nonstrict
--[[
	Peer — transport for the server and client DataModels of a playtest when the native channel is in use.
	Requests travel to the Edit DataModel's hub over PluginConnectionService (strings only); the hub forwards
	them on the launching daemon's channel and answers once the daemon replied (attach) or the channel committed
	the message (result, events). Commands arrive pushed as `cmd` messages. HttpService is never touched.

	  Peer.connect({ route = ..., timeout = 10 }) → transport | nil, reason

	Same interface as Transport/Http: request(method, path, body) → (status, data, err). `push = true` tells the
	Node not to poll; it installs `onCommand(command)` and `onNack(status)` on the transport.
]]

local Env = require(script.Parent.Parent.Env)
local Json = require(script.Parent.Parent.Json)

local Peer = {}
Peer.__index = Peer
Peer.kind = "native"
Peer.push = true
Peer.REQUEST_TIMEOUT = { ["/attach"] = 40, ["/result"] = 70, ["/events"] = 70 }
Peer.DEFAULT_TIMEOUT = 40
Peer.PROBE_TIMEOUT = 2 -- one probe attempt
Peer.PROBE_WINDOW = 15 -- seconds of probing before the Edit DataModel is declared hub-less

local function decode(text: any): any
	local hs = Env.service("HttpService")
	local ok, value = pcall(function()
		return hs:JSONDecode(text)
	end)
	return if ok then value else nil
end

--- The (single) connection to the Edit DataModel, waiting for it to appear.
local function findEditConnection(svc: any, timeout: number): any
	local editType = Env.Enum().PluginConnectionTargetType.Edit
	local ok, can = pcall(function()
		return svc:CanHaveConnectionType(editType)
	end)
	if not ok or not can then
		return nil
	end
	local deadline = Env.clock() + timeout
	while Env.clock() < deadline do
		local list = svc:GetPluginConnectionsOfType(editType)
		for _, conn in ipairs(list) do
			if conn.Connected then
				return conn
			end
		end
		Env.task().wait(0.1)
	end
	return nil
end

function Peer.connect(opts: { [string]: any }): (any, string?)
	local svc = opts.connectionService or Env.service("PluginConnectionService")
	if not svc then
		return nil, "PluginConnectionService is unavailable"
	end
	local conn = findEditConnection(svc, opts.timeout or 10)
	if not conn then
		return nil, "no connection to the Edit DataModel"
	end
	local self = setmetatable({
		conn = conn,
		route = opts.route,
		pending = {},
		ridCounter = 0,
		nodeId = nil,
		closed = false,
		onCommand = nil,
		onNack = nil,
		label = "edit-link",
	}, Peer)
	-- Each plugin may bind one callback per connection: this one handles everything the Edit side sends.
	self.binding = conn:BindToMessage(function(raw)
		self:_onMessage(raw)
	end)
	conn:GetPropertyChangedSignal("Connected"):Connect(function()
		if not conn.Connected then
			self:_closed("the Edit DataModel disconnected")
		end
	end)
	-- Is a Stagehand hub on the other side? An Edit plugin on the HTTP transport never answers.
	-- A multiplayer launch keeps the Edit DataModel busy for seconds (it is starting every client), so a single
	-- short probe used to time out and silently demote the peer to HTTP. Re-probe for the whole window.
	local window = opts.probeTimeout or Peer.PROBE_WINDOW
	local deadline = Env.clock() + window
	local status = nil
	repeat
		status = self:_roundTrip({ t = "probe" }, math.min(window, Peer.PROBE_TIMEOUT))
	until status ~= nil or Env.clock() >= deadline or self.closed
	if status == nil then
		self:destroy()
		return nil, "the Edit DataModel has no native Stagehand hub"
	end
	return self, nil
end

function Peer:destroy()
	self.closed = true
	pcall(function()
		self.binding:Disconnect()
	end)
	self:_closed("destroyed")
end

function Peer:_closed(reason: string)
	self.closed = true
	for _, wait in pairs(table.clone(self.pending)) do
		wait(nil, reason)
	end
end

function Peer:_onMessage(raw: any)
	if type(raw) == "buffer" then
		raw = buffer.tostring(raw)
	end
	local msg = decode(raw)
	if type(msg) ~= "table" then
		return
	end
	if msg.t == "res" or msg.t == "probe-ok" then
		local wait = self.pending[msg.rid]
		if wait then
			wait(msg, nil)
		end
	elseif msg.t == "cmd" then
		if self.onCommand then
			self.onCommand(msg.command)
		end
	elseif msg.t == "nack" then
		if self.onNack then
			self.onNack(msg.status, msg.data)
		end
	elseif msg.t == "bye" then
		self:_closed(tostring(msg.reason or "the Edit DataModel closed this link"))
	end
end

--- Send `message` (with a fresh rid) and wait for the matching reply. Returns the reply or nil, err.
function Peer:_roundTrip(message: any, timeout: number): (any, string?)
	if self.closed then
		return nil, "link closed"
	end
	local task = Env.task()
	self.ridCounter += 1
	local rid = "p" .. tostring(self.ridCounter)
	message.rid = rid
	local co = coroutine.running()
	local finished = false
	local yielded = false
	local early = nil -- a reply that arrived before this thread yielded
	local timer
	local function finish(res, err)
		if finished then
			return
		end
		finished = true
		if timer then
			task.cancel(timer)
		end
		self.pending[rid] = nil
		if yielded then
			task.spawn(co, res, err)
		else
			early = { res, err }
		end
	end
	self.pending[rid] = finish
	timer = task.delay(timeout, function()
		timer = nil
		finish(nil, "timed out")
	end)
	local sent, err = pcall(function()
		self.conn:SendMessage(Json.encode(message))
	end)
	if not sent then
		finish(nil, tostring(err))
	end
	if early then
		return early[1], early[2]
	end
	yielded = true
	return coroutine.yield()
end

function Peer:request(method: string, path: string, body: any?): (number, any, string?)
	local text = if type(body) == "string" then body else Json.encode(body)
	local node = nil
	if type(body) == "table" then
		node = body.node
	end
	local reply, err = self:_roundTrip({
		t = "req",
		route = self.route,
		node = node,
		method = method,
		path = path,
		body = text,
	}, Peer.REQUEST_TIMEOUT[path] or Peer.DEFAULT_TIMEOUT)
	if reply == nil then
		return 0, nil, err or "no reply"
	end
	return reply.status or 0, reply.data, nil
end

return Peer
