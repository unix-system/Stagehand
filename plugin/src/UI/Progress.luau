--!nonstrict
--[[
	"Stagehand Progress" dock widget, one per Studio window of a test: the edit node's covers the main window,
	and each multiplayer client node shows its own (steps of its player are marked YOU). The daemon pushes a
	snapshot with the `progress` command (docs/protocol.md).

	From top to bottom: run name and status, how far the run is, a card with the note of the current section
	(what is being tested, in the words of the test's author) and the timeline. The timeline is one stream in the
	order of the test. The current step stays in the same place; finished and later steps fold into one row each.
	Branches that run together stand side by side, and a timed wait is a line across the list.

	What to show is decided in ProgressModel (pure, unit-tested); this file only draws it.
]]

local Config = require(script.Parent.Parent.Config)
local Env = require(script.Parent.Parent.Env)
local Kit = require(script.Parent.Kit)
local Model = require(script.Parent.ProgressModel)
local PauseCard = require(script.Parent.PauseCard)

local Progress = {}
Progress.__index = Progress

local C = Kit.C

local RUN_LABEL = {
	running = "Running",
	passed = "Passed",
	failed = "Failed",
	cancelled = "Cancelled",
	error = "Error",
}

local PULSE_PERIOD = 0.9

local new, corner, text = Kit.new, Kit.corner, Kit.text

-- Colours of the players' tags; the player of this window is always C.running.
local PLAYER_COLORS = {
	Color3.fromRGB(240, 170, 60),
	Color3.fromRGB(180, 140, 255),
	Color3.fromRGB(80, 200, 190),
	Color3.fromRGB(240, 130, 170),
}
-- After the person scrolled or unfolded something, the list stays where it is for this long.
local HANDS_OFF = 8

local function tagColor(who: string): Color3
	if who:find("YOU", 1, true) then
		return C.running
	end
	local n = tonumber(who:match("^P(%d+)"))
	return if n then PLAYER_COLORS[(n - 1) % #PLAYER_COLORS + 1] else C.muted
end

--- `opts.autoOpen` (default true): open the widget when a session starts and on each new run. Test
--- DataModels pass false: a widget opened from there floats in the middle of the viewport. A daemon on the
--- native channel shows and docks it from outside instead (docs/plugin.md "Progress widget"); otherwise it
--- opens from its toolbar button.
function Progress.new(plugin: Plugin, opts: { autoOpen: boolean? }?)
	local self = setmetatable({
		autoOpen = not (opts and opts.autoOpen == false),
		rows = {}, -- drawn rows and columns by their key in the model
		live = {}, -- { row, step } of the running steps on screen, for the clocks
		open = {}, -- keys of the rows the person unfolded in this run
		focus = nil, -- key of the row the list last scrolled to; "" = the top
		compact = false, -- parallel steps take one line, in a low panel
		touchedAt = -math.huge, -- os.clock() when the person last scrolled or unfolded something
		runId = nil,
		snapshot = nil,
		receivedAt = 0, -- os.clock() when the snapshot arrived (elapsed counters count on from it)
		mine = nil,
		heartbeat = nil,
		pulseTween = nil,
		pillTween = nil,
	}, Progress)
	-- Docked left by default. Studio remembers a widget's dock state per id, so the id changed when the
	-- default moved from Right to Left (the old "StagehandProgress" state would otherwise win).
	local info = DockWidgetPluginGuiInfo.new(Enum.InitialDockState.Left, false, false, 340, 460, 260, 220)
	self.widget = plugin:CreateDockWidgetPluginGui("StagehandRunProgress", info)
	self.widget.Title = "Stagehand Progress"
	self.widget.Name = "StagehandProgress"
	if not self.autoOpen then
		pcall(function()
			local toolbar = plugin:CreateToolbar("Stagehand")
			local button = toolbar:CreateButton("Progress", "Show Stagehand run progress", Config.LOGO)
			button.ClickableWhenViewportHidden = true
			button:SetActive(self.widget.Enabled)
			button.Click:Connect(function()
				self.widget.Enabled = not self.widget.Enabled
			end)
			self.widget:GetPropertyChangedSignal("Enabled"):Connect(function()
				button:SetActive(self.widget.Enabled)
			end)
		end)
	end

	local root = new("Frame", {
		Size = UDim2.fromScale(1, 1),
		BackgroundColor3 = C.bg,
		BorderSizePixel = 0,
		Parent = self.widget,
	}, {
		new("UIPadding", {
			PaddingLeft = UDim.new(0, 12),
			PaddingRight = UDim.new(0, 12),
			PaddingTop = UDim.new(0, 10),
			PaddingBottom = UDim.new(0, 10),
		}),
	})

	local head = new("Frame", {
		Size = UDim2.new(1, 0, 0, Model.HEADER_FULL - 10),
		BackgroundTransparency = 1,
		Parent = root,
	}, { new("UIListLayout", { SortOrder = Enum.SortOrder.LayoutOrder, Padding = UDim.new(0, 5) }) })

	local brand =
		new("Frame", { Size = UDim2.new(1, 0, 0, 18), BackgroundTransparency = 1, LayoutOrder = 1, Parent = head })
	new("ImageLabel", {
		Size = UDim2.fromOffset(18, 18),
		BackgroundTransparency = 1,
		Image = Config.LOGO,
		ScaleType = Enum.ScaleType.Fit,
		Parent = brand,
	})
	self.head = head
	self.brand = text({
		Text = "STAGEHAND",
		TextSize = 11,
		TextColor3 = C.muted,
		Font = Enum.Font.GothamBold,
		Position = UDim2.fromOffset(24, 0),
		Size = UDim2.new(0.5, -24, 1, 0),
		TextTruncate = Enum.TextTruncate.AtEnd,
		Parent = brand,
	})
	self.pill = new("TextLabel", {
		AnchorPoint = Vector2.new(1, 0.5),
		Position = UDim2.fromScale(1, 0.5),
		Size = UDim2.fromOffset(0, 18),
		AutomaticSize = Enum.AutomaticSize.X,
		BackgroundColor3 = C.muted,
		BackgroundTransparency = 0.8,
		Font = Enum.Font.GothamBold,
		TextSize = 11,
		TextColor3 = C.muted,
		Text = "Idle",
		Parent = brand,
	}, { corner(9), new("UIPadding", { PaddingLeft = UDim.new(0, 8), PaddingRight = UDim.new(0, 8) }) }) :: TextLabel
	self.title = text({
		Text = "No run yet",
		TextSize = 15,
		Font = Enum.Font.GothamBold,
		Size = UDim2.new(1, 0, 0, 18),
		TextTruncate = Enum.TextTruncate.AtEnd,
		LayoutOrder = 2,
		Parent = head,
	})
	self.subtitle = text({
		Text = "Runs started by the agent show up here.",
		TextSize = 12,
		TextColor3 = C.muted,
		Font = Enum.Font.Gotham,
		Size = UDim2.new(1, 0, 0, 14),
		TextTruncate = Enum.TextTruncate.AtEnd,
		LayoutOrder = 3,
		Parent = head,
	})
	local track = new(
		"Frame",
		{ Size = UDim2.new(1, 0, 0, 4), BackgroundColor3 = C.track, LayoutOrder = 4, Parent = head },
		{ corner(2) }
	)
	self.bar = new(
		"Frame",
		{ Size = UDim2.fromScale(0, 1), BackgroundColor3 = C.running, Parent = track },
		{ corner(2) }
	)

	self.note = self:_noteCard(root)

	self.pausePane = new("ScrollingFrame", {
		Name = "PausePane",
		BackgroundTransparency = 1,
		BorderSizePixel = 0,
		ScrollBarThickness = 4,
		ScrollBarImageColor3 = C.muted,
		AutomaticCanvasSize = Enum.AutomaticSize.Y,
		CanvasSize = UDim2.new(),
		Visible = false,
		Parent = root,
	}) :: ScrollingFrame
	-- inset by the width of its outline, and clear of the scroll bar
	self.pauseCard = PauseCard.new(self.pausePane, { Position = UDim2.fromOffset(1, 1), Size = UDim2.new(1, -6, 0, 0) })
	self.list = new("ScrollingFrame", {
		VerticalScrollBarInset = Enum.ScrollBarInset.Always, -- rows keep their width when the bar comes and goes
		Name = "Steps",
		BackgroundTransparency = 1,
		BorderSizePixel = 0,
		ScrollBarThickness = 4,
		ScrollBarImageColor3 = C.muted,
		AutomaticCanvasSize = Enum.AutomaticSize.Y,
		CanvasSize = UDim2.new(),
		Parent = root,
	}, { new("UIListLayout", { SortOrder = Enum.SortOrder.LayoutOrder, Padding = UDim.new(0, 2) }) }) :: ScrollingFrame
	self.list.InputChanged:Connect(function(input)
		if input.UserInputType == Enum.UserInputType.MouseWheel then
			self.touchedAt = os.clock()
		end
	end)

	self.root = root
	self:_layout()
	local function relayout()
		self:_layout()
	end
	root:GetPropertyChangedSignal("AbsoluteSize"):Connect(relayout)
	self.pauseCard.frame:GetPropertyChangedSignal("AbsoluteSize"):Connect(relayout)

	return self
end

--- The card with the current note: what is being tested now.
function Progress:_noteCard(root: Frame)
	local frame = new("Frame", {
		Name = "Note",
		BackgroundColor3 = C.bg:Lerp(C.running, 0.16),
		BorderSizePixel = 0,
		ClipsDescendants = true,
		Visible = false,
		Parent = root,
	}, { corner(8) })
	local accent = new(
		"Frame",
		{ Size = UDim2.new(0, 4, 1, 0), BackgroundColor3 = C.running, BorderSizePixel = 0, Parent = frame }
	)
	local caption = text({
		Text = "TESTING",
		TextSize = 10,
		Font = Enum.Font.GothamBold,
		TextColor3 = C.running,
		Position = UDim2.fromOffset(14, 7),
		Size = UDim2.new(1, -24, 0, 12),
		Parent = frame,
	})
	local body = text({
		Text = "",
		TextSize = 15,
		Font = Enum.Font.GothamBold,
		TextWrapped = true,
		TextTruncate = Enum.TextTruncate.AtEnd,
		TextYAlignment = Enum.TextYAlignment.Center,
		Parent = frame,
	})
	return { frame = frame, accent = accent, caption = caption, body = body }
end

--- Height that the note needs with its caption at this width; nil without a note.
function Progress:_noteHeight(): number?
	local card = self.note
	if card.body.Text == "" then
		return nil
	end
	local lines = 1
	pcall(function()
		local width = math.max(60, self.root.AbsoluteSize.X - 24 - 24)
		local size = game:GetService("TextService")
			:GetTextSize(card.body.Text, card.body.TextSize, card.body.Font, Vector2.new(width, 1000))
		lines = math.max(1, math.ceil(size.Y / card.body.TextSize - 0.01))
	end)
	return 7 + 12 + 3 + math.ceil(lines * 15 * 1.2) + 8
end

--- Fit header, note, pause card and step list to the height the panel has.
function Progress:_layout()
	local height = self.root.AbsoluteSize.Y - 20 -- its padding
	local card = self.pauseCard.frame
	local paused = card.Visible
	if paused then
		self.pauseCard:setTight(Model.tightCard(height))
	end
	local noteNeeds = self:_noteHeight()
	local at = Model.layout(height, if paused then card.AbsoluteSize.Y else nil, noteNeeds)
	self.head.Visible = at.header ~= "none"
	for _, line in ipairs({ self.title, self.subtitle }) do
		line.Visible = at.header == "full"
	end
	self.brand.Text = if at.header == "full" then self.brandText or "STAGEHAND" else self.title.Text
	self.brand.TextColor3 = if at.header == "full" then C.muted else C.text

	local note = self.note
	note.frame.Visible = at.noteHeight > 0
	note.frame.Position = UDim2.fromOffset(0, at.top)
	note.frame.Size = UDim2.new(1, 0, 0, at.noteHeight)
	-- no room for all of it: the words matter more than the caption
	local whole = noteNeeds ~= nil and at.noteHeight >= noteNeeds
	note.caption.Visible = whole
	note.body.Position = UDim2.fromOffset(14, if whole then 22 else 2)
	note.body.Size = UDim2.new(1, -24, 1, if whole then -28 else -4)

	self.pausePane.Visible = paused
	self.pausePane.Position = UDim2.fromOffset(0, at.top)
	self.pausePane.Size = UDim2.new(1, 0, 0, at.cardHeight)
	self.list.Position = UDim2.fromOffset(0, at.listTop)
	self.list.Size = UDim2.new(1, 0, 0, math.max(0, height - at.listTop))
	local compact = Model.isCompact(height - at.listTop)
	if compact ~= self.compact then
		self.compact = compact
		self.focus = nil
		self:_render()
	end
end

-- Rows -----------------------------------------------------------------------------------------
-- A row keeps its instances for the whole run (self.rows, by the model's key) and one height per kind, so that
-- the list moves only when the test moves on.

local function pad(x: number, y: number): UIPadding
	return new("UIPadding", {
		PaddingLeft = UDim.new(0, x),
		PaddingRight = UDim.new(0, x),
		PaddingTop = UDim.new(0, y),
		PaddingBottom = UDim.new(0, y),
	}) :: UIPadding
end

local function dotOf(parent: Instance, x: number)
	local dot = new(
		"Frame",
		{ Position = UDim2.fromOffset(x, 4), Size = UDim2.fromOffset(8, 8), Parent = parent },
		{ corner(4) }
	)
	return dot, new("UIStroke", { Thickness = 1.5, Parent = dot })
end

local function setDot(row: any, status: string)
	local color = C[status] or C.muted
	row.dot.BackgroundColor3 = color
	row.dot.BackgroundTransparency = if status == "pending" then 1 else 0
	row.dotStroke.Color = color
end

local build = {}

function build.step(_self)
	local frame = new("Frame", {
		Size = UDim2.fromScale(1, 0),
		AutomaticSize = Enum.AutomaticSize.Y,
		BackgroundColor3 = C.running,
	}, { corner(6), pad(6, 4) })
	local dot, dotStroke = dotOf(frame, 0)
	return {
		frame = frame,
		dot = dot,
		dotStroke = dotStroke,
		label = text({
			Position = UDim2.fromOffset(16, 0),
			TextSize = 12,
			TextTruncate = Enum.TextTruncate.AtEnd,
			Parent = frame,
		}),
		-- elapsed / duration, right of the label, left of the tag
		time = text({
			AnchorPoint = Vector2.new(1, 0),
			TextSize = 10,
			Font = Enum.Font.Code,
			TextXAlignment = Enum.TextXAlignment.Right,
			Parent = frame,
		}),
		tag = text({
			AnchorPoint = Vector2.new(1, 0),
			Position = UDim2.fromScale(1, 0),
			Size = UDim2.fromOffset(46, 16),
			TextSize = 10,
			Font = Enum.Font.GothamBold,
			TextXAlignment = Enum.TextXAlignment.Right,
			Parent = frame,
		}),
		reason = text({
			Position = UDim2.fromOffset(16, 18),
			Size = UDim2.new(1, -16, 0, 0),
			AutomaticSize = Enum.AutomaticSize.Y,
			TextSize = 11,
			Font = Enum.Font.Gotham,
			TextColor3 = C.failed,
			TextWrapped = true,
			Visible = false,
			Parent = frame,
		}),
	}
end

--- "—— waiting… (8s) ——"; the line fills while the wait runs.
function build.wait(_self)
	local frame = new("Frame", { Size = UDim2.new(1, 0, 0, 26), BackgroundTransparency = 1 })
	local line = new("Frame", {
		AnchorPoint = Vector2.new(0, 0.5),
		Position = UDim2.fromScale(0, 0.5),
		Size = UDim2.new(1, 0, 0, 1),
		BackgroundColor3 = C.track,
		BorderSizePixel = 0,
		Parent = frame,
	})
	local fill = new("Frame", {
		AnchorPoint = Vector2.new(0, 0.5),
		Position = UDim2.fromScale(0, 0.5),
		Size = UDim2.fromOffset(0, 2),
		BackgroundColor3 = C.running,
		BorderSizePixel = 0,
		Parent = frame,
	})
	local label = new("TextLabel", {
		AnchorPoint = Vector2.new(0.5, 0.5),
		Position = UDim2.fromScale(0.5, 0.5),
		Size = UDim2.fromOffset(0, 16),
		AutomaticSize = Enum.AutomaticSize.X,
		BackgroundColor3 = C.bg,
		BorderSizePixel = 0,
		Font = Enum.Font.GothamMedium,
		TextSize = 11,
		ZIndex = 2,
		Parent = frame,
	}, { pad(8, 0) })
	return { frame = frame, line = line, fill = fill, label = label }
end

local function foldable(self, key: string, height: number)
	local frame = new("TextButton", {
		Size = UDim2.new(1, 0, 0, height),
		BackgroundColor3 = C.row,
		BackgroundTransparency = 1,
		Text = "",
		AutoButtonColor = false,
	}, { corner(6), pad(6, 4) }) :: TextButton
	-- turned with Rotation: the fonts have no triangles
	local chevron = text({
		AnchorPoint = Vector2.new(0.5, 0.5),
		Position = UDim2.fromOffset(4, 8),
		Size = UDim2.fromOffset(12, 12),
		TextXAlignment = Enum.TextXAlignment.Center,
		TextSize = 12,
		Font = Enum.Font.GothamBold,
		TextColor3 = C.muted,
		Text = ">",
		Parent = frame,
	})
	frame.Activated:Connect(function()
		if chevron.Visible then
			self.open[key] = not self.open[key] or nil
			self.touchedAt = os.clock()
			self:_render()
		end
	end)
	return { frame = frame, chevron = chevron }
end

function build.fold(self, key: string)
	local row: any = foldable(self, key, 24)
	row.label = text({
		Position = UDim2.fromOffset(16, 0),
		Size = UDim2.new(1, -16, 0, 16),
		TextSize = 11,
		Font = Enum.Font.Gotham,
		TextTruncate = Enum.TextTruncate.AtEnd,
		Parent = row.frame,
	})
	return row
end

function build.heading(self, key: string)
	local row: any = foldable(self, key, 0)
	row.frame.AutomaticSize = Enum.AutomaticSize.Y
	row.dot, row.dotStroke = dotOf(row.frame, 16)
	row.label = text({
		Size = UDim2.fromScale(1, 0),
		AutomaticSize = Enum.AutomaticSize.Y,
		TextSize = 12,
		Font = Enum.Font.GothamBold,
		TextWrapped = true,
		Parent = row.frame,
	})
	return row
end

--- Branches that run together: columns side by side, two in a row.
function build.parallel(_self)
	local padding = pad(0, 4)
	local frame = new("Frame", {
		Size = UDim2.fromScale(1, 0),
		AutomaticSize = Enum.AutomaticSize.Y,
		BackgroundTransparency = 1,
	}, {
		padding,
		new("UIListLayout", {
			FillDirection = Enum.FillDirection.Horizontal,
			SortOrder = Enum.SortOrder.LayoutOrder,
			Padding = UDim.new(0, 6),
			Wraps = true,
		}),
	})
	return { frame = frame, padding = padding }
end

function build.column(_self)
	local padding = pad(4, 6)
	local frame = new("Frame", {
		Size = UDim2.new(0.5, -3, 0, 0),
		AutomaticSize = Enum.AutomaticSize.Y,
		BackgroundColor3 = C.row,
		BackgroundTransparency = 0.95,
	}, {
		corner(6),
		padding,
		new("UIListLayout", { SortOrder = Enum.SortOrder.LayoutOrder, Padding = UDim.new(0, 2) }),
	})
	local stroke = new("UIStroke", { Transparency = 0.5, Parent = frame })
	local title = text({
		Size = UDim2.new(1, 0, 0, 14),
		TextSize = 10,
		Font = Enum.Font.GothamBold,
		TextXAlignment = Enum.TextXAlignment.Center,
		TextTruncate = Enum.TextTruncate.AtEnd,
		LayoutOrder = 0,
		Parent = frame,
	})
	-- of its running step: beside the step it would leave no room for the words
	local time = text({
		AnchorPoint = Vector2.new(1, 0),
		Position = UDim2.fromScale(1, 0),
		Size = UDim2.new(0.5, -4, 1, 0),
		TextSize = 10,
		Font = Enum.Font.Code,
		TextXAlignment = Enum.TextXAlignment.Right,
		Parent = title,
	})
	local waiting = text({
		Size = UDim2.new(1, 0, 0, 16),
		TextSize = 11,
		Font = Enum.Font.Gotham,
		TextColor3 = C.muted,
		TextXAlignment = Enum.TextXAlignment.Center,
		TextTruncate = Enum.TextTruncate.AtEnd,
		LayoutOrder = 1000,
		Parent = frame,
	})
	-- the whole column in one line, for a low panel: "YOU  Hold E for 2s"
	local oneLine = text({
		Size = UDim2.new(1, 0, 0, 16),
		TextSize = 11,
		RichText = true,
		TextTruncate = Enum.TextTruncate.AtEnd,
		Visible = false,
		Parent = frame,
	})
	return {
		frame = frame,
		padding = padding,
		stroke = stroke,
		title = title,
		time = time,
		waiting = waiting,
		oneLine = oneLine,
	}
end

local fill = {}

function fill.step(self, row, r, tags: boolean, column: any)
	local s = r.steps[1]
	local st = tostring(s.status)
	local running = st == "running"
	setDot(row, st)
	row.frame.BackgroundTransparency = if running then 0.8 else 1
	row.label.Text = tostring(s.display or s.id)
	row.label.TextColor3 = if running or st == "failed" then C.text else C.muted
	row.label.Font = if running then Enum.Font.GothamBold else Enum.Font.Gotham
	local who = if tags then Model.who(s, self.mine) else ""
	row.tag.Text = who
	row.tag.TextColor3 = tagColor(who)
	row.tag.TextTransparency = if running or st == "pending" then 0 else 0.4
	row.tagWidth = if tags then 50 else 0
	row.column = column
	row.label.TextWrapped = column ~= nil
	row.label.AutomaticSize = if column then Enum.AutomaticSize.Y else Enum.AutomaticSize.None
	row.reason.Text = if st == "failed" and s.reason then tostring(s.reason) else ""
	row.reason.Visible = row.reason.Text ~= ""
	self:_clock(row, s)
end

function fill.wait(self, row, r)
	local s = r.steps[1]
	local running = s.status == "running"
	row.label.TextColor3 = if running then C.running else C.muted
	row.label.TextTransparency = if running or s.status == "pending" then 0 else 0.4
	row.fill.Visible = running
	self:_clock(row, s)
end

function fill.fold(_self, row, r)
	row.chevron.Rotation = if r.open then 90 else 0
	row.label.Text = r.text
	row.label.TextColor3 = if r.status == "failed" then C.failed else C.muted
end

function fill.heading(_self, row, r)
	row.chevron.Visible = r.folds == true
	row.chevron.Rotation = if r.open then 90 else 0
	row.dot.Visible = r.folds == true
	row.label.Position = UDim2.fromOffset(if r.folds then 32 else 0, 0)
	row.label.Size = UDim2.new(1, if r.folds then -32 else 0, 0, 16)
	row.label.Text = r.text
	row.label.TextColor3 = if r.folds and r.status == "failed" then C.failed else C.text
	if r.folds then
		setDot(row, r.status)
	end
end

local function escape(s: string): string
	return (s:gsub("&", "&amp;"):gsub("<", "&lt;"):gsub(">", "&gt;"))
end

function fill.parallel(self, row, r)
	local compact = self.compact
	local edge = UDim.new(0, if compact then 1 else 4)
	row.padding.PaddingTop, row.padding.PaddingBottom = edge, edge
	for i, c in ipairs(r.columns) do
		local column = self:_take("column", c.key, row.frame, i)
		local busy = c.status == "running"
		column.title.Text = c.title
		column.title.TextColor3 = tagColor(c.title)
		column.stroke.Color = if busy then C.running elseif c.status == "failed" then C.failed else C.track
		column.waiting.Text = c.waiting or ""
		column.waiting.Visible = c.waiting ~= nil and not compact
		column.time.Text = ""
		column.title.Visible = not compact
		column.oneLine.Visible = compact
		column.model = c
		local inner = UDim.new(0, if compact then 3 else 6)
		column.padding.PaddingTop, column.padding.PaddingBottom = inner, inner
		if compact then
			self:_clock(column, c.current)
		else
			self:_draw(column.frame, c.rows, c.tags, column)
		end
	end
end

--- The row with this key, made on first use, as number `order` in `parent`.
function Progress:_take(kind: string, key: string, parent: Instance, order: number)
	local row = self.rows[key]
	if not row then
		row = build[kind](self, key)
		row.frame.Name = key
		self.rows[key] = row
	end
	if row.frame.Parent ~= parent then
		row.frame.Parent = parent
	end
	row.frame.LayoutOrder = order
	row.frame.Visible = true
	self.used[key] = true
	return row
end

function Progress:_draw(parent: Instance, rows: { Model.Row }, tags: boolean, column: any)
	for i, r in ipairs(rows) do
		local row = self:_take(r.kind, r.key, parent, i)
		fill[r.kind](self, row, r, tags, column)
	end
end

--- Time of a step or wait, as of now.
function Progress:_clock(row, s)
	local running = s.status == "running"
	local elapsed = if running then self:_elapsed(s) else nil
	if running then
		self.live[row] = s
	end
	if row.oneLine then
		local color = tagColor(row.model.title):ToHex()
		local what = escape(Model.columnText(row.model, elapsed))
		row.oneLine.Text = `<font color="#{color}"><b>{escape(row.model.title)}</b></font>  {what}`
		return
	end
	if row.fill then
		row.label.Text = Model.waitText(s, elapsed)
		local total = tonumber(s.waitMs) or 0
		row.fill.Size = UDim2.new(if total > 0 then math.clamp((elapsed or 0) / total, 0, 1) else 0, 0, 0, 2)
		return
	end
	local _, warn = Model.budget(elapsed or 0, tonumber(s.timeoutMs))
	local label = if row.column then row.column.time else row.time
	if running or not row.column then
		label.Text = Model.timeText(s, elapsed, row.column ~= nil)
		label.TextColor3 = if running and warn then C.warn else C.muted
	end
	if row.column then
		row.time.Text = ""
	end
	-- the time is right-aligned in a monospaced font and grows to the left, towards the label
	local width = if row.time.Text == "" then 0 else #row.time.Text * 6 + 6
	row.time.Position = UDim2.new(1, -row.tagWidth, 0, 0)
	row.time.Size = UDim2.fromOffset(width, 16)
	row.label.Size = UDim2.new(1, -(16 + row.tagWidth + width + 4), 0, 16)
end

-- Live effects -----------------------------------------------------------------------------------

local function tweenService()
	local ok, ts = pcall(function()
		return game:GetService("TweenService")
	end)
	return if ok then ts else nil
end

function Progress:_pulse(dot: Instance?, color: Color3?)
	if self.pulseTween then
		pcall(function()
			self.pulseTween:Cancel()
		end)
		self.pulseTween = nil
	end
	if self.pulseTarget and self.pulseTarget ~= dot then
		pcall(function()
			self.pulseTarget.BackgroundTransparency = 0
			self.pulseTarget.Size = UDim2.fromOffset(8, 8)
		end)
	end
	self.pulseTarget = dot
	local ts = tweenService()
	if not dot or not ts then
		return
	end
	pcall(function()
		dot.BackgroundColor3 = color or C.running
		local info = TweenInfo.new(PULSE_PERIOD / 2, Enum.EasingStyle.Sine, Enum.EasingDirection.InOut, -1, true)
		self.pulseTween = ts:Create(dot, info, { BackgroundTransparency = 0.6, Size = UDim2.fromOffset(10, 10) })
		self.pulseTween:Play()
	end)
end

function Progress:_pillPulse(on: boolean, color: Color3)
	if self.pillTween then
		pcall(function()
			self.pillTween:Cancel()
		end)
		self.pillTween = nil
	end
	self.pill.BackgroundTransparency = 0.8
	local ts = tweenService()
	if not on or not ts then
		return
	end
	pcall(function()
		local info = TweenInfo.new(PULSE_PERIOD, Enum.EasingStyle.Sine, Enum.EasingDirection.InOut, -1, true)
		self.pillTween = ts:Create(self.pill, info, { BackgroundTransparency = 0.5 })
		self.pill.BackgroundColor3 = color
		self.pillTween:Play()
	end)
end

--- Elapsed ms of a running step right now (snapshot value plus time since the snapshot arrived).
function Progress:_elapsed(step): number
	local base = tonumber(step.elapsedMs) or 0
	return base + (os.clock() - self.receivedAt) * 1000
end

function Progress:_tick()
	local snap = self.snapshot
	if not snap or snap.status ~= "running" then
		self:_stopHeartbeat()
		return
	end
	self.pauseCard:tick()
	if self.banner then
		self.banner:tick()
	end
	for row, s in pairs(self.live) do
		self:_clock(row, s)
	end
	self:_subtitle()
end

function Progress:_startHeartbeat()
	if self.heartbeat then
		return
	end
	local ok, rs = pcall(function()
		return game:GetService("RunService")
	end)
	if not ok or not rs then
		return
	end
	local acc = 0
	self.heartbeat = rs.Heartbeat:Connect(function(dt)
		acc += dt
		if acc >= 0.1 then
			acc = 0
			self:_tick()
		end
	end)
end

function Progress:_stopHeartbeat()
	if self.heartbeat then
		self.heartbeat:Disconnect()
		self.heartbeat = nil
	end
end

-- Rendering --------------------------------------------------------------------------------------

--- "Step 239 of 370 · 4m 12s"
function Progress:_subtitle()
	local snap = self.snapshot
	local total = tonumber(snap.total) or #(snap.steps or {})
	local finished = tonumber(snap.finished) or 0
	local running = snap.status == "running"
	local parts =
		{ if running then `Step {math.min(finished + 1, total)} of {total}` else `{finished} of {total} steps` }
	local elapsed = tonumber(snap.elapsedMs)
	if elapsed then
		if running then
			elapsed += (os.clock() - self.receivedAt) * 1000
		end
		table.insert(parts, Model.fmtDuration(elapsed))
	end
	self.subtitle.Text = table.concat(parts, " · ")
end

function Progress:_render()
	local snap = self.snapshot
	if not snap then
		return
	end
	local steps = type(snap.steps) == "table" and snap.steps or {}
	local status = tostring(snap.status or "running")
	local rows = Model.timeline(steps, status, self.mine, self.open)
	self.used, self.live = {}, {}
	self:_draw(self.list, rows, true)
	for key, row in pairs(self.rows) do
		if not self.used[key] then
			row.frame.Visible = false
		end
	end

	-- the dot of one running step pulses
	local pulsing = nil
	for row in pairs(self.live) do
		if row.dot and (pulsing == nil or row.dot == self.pulseTarget) then
			pulsing = row.dot
		end
	end
	if pulsing ~= self.pulseTarget then
		self:_pulse(pulsing)
	end

	-- Keep the current step in view in a low panel, unless the person looks at something else.
	local focused = false
	for _, r in ipairs(rows) do
		focused = focused or r.focus == true
		if r.focus and r.key ~= self.focus and os.clock() - self.touchedAt > HANDS_OFF then
			self.focus = r.key
			local frame = self.rows[r.key].frame
			Env.task().defer(function()
				local list = self.list
				local y = frame.AbsolutePosition.Y - list.AbsolutePosition.Y + list.CanvasPosition.Y
				local spare = math.max(0, list.AbsoluteSize.Y - frame.AbsoluteSize.Y)
				list.CanvasPosition = Vector2.new(0, math.max(0, y - math.min(56, spare)))
			end)
		end
	end

	if not focused and self.focus ~= "" then
		self.focus = "" -- the results after a run: from the top
		self.list.CanvasPosition = Vector2.zero
	end

	if status == "running" then
		self:_startHeartbeat()
	else
		self:_stopHeartbeat()
	end
end

--- Show or clear the pause of a run, in the widget and, in a test window, over the game.
function Progress:_renderPause(pause: any?, mine: string?, answer: PauseCard.Answer?)
	if pause and self.autoOpen and pause.stepId ~= self.pauseCard.key then
		self.widget.Enabled = true -- the run needs an answer, even when the widget was closed before
	end
	local about = if pause and self.snapshot then Model.noteOf(self.snapshot.steps or {}, pause.stepId) else nil
	self.pauseCard:set(pause, mine, answer, about)
	self:_layout()
	local banner = if pause then Model.pauseView(pause, mine).banner else false
	if banner and not self.banner then
		self.banner = PauseCard.banner()
	end
	if self.banner then
		self.banner:set(if banner then pause else nil, mine, answer, about)
	end
end

--- Forget the rows of the last run.
function Progress:_clear()
	self:_pulse(nil)
	for _, row in pairs(self.rows) do
		row.frame:Destroy()
	end
	self.rows, self.live, self.open = {}, {}, {}
	self.focus, self.touchedAt = nil, -math.huge
end

--- Open the widget as soon as a test session launches, before the daemon has a run to report.
--- Clears the previous run; the first snapshot of the next run replaces this placeholder.
function Progress:starting(sessionId: string?, detail: string?)
	self.runId = nil
	self.snapshot = nil
	self:_clear()
	self:_stopHeartbeat()
	self.note.body.Text = ""
	self:_renderPause(nil)
	self.title.Text = "Starting session"
	self:_layout()
	self.subtitle.Text = (if sessionId then sessionId else "Test session") .. (if detail then ` · {detail}` else "")
	self.pill.Text = "Starting"
	self.pill.TextColor3, self.pill.BackgroundColor3 = C.running, C.running
	self:_pillPulse(true, C.running)
	self.bar.Size = UDim2.fromScale(0, 1)
	if self.autoOpen then
		self.widget.Enabled = true
	end
end

--- Apply a progress snapshot. `mine` ("client#N") marks this window's own steps as YOU; `answer` sends the
--- person's reply to the snapshot's `pause` back to the daemon.
function Progress:update(snap: any, mine: string?, answer: PauseCard.Answer?)
	local steps = type(snap.steps) == "table" and snap.steps or {}
	local total = tonumber(snap.total) or #steps
	local finished = tonumber(snap.finished) or 0
	local status = tostring(snap.status or "running")
	local color = C[status] or C.running

	if snap.runId ~= self.runId then
		self.runId = snap.runId
		self:_clear()
		if self.autoOpen then
			self.widget.Enabled = true -- surface each new run; closing it mid-run sticks
		end
	end
	self.snapshot = snap
	self.receivedAt = os.clock()
	self.mine = mine

	self.title.Text = tostring(snap.name or "playtest")
	self.brandText = if mine then `YOU ARE {Model.tag(mine)}` else "STAGEHAND"
	local note, failed = Model.currentNote(steps, status, mine)
	local noteColor = if failed then C.failed else C.running
	self.note.body.Text = note or ""
	self.note.caption.Text = if failed then "FAILED WHILE TESTING" else "TESTING"
	self.note.caption.TextColor3, self.note.accent.BackgroundColor3 = noteColor, noteColor
	self.note.frame.BackgroundColor3 = C.bg:Lerp(noteColor, 0.16)
	local pause = if status == "running" and type(snap.pause) == "table" then snap.pause else nil
	self:_renderPause(pause, mine, answer)
	if pause then
		color = C.warn
	end
	self.pill.Text = if pause then "Your turn" else RUN_LABEL[status] or status
	self.pill.TextColor3, self.pill.BackgroundColor3 = color, color
	self:_pillPulse(status == "running", color)
	self.bar.BackgroundColor3 = color
	self.bar.Size = UDim2.fromScale(if total > 0 then finished / total else 0, 1)
	self:_subtitle()
	self:_render()
end

function Progress:destroy()
	self:_stopHeartbeat()
	self:_pulse(nil)
	self:_pillPulse(false, C.muted)
	if self.banner then
		self.banner:destroy()
	end
	if self.widget then
		self.widget:Destroy()
	end
end

return Progress
