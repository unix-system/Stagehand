--!nonstrict
--[[
	Link — one ordered, durable duplex message stream over a native channel handle (the plugin side of
	packages/mcp/src/broker/native/link.ts; docs/protocol.md "Native transport").

	Outbound: one send in flight per handle. A sequence number is allocated when a message starts sending and
	its exact bytes are kept until the receipt arrives; a timeout (delivery unknown) retries the same bytes, and
	the channel answers an identical retry of the latest sequence with the original receipt. Priority 0 (results,
	replies, cancellation) goes before priority 1 (events, logs) but never pre-empts a send already in flight.
	Inbound: drained from a byte cursor that moves only after the message was applied.

	`endpoint` is a Transport/PluginChannel endpoint (or a stub with send/read/close). Never errors out of a
	worker thread: failures end in onFatal(reason).
]]

local Env = require(script.Parent.Parent.Env)
local Framing = require(script.Parent.Framing)
local Json = require(script.Parent.Parent.Json)

local Link = {}
Link.__index = Link

Link.MAX_ATTEMPTS = 20
Link.RETRY_BASE = 0.2

local FATAL = { "conflict", "closed", "wrong resume credential", "unknown channel", "generation", "endpoint" }

local function isFatal(message: string): boolean
	local lower = string.lower(message)
	for _, needle in ipairs(FATAL) do
		if string.find(lower, needle, 1, true) then
			return true
		end
	end
	return false
end

function Link.new(opts: { [string]: any })
	return setmetatable({
		endpoint = opts.endpoint,
		handle = opts.handle,
		onMessage = opts.onMessage,
		onFatal = opts.onFatal,
		seq = 0, -- last committed outbound sequence
		cursor = 0, -- inbound byte cursor
		inflight = nil, -- { seq, data, done }
		queues = { {}, {} },
		sending = false,
		draining = false,
		again = false,
		attempts = 0,
		closed = false,
		lastError = nil,
		transferCounter = 0,
		reassembler = Framing.Reassembler.new(),
	}, Link)
end

function Link:snapshot()
	return {
		handle = self.handle,
		sent = self.seq,
		cursor = self.cursor,
		backlog = #self.queues[1] + #self.queues[2] + (if self.inflight then 1 else 0),
		inflight = if self.inflight then self.inflight.seq else nil,
		closed = self.closed,
		lastError = self.lastError,
	}
end

--- Queue a logical message (a table, encoded here). `done(ok, err)` runs once the last frame is committed
--- (ok = true) or the link failed before that (ok = false). Priority 0 = results/replies, 1 = events.
function Link:enqueue(msg: any, priority: number?, done: ((boolean, string?) -> ())?)
	if self.closed then
		if done then
			Env.task().defer(done, false, "channel closed")
		end
		return
	end
	self.transferCounter += 1
	local frames =
		Framing.frame(Json.encode(msg), string.format("%s-%d", string.sub(self.handle, -6), self.transferCounter))
	local queue = self.queues[(priority or 1) + 1]
	for i, data in ipairs(frames) do
		table.insert(queue, { data = data, done = if i == #frames then done else nil })
	end
	Env.task().spawn(function()
		self:_pump()
	end)
end

function Link:_next()
	local item = table.remove(self.queues[1], 1)
	if item == nil then
		item = table.remove(self.queues[2], 1)
	end
	return item
end

function Link:_pump()
	if self.sending or self.closed then
		return
	end
	self.sending = true
	local task = Env.task()
	while not self.closed do
		if not self.inflight then
			local item = self:_next()
			if not item then
				break
			end
			self.inflight = { seq = self.seq + 1, data = item.data, done = item.done }
		end
		local cur = self.inflight
		local ok, err = pcall(function()
			return self.endpoint:send(self.handle, cur.seq, cur.data)
		end)
		if ok then
			self.seq = cur.seq
			self.inflight = nil
			self.attempts = 0
			self.lastError = nil
			if cur.done then
				cur.done(true)
			end
		else
			local message = tostring(err)
			self.lastError = message
			if isFatal(message) then
				self.sending = false
				self:_fail(`send {cur.seq}: {message}`)
				return
			end
			self.attempts += 1
			if self.attempts > Link.MAX_ATTEMPTS then
				self.sending = false
				self:_fail(`send {cur.seq} failed {self.attempts} times: {message}`)
				return
			end
			-- delivery is uncertain: pause, then retry the exact same bytes before anything else is sent
			task.wait(math.min(Link.RETRY_BASE * 2 ^ (self.attempts - 1), 5))
		end
	end
	self.sending = false
end

--- Channel-changed wakeup (or a periodic poll): drain inbound messages. Coalesces concurrent wakeups.
function Link:wake()
	if self.closed then
		return
	end
	if self.draining then
		self.again = true
		return
	end
	self.draining = true
	Env.task().spawn(function()
		self:_drain()
	end)
end

function Link:_drain()
	repeat
		self.again = false
		while not self.closed do
			local ok, page = pcall(function()
				return self.endpoint:read(self.handle, self.cursor)
			end)
			if not ok then
				local message = tostring(page)
				self.lastError = message
				if isFatal(message) then
					self.draining = false
					self:_fail(`read: {message}`)
					return
				end
				Env.task().wait(0.5)
				break
			end
			if not page.available then
				local status = tostring(page.status)
				if status == "completed" or string.find(status, "closed") or string.find(status, "interrupted") then
					self.draining = false
					self:_fail(`channel {status}`)
					return
				end
				break
			end
			self:_apply(page.data)
			self.cursor = page.cursor -- checkpoint only after the message was applied
		end
	until not self.again
	self.draining = false
end

function Link:_apply(text: string)
	local hs = Env.service("HttpService")
	local ok, err = pcall(function()
		local msg = hs:JSONDecode(text)
		if type(msg) == "table" and msg.t == "chunk" then
			local full = self.reassembler:accept(msg)
			if full == nil then
				return
			end
			msg = hs:JSONDecode(full)
		end
		self.onMessage(msg)
	end)
	if not ok then
		-- a poison message must not wedge the stream
		Env.warn("[Stagehand] native: dropped an undecodable message: " .. tostring(err))
	end
end

function Link:_fail(reason: string)
	if self.closed then
		return
	end
	self.closed = true
	self.lastError = reason
	local pending = {}
	if self.inflight and self.inflight.done then
		table.insert(pending, self.inflight.done)
	end
	for _, q in ipairs(self.queues) do
		for _, item in ipairs(q) do
			if item.done then
				table.insert(pending, item.done)
			end
		end
	end
	self.inflight = nil
	self.queues = { {}, {} }
	for _, done in ipairs(pending) do
		pcall(done, false, reason)
	end
	if self.onFatal then
		self.onFatal(reason)
	end
end

--- The session was closed on purpose (daemon gone, endpoint destroyed).
function Link:close(reason: string?)
	self:_fail(reason or "closed")
end

return Link
