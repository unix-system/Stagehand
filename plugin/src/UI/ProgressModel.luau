--!strict
--[[
	ProgressModel — the pure part of the "Stagehand Progress" widget (no Instances, no Roblox
	datatypes), so it can be unit-tested under Lune. Progress.luau renders what this computes.

	A progress snapshot (docs/protocol.md `progress` command) lists every step in order. `timeline` turns it
	into the few rows a person can follow: one stream in the order of the test, in which the current step stays
	in the same place. Finished and later steps fold into one row each. Branches of a `parallel` step run
	together, so they stand side by side in columns and meet again below.
]]

local ProgressModel = {}

export type Step = {
	id: string,
	display: string?,
	target: string?, -- where it runs: "server" | "client#N" | "edit" | "daemon"
	player: number?, -- the player it is about
	note: string?, -- what its section tests
	waitMs: number?, -- a timed wait
	waitLabel: string?,
	status: string?,
	reason: string?,
	verb: string?,
	elapsedMs: number?,
	durationMs: number?,
	timeoutMs: number?,
	soft: boolean?,
}

--- One row; `kind` tells which of the optional fields it has.
export type Row = {
	kind: "step" | "wait" | "heading" | "fold" | "parallel",
	key: string, -- stable per run
	steps: { Step }, -- the steps it stands for
	status: string, -- rolled up: failed | running | pending | passed | skipped
	focus: boolean?, -- the row to look at now
	text: string?, -- heading, fold
	open: boolean?, -- heading, fold: the person unfolded it
	folds: boolean?, -- heading: it can be unfolded
	columns: { Column }?, -- parallel
}
export type Column = {
	key: string,
	title: string,
	status: string,
	rows: { Row },
	current: Step, -- what the branch does now, else next or last
	waiting: string?,
	tags: boolean,
}

-- Rows around the current one; the rest folds.
ProgressModel.BEFORE = 2
ProgressModel.AFTER = 8
ProgressModel.COLUMN_BEFORE = 1
ProgressModel.COLUMN_AFTER = 3

local function isDone(status: any): boolean
	return status ~= "pending" and status ~= "running"
end

--- "client#2" → "P2", "server" → "SERVER".
function ProgressModel.tag(target: string): string
	local n = target:match("^client#(%d+)$")
	return if n then "P" .. n else string.upper(target)
end

