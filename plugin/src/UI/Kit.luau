--!nonstrict
-- Colours and small builders shared by the Stagehand widgets and in-game overlays.

local Env = require(script.Parent.Parent.Env)

local Kit = {}

local C = {
	bg = Color3.fromRGB(20, 22, 27),
	row = Color3.fromRGB(255, 255, 255),
	text = Color3.fromRGB(236, 238, 242),
	muted = Color3.fromRGB(148, 154, 166),
	running = Color3.fromRGB(86, 156, 255),
	passed = Color3.fromRGB(64, 196, 120),
	failed = Color3.fromRGB(240, 88, 88),
	skipped = Color3.fromRGB(110, 116, 128),
	warn = Color3.fromRGB(240, 170, 60),
	track = Color3.fromRGB(52, 56, 66),
}
C.pending = C.muted
C.cancelled = C.skipped
C.error = C.failed
Kit.C = C

function Kit.new(className: string, props: { [string]: any }, children: { Instance }?): Instance
	local inst = Instance.new(className)
	for k, v in pairs(props) do
		if k ~= "Parent" then
			inst[k] = v
		end
	end
	for _, c in ipairs(children or {}) do
		c.Parent = inst
	end
	inst.Parent = props.Parent
	return inst
end

function Kit.corner(r: number): UICorner
	return Kit.new("UICorner", { CornerRadius = UDim.new(0, r) }) :: UICorner
end

function Kit.text(props: { [string]: any }): TextLabel
	props.BackgroundTransparency = 1
	props.Font = props.Font or Enum.Font.GothamMedium
	props.TextColor3 = props.TextColor3 or C.text
	props.TextXAlignment = props.TextXAlignment or Enum.TextXAlignment.Left
	return Kit.new("TextLabel", props) :: TextLabel
end

--- Parent a ScreenGui over the game: CoreGui, or PlayerGui where that is not allowed.
function Kit.overGame(gui: ScreenGui): boolean
	local core = Env.service("CoreGui")
	if core then
		local ok = pcall(function()
			gui.Parent = core
		end)
		if ok and gui.Parent == core then
			return true
		end
	end
	local players = Env.service("Players")
	local lp = players and players.LocalPlayer
	local pg = lp and lp:FindFirstChildOfClass("PlayerGui")
	if pg then
		local ok = pcall(function()
			gui.Parent = pg
		end)
		return ok and gui.Parent == pg
	end
	return false
end

return Kit
