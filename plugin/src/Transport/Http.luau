--!nonstrict
--[[
	Default transport: HttpService:RequestAsync against the local daemon broker.
	request(method, path, body?) → (status, data, err). status 0 = connection failure
	(daemon down, or the localhost permission prompt was declined).
]]

local Env = require(script.Parent.Parent.Env)
local Json = require(script.Parent.Parent.Json)

local Http = {}
Http.__index = Http
Http.kind = "http"

function Http.new(port: number)
	return setmetatable({ port = port, baseUrl = "http://127.0.0.1:" .. tostring(port) .. "/v1" }, Http)
end

-- How many HttpService requests this DataModel's plugin made (`ping` reports it; a native node must show 0).
Http.count = 0

--[[
	Request budget. Roblox caps HttpService at 500 requests/min per game server (per Studio peer), shared by every
	node whose traffic leaves through this DataModel (the server node plus the relayed client nodes). Polls and
	event flushes are high-rate and low-value; results are rare and must never be lost. So:
	  * every request is counted in a sliding window;
	  * low-priority requests (poll, events, ...) are refused locally ("throttled", no request made) once the
	    window passes LOW_CAP, or while a real "exceeded limit" error is cooling down;
	  * priority requests (/result, /attach) wait for budget instead of failing, up to PRIORITY_MAX_WAIT.
]]
Http.WINDOW = 60
Http.LIMIT = 500
Http.LOW_CAP = 380 -- event flushes stop here
Http.POLL_CAP = 440 -- polls stop here (commands outrank event flushes, results outrank both)
Http.HARD_CAP = 480 -- nothing is sent above this, even results (they wait)
Http.COOLDOWN = 3 -- seconds low-priority traffic backs off after a real "exceeded limit" error
Http.PRIORITY_MAX_WAIT = 120
Http.THROTTLED = "throttled: HttpService request budget"

local PRIORITY = { ["/result"] = true, ["/attach"] = true }
local stamps: { number } = {}
local blockedUntil = 0
local episode = nil -- { since, shed } while requests are being shed; one warn opens and one closes it

local function shedStarted(what: string, used: number)
	if episode then
		episode.shed += 1
		return
	end
	episode = { since = Env.clock(), shed = 1 }
	Env.warn(
		string.format(
			"[Stagehand] HTTP budget: %s paused (%d requests in the last %ds, limit %d); results keep priority",
			what,
			used,
			Http.WINDOW,
			Http.LIMIT
		)
	)
end

local function shedEnded()
	if episode then
		Env.warn(
			string.format(
				"[Stagehand] HTTP budget: resumed after %.1fs (%d requests shed)",
				Env.clock() - episode.since,
				episode.shed
			)
		)
		episode = nil
	end
end

local function isPriority(path: string): boolean
	local base = path:match("^(/[%w_]+)")
	return base ~= nil and PRIORITY[base] == true
end

local function used(now: number): number
	local keep = 1
	while keep <= #stamps and stamps[keep] <= now - Http.WINDOW do
		keep += 1
	end
	if keep > 1 then
		stamps = table.move(stamps, keep, #stamps, 1, {})
	end
	return #stamps
end

--- True for an error produced by this module's own budget (or Roblox's) so callers can wait instead of failing.
function Http.isThrottled(err: any): boolean
	if type(err) ~= "string" then
		return false
	end
	return err:find("throttled", 1, true) ~= nil or err:lower():find("exceeded limit", 1, true) ~= nil
end

--- Test hook: forget the window.
function Http.resetBudget()
	stamps = {}
	blockedUntil = 0
	episode = nil
	Http.count = 0
end

--- Requests counted in the current window.
function Http.windowUsed(): number
	return used(Env.clock())
end

function Http:request(method: string, path: string, body: any?, _waitStart: number?): (number, any, string?)
	local priority = isPriority(path)
	local waitStart = _waitStart or Env.clock()
	while true do
		local now = Env.clock()
		local inWindow = used(now)
		if priority then
			if inWindow < Http.HARD_CAP and now >= blockedUntil then
				if now - waitStart > 0.6 then
					Env.warn(
						string.format(
							"[Stagehand] HTTP budget: %s delayed %.1fs waiting for budget",
							path,
							now - waitStart
						)
					)
				end
				break
			end
			if now - waitStart > Http.PRIORITY_MAX_WAIT then
				return 0, nil, Http.THROTTLED .. " (waited " .. tostring(math.floor(now - waitStart)) .. "s)"
			end
			Env.task().wait(0.5)
		else
			local cap = if path:sub(1, 5) == "/poll" then Http.POLL_CAP else Http.LOW_CAP
			if inWindow >= cap or now < blockedUntil then
				shedStarted(if path:sub(1, 5) == "/poll" then "polls" else "event flushes", inWindow)
				return 0, nil, Http.THROTTLED
			end
			shedEnded()
			break
		end
	end
	table.insert(stamps, Env.clock())
	Http.count += 1
	local hs = Env.service("HttpService")
	if not hs then
		return 0, nil, "HttpService unavailable"
	end
	local req = {
		Url = self.baseUrl .. path,
		Method = method,
		Headers = { ["Content-Type"] = "application/json" },
	}
	if type(body) == "string" then
		req.Body = body -- pre-encoded (relayed from a client node)
	elseif body ~= nil then
		req.Body = Json.encode(body)
	end
	local ok, res = pcall(function()
		return hs:RequestAsync(req)
	end)
	if not ok then
		local msg = tostring(res)
		if msg:lower():find("exceeded limit", 1, true) then
			-- Roblox says the window is full (other plugins or a miscount): everyone backs off briefly, and the
			-- window is treated as saturated so results queue instead of hammering the limit.
			blockedUntil = Env.clock() + Http.COOLDOWN
			if priority and Env.clock() - waitStart <= Http.PRIORITY_MAX_WAIT then
				Env.task().wait(Http.COOLDOWN)
				return self:request(method, path, body, waitStart)
			end
		end
		return 0, nil, msg
	end
	local data = nil
	if type(res.Body) == "string" and #res.Body > 0 then
		local okDecode, decoded = pcall(function()
			return hs:JSONDecode(res.Body)
		end)
		if okDecode then
			data = decoded
		end
	end
	return res.StatusCode, data, nil
end

return Http
