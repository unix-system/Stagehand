--!nonstrict
--[[
	LogCapture — LogService.MessageOut → `log` events, attributed to the active step.
	Keeps a bounded buffer for log.* conditions and eval logs. Lines starting with "[Stagehand]"
	(the plugin's own diagnostics) or "[Roblox][" (CoreScript loggers) are kept out of the event
	stream so they never fail a step or clutter a report. Every error carries its origin (see LogOrigin),
	so that a test can ignore what its game did not cause.
]]

local Env = require(script.Parent.Env)
local LogOrigin = require(script.Parent.LogOrigin)
local Signal = require(script.Parent.Signal)

local LogCapture = {}
LogCapture.__index = LogCapture

LogCapture.MAX = 2000
LogCapture.OWN_PREFIX = "[Stagehand]"
-- Script errors waiting for their Output line; only errors that never reach the Output pile up here.
LogCapture.MAX_RAISED = 200

function LogCapture.new()
	return setmetatable({
		entries = {},
		base = 0, -- absolute index of entries[1] - 1
		runStart = 1, -- absolute index where the current run started
		runId = nil,
		stepId = nil,
		running = {}, -- step ids in start order, across concurrent segments
		added = Signal.new(),
		onLog = nil, -- function(entry) set by Node
		raised = {}, -- { message, origin } from ScriptContext.Error, waiting for the Output line
		unsettled = {}, -- error entries whose origin only the log history knows
		_conn = nil,
		_errorConn = nil, -- nil: origins are unknown, and errors carry none
	}, LogCapture)
end

function LogCapture.levelOf(messageType: any): string
	local name = if type(messageType) == "string" then messageType else (messageType and messageType.Name)
	if name == "MessageWarning" then
		return "warn"
	elseif name == "MessageError" then
		return "error"
	end
	return "info"
end

function LogCapture:start()
	local ls = Env.service("LogService")
	if not ls or self._conn then
		return
	end
	-- Connected first: a script error raises this event before its Output line.
	pcall(function()
		self._errorConn = Env.service("ScriptContext").Error:Connect(function(message, trace, source)
			self:raise(message, LogOrigin.ofScriptError(trace, source))
		end)
	end)
	local ok, conn = pcall(function()
		return ls.MessageOut:Connect(function(message, messageType, context)
			local level = LogCapture.levelOf(messageType)
			if level == "error" and self._errorConn then
				self:pushError(message, context)
			else
				self:push(message, level)
			end
		end)
	end)
	if ok then
		self._conn = conn
	end
end

function LogCapture:stop()
	for _, key in ipairs({ "_conn", "_errorConn" }) do
		if self[key] then
			self[key]:Disconnect()
			self[key] = nil
		end
	end
end

-- Prefixes never attributable to the game: our own diagnostics and Roblox's CoreScript loggers
-- (e.g. "[Roblox][CorePackages...UIBlox] FoundationProvider not found" with a 20-line stack).
LogCapture.IGNORED_PREFIXES = { LogCapture.OWN_PREFIX, "[Roblox][" }

function LogCapture:_entry(message: any, level: string, origin: string?): any
	if type(message) ~= "string" then
		return nil
	end
	for _, prefix in ipairs(LogCapture.IGNORED_PREFIXES) do
		if message:sub(1, #prefix) == prefix then
			return nil
		end
	end
	return { level = level, message = message, origin = origin, t = Env.clock() * 1000, stepId = self.stepId }
end

function LogCapture:_add(entry: any)
	table.insert(self.entries, entry)
	if #self.entries > LogCapture.MAX then
		table.remove(self.entries, 1)
		self.base += 1
	end
	if self.onLog then
		Env.task().spawn(self.onLog, entry)
	end
	self.added:Fire(entry)
end

function LogCapture:push(message: string, level: string, origin: string?)
	local entry = self:_entry(message, level, origin)
	if entry then
		self:_add(entry)
	end
end

--- A script error was raised; its Output line follows.
function LogCapture:raise(message: string, origin: string)
	table.insert(self.raised, { message = message, origin = origin })
	if #self.raised > LogCapture.MAX_RAISED then
		table.remove(self.raised, 1)
	end
end

--- An error line of the Output: find out where it comes from, then record it.
function LogCapture:pushError(message: string, context: any)
	for i, r in ipairs(self.raised) do
		if r.message == message then
			table.remove(self.raised, i)
			self:push(message, "error", r.origin)
			return
		end
	end
	local entry = self:_entry(message, "error", nil)
	if entry == nil then
		return
	end
	entry.origin = LogOrigin.ofMessage(message, context)
	if entry.origin then
		self:_add(entry)
		return
	end
	-- An engine error, or a script's Logger:Error. The history tells, but only after this event.
	table.insert(self.unsettled, entry)
	if #self.unsettled == 1 then
		Env.task().defer(function()
			self:_settle()
		end)
	end
end

function LogCapture:_settle()
	local entries = self.unsettled
	self.unsettled = {}
	local fromLogger = {}
	pcall(function()
		for _, h in ipairs(Env.service("LogService"):GetLogHistory()) do
			if h.loggerFullPath then
				fromLogger[h.message] = true
			end
		end
	end)
	for _, entry in ipairs(entries) do
		entry.origin = if fromLogger[entry.message] then "script" else "engine"
		self:_add(entry)
	end
end

--- Mark `stepId` running. Concurrent segments each mark their own step; logs go to the most
--- recently started one that is still running.
function LogCapture:setStep(stepId: string)
	table.insert(self.running, stepId)
	self.stepId = stepId
end

--- Mark `stepId` finished.
function LogCapture:clearStep(stepId: string)
	local i = table.find(self.running, stepId)
	if i then
		table.remove(self.running, i)
	end
	self.stepId = self.running[#self.running]
end

function LogCapture:markRun(runId: string?)
	if runId ~= nil and runId ~= self.runId then
		self.runId = runId
		self.runStart = self:count() + 1
	end
end

function LogCapture:count(): number
	return self.base + #self.entries
end

--- Entries with absolute index >= from.
function LogCapture:since(from: number): { any }
	local out = {}
	for i = math.max(from - self.base, 1), #self.entries do
		table.insert(out, self.entries[i])
	end
	return out
end

function LogCapture:sinceRunStart(): { any }
	return self:since(self.runStart)
end

function LogCapture:clear()
	self.base += #self.entries
	self.entries = {}
	self.runStart = self.base + 1
end

return LogCapture
