local H = require("./harness")
local Setup = require("./setup")
local Env = H.require(H.src.Env)
local Http = H.require(H.src.Transport.Http)
local Node = H.require(H.src.Node)
local Json = H.require(H.src.Json)
local serde = require("@lune/serde")

local describe, it, eq, truthy = H.describe, H.it, H.eq, H.truthy

-- Simulated time + a HttpService that enforces Roblox's 500 requests per 60 s window.
local function budgetEnv(limit)
	Setup.dataModel()
	local now = 0
	local served = {}
	local rejected = 0
	local hits = {}
	Env.override({
		clock = function()
			return now
		end,
		task = {
			wait = function(s)
				now += s or 0.03
				return s
			end,
			spawn = function(f, ...)
				return f(...)
			end,
			delay = function() end,
			cancel = function() end,
		},
		["service:HttpService"] = {
			JSONDecode = function(_, s)
				return serde.decode("json", s)
			end,
			RequestAsync = function(_, req)
				local recent = {}
				for _, t in ipairs(hits) do
					if t > now - 60 then
						table.insert(recent, t)
					end
				end
				hits = recent
				if #hits >= limit then
					rejected += 1
					error("Number of requests exceeded limit")
				end
				table.insert(hits, now)
				table.insert(served, req.Url)
				return { StatusCode = 200, Body = "{}" }
			end,
		},
	})
	Http.resetBudget()
	return {
		advance = function(s)
			now += s
		end,
		served = served,
		rejected = function()
			return rejected
		end,
	}
end

describe("Http request budget", function()
	it("refuses low-priority traffic past the cap but still delivers every result", function()
		local sim = budgetEnv(500)
		local http = Http.new(1)
		-- 3 clients' worth of polls and event flushes would use far more than a minute's budget
		local refused = 0
		for _ = 1, 1500 do
			local status, _, err = http:request("GET", "/poll?node=n&wait=0")
			if status == 0 and Http.isThrottled(err) then
				refused += 1
			end
			sim.advance(0.02) -- 1500 polls in 30 s
		end
		truthy(refused > 1000, "polls were shed: " .. refused)
		truthy(Http.windowUsed() <= Http.POLL_CAP, "window stayed under the low-priority cap")
		-- results now go out immediately: the reserve is still there
		for i = 1, 100 do
			local status, _, err = http:request("POST", "/result", { commandId = "c" .. i })
			eq(status, 200, "result " .. i .. " " .. tostring(err))
		end
		eq(sim.rejected(), 0, "Roblox never rejected a request")
	end)

	it("a result waits for budget instead of failing when the window is full", function()
		local sim = budgetEnv(500)
		local http = Http.new(1)
		for _ = 1, Http.HARD_CAP do
			http:request("POST", "/result", { commandId = "x" })
			sim.advance(0.01)
		end
		local before = sim.rejected()
		local status = http:request("POST", "/result", { commandId = "late" })
		eq(status, 200, "late result delivered after waiting")
		eq(sim.rejected(), before, "without tripping Roblox's limiter")
	end)

	it("a real limit error from Roblox backs polls off and retries the result", function()
		local sim = budgetEnv(10) -- our counter thinks there is room, Roblox disagrees
		local http = Http.new(1)
		for _ = 1, 10 do
			http:request("POST", "/events", { events = {} })
		end
		local status, _, err = http:request("GET", "/poll?node=n")
		eq(status, 0)
		truthy(Http.isThrottled(err), "poll shed: " .. tostring(err))
		local rs = http:request("POST", "/result", { commandId = "c" })
		eq(rs, 200, "result retried until the window opened")
		truthy(sim.rejected() >= 1, "Roblox rejected at least once")
	end)

	it("Node posts every result of a long 3-node run over a budget-limited transport", function()
		local sim = budgetEnv(500)
		local http = Http.new(1)
		local delivered = {}
		local transport = {
			kind = "http",
			request = function(_, method, path, body)
				local status, data, err = http:request(method, path, body)
				if status == 200 and path == "/result" then
					delivered[body.commandId] = true
				end
				return status, data, err
			end,
		}
		local nodes = {}
		for i = 1, 3 do
			nodes[i] = Node.new({ role = "client", transport = transport, version = "0" })
			nodes[i].nodeId = "n" .. i
		end
		local expected = 0
		for minute = 1, 3 do
			for tick = 1, 600 do -- noisy low-priority traffic from every node at 10/s
				for i = 1, 3 do
					transport:request("GET", "/poll?node=n" .. i .. "&wait=0")
				end
				if tick % 10 == 0 then
					local i = tick // 10 % 3 + 1
					expected += 1
					nodes[i]:_postResult("c" .. minute .. "_" .. tick, true, Json.object({}))
				end
				sim.advance(0.1)
			end
		end
		local count = 0
		for _ in pairs(delivered) do
			count += 1
		end
		eq(count, expected, "every result delivered")
		eq(sim.rejected(), 0, "Roblox's limiter never fired")
	end)
end)

describe("Http polling for a 3-client session", function()
	it("polls, events and results stay in budget for 3 minutes with sub-second command pickup", function()
		local sim = budgetEnv(500)
		local http = Http.new(1)
		local interval = Node.sessionPollInterval(3)
		truthy(interval < 1, "poll interval " .. interval)
		local nodes = 4 -- server + 3 relayed clients, all through this DataModel's HttpService
		local nextPoll, nextFlush = {}, {}
		for i = 1, nodes do
			nextPoll[i] = (i - 1) * interval / nodes
			nextFlush[i] = i * 0.25
		end
		local dt = 0.01
		local shedPolls, worst = 0, 0
		local pendingSince = {} -- node -> dispatch time of a command waiting to be picked up
		local now = 0
		local nextCommand = 1.3
		local resultsSent, resultsOk = 0, 0
		while now < 180 do
			if now >= nextCommand then
				local n = (math.floor(nextCommand * 7) % nodes) + 1
				pendingSince[n] = pendingSince[n] or now
				nextCommand += 2.7
			end
			for i = 1, nodes do
				if now >= nextPoll[i] then
					nextPoll[i] += interval
					local status, _, err = http:request("GET", "/poll?node=n" .. i .. "&wait=0")
					if status == 200 then
						if pendingSince[i] then
							worst = math.max(worst, now - pendingSince[i])
							pendingSince[i] = nil
							resultsSent += 1
							if http:request("POST", "/result", { commandId = "c" .. resultsSent }) == 200 then
								resultsOk += 1
							end
						end
					else
						shedPolls += 1
						truthy(Http.isThrottled(err), tostring(err))
					end
				end
				if now >= nextFlush[i] then
					nextFlush[i] += Node.HTTP_FLUSH_INTERVAL
					http:request("POST", "/events", { events = {} })
				end
			end
			now += dt
			sim.advance(dt)
		end
		eq(shedPolls, 0, "no poll was shed")
		eq(sim.rejected(), 0, "Roblox's limiter never fired")
		truthy(worst < 1, "worst command pickup " .. worst)
		eq(resultsOk, resultsSent, "every result delivered")
		truthy(Http.windowUsed() < Http.POLL_CAP, "steady-state window " .. Http.windowUsed())
	end)
end)

Env.reset()
