--!nonstrict
--[[
	PauseCard — what a `pause` step shows while the run waits for the person at Studio: the message, the time
	left, a note field and the buttons that answer it. Progress puts one in the "Stagehand Progress" widget;
	`PauseCard.banner` puts one over the game, so nobody has to look for the widget among several windows.
]]

local Env = require(script.Parent.Parent.Env)
local Kit = require(script.Parent.Kit)
local Model = require(script.Parent.ProgressModel)

local PauseCard = {}
PauseCard.__index = PauseCard

local new, corner, text, C = Kit.new, Kit.corner, Kit.text, Kit.C

-- An answer that got lost: the buttons come back when the run still waits this long after a click.
local RETRY_AFTER = 3

export type Answer = (action: string, note: string) -> ()

local function button(label: string, order: number, color: Color3, filled: boolean, parent: Instance): TextButton
	return new("TextButton", {
		Name = label,
		Text = label,
		TextSize = 12,
		Font = Enum.Font.GothamBold,
		TextColor3 = if filled then C.bg else color,
		BackgroundColor3 = color,
		BackgroundTransparency = if filled then 0 else 0.85,
		AutomaticSize = Enum.AutomaticSize.X,
		Size = UDim2.fromOffset(0, 28),
		LayoutOrder = order,
		Parent = parent,
	}, {
		corner(6),
		new("UIPadding", { PaddingLeft = UDim.new(0, 12), PaddingRight = UDim.new(0, 12) }),
	}) :: TextButton
end

function PauseCard.new(parent: Instance, props: { [string]: any }?)
	local self = setmetatable({ key = nil, answer = nil, sentAt = nil }, PauseCard)
	local frame = new("Frame", {
		Name = "Pause",
		Size = UDim2.fromScale(1, 0),
		AutomaticSize = Enum.AutomaticSize.Y,
		BackgroundColor3 = C.bg:Lerp(C.warn, 0.12),
		BorderSizePixel = 0,
		Visible = false,
		Parent = parent,
	}, {
		corner(8),
		new("UIStroke", { Color = C.warn, Transparency = 0.4 }),
	})
	self.padding = new("UIPadding", { PaddingLeft = UDim.new(0, 12), PaddingRight = UDim.new(0, 12), Parent = frame })
	self.rows = new("UIListLayout", { SortOrder = Enum.SortOrder.LayoutOrder, Parent = frame })
	for k, v in pairs(props or {}) do
		frame[k] = v
	end
	self.frame = frame

	local head =
		new("Frame", { Size = UDim2.new(1, 0, 0, 16), BackgroundTransparency = 1, LayoutOrder = 1, Parent = frame })
	self.title = text({
		Text = "",
		TextSize = 11,
		Font = Enum.Font.GothamBold,
		TextColor3 = C.warn,
		Size = UDim2.new(1, -110, 1, 0),
		TextTruncate = Enum.TextTruncate.AtEnd,
		Parent = head,
	})
	self.left = text({
		Text = "",
		TextSize = 11,
		Font = Enum.Font.Code,
		TextColor3 = C.muted,
		TextXAlignment = Enum.TextXAlignment.Right,
		AnchorPoint = Vector2.new(1, 0),
		Position = UDim2.fromScale(1, 0),
		Size = UDim2.new(0, 110, 1, 0),
		Parent = head,
	})
	self.head = head
	local function paragraph(order: number, size: number, color: Color3): TextLabel
		return text({
			Text = "",
			TextSize = size,
			TextColor3 = color,
			TextWrapped = true,
			Size = UDim2.fromScale(1, 0),
			AutomaticSize = Enum.AutomaticSize.Y,
			LayoutOrder = order,
			Parent = frame,
		})
	end
	self.about = paragraph(2, 12, C.running)
	self.message = paragraph(3, 14, C.text)
	self.untilText = paragraph(4, 11, C.muted)
	self.note = new("TextBox", {
		Text = "",
		PlaceholderText = "Note for the agent (optional)",
		PlaceholderColor3 = C.muted,
		ClearTextOnFocus = false,
		TextSize = 12,
		Font = Enum.Font.Gotham,
		TextColor3 = C.text,
		TextXAlignment = Enum.TextXAlignment.Left,
		TextWrapped = true,
		BackgroundColor3 = C.track,
		AutomaticSize = Enum.AutomaticSize.Y,
		Size = UDim2.new(1, 0, 0, 28),
		LayoutOrder = 5,
		Parent = frame,
	}, {
		corner(6),
		new("UIPadding", {
			PaddingLeft = UDim.new(0, 8),
			PaddingRight = UDim.new(0, 8),
			PaddingTop = UDim.new(0, 6),
			PaddingBottom = UDim.new(0, 6),
		}),
	}) :: TextBox
	self.buttons = new("Frame", {
		Name = "Buttons",
		Size = UDim2.new(1, 0, 0, 28),
		AutomaticSize = Enum.AutomaticSize.Y,
		BackgroundTransparency = 1,
		LayoutOrder = 6,
		Parent = frame,
	}, {
		new("UIListLayout", {
			FillDirection = Enum.FillDirection.Horizontal,
			SortOrder = Enum.SortOrder.LayoutOrder,
			Padding = UDim.new(0, 6),
			Wraps = true,
		}),
	})
	self:setTight(false)
	for i, b in ipairs(Model.PAUSE_BUTTONS) do
		button(b.label, i, C[b.color], i == 1, self.buttons).Activated:Connect(function()
			self:send(b.action)
		end)
	end
	return self
