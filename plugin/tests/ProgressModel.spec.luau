local H = require("./harness")
local PM = H.require(H.src.UI.ProgressModel)

local describe, it, eq, truthy = H.describe, H.it, H.eq, H.truthy

local function step(id, target, status, extra)
	local s = { id = id, display = id, target = target, status = status }
	for k, v in pairs(extra or {}) do
		s[k] = v
	end
	return s
end

describe("ProgressModel", function()
	-- one line per row, columns in braces: "earlier 5 | s6* | wait"
	local function show(rows)
		local out = {}
		for _, r in ipairs(rows) do
			local t = r.kind
			if r.kind == "step" then
				t = r.steps[1].id
			elseif r.kind == "heading" then
				t = "# " .. r.text .. (if r.folds then " (" .. r.status .. ")" else "")
			elseif r.kind == "fold" then
				t = "[" .. r.text .. "]"
			elseif r.kind == "parallel" then
				local cols = {}
				for _, c in ipairs(r.columns) do
					table.insert(cols, c.title .. ": " .. show(c.rows) .. (if c.waiting then " ~" .. c.waiting else ""))
				end
				t = "{" .. table.concat(cols, " || ") .. "}"
			end
			table.insert(out, t .. (if r.focus then "*" else ""))
		end
		return table.concat(out, " | ")
	end
	local function many(n, current)
		local steps = {}
		for i = 1, n do
			local st = if i < current then "passed" elseif i == current then "running" else "pending"
			table.insert(steps, step("steps." .. i, "server", st))
		end
		return steps
	end

	it("names who a step is about, not where it runs", function()
		eq(PM.tag("client#2"), "P2")
		eq(PM.who(step("a", "server", "passed"), nil), "SERVER")
		eq(PM.who(step("a", "server", "passed", { player = 1 }), "client#1"), "YOU")
		eq(PM.who(step("a", "server", "passed", { player = 2 }), "client#1"), "P2")
		eq(PM.who(step("a", "client#1", "passed"), "client#1"), "YOU")
		eq(PM.who(step("a", "daemon", "passed"), nil), "")
	end)

	it("rolls statuses up", function()
		eq(PM.rollup({ step("a", "server", "passed"), step("b", "server", "running") }), "running")
		eq(PM.rollup({ step("a", "server", "passed"), step("b", "server", "pending") }), "running")
		eq(PM.rollup({ step("a", "server", "failed"), step("b", "server", "running") }), "failed")
		eq(PM.rollup({ step("a", "server", "pending") }), "pending")
		eq(PM.rollup({ step("a", "server", "passed"), step("b", "server", "skipped") }), "passed")
		eq(PM.rollup({ step("a", "server", "skipped") }), "skipped")
	end)

	it("timeline: the current step stays in the same place, the rest folds", function()
		eq(
			show(PM.timeline(many(40, 20), "running", nil)),
			"[17 earlier steps] | steps.18 | steps.19 | steps.20* | steps.21 | steps.22 | steps.23 | steps.24 | "
				.. "steps.25 | steps.26 | steps.27 | steps.28 | [12 more steps]"
		)
		for at = 5, 30 do
			local rows = PM.timeline(many(40, at), "running", nil)
			truthy(rows[4].focus, "the current step is always the fourth row")
		end
		eq(show(PM.timeline(many(3, 1), "running", nil)), "steps.1* | steps.2 | steps.3")
		-- a single row is not worth folding
		eq(show(PM.timeline(many(5, 4), "running", nil)), "steps.1 | steps.2 | steps.3 | steps.4* | steps.5")
		-- between two steps nothing runs: the next one is current
		local between = many(4, 3)
		between[3].status = "pending"
		eq(show(PM.timeline(between, "running", nil)), "steps.1 | steps.2 | steps.3* | steps.4")
	end)

	it("timeline: a fold says what failed in it, and opens", function()
		local steps = many(12, 10)
		steps[2].status, steps[2].soft = "failed", true
		local rows = PM.timeline(steps, "running", nil)
		eq(rows[1].text, "7 earlier steps · 1 failed")
		eq(rows[1].status, "failed")
		rows = PM.timeline(steps, "running", nil, { [rows[1].key] = true })
		eq(rows[1].open, true)
		eq(#rows, 13)
	end)

	it("timeline: notes, setup and teardown head their sections", function()
		local steps = {
			step("setup.0", "server", "passed"),
			step("steps.1", "server", "passed", { note = "Guns make hostile" }),
			step("steps.2", "server", "running", { note = "Guns make hostile" }),
			step("steps.4", "server", "pending", { note = "Red stays calm" }),
			step("teardown.0", "server", "pending"),
		}
		eq(
			show(PM.timeline(steps, "running", nil)),
			"[1 earlier step] | steps.1 | steps.2* | # Red stays calm | steps.4 | # Cleaning up | teardown.0",
			"the card shows the current note, so its heading and what is before it fold"
		)
		eq(
			show(PM.timeline({ steps[1], step("steps.0", "server", "running") }, "running", nil)),
			"# Setting up | setup.0 | # Next steps | steps.0*"
		)
	end)

	it("timeline: branches that run together stand side by side and wait for each other", function()
		local steps = {
			step("steps.0", "server", "passed"),
			step("steps.1.parallel.0.0", "server", "passed", { player = 1 }),
			step("steps.1.parallel.0.1", "client#1", "passed"),
			step("steps.1.parallel.1.0", "server", "running"),
			step("steps.1.parallel.1.1", "server", "pending"),
			step("steps.2", "server", "pending"),
		}
		eq(
			show(PM.timeline(steps, "running", "client#1")),
			"steps.0 | {YOU: steps.1.parallel.0.0 | steps.1.parallel.0.1* ~waiting for SERVER || "
				.. "SERVER: steps.1.parallel.1.0* | steps.1.parallel.1.1}* | steps.2"
		)
		-- a parallel step with one branch is a plain list
		eq(
			show(PM.timeline({ steps[2], steps[3], steps[6] }, "running", nil)),
			"steps.1.parallel.0.0 | steps.1.parallel.0.1 | steps.2*"
		)
	end)

	it("low panel: one line per column says what runs now", function()
		eq(PM.isCompact(24), true)
		eq(PM.isCompact(300), false)
		local steps = {
			step("steps.1.parallel.0.0", "server", "passed", { player = 1 }),
			step("steps.1.parallel.1.0", "server", "passed"),
			step("steps.1.parallel.1.1", "server", "running", { waitMs = 8000 }),
			step("steps.1.parallel.1.2", "server", "pending", { display = "Check it" }),
		}
		local columns = PM.timeline(steps, "running", nil)[1].columns
		eq(PM.columnText(columns[1]), "waiting for SERVER")
		eq(PM.columnText(columns[2], 2000), "waiting… (6s)")
		steps[3].status = "passed"
		eq(
			PM.columnText(PM.timeline(steps, "running", nil)[1].columns[2]),
			"Check it",
			"between two steps: the next one"
		)
		steps[4].status = "failed"
		eq(PM.timeline(steps, "failed", nil)[1].columns[2].current.id, "steps.1.parallel.1.2")
	end)

	it("timeline: long branches fold on their own, and their notes stand in their column", function()
		local steps = {}
		for b = 0, 1 do
			for i = 0, 9 do
				local st = if i < 4 then "passed" elseif i == 4 then "running" else "pending"
				table.insert(steps, step(`steps.0.parallel.{b}.{i}`, "server", st, { player = b + 1, note = "N" .. b }))
			end
		end
		local rows = PM.timeline(steps, "running", nil)
		eq(#rows, 1, "no heading above the block")
		eq(
			show(rows[1].columns[1].rows),
			"[3 earlier steps] | steps.0.parallel.0.3 | steps.0.parallel.0.4* | steps.0.parallel.0.5 | "
				.. "steps.0.parallel.0.6 | steps.0.parallel.0.7 | [2 more steps]"
		)
		eq(show(rows[1].columns[2].rows):sub(1, 17), "[3 earlier steps]")
		for _, s in ipairs(steps) do
			s.note = "Both"
		end
		eq(#PM.timeline(steps, "running", nil), 1, "the card above the list shows the note of the current section")
		table.insert(steps, 1, step("setup.0", "server", "passed"))
		steps[1].status = "running"
		eq(PM.timeline(steps, "running", nil)[3].text, "Both", "a shared note stands above the block")
	end)

	it("timeline: after the run, one row per section and what failed", function()
		local steps = {
			step("setup.0", "server", "passed"),
			step("steps.1", "server", "passed", { note = "A" }),
			step("steps.2", "server", "passed", { note = "A" }),
			step("steps.4", "server", "failed", { note = "B" }),
			step("steps.5", "server", "skipped", { note = "B" }),
			step("steps.7", "server", "skipped", { note = "C" }),
		}
		local rows = PM.timeline(steps, "failed", nil)
		eq(show(rows), "# Setting up (passed) | # A (passed) | # B (failed) | steps.4* | # C (skipped)")
		eq(
			show(PM.timeline(steps, "failed", nil, { [rows[2].key] = true })):sub(1, 66),
			"# Setting up (passed) | # A (passed) | steps.1 | steps.2 | # B (fa"
		)
		local plain = many(30, 31)
		eq(show(PM.timeline(plain, "passed", nil)), "[27 earlier steps] | steps.28 | steps.29 | steps.30*")
	end)

	it("currentNote: the running section, the player's own branch first, or the one that failed", function()
		local steps = {
			step("a", "server", "passed", { note = "A" }),
			step("b", "server", "running", { note = "B", player = 1 }),
			step("c", "server", "running", { note = "C", player = 2 }),
			step("d", "server", "pending", { note = "D" }),
		}
		eq(PM.currentNote(steps, "running", nil), "B")
		eq(PM.currentNote(steps, "running", "client#2"), "C")
		steps[2].status, steps[3].status = "passed", "passed"
		eq(PM.currentNote(steps, "running", nil), "D", "between sections: the next one")
		steps[4].status = "passed"
		eq(PM.currentNote(steps, "passed", nil), nil)
		steps[1].status = "failed"
		local note, failed = PM.currentNote(steps, "failed", nil)
		eq(note, "A")
		eq(failed, true)
		steps[1].soft = true
		eq(PM.currentNote(steps, "passed", nil), nil, "a soft failure does not fail the test")
		eq(PM.noteOf(steps, "c"), "C")
	end)

	it("timed waits: a line of their own that counts down", function()
		local s = step("steps.0", "server", "pending", { waitMs = 8000 })
		eq(PM.timeline({ s }, "running", nil)[1].kind, "wait")
		eq(PM.waitText(s), "waiting… (8s)")
		s.status = "running"
		eq(PM.waitText(s, 2500), "waiting… (6s)")
		eq(PM.waitText(s, 9000), "waiting… (0s)")
		s.status = "passed"
		eq(PM.waitText(s), "waited 8s")
		s.waitLabel = "Let the round start"
		eq(PM.waitText(s), "Let the round start (8s)")
		s.status, s.waitMs = "pending", 500
		eq(PM.waitText(s), "Let the round start… (0.5s)")
		eq(PM.waitText(step("x", "server", "pending", { waitMs = 0 })), "waiting…", "a length from a variable")
		s.status = "failed"
		eq(PM.timeline({ s }, "failed", nil)[1].kind, "step", "a failure needs room for its reason")
	end)

	it("times: short steps show none, and the limit shows when it comes close", function()
		eq(PM.fmtSeconds(2400), "2.4s")
		eq(PM.fmtSeconds(65000), "1m 05s")
		eq(PM.fmtDuration(42900), "42s")
		eq(PM.fmtDuration(252000), "4m 12s")
		local s = step("a", "server", "running", { timeoutMs = 10000 })
		eq(PM.timeText(s, 400), "")
		eq(PM.timeText(s, 2400), "2.4s")
		eq(PM.timeText(s, 8100), "8.1s / 10.0s")
		eq(PM.timeText(s, 8100, true), "8.1s")
		eq(PM.timeText(step("a", "server", "passed", { durationMs = 40 })), "")
		eq(PM.timeText(step("a", "server", "passed", { durationMs = 1240 })), "1.2s")
		local f, warn = PM.budget(8000, 10000)
		eq(f, 0.8)
		eq(warn, true)
		eq((PM.budget(100, nil)), 0)
	end)

	it("pause: whose turn it is, and where the banner goes", function()
		local pause = {
			stepId = "steps.1",
			message = "Try the dash",
			timeoutMs = 60000,
			elapsedMs = 15000,
			["until"] = "character.near",
		}
		local edit = PM.pauseView(pause, nil)
		eq(edit.title, "YOUR TURN")
		eq(edit.banner, false, "the Edit window has no game view to cover")
		eq(edit.leftMs, 45000)
		eq(edit.untilText, "Continues by itself on: character.near")
		eq(PM.pauseView(pause, "client#1").banner, true)

		pause.actor = { name = "p2", playerIndex = 2 }
		pause["until"] = nil
		eq(PM.pauseView(pause, nil).title, "PLAYER 2'S TURN")
		eq(PM.pauseView(pause, "client#1").title, "PLAYER 2'S TURN")
		eq(PM.pauseView(pause, "client#1").banner, false)
		local mine = PM.pauseView(pause, "client#2")
		eq(mine.title, "YOUR TURN")
		eq(mine.banner, true)
		eq(mine.untilText, "")
		eq(PM.PAUSE_BUTTONS[1].action, "continue")
	end)

	it("layout: a low panel keeps the steps in view, and a pause comes first", function()
		local tall = PM.layout(440, nil)
		eq(tall.header, "full")
		eq(tall.listTop, 80)
		local low = PM.layout(100, nil)
		eq(low.header, "line")
		eq(low.listTop, 32)
		local roomy = PM.layout(440, 180)
		eq(roomy.header, "full")
		eq(roomy.top, 80)
		eq(roomy.cardHeight, 180)
		eq(roomy.listTop, 268)
		eq(PM.layout(230, 180).header, "line")
		local tight = PM.layout(100, 180)
		eq(tight.header, "none")
		eq(tight.top, 0)
		eq(tight.cardHeight, 100, "the card scrolls in what there is")
		eq(PM.tightCard(100), true)
		eq(PM.tightCard(440), false)
	end)

	it("layout: the note comes before the steps when there is little room", function()
		local tall = PM.layout(440, nil, 60)
		eq(tall.header, "full")
		eq(tall.noteHeight, 60)
		eq(tall.listTop, 148)
		local low = PM.layout(180, nil, 60)
		eq(low.header, "line")
		eq(low.noteHeight, 60)
		eq(low.listTop, 100)
		eq(PM.layout(100, nil, 60).noteHeight, 36, "one step row stays")
		eq(PM.layout(80, nil, 60).noteHeight, 48, "no room for both: the note")
		eq(PM.layout(440, 180, 60).noteHeight, 0, "the pause card shows it itself")
	end)
end)