--- Who a step is about: a player ("P2", or "YOU" in that player's window), else where it runs.
function ProgressModel.who(step: Step, mine: string?): string
	local target = if step.player then "client#" .. tostring(step.player) else tostring(step.target)
	if target == mine then
		return "YOU"
	end
	return if target == "daemon" then "" else ProgressModel.tag(target)
end

--- Roll a list of statuses up into one: failed > running > pending (any left) > passed/skipped.
--- Steps that are done with others left count as running: the branch or section is in progress.
function ProgressModel.rollup(steps: { Step }): string
	local running, pending, done, passed = false, false, false, false
	for _, s in ipairs(steps) do
		local st = tostring(s.status)
		if st == "failed" then
			return "failed"
		elseif st == "running" then
			running = true
		elseif st == "pending" then
			pending = true
		else
			done = true
			passed = passed or st == "passed"
		end
	end
	if running or (pending and done) then
		return "running"
	end
	return if pending then "pending" elseif passed or #steps == 0 then "passed" else "skipped"
end

local PHASE_HEADING = { setup = "Setting up", teardown = "Cleaning up" }

--- Heading of the section a step belongs to; nil when the test has none there.
local function sectionOf(step: Step): string?
	return step.note or PHASE_HEADING[step.id:match("^%a+") or ""]
end

--- "steps.4.parallel.1.0" → "steps.4", "1", and where the rest of the id starts.
local function branchOf(id: string, from: number): (string?, string?, number)
	local s, e, n = id:find("%.parallel%.(%d+)%.", from)
	if s == nil or e == nil then
		return nil, nil, from
	end
	return id:sub(1, s - 1), n :: any, e
end

local function newRow(kind: any, key: string, steps: { Step }, text: string?): Row
	return { kind = kind, key = key, steps = steps, status = ProgressModel.rollup(steps), text = text }
end

local buildRows: (any, { Step }, number, number, number, string?) -> { Row }

--- The step a branch is at: the running one, else the next one, else (all done) the failed or last one.
local function currentOf(steps: { Step }): Step
	local pending, failed = nil, nil
	for _, s in ipairs(steps) do
		if s.status == "running" then
			return s
		elseif s.status == "pending" then
			pending = pending or s
		elseif s.status == "failed" then
			failed = failed or s
		end
	end
	return pending or failed or steps[#steps]
end

--- The columns of a parallel block. `note` is the section the block is in.
local function columnsOf(ctx: any, steps: { Step }, branches: { any }, from: number, note: string?): { Column }
	local columns: { Column } = {}
	for _, b in ipairs(branches) do
		local names: { string } = {}
		for i = b.first, b.last do
			-- a timed wait is nobody's work
			local who = if steps[i].waitMs then "" else ProgressModel.who(steps[i], ctx.mine)
			if who ~= "" and not table.find(names, who) then
				table.insert(names, who)
			end
		end
		local own = table.move(steps, b.first, b.last, 1, {})
		local key = "c" .. b.first
		table.insert(columns, {
			key = key,
			title = if #names == 0 then "CHECKS" else table.concat(names, " + "),
			status = ProgressModel.rollup(own),
			current = currentOf(own),
			rows = ProgressModel.window(
				ctx,
				buildRows(ctx, steps, b.first, b.last, from, note),
				key,
				ProgressModel.COLUMN_BEFORE,
				ProgressModel.COLUMN_AFTER
			),
			tags = #names > 1,
		})
	end
	-- the branches meet at the end of the block: say who is still being waited for
	for _, c in ipairs(columns) do
		if isDone(c.status) then
			local busy: { string } = {}
			for _, other in ipairs(columns) do
				if not isDone(other.status) then
					table.insert(busy, other.title)
				end
			end
			c.waiting = if #busy > 0 then "waiting for " .. table.concat(busy, " and ") else nil
		end
	end
	return columns
end

--- Every row for steps first..last, headings included. `from` skips the part of the ids that is already used.
function buildRows(ctx: any, steps: { Step }, first: number, last: number, from: number, note: string?): { Row }
	local rows: { Row } = {}
	local function heading(i: number, text: string?)
		if text ~= note then
			note = text
			table.insert(rows, newRow("heading", "h" .. i, {}, text or "Next steps"))
		end
	end
	local i = first
	while i <= last do
		local s = steps[i]
		local block, _, rest = branchOf(s.id, from)
		if block == nil then
			heading(i, sectionOf(s))
			local timed = s.waitMs ~= nil and s.status ~= "failed"
			table.insert(rows, newRow(if timed then "wait" else "step", (if timed then "w" else "s") .. i, { s }))
			i += 1
			continue
		end
		local branches: { any } = {}
		local current: string? = nil
		local j = i
		while j <= last do
			local b, n = branchOf(steps[j].id, from)
			if b ~= block then
				break
			end
			if n ~= current then
				current = n
				table.insert(branches, { first = j, last = j })
			end
			branches[#branches].last = j
			j += 1
		end
		if #branches == 1 then
			local inner = buildRows(ctx, steps, i, j - 1, rest, note)
			table.move(inner, 1, #inner, #rows + 1, rows)
			note = sectionOf(steps[j - 1])
		else
			-- a note that every branch starts with stands above the block; others stand in their column
			local shared = sectionOf(s)
			for _, b in ipairs(branches) do
				if sectionOf(steps[b.first]) ~= shared then
					shared = note
				end
			end
			heading(i, shared)
			local row = newRow("parallel", "p" .. i, table.move(steps, i, j - 1, 1, {}))
			row.columns = columnsOf(ctx, steps, branches, rest, note)
			table.insert(rows, row)
		end
		i = j
	end
	return rows
end

--- Index of the row to look at: the running one, else the next one, else (all done) the failed or last one.
local function focusOf(rows: { Row }): number?
	local pending, failed, last = nil, nil, nil
	for i, r in ipairs(rows) do
		if r.kind ~= "heading" then
			if r.status == "running" then
				return i
			elseif r.status == "pending" then
				pending = pending or i
			elseif r.status == "failed" then
				failed = failed or i
			end
			last = i
		end
	end
	return pending or failed or last
end

--- Keep `before` finished and `after` later rows around the current one and fold the others into one row each.
function ProgressModel.window(ctx: any, rows: { Row }, key: string, before: number, after: number): { Row }
	local focus = focusOf(rows)
	if focus == nil then
		return rows
	end
	rows[focus].focus = true
	-- The card above the list shows the note of the current section, so what is before that section folds as a whole.
	local noted = key == "" and rows[focus].steps[1].note ~= nil
	local function edge(step: number, room: number): number
		local at, i = focus :: number, focus :: number
		while rows[i + step] do
			i += step
			if rows[i].kind ~= "heading" then
				if room == 0 then
					break
				end
				room -= 1
				at = i
			elseif step < 0 then
				if noted then
					break
				end
				at = i -- the heading of the first visible step; one after the last step would head nothing
			end
		end
		return at
	end
	local first, last = edge(-1, before), edge(1, after)
	local out: { Row } = {}
	local function fold(from: number, to: number, name: string, what: string)
		local hidden: { Step } = {}
		local count = 0
		for i = from, to do
			table.move(rows[i].steps, 1, #rows[i].steps, #hidden + 1, hidden)
			count += if rows[i].kind == "heading" then 0 else 1
		end
		local open = ctx.open[key .. name] == true
		if count == 0 then
			return
		end
		local folds = count > 1 or rows[to].kind == "heading"
		if folds then
			local text = `{#hidden} {what} step{if #hidden == 1 then "" else "s"}`
			local failed = 0
			for _, s in ipairs(hidden) do
				failed += if s.status == "failed" then 1 else 0
			end
			if failed > 0 then
				text ..= ` · {failed} failed`
			end
			local row = newRow("fold", key .. name, hidden, text)
			row.open = open
			table.insert(out, row)
		end
		if open or not folds then
			table.move(rows, from, to, #out + 1, out)
		end
	end
	fold(1, first - 1, "before", "earlier")
	table.move(rows, first, last, #out + 1, out)
	fold(last + 1, #rows, "after", "more")
	return out
end

--- After the run: one row per section with its result, failed steps below it. nil when the test has no notes.
local function overview(ctx: any, rows: { Row }): { Row }?
	local out: { Row } = {}
	local head: Row? = nil
	local children: { Row } = {}
	local noted = false
	local function close()
		if head == nil then
			table.move(children, 1, #children, #out + 1, out)
		else
			local h = head :: Row
			h.status = ProgressModel.rollup(h.steps)
			h.folds, h.open = true, ctx.open[h.key] == true
			table.insert(out, h)
			for _, r in ipairs(children) do
				if h.open or r.status == "failed" then
					table.insert(out, r)
				end
			end
		end
		children = {}
	end
	for _, r in ipairs(rows) do
		if r.kind == "heading" then
			close()
			head = r
		else
			if head then
				table.move(r.steps, 1, #r.steps, #head.steps + 1, head.steps)
			end
			table.insert(children, r)
		end
		noted = noted or (r.steps[1] ~= nil and r.steps[1].note ~= nil)
	end
	close()
	local failed = nil
	for _, r in ipairs(out) do
		if r.kind ~= "heading" and r.status == "failed" and not failed then
			failed = r
			r.focus = true
		end
	end
	return if noted then out else nil
end

--- The rows for a snapshot. `mine` is this window's "client#N"; `open` holds the keys of the rows that the
--- person unfolded.
function ProgressModel.timeline(steps: { Step }, status: string, mine: string?, open: { [string]: boolean }?): { Row }
	local ctx = { mine = mine, open = open or {} }
	local rows = buildRows(ctx, steps, 1, #steps, 1, nil)
	local over = if isDone(status) and status ~= "queued" then overview(ctx, rows) else nil
	return over or ProgressModel.window(ctx, rows, "", ProgressModel.BEFORE, ProgressModel.AFTER)
end

--- The note to show on top: what is being tested now, or what was being tested when the run failed.
function ProgressModel.currentNote(steps: { Step }, status: string, mine: string?): (string?, boolean)
	local running: Step?, pending: Step? = nil, nil
	for _, s in ipairs(steps) do
		if s.status == "failed" and not s.soft then
			return s.note, true
		elseif s.status == "running" then
			-- parallel branches can have notes of their own: this window shows the one of its player
			if
				running == nil or (ProgressModel.who(s, mine) == "YOU" and ProgressModel.who(running, mine) ~= "YOU")
			then
				running = s
			end
		elseif s.status == "pending" then
			pending = pending or s
		end
	end
	local at = running or pending
	return if at and status == "running" then at.note else nil, false
end

--- Whether a list this high has room for one line per column only: whole columns would hide what runs now.
function ProgressModel.isCompact(listHeight: number): boolean
	return listHeight < ProgressModel.COLUMNS_MIN
end

--- That one line: what the branch does now, or whom it waits for.
function ProgressModel.columnText(column: Column, elapsedMs: number?): string
	local s = column.current
	if column.waiting then
		return column.waiting
	elseif s.waitMs and s.status ~= "failed" then
		return ProgressModel.waitText(s, elapsedMs)
	end
	return tostring(s.display or s.id)
end

--- Note of one step.
function ProgressModel.noteOf(steps: { Step }, stepId: string?): string?
	for _, s in ipairs(steps) do
		if s.id == stepId then
			return s.note
		end
	end
	return nil
end

--- Length of a timed wait: "0.5s", "8s", "1m 05s".
local function fmtWait(ms: number): string
	local s = ms / 1000
	if s >= 60 then
		return string.format("%dm %02ds", math.floor(s / 60), math.floor(s % 60))
	end
	return if s >= 1 or s <= 0 then `{math.ceil(s)}s` else string.format("%.1fs", s)
end

--- Text of a timed wait: "waiting… (8s)", counting down while it runs, then "waited 8s".
function ProgressModel.waitText(step: Step, elapsedMs: number?): string
	local total = tonumber(step.waitMs) or 0
	local label = step.waitLabel
	if total <= 0 then
		return label or "waiting…"
	end
	if step.status == "passed" then
		return if label then `{label} ({fmtWait(total)})` else "waited " .. fmtWait(total)
	end
	local left = if step.status == "running" then math.max(0, total - (elapsedMs or 0)) else total
	return `{label or "waiting"}… ({fmtWait(left)})`
end

--- "2.4s" / "0.3s" / "1m 05s"
function ProgressModel.fmtSeconds(ms: number): string
	local s = math.max(0, ms) / 1000
	if s >= 60 then
		return string.format("%dm %02ds", math.floor(s / 60), math.floor(s % 60))
	end
	return string.format("%.1fs", s)
end

--- "42s" / "4m 12s"
function ProgressModel.fmtDuration(ms: number): string
	local s = math.floor(math.max(0, ms) / 1000)
	return if s >= 60 then string.format("%dm %02ds", s // 60, s % 60) else `{s}s`
end

--- Time of a step: nothing while it is short, its limit only when that comes close ("8.1s / 10.0s") and there
--- is room for it (not `short`).
function ProgressModel.timeText(step: Step, elapsedMs: number?, short: boolean?): string
	if step.status == "running" then
		local ms = elapsedMs or tonumber(step.elapsedMs) or 0
		local _, warn = ProgressModel.budget(ms, step.timeoutMs)
		if warn and not short then
			return ProgressModel.fmtSeconds(ms) .. " / " .. ProgressModel.fmtSeconds(step.timeoutMs :: number)
		end
		return if ms >= 1000 then ProgressModel.fmtSeconds(ms) else ""
	end
	local ms = tonumber(step.durationMs) or 0
	return if (step.status == "passed" or step.status == "failed") and ms >= 100
		then ProgressModel.fmtSeconds(ms)
		else ""
end

--- Fraction of the budget used (0..1); `warn` when past 75 %.
function ProgressModel.budget(elapsedMs: number, timeoutMs: number?): (number, boolean)
	if not timeoutMs or timeoutMs <= 0 then
		return 0, false
	end
	local f = math.clamp(elapsedMs / timeoutMs, 0, 1)
	return f, f >= 0.75
end

-- Heights in the widget: the whole header, its one-line form, and what the step list needs to be of use.
ProgressModel.HEADER_FULL = 80
ProgressModel.HEADER_LINE = 32
ProgressModel.LIST_MIN = 60
ProgressModel.COLUMNS_MIN = 110
ProgressModel.ROW = 24
ProgressModel.NOTE_LINE = 30
ProgressModel.GAP = 8
ProgressModel.CARD_ROOMY = 240

--- Whether a panel this high shows the pause card with its buttons right under the message (it has to scroll).
function ProgressModel.tightCard(height: number): boolean
	return height < ProgressModel.CARD_ROOMY
end

--- What fits into a panel whose content is `height` px high: docked next to other panels it is often only
--- 100 px. `card` is the height of the pause card while the run waits for an answer; it comes before the rest.
--- `note` is the height that the current note needs; in a low panel it comes before the steps.
function ProgressModel.layout(height: number, card: number?, note: number?)
	local full, line, gap = ProgressModel.HEADER_FULL, ProgressModel.HEADER_LINE, ProgressModel.GAP
	local wanted = if card then nil else note
	local below = card or (ProgressModel.LIST_MIN + (if wanted then wanted + gap else 0))
	local header = if height >= full + below then "full" elseif not card or height >= line + card then "line" else "none"
	local top = if header == "full" then full elseif header == "line" then line else 0
	local cardHeight = if card then math.min(card, height - top) else 0
	local noteHeight = 0
	if wanted then
		local left = math.max(0, height - top)
		local besideRow = left - gap - ProgressModel.ROW
		noteHeight = math.min(wanted, if besideRow >= ProgressModel.NOTE_LINE then besideRow else left)
	end
	local used = cardHeight + noteHeight
	local listTop = if used > 0 then top + used + gap else top
	return { header = header, top = top, cardHeight = cardHeight, noteHeight = noteHeight, listTop = listTop }
end

-- What a person can answer to a `pause` step; `color` names an entry of Kit.C.
ProgressModel.PAUSE_BUTTONS = {
	{ action = "continue", label = "Continue", color = "passed" },
	{ action = "problem", label = "Report a problem", color = "warn" },
	{ action = "stop", label = "Stop run", color = "muted" },
}

--- Texts for a paused run (`pause` in the snapshot), and whether this window is the one to act in.
function ProgressModel.pauseView(pause: any, mine: string?)
	local index = type(pause.actor) == "table" and tonumber(pause.actor.playerIndex) or nil
	local here = index == nil or mine == nil or mine == "client#" .. index
	return {
		title = if index == nil or (mine and here) then "YOUR TURN" else `PLAYER {index}'S TURN`,
		message = tostring(pause.message),
		untilText = if type(pause["until"]) == "string" then "Continues by itself on: " .. pause["until"] else "",
		leftMs = math.max(0, (tonumber(pause.timeoutMs) or 0) - (tonumber(pause.elapsedMs) or 0)),
		banner = mine ~= nil and here,
	}
end

return ProgressModel
