--!nonstrict
--[[
	Mailbox — transport of a node injected into a headless Studio (docs/protocol.md "Headless transport").
	Localhost HTTP and the plugin channel are both unavailable there; the only way in and out is code the daemon
	runs through Studio's own MCP server. The daemon calls two functions of this object that way:

	  poll(ack, wait)      messages after sequence `ack`, waiting up to `wait` seconds for the first one
	  deliver(from, json)  hand over messages numbered from `from`; returns the last number accepted

	Outbound messages stay queued until a later poll acknowledges them and inbound numbers are accepted once, so
	a call that is lost or repeated neither drops nor repeats a message. An answer is capped at 100,000
	characters by Studio's MCP server, hence PAGE and the chunk sizes.
]]

local Env = require(script.Parent.Parent.Env)
local Json = require(script.Parent.Parent.Json)
local Framing = require(script.Parent.Framing)
local Conditions = require(script.Parent.Parent.Conditions)
local Signal = require(script.Parent.Parent.Signal)

local Mailbox = {}
Mailbox.__index = Mailbox

Mailbox.PAGE = 80_000
Mailbox.CHUNK = 40_000 -- its quotes and backslashes double when the piece becomes a JSON string
Mailbox.REPLY_TIMEOUT = 30

function Mailbox.new()
	return setmetatable({
		kind = "studiomcp",
		push = true,
		onCommand = nil, -- function(command)
		onNack = nil, -- function(status, data)
		_out = {}, -- { { seq, text } }
		_seq = 0,
		_in = 0,
		_rid = 0,
		_waiting = {}, -- rid -> { reply?, signal }
		_queued = Signal.new(),
		_closed = false,
	}, Mailbox)
end

function Mailbox:_send(msg: any)
	self._rid += 1
	for _, text in ipairs(Framing.frame(Json.encode(msg), "m" .. self._rid, Mailbox.PAGE, Mailbox.CHUNK)) do
		self._seq += 1
		table.insert(self._out, { seq = self._seq, text = text })
	end
	self._queued:Fire()
end

--- Results and events count as sent once queued: the queue is only cleared by an acknowledgement, and a node the
--- daemon no longer knows hears about it through onNack.
function Mailbox:request(method: string, path: string, body: any?): (number, any, string?)
	if self._closed then
		return 0, nil, "the daemon closed this connection"
	end
	if path == "/result" or path == "/events" then
		self:_send({ t = "req", ack = "commit", method = method, path = path, body = body })
		return 200, {}, nil
	end
	local rid = tostring(self._rid + 1)
	local wait = { signal = Signal.new() }
	self._waiting[rid] = wait
	self:_send({ t = "req", rid = rid, method = method, path = path, body = body })
	local deadline = Env.clock() + Mailbox.REPLY_TIMEOUT
	while not wait.reply and not self._closed and Env.clock() < deadline do
		Conditions.waitForWake({ wait.signal }, 0.5, nil)
	end
	self._waiting[rid] = nil
	if wait.reply then
		return wait.reply.status, wait.reply.data, nil
	end
	return 0, nil, "no answer from the daemon"
end

--- Called by the daemon. Returns `{"in":n,"m":[[seq,message],…]}`.
function Mailbox:poll(ack: number, wait: number): string
	while self._out[1] and self._out[1].seq <= ack do
		table.remove(self._out, 1)
	end
	local deadline = Env.clock() + wait
	while #self._out == 0 and not self._closed and Env.clock() < deadline do
		Conditions.waitForWake({ self._queued }, math.max(0, deadline - Env.clock()), nil)
	end
	local parts, size = {}, 0
	for _, m in ipairs(self._out) do
		size += #m.text
		if #parts > 0 and size > Mailbox.PAGE then
			break
		end
		table.insert(parts, `[{m.seq},{m.text}]`)
	end
	return `\{"in":{self._in},"m":[{table.concat(parts, ",")}]}`
end

--- Called by the daemon with a JSON array of messages numbered from `from`.
function Mailbox:deliver(from: number, json: string): number
	local messages = Env.service("HttpService"):JSONDecode(json)
	for i, msg in ipairs(messages) do
		local seq = from + i - 1
		if seq == self._in + 1 then
			self._in = seq
			Env.task().spawn(function()
				self:_receive(msg)
			end)
		end
	end
	return self._in
end

function Mailbox:_receive(msg: any)
	if msg.t == "cmd" then
		if self.onCommand then
			self.onCommand(msg.command)
		end
	elseif msg.t == "res" then
		local wait = self._waiting[tostring(msg.rid)]
		if wait then
			wait.reply = msg
			wait.signal:Fire()
		elseif msg.status ~= 200 and self.onNack then
			self.onNack(msg.status, msg.data)
		end
	end
end

function Mailbox:close()
	self._closed = true
	self._out = {}
	self._queued:Fire()
end

return Mailbox