end

--- Tight: less padding, and the buttons right under the message, so a low panel shows them without scrolling.
function PauseCard:setTight(tight: boolean)
	local edge = UDim.new(0, if tight then 6 else 10)
	self.padding.PaddingTop, self.padding.PaddingBottom = edge, edge
	self.rows.Padding = UDim.new(0, if tight then 5 else 8)
	self.buttons.LayoutOrder = if tight then 2 else 6
	self.message.LayoutOrder = if tight then 1 else 3
	self.about.LayoutOrder = if tight then 3 else 2
	self.head.LayoutOrder = if tight then 0 else 1
end

function PauseCard:send(action: string)
	if not self.answer or self.sentAt then
		return
	end
	self.sentAt = os.clock()
	self.left.Text = "sending…"
	self.buttons.Visible = false
	self.answer(action, self.note.Text)
end

--- Show a pause (nil hides the card). `answer(action, note)` reports what the person chose; `about` is the note
--- of the test section the pause is in.
function PauseCard:set(pause: any?, mine: string?, answer: Answer?, about: string?)
	self.answer = answer
	if not pause then
		self.key = nil
		self.sentAt = nil
		self.frame.Visible = false
		return
	end
	if pause.stepId ~= self.key then
		self.key = pause.stepId
		self.sentAt = nil
		self.note.Text = ""
	elseif self.sentAt and os.clock() - self.sentAt > RETRY_AFTER then
		self.sentAt = nil
	end
	local view = Model.pauseView(pause, mine)
	self.title.Text = view.title
	self.about.Text = if about then "Testing: " .. about else ""
	self.about.Visible = about ~= nil
	self.message.Text = view.message
	self.untilText.Text = view.untilText
	self.untilText.Visible = view.untilText ~= ""
	self.buttons.Visible = self.sentAt == nil
	self.frame.Visible = true
	self.deadline = os.clock() + view.leftMs / 1000
	self:tick()
end

function PauseCard:tick()
	if self.key and not self.sentAt then
		self.left.Text = Model.fmtSeconds((self.deadline - os.clock()) * 1000) .. " left"
	end
end

--- The same card over the game view, answered with its buttons or Ctrl+Enter (games often lock the mouse).
--- Returns nil when nothing may be drawn over the game.
function PauseCard.banner()
	local gui = new("ScreenGui", {
		Name = "StagehandPause",
		DisplayOrder = 2147483646,
		ResetOnSpawn = false,
		ZIndexBehavior = Enum.ZIndexBehavior.Sibling,
	}) :: ScreenGui
	if not Kit.overGame(gui) then
		gui:Destroy()
		return nil
	end
	local card = PauseCard.new(gui, {
		AnchorPoint = Vector2.new(0.5, 0),
		Position = UDim2.new(0.5, 0, 0, 12),
		Size = UDim2.fromScale(0.9, 0),
		BackgroundTransparency = 0.08,
	})
	new("UISizeConstraint", { MaxSize = Vector2.new(440, math.huge), Parent = card.frame })
	card.gui = gui
	card.shortcut = text({
		Text = "Ctrl+Enter continues",
		TextSize = 11,
		TextColor3 = C.muted,
		Size = UDim2.new(1, 0, 0, 14),
		LayoutOrder = 7,
		Parent = card.frame,
	})

	-- Folds down to its title, so it does not cover the part of the game that is being tried out.
	local parts = { card.about, card.message, card.untilText, card.note, card.buttons, card.shortcut }
	local folded = false
	local fold = new("TextButton", {
		Text = "Hide",
		TextSize = 11,
		Font = Enum.Font.GothamBold,
		TextColor3 = C.muted,
		BackgroundTransparency = 1,
		AnchorPoint = Vector2.new(1, 0),
		Position = UDim2.fromScale(1, 0),
		Size = UDim2.new(0, 34, 1, 0),
		Parent = card.head,
	}) :: TextButton
	card.left.Position = UDim2.new(1, -42, 0, 0)
	local function render()
		fold.Text = if folded then "Show" else "Hide"
		for _, p in ipairs(parts) do
			p.Visible = not folded
		end
		if not folded then
			card.about.Visible = card.about.Text ~= ""
			card.untilText.Visible = card.untilText.Text ~= ""
			card.buttons.Visible = card.sentAt == nil
		end
	end
	fold.Activated:Connect(function()
		folded = not folded
		render()
	end)
	local set = PauseCard.set
	function card:set(pause, mine, answer, about)
		if pause and pause.stepId ~= self.key then
			folded = false
		end
		set(self, pause, mine, answer, about)
		render()
	end

	local input = Env.service("UserInputService")
	card.keys = input
		and input.InputBegan:Connect(function(key)
			if
				card.frame.Visible
				and (key.KeyCode == Enum.KeyCode.Return or key.KeyCode == Enum.KeyCode.KeypadEnter)
				and (input:IsKeyDown(Enum.KeyCode.LeftControl) or input:IsKeyDown(Enum.KeyCode.RightControl))
			then
				card:send("continue")
			end
		end)
	return card
end

function PauseCard:destroy()
	if self.keys then
		self.keys:Disconnect()
	end
	(self.gui or self.frame):Destroy()
end

return PauseCard
