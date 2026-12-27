local H = require("./harness")
local Setup = require("./setup")
local task = require("@lune/task")
local serde = require("@lune/serde")
local Mailbox = H.require(H.src.Transport.Mailbox)
local Framing = H.require(H.src.Transport.Framing)
local Env = H.require(H.src.Env)

local describe, it, eq, truthy = H.describe, H.it, H.eq, H.truthy

local function mailbox()
	Setup.dataModel()
	local game = Env.game()
	Env.override({
		game = setmetatable({
			GetService = function(_, name)
				if name == "HttpService" then
					return {
						JSONDecode = function(_, text)
							return serde.decode("json", text)
						end,
					}
				end
				return game:GetService(name)
			end,
		}, { __index = game }),
	})
	return Mailbox.new()
end

local function poll(box, ack, wait)
	return serde.decode("json", box:poll(ack, wait or 0))
end

describe("Mailbox", function()
	it("keeps a message until a poll acknowledges it", function()
		local box = mailbox()
		eq((box:request("POST", "/events", { events = { "a" } })), 200)
		box:request("POST", "/result", { id = "c_1" })
		local first = poll(box, 0)
		eq(#first.m, 2)
		eq(first.m[1][1], 1)
		eq(first.m[1][2].path, "/events")
		eq(first.m[1][2].ack, "commit")
		-- the answer got lost: the same messages come again
		eq(#poll(box, 0).m, 2)
		local rest = poll(box, 1)
		eq(#rest.m, 1)
		eq(rest.m[1][2].path, "/result")
		eq(#poll(box, 2).m, 0)
	end)

	it("a waiting poll answers as soon as there is a message", function()
		local box = mailbox()
		task.delay(0.05, function()
			box:request("POST", "/events", { events = {} })
		end)
		local t0 = os.clock()
		eq(#poll(box, 0, 5).m, 1)
		truthy(os.clock() - t0 < 1, "waited " .. os.clock() - t0)
	end)

	it("accepts each inbound message once and in order", function()
		local box = mailbox()
		local got = {}
		box.onCommand = function(c)
			table.insert(got, c.id)
		end
		local function cmd(id)
			return `\{"t":"cmd","command":\{"id":"{id}"}}`
		end
		eq(box:deliver(1, `[{cmd("a")},{cmd("b")}]`), 2)
		eq(box:deliver(1, `[{cmd("a")},{cmd("b")},{cmd("c")}]`), 3)
		eq(box:deliver(6, `[{cmd("f")}]`), 3, "a gap is not accepted")
		eq(table.concat(got, ""), "abc")
		eq(poll(box, 0)["in"], 3)
	end)

	it("a request returns the daemon's answer; an unknown node is reported through onNack", function()
		local box = mailbox()
		local status, data
		task.spawn(function()
			status, data = box:request("POST", "/attach", { role = "edit" })
		end)
		local rid = poll(box, 0).m[1][2].rid
		box:deliver(1, `[\{"t":"res","rid":"{rid}","status":200,"data":\{"nodeId":"n_1"}}]`)
		task.wait(0.05)
		eq(status, 200)
		eq(data.nodeId, "n_1")
		local nack
		box.onNack = function(s)
			nack = s
		end
		box:deliver(2, `[\{"t":"res","rid":"99","status":410,"data":\{}}]`)
		eq(nack, 410)
	end)

	it("splits a large message into pages that put together give the original", function()
		local box = mailbox()
		local big = string.rep('"\\x', 50_000)
		box:request("POST", "/result", { id = "c_1", value = big })
		local parts, ack, pages = Framing.Reassembler.new(), 0, 0
		local full
		while not full do
			local text = box:poll(ack, 0)
			truthy(#text < 100_000, "page of " .. #text)
			pages += 1
			for _, m in ipairs(serde.decode("json", text).m) do
				ack = m[1]
				full = parts:accept(m[2])
			end
		end
		truthy(pages > 1)
		eq(serde.decode("json", full).body.value, big)
	end)

	it("closing ends waiting requests", function()
		local box = mailbox()
		local err
		task.spawn(function()
			_, _, err = box:request("POST", "/attach", {})
		end)
		task.delay(0.02, function()
			box:close()
		end)
		task.wait(0.7)
		truthy(err, "the request is still waiting")
		eq(box:request("GET", "/x"), 0)
	end)
end)
